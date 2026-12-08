import AppKit
import Foundation
import LanWhiskCore
import LanWhiskSystem
import Observation

@MainActor @Observable public final class ScanModel {
  public var interfaces: [NetworkInterface] = []
  public var interfaceID = ""
  public var rangeText = ""
  public var devices: [Device] = []
  public var selection: String?
  public var search = ""
  public var isScanning = false
  public var isStopping = false
  public var progress = 0.0
  public var phase = "Ready to discover"
  public var diagnostics: [String] = []
  public var lastScan: Date?
  public var showInspector = true
  public var showHelp = false
  public var showSavedNames = false
  public var showIdentificationSettings = false
  public private(set) var recogEnabled: Bool
  public private(set) var fingerbankEnabled: Bool
  public private(set) var hasAPIKey = false
  public var identificationStatus = "Fingerbank is off"
  private let keyStore: (any APIKeyStoring)?
  private let fingerbank: (any FingerbankIdentifying)?
  private let ssdp: (any SSDPDiscovering)?
  private let ipv6: (any IPv6Discovering)?
  private var providerGeneration = 0
  private var identificationTask: Task<Void, Never>?

  public var errorMessage: String?
  private var aliases: AliasBook
  private var aliasLoadingFailed = false
  private let preferences: UserDefaults
  private let engine: ScanEngine
  private let bonjour: BonjourDiscovery
  private let loadInterfaces: @MainActor () throws -> [NetworkInterface]
  private let sleep: @Sendable (_ duration: Duration) async throws -> Void
  private let now: @Sendable () -> Date
  private var scanTask: Task<Void, Never>?
  private var scanDevices: [Device] = []
  private var resultScope = ""
  private var resultInterfaceName = ""
  private let beforeIPv4Publication: @Sendable (_ devices: [Device]) async -> Void
  private let beforeSSDPWait: @Sendable () async -> Void

  public init(
    preferences: UserDefaults, vendors: VendorDatabase, client: any ScanClient, bonjour: BonjourDiscovery,
    loadInterfaces: @escaping @MainActor () throws -> [NetworkInterface],
    sleep: @escaping @Sendable (_ duration: Duration) async throws -> Void, now: @escaping @Sendable () -> Date,
    keyStore: (any APIKeyStoring)? = nil, fingerbank: (any FingerbankIdentifying)? = nil, ssdp: (any SSDPDiscovering)? = nil,
    ipv6: (any IPv6Discovering)? = nil, beforeSSDPWait: @escaping @Sendable () async -> Void = {},
    beforeIPv4Publication: @escaping @Sendable (_ devices: [Device]) async -> Void = { _ in }
  ) {
    self.beforeIPv4Publication = beforeIPv4Publication
    self.beforeSSDPWait = beforeSSDPWait
    self.keyStore = keyStore;
    self.fingerbank = fingerbank;
    self.ssdp = ssdp;
    self.ipv6 = ipv6
    recogEnabled = preferences.object(forKey: "recogEnabled") as? Bool ?? true
    fingerbankEnabled = preferences.object(forKey: "fingerbankEnabled") as? Bool ?? false
    bonjour.recogEnabled = preferences.object(forKey: "recogEnabled") as? Bool ?? true
    self.bonjour = bonjour
    self.loadInterfaces = loadInterfaces
    self.sleep = sleep
    self.now = now
    self.preferences = preferences
    self.engine = ScanEngine(client: client, vendors: vendors)
    self.aliases = try! AliasBook(entries: [:])
    do {
      if let stored = preferences.object(forKey: "deviceNames") {
        guard let entries = stored as? [String: String] else { throw AliasError.invalidData }
        self.aliases = try AliasBook(entries: entries)
      }
    } catch {
      aliasLoadingFailed = true;
      errorMessage = error.localizedDescription
    }
    if fingerbankEnabled { identificationStatus = "Fingerbank enabled; requests run during your next scan" }
    refreshInterfaces()
  }

