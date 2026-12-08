import Foundation
import LanWhiskApplication
import LanWhiskCore
import LanWhiskSystem
import Security
import XCTest

@MainActor private final class MemoryKeyStore: APIKeyStoring {
  var key: String?
  var reads = 0
  var readFailure: (any Error)?
  func read() throws -> String? {
    reads += 1;
    if let readFailure { throw readFailure }
    return key
  }
  func save(_ key: String) throws { self.key = key }
  func delete() throws { key = nil }
}
private final class SettingsBrowser: NetServiceBrowser {
  override func searchForServices(ofType type: String, inDomain domain: String) {}
  override func stop() {}
}
private actor SettingsClient: ScanClient {
  func probe(address: IPv4, source: IPv4) async throws -> ProbeResult { .silent }
  private(set) var neighborReads = 0
  func neighbors(interface: String) async throws -> [Neighbor] {
    neighborReads += 1
    return [Neighbor(address: IPv4("192.0.2.1")!, mac: "00:11:22:33:44:55")]
  }
  func hostname(address: IPv4) async throws -> String? { "fixture.local" }
}
private actor SettingsFingerbank: FingerbankIdentifying {
  var calls = 0
  let gate: Suspension?
  init(gate: Suspension? = nil) { self.gate = gate }
  func identify(_ evidence: FingerbankEvidence, key: String) async throws -> FingerbankRecognition? {
    calls += 1
    if let gate { await gate.wait() }
    return try FingerbankRecognition.decode(Data(#"{"device":{"name":"Cloud fixture"},"score":81}"#.utf8))
  }
  func clearCache() {}
}

@MainActor final class IdentificationSettingsTests: XCTestCase {
  private func fixture(_ provider: SettingsFingerbank, keyStore: MemoryKeyStore, client: SettingsClient = SettingsClient()) throws -> (
    ScanModel, UserDefaults, URL
  ) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let preferences = try XCTUnwrap(UserDefaults(suiteName: directory.appendingPathComponent("prefs").path))
    let interface = NetworkInterface(name: "fixture", address: IPv4("192.0.2.1")!, subnet: try IPv4Subnet("192.0.2.0/24"))
    let model = ScanModel(
      preferences: preferences, vendors: VendorDatabase(entries: [:]), client: client,
      bonjour: BonjourDiscovery(
        fingerprints: try RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture")), makeBrowser: { SettingsBrowser() },
        resolve: { _ in }), loadInterfaces: { [interface] }, sleep: { _ in }, now: { Date(timeIntervalSince1970: 1) }, keyStore: keyStore,
      fingerbank: provider)
    model.rangeText = "192.0.2.1/32"
    return (model, preferences, directory)
  }
  func testDefaultsDoNotReadKeyOrSendEvidenceAndControlsPersist() async throws {
    let provider = SettingsFingerbank();
    let keys = MemoryKeyStore();
    keys.key = "fixture-key"
    let (model, preferences, directory) = try fixture(provider, keyStore: keys)
    defer { try? FileManager.default.removeItem(at: directory) }
    XCTAssertTrue(model.recogEnabled);
    XCTAssertFalse(model.fingerbankEnabled);
    XCTAssertEqual(keys.reads, 0)
    model.scan();
    await model.waitForScan()
    let calls = await provider.calls;
    XCTAssertEqual(calls, 0);
    XCTAssertEqual(keys.reads, 0)
    XCTAssertFalse(model.devices.isEmpty)
    model.setRecogEnabled(false);
    model.setFingerbankEnabled(true)
    XCTAssertEqual(preferences.object(forKey: "recogEnabled") as? Bool, false)
    XCTAssertEqual(preferences.object(forKey: "fingerbankEnabled") as? Bool, true)
    let reconstructedProvider = SettingsFingerbank()
    let interface = NetworkInterface(name: "fixture", address: IPv4("192.0.2.1")!, subnet: try IPv4Subnet("192.0.2.0/24"))
    let reconstructed = ScanModel(
      preferences: preferences, vendors: VendorDatabase(entries: [:]), client: SettingsClient(),
      bonjour: BonjourDiscovery(
        fingerprints: try RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture")), makeBrowser: { SettingsBrowser() },
        resolve: { _ in }), loadInterfaces: { [interface] }, sleep: { _ in }, now: { Date(timeIntervalSince1970: 1) }, keyStore: keys,
      fingerbank: reconstructedProvider)
    XCTAssertTrue(reconstructed.fingerbankEnabled);
    XCTAssertFalse(reconstructed.recogEnabled)
    XCTAssertFalse(reconstructed.isScanning);
    XCTAssertEqual(keys.reads, 0)
    let idleCalls = await reconstructedProvider.calls;
    XCTAssertEqual(idleCalls, 0)
    reconstructed.rangeText = "192.0.2.1/32";
    reconstructed.scan();
    await reconstructed.waitForScan()
    let restoredCalls = await reconstructedProvider.calls;
    XCTAssertEqual(restoredCalls, 1)
    model.scan();
    await model.waitForScan()
    XCTAssertEqual(model.devices.first?.fingerbank?.name, "Cloud fixture")
    model.search = "Cloud fixture";
    XCTAssertEqual(model.filteredDevices.count, 1)
    model.setFingerbankEnabled(false)
    XCTAssertNil(model.devices.first?.fingerbank);
    XCTAssertTrue(model.filteredDevices.isEmpty)
    XCTAssertNil(preferences.object(forKey: "api-key"))
  }
  func testKeyStatusFollowsTheStoreAndReportsAReadFailure() throws {
    let keys = MemoryKeyStore()
    let (model, _, directory) = try fixture(SettingsFingerbank(), keyStore: keys)
    defer { try? FileManager.default.removeItem(at: directory) }
    model.refreshKeyStatus()
    XCTAssertFalse(model.hasAPIKey)
    keys.key = "fixture-key"
    model.refreshKeyStatus()
    XCTAssertTrue(model.hasAPIKey)
    XCTAssertNil(model.errorMessage)
    keys.readFailure = CommandError.outputLimit
    model.refreshKeyStatus()
    XCTAssertEqual(model.errorMessage, "A system command exceeded its output limit.")
    XCTAssertTrue(model.hasAPIKey, "a failed read must not change the last known state")
  }
  func testScanWithFingerbankOnExplainsAMissingOrUnreadableKey() async throws {
    let provider = SettingsFingerbank()
    let keys = MemoryKeyStore()
    let (model, _, directory) = try fixture(provider, keyStore: keys)
    defer { try? FileManager.default.removeItem(at: directory) }
    model.setFingerbankEnabled(true)
    model.scan()
    await model.waitForScan()
    XCTAssertEqual(model.identificationStatus, "Add your Fingerbank API key in Identification settings")
    keys.readFailure = CommandError.timedOut("fixture")
    model.scan()
    await model.waitForScan()
    XCTAssertEqual(model.identificationStatus, "fixture timed out.")
    let calls = await provider.calls
    XCTAssertEqual(calls, 0)
    XCTAssertFalse(model.devices.isEmpty, "local results survive an identification failure")
  }
  func testDisplayNamePrefersTheSavedNameAndInterfaceChangeRestoresTheSuggestedRange() async throws {
    let (model, _, directory) = try fixture(SettingsFingerbank(), keyStore: MemoryKeyStore())
    defer { try? FileManager.default.removeItem(at: directory) }
    model.scan()
    await model.waitForScan()
    let device = try XCTUnwrap(model.devices.first)
    XCTAssertEqual(model.displayName(device), device.discoveredName)
    model.saveName("Desk", device: device)
    XCTAssertEqual(model.displayName(device), "Desk")
    XCTAssertEqual(model.rangeText, "192.0.2.1/32")
    model.interfaceChanged()
    XCTAssertEqual(model.rangeText, "192.0.2.0/24")
  }
  func testSearchAndDiscoveredNameUseUPnPEvidence() throws {
    let (model, _, directory) = try fixture(SettingsFingerbank(), keyStore: MemoryKeyStore())
    defer { try? FileManager.default.removeItem(at: directory) }
    var speaker = Device(address: IPv4("192.0.2.2")!, presence: .ssdp)
    speaker.upnp = [UPnPEvidence(server: "Fixture/1.0"), UPnPEvidence(friendlyName: "Lounge speaker", manufacturer: "Maker", model: "S1")]
    model.devices = [speaker, Device(address: IPv4("192.0.2.3")!, presence: .responded)]
    XCTAssertEqual(speaker.discoveredName, "Lounge speaker")
    for term in ["fixture/1.0", "lounge", "maker", "s1"] {
      model.search = term
      XCTAssertEqual(model.filteredDevices.map(\.id), ["192.0.2.2"], term)
    }
  }
  func testScanMenuRulesFollowScanningAndResults() async throws {
    let gate = Suspension()
    let keys = MemoryKeyStore()
    keys.key = "fixture"
    let client = SettingsClient()
    let (model, _, directory) = try fixture(SettingsFingerbank(gate: gate), keyStore: keys, client: client)
    defer { try? FileManager.default.removeItem(at: directory) }
    XCTAssertTrue(model.canStartScan)
    XCTAssertFalse(model.canExport, "nothing to export before a scan")
    let selected = model.interfaceID
    model.interfaceID = "absent"
    XCTAssertFalse(model.canStartScan, "no interface to scan")
    model.scan()
    XCTAssertFalse(model.isScanning, "scan() needs an interface")
    model.interfaceID = selected
    // Fingerbank is on with a key so the scan waits on the gated stand-in after its devices are published.
    model.setFingerbankEnabled(true)
    model.scan()
    for _ in 0..<10000 {
      if await gate.calls > 0 { break }
      await Task.yield()
    }
    let reached = await gate.calls > 0
    guard reached else { return XCTFail("the scan never reached the gated Fingerbank stand-in") }
    XCTAssertTrue(model.isScanning)
    XCTAssertFalse(model.devices.isEmpty)
    XCTAssertFalse(model.canStartScan)
    XCTAssertFalse(model.canExport, "results exist, but the scan is still running")
    // scan() asks the same rule: a second call while one runs starts nothing, so the neighbour table is read once.
    model.scan()
    await gate.release()
    await model.waitForScan()
    let neighborReads = await client.neighborReads
    XCTAssertEqual(neighborReads, 1)
    XCTAssertTrue(model.canStartScan)
    XCTAssertTrue(model.canExport)
  }
  func testSavedNamesAreOrderedByNameThenKey() throws {
    let (model, _, directory) = try fixture(SettingsFingerbank(), keyStore: MemoryKeyStore())
    defer { try? FileManager.default.removeItem(at: directory) }
    // Printer has the lowest key, so an order by key alone would put it first. The names are kept in a dictionary,
    // whose order changes from run to run, so several share a name: an order by name alone would have to fall into
    // place by chance.
    model.saveName("Printer", device: Device(address: IPv4("192.0.2.9")!, mac: "00:11:22:33:44:10", presence: .responded))
    let desks = ["55", "22", "44", "11", "33", "66"]
    for suffix in desks {
      model.saveName("Desk", device: Device(address: IPv4("192.0.2.8")!, mac: "00:11:22:33:44:\(suffix)", presence: .responded))
    }
    XCTAssertEqual(model.savedNames.map(\.name), desks.map { _ in "Desk" } + ["Printer"])
    XCTAssertEqual(model.savedNames.map(\.key), desks.sorted().map { "mac:00:11:22:33:44:\($0)" } + ["mac:00:11:22:33:44:10"])
  }
  func testKeychainFailureTellsTheUserWhatToDo() {
    XCTAssertEqual(
      KeyStoreError().localizedDescription, "LanWhisk could not access its Fingerbank key in Keychain. Unlock Keychain and try again.")
  }
  func testDisablingDuringRequestRejectsLateResult() async throws {
    let gate = Suspension();
    let provider = SettingsFingerbank(gate: gate);
    let keys = MemoryKeyStore();
    keys.key = "fixture"
    let (model, _, directory) = try fixture(provider, keyStore: keys)
    defer { try? FileManager.default.removeItem(at: directory) }
    model.setFingerbankEnabled(true);
    model.scan()
    for _ in 0..<10000 {
      if await gate.calls > 0 { break };
      await Task.yield()
    }
    let started = await gate.calls;
    XCTAssertEqual(started, 1)
    model.setFingerbankEnabled(false);
    await gate.release();
    await model.waitForScan()
    XCTAssertNil(model.devices.first?.fingerbank);
    XCTAssertEqual(model.identificationStatus, "Fingerbank is off")
  }
  func testKeyReplacementRejectsLateResultAndDeleteDisables() async throws {
    let gate = Suspension();
    let provider = SettingsFingerbank(gate: gate);
    let keys = MemoryKeyStore();
    keys.key = "fixture"
    let (model, _, directory) = try fixture(provider, keyStore: keys)
    defer { try? FileManager.default.removeItem(at: directory) }
    model.setFingerbankEnabled(true);
    model.scan()
    for _ in 0..<10000 {
      if await gate.calls > 0 { break };
      await Task.yield()
    }
    let started = await gate.calls;
    XCTAssertEqual(started, 1)
    model.saveAPIKey("replacement");
    await gate.release();
    await model.waitForScan()
    XCTAssertNil(model.devices.first?.fingerbank);
    XCTAssertEqual(keys.key, "replacement")
    model.deleteAPIKey();
    XCTAssertNil(keys.key);
    XCTAssertFalse(model.fingerbankEnabled)
  }
  func testRecogOffRemovesMatchButKeepsRawEvidence() throws {
    let (model, _, directory) = try fixture(SettingsFingerbank(), keyStore: MemoryKeyStore())
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = try RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture"))
    model.devices = [
      Device(
        address: IPv4("192.0.2.2")!, presence: .advertised,
        services: [
          AdvertisedService(
            name: "Desk", type: "_device-info._tcp.", port: 0, hostname: "", model: "MacBookPro18,3",
            recognition: database.recognize(model: "MacBookPro18,3"))
        ])
    ]
    XCTAssertFalse(model.devices[0].recognitions.isEmpty)
    model.setRecogEnabled(false)
    XCTAssertTrue(model.devices[0].recognitions.isEmpty);
    XCTAssertEqual(model.devices[0].model, "MacBookPro18,3")
  }
  func testKeychainQueriesHaveDedicatedServiceAndDoNotSynchronize() throws {
    var saved: Data?
    let store = FingerbankKeyStore(
      copy: { query, result in
        let query = query as NSDictionary
        XCTAssertEqual(query[kSecAttrService] as? String, "com.milosrandelovic.lanwhisk.fingerbank")
        XCTAssertEqual(query[kSecAttrSynchronizable] as? Bool, false)
        guard let saved else { return errSecItemNotFound }
        result?.pointee = saved as CFData;
        return errSecSuccess
      },
      add: { query, _ in
        let query = query as NSDictionary
        XCTAssertEqual(query[kSecAttrAccessible] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        saved = query[kSecValueData] as? Data;
        return errSecSuccess
      },
      update: { _, attributes in
        guard saved != nil else { return errSecItemNotFound }
        saved = (attributes as NSDictionary)[kSecValueData] as? Data;
        return errSecSuccess
      },
      remove: { _ in
        saved = nil;
        return errSecSuccess
      })
    XCTAssertNil(try store.read());
    try store.save("fixture-key");
    XCTAssertEqual(try store.read(), "fixture-key")
    try store.save("replacement");
    XCTAssertEqual(try store.read(), "replacement")
    try store.delete();
    XCTAssertNil(try store.read())
  }
}
