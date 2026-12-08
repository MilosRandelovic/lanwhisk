import Foundation
import LanWhiskApplication
import LanWhiskCore
import LanWhiskSystem
import Security
import XCTest

private actor IntegrationClient: ScanClient {
  var probes = 0
  func probe(address: IPv4, source: IPv4) async throws -> ProbeResult {
    probes += 1;
    return .silent
  }
  func neighbors(interface: String) async throws -> [Neighbor] { [] }
  func hostname(address: IPv4) async throws -> String? { nil }
}
private actor IntegrationRunner: CommandExecuting {
  func run(executable: String, arguments: [String], timeout: Duration) async throws -> CommandOutput { CommandOutput(status: 2, text: "") }
}
private actor IntegrationSSDP: SSDPDiscovering {
  let gate: Suspension?
  let count: Int
  var calls = 0
  init(gate: Suspension? = nil, count: Int = 1) {
    self.gate = gate;
    self.count = count
  }
  func discover(source: IPv4, range: IPv4Subnet) async throws -> SSDPResult {
    calls += 1;
    XCTAssertEqual(source.description, "192.0.2.1")
    if let gate { await gate.wait() }
    return SSDPResult(
      observations: Dictionary(
        uniqueKeysWithValues: (2..<(2 + count)).map { (IPv4(value: source.value + UInt32($0 - 1)), [UPnPEvidence()]) }),
      diagnostics: ["SSDP fixture diagnostic"])
  }
}
private actor IntegrationIPv6: IPv6Discovering {
  let gate: Suspension?
  var calls = 0
  init(gate: Suspension? = nil) { self.gate = gate }
  func discover(interface: NetworkInterface, services: [IPv6: [AdvertisedService]]) async throws -> ScanResult {
    calls += 1
    if let gate { await gate.wait() }
    return try await IPv6Discovery(snapshot: { Data() }, runner: IntegrationRunner(), vendors: VendorDatabase(entries: [:])).discover(
      interface: interface, services: services)
  }
}
@MainActor private final class IntegrationKeys: APIKeyStoring {
  var writes: [String] = []
  func read() throws -> String? { "fixture-key" }
  func save(_ key: String) throws { writes.append(key) }
  func delete() throws {}
}
private actor IntegrationProvider: FingerbankIdentifying {
  let gate: Suspension?
  let fail: Bool
  var calls = 0
  init(gate: Suspension? = nil, fail: Bool = false) {
    self.gate = gate;
    self.fail = fail
  }
  func identify(_ evidence: FingerbankEvidence, key: String) async throws -> FingerbankRecognition? {
    calls += 1
    if let gate { await gate.wait() }
    if fail { throw FingerbankError.forbidden }
    return try FingerbankRecognition.decode(Data(#"{"device":{"name":"Cloud fixture"},"score":50}"#.utf8))
  }
  func clearCache() {}
}
@MainActor final class ScanIntegrationBoundaryTests: XCTestCase {
  private struct Fixture {
    let model: ScanModel
    let browser: BoundaryBrowser
    let bonjour: BonjourDiscovery
    let client: IntegrationClient
    let keys: IntegrationKeys
    let directory: URL
  }
  private func fixture(
    ipv6Only: Bool = false, browse: Suspension? = nil, ssdp: IntegrationSSDP = IntegrationSSDP(), ipv6: IntegrationIPv6 = IntegrationIPv6(),
    provider: IntegrationProvider = IntegrationProvider(), recog: Bool = true, checkpoint: Suspension? = nil
  ) throws -> Fixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let preferences = try XCTUnwrap(UserDefaults(suiteName: directory.appendingPathComponent("preferences").path))
    preferences.set(recog, forKey: "recogEnabled")
    let browser = BoundaryBrowser();
    let client = IntegrationClient();
    let keys = IntegrationKeys()
    let bonjour = BonjourDiscovery(
      fingerprints: try RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture")), makeBrowser: { browser }, resolve: { _ in })
    var interface = NetworkInterface(name: "fixture", ipv6Subnets: [IPv6Subnet(address: IPv6("fe80::1%fixture")!, prefix: 64)!], index: 7)
    if !ipv6Only {
      interface.address = IPv4("192.0.2.1")!;
      interface.subnet = try IPv4Subnet("192.0.2.0/24")
    }
    let fixedInterface = interface
    let model = ScanModel(
      preferences: preferences, vendors: VendorDatabase(entries: [:]), client: client, bonjour: bonjour,
      loadInterfaces: { [fixedInterface] }, sleep: { _ in if let browse { await browse.wait() } },
      now: { Date(timeIntervalSince1970: 123) }, keyStore: keys, fingerbank: provider, ssdp: ssdp, ipv6: ipv6,
      beforeSSDPWait: { if let checkpoint { await checkpoint.wait() } })
    if !ipv6Only { model.rangeText = "192.0.2.1/32" }
    return Fixture(model: model, browser: browser, bonjour: bonjour, client: client, keys: keys, directory: directory)
  }
  private func wait(_ gate: Suspension) async {
    for _ in 0..<10000 {
      if await gate.calls > 0 { break };
      await Task.yield()
    }
    let calls = await gate.calls;
    XCTAssertGreaterThan(calls, 0)
  }
  private func resolve(_ fixture: Fixture, addresses: [Data]) {
    let service = BoundaryService(addresses: addresses)
    fixture.browser.delegate?.netServiceBrowser?(fixture.browser, didFind: service, moreComing: false)
    service.delegate?.netServiceDidResolveAddress?(service)
  }
  func testIPv6OnlyModelEntryDiagnosticsOffLinkAndLiteralAliasScope() async throws {
    let browse = Suspension();
    let ssdp = IntegrationSSDP();
    let ipv6 = IntegrationIPv6();
    let provider = IntegrationProvider()
    let fixture = try fixture(ipv6Only: true, browse: browse, ssdp: ssdp, ipv6: ipv6, provider: provider)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    fixture.model.scan();
    await wait(browse)
    resolve(fixture, addresses: [fixtureIPv6Socket("fe80::2"), fixtureIPv6Socket("2001:db8::2"), fixtureIPv6Socket("fe80::3", scope: 8)])
    await browse.release();
    await fixture.model.waitForScan()
    XCTAssertEqual(Set(fixture.model.devices.map(\.id)), ["fe80::1%fixture", "fe80::2%fixture"])
    let device = try XCTUnwrap(fixture.model.devices.first { $0.id == "fe80::2%fixture" })
    XCTAssertEqual(fixture.model.aliasKey(device), "ipv6:fixture:ip:fe80::2%fixture")
    fixture.model.saveName("Fixture alias", device: device)
    XCTAssertEqual(fixture.model.savedNames.first?.key, "ipv6:fixture:ip:fe80::2%fixture")
    XCTAssertEqual(device.model, "MacBookPro18,3");
    XCTAssertEqual(device.presence, .advertised)
    XCTAssertTrue(fixture.model.diagnostics.contains { $0.contains("no usable entries") })
    let calls = await ipv6.calls;
    XCTAssertEqual(calls, 1)
    let ssdpCalls = await ssdp.calls;
    XCTAssertEqual(ssdpCalls, 0)
    let probes = await fixture.client.probes;
    XCTAssertEqual(probes, 0)
    let cloud = await provider.calls;
    XCTAssertEqual(cloud, 0)
  }
  func testImmediateIPv6OnlyStopPreservesStoppingWhileBrowseDrains() async throws {
    let browse = Suspension();
    let ipv6 = IntegrationIPv6()
    let fixture = try fixture(ipv6Only: true, browse: browse, ipv6: ipv6)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    fixture.model.scan();
    fixture.model.cancel()
    await wait(browse)
    XCTAssertTrue(fixture.model.isScanning)
    XCTAssertTrue(fixture.model.isStopping)
    XCTAssertEqual(fixture.model.phase, "Stopping…")
    await browse.release();
    await fixture.model.waitForScan()
    XCTAssertFalse(fixture.model.isScanning)
    XCTAssertFalse(fixture.model.isStopping)
    XCTAssertEqual(fixture.model.phase, "Scan stopped")
    XCTAssertNil(fixture.model.lastScan)
    let ipv6Calls = await ipv6.calls;
    XCTAssertEqual(ipv6Calls, 0)
  }
  func testLateBonjourBeforeSSDPCutoffAndStopBeforeIPv6() async throws {
    let ssdpGate = Suspension();
    let ipv6Gate = Suspension();
    let checkpoint = Suspension()
    let fixture = try fixture(ssdp: IntegrationSSDP(gate: ssdpGate), ipv6: IntegrationIPv6(gate: ipv6Gate), checkpoint: checkpoint)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    fixture.model.scan();
    await wait(checkpoint);
    await wait(ssdpGate)
    XCTAssertFalse(fixture.browser.stopped)
    resolve(fixture, addresses: [fixtureIPv4Socket("192.0.2.1"), fixtureIPv6Socket("fe80::2")])
    await checkpoint.release();
    await ssdpGate.release();
    await wait(ipv6Gate)
    XCTAssertTrue(fixture.browser.stopped);
    XCTAssertNil(fixture.browser.delegate)
    XCTAssertTrue(fixture.model.isScanning)
    XCTAssertEqual(fixture.model.devices.first { $0.id == "192.0.2.1" }?.model, "MacBookPro18,3")
    XCTAssertEqual(fixture.model.devices.first { $0.id == "192.0.2.2" }?.presence, .ssdp)
    await ipv6Gate.release();
    await fixture.model.waitForScan()
    XCTAssertEqual(fixture.model.devices.first { $0.id == "192.0.2.1" }?.model, "MacBookPro18,3")
    XCTAssertEqual(fixture.model.devices.first { $0.id == "fe80::2%fixture" }?.model, "MacBookPro18,3")
    let emptySSDP = try XCTUnwrap(fixture.model.devices.first { $0.id == "192.0.2.2" })
    XCTAssertEqual(emptySSDP.presence, .ssdp);
    XCTAssertEqual(emptySSDP.upnp, [UPnPEvidence()])
    XCTAssertEqual(fixture.model.identifiedCount, 2)
    XCTAssertTrue(fixture.model.diagnostics.contains("SSDP fixture diagnostic"))
  }
  func testRecogOffAndDisableDuringBrowsePreserveRawEvidenceAndProviderStatus() async throws {
    for initiallyEnabled in [false, true] {
      let browse = Suspension();
      let fixture = try fixture(browse: browse, recog: initiallyEnabled)
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      fixture.model.scan();
      await wait(browse)
      resolve(fixture, addresses: [fixtureIPv4Socket("192.0.2.1"), fixtureIPv6Socket("fe80::2")])
      if !initiallyEnabled { XCTAssertTrue(fixture.bonjour.observations.values.flatMap { $0 }.compactMap(\.recognition).isEmpty) }
      if initiallyEnabled {
        XCTAssertFalse(fixture.bonjour.observations.values.flatMap { $0 }.compactMap(\.recognition).isEmpty)
        fixture.model.identificationStatus = "Fingerbank failure retained"
        fixture.model.setRecogEnabled(false)
        XCTAssertEqual(fixture.model.identificationStatus, "Fingerbank failure retained")
      }
      resolve(fixture, addresses: [fixtureIPv4Socket("192.0.2.1")])
      XCTAssertTrue(fixture.model.isScanning)
      XCTAssertTrue(fixture.model.devices.flatMap(\.recognitions).isEmpty)
      await browse.release();
      await fixture.model.waitForScan()
      XCTAssertTrue(fixture.model.devices.flatMap(\.recognitions).isEmpty)
      XCTAssertEqual(fixture.model.devices.first { $0.id == "192.0.2.1" }?.model, "MacBookPro18,3")
    }
  }
  func testStopDuringLookupAndFailureRetainLocalDevicesAndHaltProvider() async throws {
    for stop in [false, true] {
      let gate = Suspension();
      let provider = IntegrationProvider(gate: stop ? gate : nil, fail: !stop)
      let fixture = try fixture(ssdp: IntegrationSSDP(count: 3), provider: provider)
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      fixture.model.setFingerbankEnabled(true);
      fixture.model.scan()
      if stop {
        await wait(gate);
        fixture.model.cancel();
        await gate.release()
      }
      await fixture.model.waitForScan()
      let calls = await provider.calls;
      XCTAssertEqual(calls, 1)
      XCTAssertEqual(fixture.model.devices.count, 5)
      XCTAssertTrue(fixture.model.devices.allSatisfy { $0.fingerbank == nil })
      if stop {
        XCTAssertEqual(fixture.model.phase, "Scan stopped")
        XCTAssertEqual(fixture.model.identificationStatus, "Fingerbank lookup stopped")
      } else {
        XCTAssertEqual(fixture.model.identificationStatus, FingerbankError.forbidden.localizedDescription)
      }
    }
  }
  func testStopWhileSSDPPendingKeepsPartialRowsAndSkipsIPv6() async throws {
    let ssdpGate = Suspension();
    let checkpoint = Suspension();
    let ipv6 = IntegrationIPv6()
    let fixture = try fixture(ssdp: IntegrationSSDP(gate: ssdpGate), ipv6: ipv6, checkpoint: checkpoint)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    fixture.model.scan();
    await wait(checkpoint);
    await wait(ssdpGate)
    let published = fixture.model.devices
    XCTAssertEqual(published.map(\.id), ["192.0.2.1"])
    fixture.model.cancel()
    await checkpoint.release();
    await ssdpGate.release();
    await fixture.model.waitForScan()
    XCTAssertEqual(fixture.model.devices, published)
    XCTAssertNil(fixture.model.lastScan)
    XCTAssertEqual(fixture.model.phase, "Scan stopped")
    let ipv6Calls = await ipv6.calls;
    XCTAssertEqual(ipv6Calls, 0)
  }

  func testRowBudgetAndApplicationKeyValidation() async throws {
    let provider = IntegrationProvider();
    let fixture = try fixture(ssdp: IntegrationSSDP(count: 130), provider: provider)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    for key in ["", "a b", "a\tb", "é", String(repeating: "x", count: 513)] {
      fixture.model.saveAPIKey(key);
      XCTAssertTrue(fixture.keys.writes.isEmpty)
      XCTAssertEqual(fixture.model.errorMessage, "Enter a valid Fingerbank API key.")
    }
    fixture.model.saveAPIKey(" fixture-key ");
    XCTAssertEqual(fixture.keys.writes, ["fixture-key"])
    fixture.model.setFingerbankEnabled(true);
    fixture.model.scan();
    await fixture.model.waitForScan()
    let calls = await provider.calls;
    XCTAssertEqual(calls, 128)
    XCTAssertEqual(fixture.model.devices.count, 132)
    XCTAssertEqual(fixture.model.devices.compactMap(\.fingerbank).count, 128)
    XCTAssertTrue(fixture.model.identificationStatus.contains("128 rows"))
  }
  func testUPnPIdentityRequiresUsableFields() throws {
    let fixture = try fixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    for evidence in [UPnPEvidence(), UPnPEvidence(server: " ", friendlyName: "", manufacturer: "\n", model: "\t")] {
      var device = Device(address: IPv4("192.0.2.2")!, presence: .ssdp);
      device.upnp = [evidence]
      fixture.model.devices = [device];
      XCTAssertEqual(fixture.model.identifiedCount, 0)
    }
    for evidence in [
      UPnPEvidence(server: "Server"), UPnPEvidence(friendlyName: "Name"), UPnPEvidence(manufacturer: "Maker"), UPnPEvidence(model: "Model"),
    ] {
      var device = Device(address: IPv4("192.0.2.2")!, presence: .ssdp);
      device.upnp = [evidence]
      fixture.model.devices = [device];
      XCTAssertEqual(fixture.model.identifiedCount, 1)
    }
  }
  func testKeychainFailuresAreErrors() throws {
    for operation in ["copy", "add", "update", "delete"] {
      let store = FingerbankKeyStore(
        copy: { _, result in
          result?.pointee = Data("fixture".utf8) as CFData;
          return operation == "copy" ? errSecAuthFailed : errSecSuccess
        }, add: { _, _ in errSecAuthFailed }, update: { _, _ in operation == "add" ? errSecItemNotFound : errSecAuthFailed },
        remove: { _ in errSecAuthFailed })
      switch operation {
      case "copy": XCTAssertThrowsError(try store.read())
      case "delete": XCTAssertThrowsError(try store.delete())
      default: XCTAssertThrowsError(try store.save("fixture"))
      }
    }
  }
  func testSettingsChangeDuringDiscoverySkipsProviderUntilNextScan() async throws {
    for replaceKey in [false, true] {
      let browse = Suspension();
      let provider = IntegrationProvider()
      let fixture = try fixture(browse: browse, provider: provider)
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      fixture.model.setFingerbankEnabled(true);
      fixture.model.scan();
      await wait(browse)
      if replaceKey {
        fixture.model.saveAPIKey("replacement")
      } else {
        fixture.model.setFingerbankEnabled(false);
        fixture.model.setFingerbankEnabled(true)
      }
      let status = fixture.model.identificationStatus
      await browse.release();
      await fixture.model.waitForScan()
      let skipped = await provider.calls;
      XCTAssertEqual(skipped, 0)
      XCTAssertFalse(fixture.model.devices.isEmpty);
      XCTAssertEqual(fixture.model.identificationStatus, status)
      fixture.model.scan();
      await fixture.model.waitForScan()
      let next = await provider.calls;
      XCTAssertGreaterThan(next, 0)
      XCTAssertEqual(fixture.model.identificationStatus, "Fingerbank lookup complete")
    }
  }
  func testStaleProviderErrorOrCancellationPreservesNewStatus() async throws {
    for fail in [false, true] {
      for replaceKey in [false, true] {
        let gate = Suspension();
        let provider = IntegrationProvider(gate: gate, fail: fail)
        let fixture = try fixture(provider: provider)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        fixture.model.setFingerbankEnabled(true);
        fixture.model.scan();
        await wait(gate)
        if replaceKey { fixture.model.saveAPIKey("replacement") } else { fixture.model.setFingerbankEnabled(false) }
        let expected = replaceKey ? "Key saved in Keychain; scan again to use it" : "Fingerbank is off"
        await gate.release();
        await fixture.model.waitForScan()
        XCTAssertEqual(fixture.model.identificationStatus, expected)
        XCTAssertTrue(fixture.model.devices.allSatisfy { $0.fingerbank == nil })
      }
    }
  }
  func testIPv6AliasSurvivesDualStackToIPv6OnlyAndUsesCapturedInterface() async throws {
    let fixture = try fixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let device = Device(address: .v6(IPv6("2001:db8::2")!), presence: .advertised)
    fixture.model.scan();
    await fixture.model.waitForScan()
    XCTAssertEqual(fixture.model.aliasKey(device), "ipv6:fixture:ip:2001:db8::2")
    XCTAssertEqual(fixture.model.aliasKey(Device(address: IPv4("192.0.2.2")!, presence: .neighbor)), "192.0.2.0/24:ip:192.0.2.2")
    let mac = Device(address: .v6(IPv6("2001:db8::2")!), mac: "00:11:22:33:44:55", presence: .neighbor)
    XCTAssertEqual(fixture.model.aliasKey(mac), "mac:00:11:22:33:44:55")
    fixture.model.saveName("IPv6 alias", device: device)
    for name in ["fixture", "other"] {
      let interface = NetworkInterface(name: name, ipv6Subnets: [IPv6Subnet(address: IPv6("2001:db8::1")!, prefix: 64)!], index: 7)
      fixture.model.interfaces = [interface];
      fixture.model.interfaceID = interface.id
      if name == "other" { XCTAssertEqual(fixture.model.aliasKey(device), "ipv6:fixture:ip:2001:db8::2") }
      fixture.model.scan();
      await fixture.model.waitForScan()
      XCTAssertEqual(fixture.model.aliasKey(device), name == "fixture" ? "ipv6:fixture:ip:2001:db8::2" : "ipv6:other:ip:2001:db8::2")
      XCTAssertEqual(fixture.model.customName(device), name == "fixture" ? "IPv6 alias" : "")
      XCTAssertEqual(fixture.model.aliasKey(mac), "mac:00:11:22:33:44:55")
    }
  }

}