  public var selectedInterface: NetworkInterface? { interfaces.first { $0.id == interfaceID } }
  public var selectedDevice: Device? { devices.first { $0.id == selection } }
  public var identifiedCount: Int {
    devices.filter {
      $0.hostname != nil || !$0.services.isEmpty || $0.vendor != nil
        || $0.upnp.contains { evidence in
          [evidence.server, evidence.friendlyName, evidence.manufacturer, evidence.model].contains {
            EvidenceText.bounded($0, limit: 512) != nil
          }
        } || $0.fingerbank != nil || !customName($0).isEmpty
    }.count
  }
  public var filteredDevices: [Device] {
    devices.filter { device in
      search.isEmpty
        || [
          device.id, device.mac ?? "", device.hostname ?? "", device.vendor ?? "", customName(device), device.category.label,
          device.model ?? "", device.allAddresses.map(\.description).joined(separator: " "),
          device.fingerbank.map { "\($0.name) \($0.manufacturer ?? "") \($0.operatingSystem ?? "") \($0.source)" } ?? "",
          device.upnp.map { "\($0.server ?? "") \($0.friendlyName ?? "") \($0.manufacturer ?? "") \($0.model ?? "")" }.joined(
            separator: " "),
          device.recognitions.map { "\($0.product) \($0.vendor) \($0.deviceType) \($0.source) \($0.advertisedModel)" }.joined(
            separator: " "), device.services.flatMap { [$0.name, $0.friendlyName ?? "", $0.label, $0.type] }.joined(separator: " "),
        ].contains { $0.localizedCaseInsensitiveContains(search) }
    }
  }

  public func aliasKey(_ device: Device) -> String {
    let scope: String
    switch device.address {
    case .v4: scope = resultScope
    case .v6: scope = "ipv6:\(resultInterfaceName)"
    }
    return device.mac != nil ? device.identityKey : "\(scope):\(device.identityKey)"
  }
  public func customName(_ device: Device) -> String { aliases.entries[aliasKey(device)] ?? "" }
  public func displayName(_ device: Device) -> String { customName(device).isEmpty ? device.discoveredName : customName(device) }
  public func saveName(_ name: String, device: Device) {
    guard !isScanning else { return }
    guard !aliasLoadingFailed else {
      errorMessage = AliasError.invalidData.localizedDescription;
      return
    }
    do {
      try aliases.set(name, for: aliasKey(device))
      preferences.set(aliases.entries, forKey: "deviceNames")
    } catch { errorMessage = error.localizedDescription }
  }

  public var savedNames: [(key: String, name: String)] {
    aliases.entries.map { (key: $0.key, name: $0.value) }.sorted { ($0.name, $0.key) < ($1.name, $1.key) }
  }

  public func removeSavedName(key: String) {
    guard !aliasLoadingFailed else {
      errorMessage = AliasError.invalidData.localizedDescription;
      return
    }
    do {
      try aliases.set("", for: key)
      preferences.set(aliases.entries, forKey: "deviceNames")
    } catch { errorMessage = error.localizedDescription }
  }

  public func waitForScan() async { await scanTask?.value }

  public func refreshInterfaces() {
    guard !isScanning else { return }
    do {
      interfaces = try loadInterfaces()
      if !interfaces.contains(where: { $0.id == interfaceID }) { interfaceID = interfaces.first?.id ?? "" }
      rangeText = selectedInterface?.suggestedRange ?? ""
      if interfaces.isEmpty { phase = "Connect to Wi-Fi or Ethernet to begin" }
    } catch { errorMessage = "Could not read network interfaces: \(error.localizedDescription)" }
  }

  /// Whether `scan()` gets past its first check: none is running and an interface is selected. An invalid range still stops it.
  public var canStartScan: Bool { !isScanning && selectedInterface != nil }
  /// Whether there is a finished or stopped scan's result to export.
  public var canExport: Bool { !devices.isEmpty && !isScanning }

  public func interfaceChanged() { rangeText = selectedInterface?.suggestedRange ?? "" }

  public func cancel() {
    guard isScanning else { return }
    isStopping = true
    phase = "Stopping…"
    scanTask?.cancel()
    identificationTask?.cancel()
    bonjour.stop()
  }

  public func scan() {
    guard canStartScan, let interface = selectedInterface else { return }
    let range: IPv4Subnet?
    do {
      if let subnet = interface.subnet {
        let requested = try IPv4Subnet(rangeText)
        _ = try requested.hosts(inside: subnet)
        range = requested
      } else {
        guard !interface.ipv6Subnets.isEmpty else { throw RangeError.outsideInterface }
        range = nil
      }
    } catch {
      errorMessage = error.localizedDescription;
      return
    }
    invalidateIdentification()
    let scanGeneration = providerGeneration
    isScanning = true
    isStopping = false
    progress = 0
    diagnostics = []
    selection = nil
    devices = []
    scanDevices = []
    resultInterfaceName = interface.name
    resultScope = interface.subnet?.description ?? "ipv6:\(interface.name)"
    phase = "Discovering devices…"
    bonjour.start(interfaceName: interface.name, interfaceIndex: interface.index) { [weak self] in
      guard let self, let range else { return }
      self.publishIPv4Devices(self.scanDevices, range: range)
    }
    scanTask = Task { [self] in
      defer {
        bonjour.stop()
        isScanning = false
        isStopping = false
        scanTask = nil
      }
      do {
        async let minimumBrowse: Void = sleep(.seconds(4))
        async let ssdpCollection = collectSSDP(interface: interface, range: range)
        var result = ScanResult(devices: [], diagnostics: [])
        if let range, let subnet = interface.subnet, let address = interface.address {
          result = try await engine.scan(
            range: range, interfaceSubnet: subnet, interfaceName: interface.name, localAddress: address,
            devicesChanged: { [weak self, beforeIPv4Publication] devices in
              await beforeIPv4Publication(devices)
              await self?.publishIPv4Devices(devices, range: range)
            }
          ) { [weak self] completed, total in await self?.updateProgress(completed: completed, total: total) }
        }
        try Task.checkCancellation()
        phase = "Gathering device details…"
        try await minimumBrowse
        try Task.checkCancellation()
        await beforeSSDPWait()
        let ssdpResult = try await ssdpCollection
        try Task.checkCancellation()
        let bonjourDiagnostics = bonjour.snapshotDiagnostics.sorted()
        bonjour.stop()
        if let range { result.devices = IdentificationMerger.merge(devices: result.devices, services: bonjour.observations, range: range) }
        var byAddress = Dictionary(uniqueKeysWithValues: result.devices.map { ($0.address, $0) })
        for (address, evidence) in ssdpResult.observations {
          var device = byAddress[.v4(address)] ?? Device(address: address, presence: .ssdp)
          if device.presence == .neighbor { device.presence = .ssdp }
          device.upnp = evidence;
          byAddress[.v4(address)] = device
        }
        if let range { publishIPv4Devices(Array(byAddress.values), range: range) }
        diagnostics = result.diagnostics + bonjourDiagnostics + ssdpResult.diagnostics
        let ipv6Result =
          try await ipv6?.discover(interface: interface, services: bonjour.ipv6Observations) ?? ScanResult(devices: [], diagnostics: [])
        try Task.checkCancellation()
        devices = DeviceMerger.merge(Array(byAddress.values) + ipv6Result.devices)
        if let selectedAddress = selection {
          selection = devices.first { $0.allAddresses.contains { $0.description == selectedAddress } }?.id
        }
        if !recogEnabled { clearRecogResults() }
        diagnostics = result.diagnostics + bonjourDiagnostics + ssdpResult.diagnostics + ipv6Result.diagnostics
        bonjour.stop()
        if scanGeneration == providerGeneration { await identifyDevices() }
        try Task.checkCancellation()
        lastScan = now()
        progress = 1
        phase = "Scan complete"
      } catch is CancellationError { phase = "Scan stopped" } catch {
        phase = "Scan failed";
        errorMessage = error.localizedDescription
      }
    }
  }

  private func collectSSDP(interface: NetworkInterface, range: IPv4Subnet?) async throws -> SSDPResult {
    guard let ssdp, let address = interface.address, let range else { return SSDPResult() }
    return try await ssdp.discover(source: address, range: range)
  }

  private func publishIPv4Devices(_ discovered: [Device], range: IPv4Subnet) {
    guard isScanning, !isStopping else { return }
    scanDevices = discovered
    let updated = IdentificationMerger.merge(devices: discovered, services: bonjour.observations, range: range)
    if devices != updated { devices = updated }
    if !recogEnabled { clearRecogResults() }
  }

  public func setRecogEnabled(_ enabled: Bool) {
    recogEnabled = enabled;
    preferences.set(enabled, forKey: "recogEnabled");
    bonjour.recogEnabled = enabled
    clearRecogResults()
  }
  private func clearRecogResults() {
    for index in devices.indices { for service in devices[index].services.indices { devices[index].services[service].recognition = nil } }
  }
  public func setFingerbankEnabled(_ enabled: Bool) {
    invalidateIdentification()
    fingerbankEnabled = enabled;
    preferences.set(enabled, forKey: "fingerbankEnabled")
    if !enabled, let fingerbank { Task { await fingerbank.clearCache() } }
    identificationStatus = enabled ? "Fingerbank enabled; requests run during your next scan" : "Fingerbank is off"
  }
  public func refreshKeyStatus() { do { hasAPIKey = try keyStore?.read() != nil } catch { errorMessage = error.localizedDescription } }
  public func saveAPIKey(_ key: String) {
    let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard EvidenceText.bounded(key, limit: 512) != nil, !key.contains(where: \.isWhitespace), key.allSatisfy(\.isASCII) else {
      errorMessage = "Enter a valid Fingerbank API key.";
      return
    }
    do {
      guard let keyStore else { throw KeyStoreError() }
      try keyStore.save(key);
      invalidateIdentification();
      hasAPIKey = true
      identificationStatus = "Key saved in Keychain; scan again to use it"
    } catch { errorMessage = error.localizedDescription }
  }
  public func deleteAPIKey() {
    do {
      try keyStore?.delete();
      invalidateIdentification();
      hasAPIKey = false;
      setFingerbankEnabled(false)
    } catch { errorMessage = error.localizedDescription }
  }
  private func invalidateIdentification() {
    providerGeneration += 1;
    identificationTask?.cancel();
    identificationTask = nil
    for index in devices.indices { devices[index].fingerbank = nil }
  }
  private func identifyDevices() async {
    guard fingerbankEnabled, let fingerbank else { return }
    let key: String
    do {
      guard let stored = try keyStore?.read(), !stored.isEmpty else {
        identificationStatus = "Add your Fingerbank API key in Identification settings";
        return
      }
      key = stored;
      hasAPIKey = true
    } catch {
      identificationStatus = error.localizedDescription;
      return
    }
    let generation = providerGeneration
    let candidates = Array(devices.prefix(128))
    let omitted = devices.count > candidates.count
    identificationStatus = "Identifying with Fingerbank…"
    let task = Task { [self] in
      for device in candidates {
        do {
          try Task.checkCancellation()
          guard generation == providerGeneration, fingerbankEnabled else { return }
          let recognition = try await fingerbank.identify(FingerbankEvidence(device: device), key: key)
          try Task.checkCancellation()
          guard generation == providerGeneration, fingerbankEnabled else { return }
          if let index = devices.firstIndex(where: { $0.id == device.id }) { devices[index].fingerbank = recognition }
        } catch is CancellationError {
          if generation == providerGeneration { identificationStatus = "Fingerbank lookup stopped" }
          return
        } catch {
          guard generation == providerGeneration else { return }
          identificationStatus = error.localizedDescription
          return
        }
      }
      if generation == providerGeneration {
        identificationStatus =
          omitted ? "Fingerbank lookup complete; scan budget limited this lookup to 128 rows" : "Fingerbank lookup complete"
      }
    }
    identificationTask = task
    await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
    if generation == providerGeneration { identificationTask = nil }
  }

  private func updateProgress(completed: Int, total: Int) {
    guard !isStopping else { return }
    progress = Double(completed) / Double(max(1, total))
    phase = completed == total ? "Resolving names and services…" : "Probing \(completed) of \(total) addresses…"
  }

  public func export() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.commaSeparatedText]
    panel.nameFieldStringValue = "LanWhisk.csv"
    panel.begin { [weak self] response in
      guard response == .OK, let url = panel.url, let self else { return }
      let names = self.devices.reduce(into: [String: String]()) { $0[$1.identityKey] = self.customName($1) }
      do { try CSVExport.render(devices: self.devices, names: names).write(to: url, atomically: true, encoding: .utf8) } catch {
        self.errorMessage = "Could not export: \(error.localizedDescription)"
      }
    }
  }
}
