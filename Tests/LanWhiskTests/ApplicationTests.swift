import Darwin
import Foundation
import LanWhiskApplication
import LanWhiskCore
import LanWhiskSystem
import XCTest

private actor ApplicationClient: ScanClient {
  private(set) var probes = 0
  private(set) var hostnameCalls = 0
  func probe(address: IPv4, source: IPv4) async throws -> ProbeResult {
    probes += 1;
    return .silent
  }
  func neighbors(interface: String) async throws -> [Neighbor] { [] }
  func hostname(address: IPv4) async throws -> String? {
    hostnameCalls += 1;
    return nil
  }
}

private final class FixtureBrowser: NetServiceBrowser {
  var searches: [(String, String)] = []
  var stops = 0
  override func searchForServices(ofType type: String, inDomain domain: String) { searches.append((type, domain)) }
  override func stop() { stops += 1 }
}

private final class FixtureService: NetService {
  var fixtureAddresses: [Data] = []
  var stops = 0
  var fixtureTXT = ["model": Data("Fixture model".utf8)]
  var fixtureTXTData: Data?
  override var addresses: [Data]? { fixtureAddresses }
  override var hostName: String? { "fixture.local." }
  override func txtRecordData() -> Data? { fixtureTXTData ?? NetService.data(fromTXTRecord: fixtureTXT) }
  override func stop() { stops += 1 }
}

@MainActor final class ApplicationTests: XCTestCase {
  private func preferences() throws -> (UserDefaults, URL) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return (try XCTUnwrap(UserDefaults(suiteName: directory.appendingPathComponent("preferences").path)), directory)
  }

  private func model(
    _ preferences: UserDefaults, bonjour: BonjourDiscovery? = nil, gate: Suspension? = nil, client: any ScanClient = ApplicationClient(),
    prefix: Int = 24
  ) throws -> ScanModel {
    let interface = NetworkInterface(
      name: "fixture", address: IPv4("192.0.2.1")!, subnet: try IPv4Subnet(address: IPv4("192.0.2.1")!, prefix: prefix))
    return ScanModel(
      preferences: preferences, vendors: VendorDatabase(entries: [:]), client: client,
      bonjour: bonjour
        ?? BonjourDiscovery(
          fingerprints: try! RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture")), makeBrowser: { FixtureBrowser() },
          resolve: { _ in }), loadInterfaces: { [interface] },
      sleep: { duration in
        XCTAssertEqual(duration, .seconds(4))
        if let gate { await gate.wait() }
      }, now: { Date(timeIntervalSince1970: 123) })
  }

  func testNeutralServiceLabelAndProtocolSearch() throws {
    let (preferences, directory) = try preferences()
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = try model(preferences)
    let ssh = Device(
      address: IPv4("192.0.2.2")!, presence: .advertised,
      services: [AdvertisedService(name: "Desk", type: "_ssh._tcp.", port: 22, hostname: "")])
    let web = Device(
      address: IPv4("192.0.2.3")!, presence: .advertised,
      services: [AdvertisedService(name: "Office", type: "_http._tcp.", port: 80, hostname: "")])
    let cast = Device(
      address: IPv4("192.0.2.4")!, hostname: "12345678-1234-5678-9abc-123456789abc.local", presence: .advertised,
      services: [AdvertisedService(name: "Cast-id", type: "_googlecast._tcp.", port: 8009, hostname: "", friendlyName: "Kitchen speaker")])
    model.devices = [ssh, web, cast]
    for (query, expected) in [("SSH", ssh), ("Web server", web), ("_http._tcp.", web), ("_ssh._tcp.", ssh), ("kitchen speaker", cast)] {
      model.search = query
      XCTAssertEqual(model.filteredDevices, [expected])
    }
  }

  func testBonjourRecognitionReachesScanResultsAndSearchWithRawEvidence() async throws {
    let (preferences, directory) = try preferences()
    defer { try? FileManager.default.removeItem(at: directory) }
    let gate = Suspension()
    let browser = FixtureBrowser()
    let bonjour = BonjourDiscovery(
      fingerprints: try RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture")), makeBrowser: { browser }, resolve: { _ in })
    let model = try model(preferences, bonjour: bonjour, gate: gate)
    model.rangeText = "192.0.2.1/32"
    model.scan()
    for _ in 0..<10000 {
      if await gate.calls > 0 { break };
      await Task.yield()
    }
    let browseCalls = await gate.calls
    XCTAssertEqual(browseCalls, 1)
    let service = FixtureService(domain: "local.", type: "_device-info._tcp.", name: "Desk", port: 0)
    service.fixtureTXT = ["model": Data("MacBookPro18,3".utf8)]
    service.fixtureAddresses = [address("192.0.2.1")]
    browser.delegate?.netServiceBrowser?(browser, didFind: service, moreComing: false)
    service.delegate?.netServiceDidResolveAddress?(service)
    await gate.release();
    await model.waitForScan()
    let device = try XCTUnwrap(model.devices.first)
    XCTAssertEqual(device.model, "MacBookPro18,3")
    XCTAssertEqual(device.recognitions.map(\.product), ["MacBook Pro (14-Inch, M1, 2021)"])
    XCTAssertEqual(device.recognitions.map(\.deviceType), ["Laptop"])
    for query in ["MacBook Pro", "Recog", "MacBookPro18,3", "Laptop", "Apple"] {
      model.search = query
      XCTAssertEqual(model.filteredDevices, [device], query)
    }
    model.search = "not a matching device"
    XCTAssertTrue(model.filteredDevices.isEmpty)
    let other = FixtureService(domain: "local.", type: "_googlecast._tcp.", name: "Other", port: 8009)
    other.fixtureTXT = service.fixtureTXT
    other.fixtureAddresses = [address("192.0.2.1")]
    bonjour.start()
    browser.delegate?.netServiceBrowser?(browser, didFind: other, moreComing: false)
    other.delegate?.netServiceDidResolveAddress?(other)
    let otherObservation = try XCTUnwrap(bonjour.observations[IPv4("192.0.2.1")!]?.first)
    XCTAssertEqual(otherObservation.model, "MacBookPro18,3")
    XCTAssertNil(otherObservation.recognition)
    bonjour.stop()
  }

  func testDeviceInfoRecognitionUsesOnlyLiteralModelWhileRetainingFallbackEvidence() throws {
    let browser = FixtureBrowser()
    let bonjour = BonjourDiscovery(
      fingerprints: try RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture")), makeBrowser: { browser }, resolve: { _ in })
    let raw = Data("MacBookPro18,3".utf8)
    for (txt, recognized) in [
      (["model": raw], true), (["md": raw], false), (["ty": raw], false), (["model": Data(), "md": raw], false),
      (["model": Data([0xff]), "ty": raw], false),
    ] {
      bonjour.start()
      let service = FixtureService(domain: "local.", type: "_device-info._tcp.", name: "Desk", port: 0)
      service.fixtureTXT = txt
      if txt["model"]?.isEmpty == true {
        service.fixtureTXTData = Data([6] + Array("model=".utf8)) + NetService.data(fromTXTRecord: ["md": raw])
      }
      service.fixtureAddresses = [address("192.0.2.1")]
      browser.delegate?.netServiceBrowser?(browser, didFind: service, moreComing: false)
      service.delegate?.netServiceDidResolveAddress?(service)
      let observations = try XCTUnwrap(bonjour.observations[IPv4("192.0.2.1")!])
      XCTAssertEqual(observations.count, 1)
      let observation = try XCTUnwrap(observations.first)
      XCTAssertEqual(observation.model, "MacBookPro18,3")
      XCTAssertEqual(observation.recognition?.product, recognized ? "MacBook Pro (14-Inch, M1, 2021)" : nil)
      XCTAssertEqual(observation.recognition?.advertisedModel, recognized ? "MacBookPro18,3" : nil)
      bonjour.stop()
    }
  }

  func testSearchIncludesNonPrimaryConflictingProductAndSharedProductModel() throws {
    let (preferences, directory) = try preferences()
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = try model(preferences)
    let xml = """
      <fingerprints matches="mdns.device-info.txt">
      <fingerprint pattern="^model=[XY]$"><param name="hw.product" pos="0" value="Alpha hardware"/></fingerprint>
      <fingerprint pattern="^model=Z$"><param name="hw.product" pos="0" value="Zulu hardware"/></fingerprint>
      </fingerprints>
      """
    let database = try RecogDatabase(xml: Data(xml.utf8))
    let services = try ["Z", "Y", "Z", "X", "Y"].map { raw in
      AdvertisedService(
        name: raw == "X" ? "First" : raw == "Y" ? "Middle" : "Last", type: "_device-info._tcp.", port: 0, hostname: "", model: raw,
        recognition: try XCTUnwrap(database.recognize(model: raw)))
    }
    model.devices = IdentificationMerger.merge(devices: [], services: [IPv4("192.0.2.1")!: services], range: try IPv4Subnet("192.0.2.0/24"))
    let device = try XCTUnwrap(model.devices.first)
    XCTAssertEqual(
      device.recognitions.map { [$0.product, $0.source, $0.advertisedModel] },
      [
        ["Alpha hardware", "Rapid7 Recog (Bonjour model)", "X"], ["Alpha hardware", "Rapid7 Recog (Bonjour model)", "Y"],
        ["Zulu hardware", "Rapid7 Recog (Bonjour model)", "Z"],
      ])
    XCTAssertEqual(device.model, "X")
    for query in ["Zulu hardware", "Y", "Z"] {
      model.search = query
      XCTAssertEqual(model.filteredDevices, [device], query)
    }
  }

  func testInvalidRangeStartsNoDiscoveryFromMainActorEntry() async throws {
    let (preferences, directory) = try preferences()
    defer { try? FileManager.default.removeItem(at: directory) }
    var browsers: [FixtureBrowser] = []
    let bonjour = BonjourDiscovery(
      fingerprints: try! RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture")),
      makeBrowser: {
        let browser = FixtureBrowser();
        browsers.append(browser);
        return browser
      }, resolve: { _ in XCTFail("Unexpected resolve") })
    let client = ApplicationClient()
    let model = try model(preferences, bonjour: bonjour, client: client)
    model.rangeText = "192.0.2.0/22"
    await Task.detached { await model.scan() }.value
    await model.waitForScan()
    XCTAssertTrue(browsers.isEmpty)
    let probes = await client.probes
    XCTAssertEqual(probes, 0)
    XCTAssertNotNil(model.errorMessage)
  }

  func testCorruptPreferencesPreservedOnSaveAndRemove() throws {
    let (preferences, directory) = try preferences()
    defer { try? FileManager.default.removeItem(at: directory) }
    for corrupt: Any in ["recoverable", ["key": String(repeating: "x", count: 129)]] {
      preferences.set(corrupt, forKey: "deviceNames")
      let original = preferences.object(forKey: "deviceNames") as? NSObject
      let model = try model(preferences)
      let device = Device(address: IPv4("192.0.2.2")!, presence: .neighbor)
      model.saveName("New", device: device)
      XCTAssertEqual(preferences.object(forKey: "deviceNames") as? NSObject, original)
      model.removeSavedName(key: "key")
      XCTAssertEqual(preferences.object(forKey: "deviceNames") as? NSObject, original)
      XCTAssertNotNil(model.errorMessage)
    }
  }

  func testAliasesPersistLiteralKeysAndAbsentRemoval() async throws {
    let (preferences, directory) = try preferences()
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = try model(preferences)
    first.rangeText = "192.0.2.1/32"
    await Task.detached { await first.scan() }.value
    await first.waitForScan()
    let device = Device(address: IPv4("192.0.2.9")!, presence: .neighbor)
    let mac = Device(address: device.address, mac: "00:11:22:33:44:55", presence: .neighbor)
    XCTAssertEqual(first.aliasKey(device), "192.0.2.0/24:ip:192.0.2.9")
    XCTAssertEqual(first.aliasKey(mac), "mac:00:11:22:33:44:55")
    first.saveName("IP name", device: device)
    first.saveName("MAC name", device: mac)
    let reconstructedPreferences = try XCTUnwrap(UserDefaults(suiteName: directory.appendingPathComponent("preferences").path))
    let second = try model(reconstructedPreferences)
    second.rangeText = "192.0.2.1/32";
    second.scan();
    await second.waitForScan()
    XCTAssertEqual(second.customName(device), "IP name")
    var moved = mac;
    moved.address = .v4(IPv4("192.0.2.99")!)
    XCTAssertEqual(second.customName(moved), "MAC name")
    let otherSubnet = try model(preferences, prefix: 16)
    otherSubnet.rangeText = "192.0.2.1/32";
    otherSubnet.scan();
    await otherSubnet.waitForScan()
    XCTAssertEqual(otherSubnet.aliasKey(device), "192.0.0.0/16:ip:192.0.2.9")
    XCTAssertEqual(otherSubnet.customName(device), "")
    second.devices = []
    second.removeSavedName(key: "192.0.2.0/24:ip:192.0.2.9")
    XCTAssertEqual(second.savedNames.map(\.key), ["mac:00:11:22:33:44:55"])
    let afterRemovalPreferences = try XCTUnwrap(UserDefaults(suiteName: directory.appendingPathComponent("preferences").path))
    let afterRemoval = try model(afterRemovalPreferences)
    XCTAssertEqual(afterRemoval.savedNames.map(\.key), ["mac:00:11:22:33:44:55"])
    XCTAssertEqual(afterRemoval.customName(moved), "MAC name")
  }

  func testControlledBrowseWaitMergeAndPendingSnapshot() async throws {
    let (preferences, directory) = try preferences()
    defer { try? FileManager.default.removeItem(at: directory) }
    let gate = Suspension()
    let browser = FixtureBrowser()
    let bonjour = BonjourDiscovery(
      fingerprints: try! RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture")), makeBrowser: { browser }, resolve: { _ in }
    )
    let client = ApplicationClient()
    let model = try model(preferences, bonjour: bonjour, gate: gate, client: client)
    model.rangeText = "192.0.2.1/32"
    await Task.detached { await model.scan() }.value
    for _ in 0..<10000 {
      if await gate.calls > 0 { break };
      await Task.yield()
    }
    for _ in 0..<10000 {
      if await client.hostnameCalls > 0 { break };
      await Task.yield()
    }
    let browseEntered = await gate.calls
    let hostnameEntered = await client.hostnameCalls
    XCTAssertGreaterThan(browseEntered, 0)
    XCTAssertGreaterThan(hostnameEntered, 0)
    guard browseEntered > 0, hostnameEntered > 0 else {
      model.cancel();
      await gate.release();
      await model.waitForScan();
      return
    }
    for _ in 0..<100 { await Task.yield() }
    XCTAssertEqual(browser.searches.map(\.0), BonjourDiscovery.serviceTypes)
    XCTAssertTrue(browser.searches.allSatisfy { $0.1 == "local." })
    XCTAssertTrue(model.isScanning)
    XCTAssertNil(model.lastScan)
    let service = FixtureService(domain: "local.", type: "_ssh._tcp.", name: "Desk", port: 22)
    service.fixtureAddresses = [address("192.0.2.1"), address("192.0.3.1")]
    browser.delegate?.netServiceBrowser?(browser, didFind: service, moreComing: false)
    service.delegate?.netServiceDidResolveAddress?(service)
    XCTAssertTrue(model.isScanning)
    XCTAssertEqual(model.devices.map(\.id), ["192.0.2.1"])
    XCTAssertEqual(model.devices.first?.services.map(\.name), ["Desk"])
    let pending = FixtureService(domain: "local.", type: "_http._tcp.", name: "Pending", port: 80)
    browser.delegate?.netServiceBrowser?(browser, didFind: pending, moreComing: false)
    await gate.release();
    await model.waitForScan()
    XCTAssertEqual(model.devices.map(\.id), ["192.0.2.1"])
    XCTAssertEqual(model.devices[0].services.map(\.name), ["Desk"])
    XCTAssertEqual(model.devices[0].model, "Fixture model")
    XCTAssertEqual(model.devices[0].hostname, "fixture.local")
    XCTAssertEqual(model.lastScan, Date(timeIntervalSince1970: 123))
    XCTAssertTrue(model.diagnostics.contains { $0.contains("still resolving") })
    XCTAssertEqual(pending.stops, 1)
    XCTAssertNil(pending.delegate)
  }

  func testStoppedScanRetainsAlreadyPublishedResults() async throws {
    let (preferences, directory) = try preferences()
    defer { try? FileManager.default.removeItem(at: directory) }
    let gate = Suspension()
    let client = ApplicationClient()
    let model = try model(preferences, gate: gate, client: client)
    model.rangeText = "192.0.2.1/32";
    model.scan()
    for _ in 0..<10000 {
      if await gate.calls > 0 { break };
      await Task.yield()
    }
    for _ in 0..<10000 {
      if await client.hostnameCalls > 0 { break };
      await Task.yield()
    }
    let browseEntered = await gate.calls
    let hostnameEntered = await client.hostnameCalls
    XCTAssertGreaterThan(browseEntered, 0)
    XCTAssertGreaterThan(hostnameEntered, 0)
    guard browseEntered > 0, hostnameEntered > 0 else {
      model.cancel();
      await gate.release();
      await model.waitForScan();
      return
    }
    for _ in 0..<100 { await Task.yield() }
    let published = model.devices
    XCTAssertEqual(published.map(\.id), ["192.0.2.1"])
    model.cancel();
    await gate.release();
    await model.waitForScan()
    XCTAssertEqual(model.devices, published)
    XCTAssertNil(model.lastScan)
    XCTAssertEqual(model.phase, "Scan stopped")
    XCTAssertFalse(model.isScanning)
  }

  func testPartialRowsAppearDuringProbesAndStopRejectsLateUpdates() async throws {
    let (preferences, directory) = try preferences()
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = ProgressiveClient()
    let model = try model(preferences, client: client)
    model.rangeText = "192.0.2.0/29"
    model.scan()
    for _ in 0..<10000 {
      if model.devices.contains(where: { $0.id == "192.0.2.3" }) { break }
      await Task.yield()
    }
    XCTAssertTrue(model.isScanning)
    XCTAssertNil(model.lastScan)
    XCTAssertEqual(model.devices.map(\.id), ["192.0.2.1", "192.0.2.3"])
    model.selection = "192.0.2.3"
    await client.probeGate.release()
    for _ in 0..<10000 {
      if model.devices.contains(where: { $0.hostname == "printer.local" }) { break }
      await Task.yield()
    }
    XCTAssertEqual(model.devices.map(\.id), ["192.0.2.1", "192.0.2.2", "192.0.2.3"])
    XCTAssertEqual(model.selectedDevice?.hostname, "printer.local")
    let published = model.devices
    model.cancel()
    await client.nameGate.release()
    await model.waitForScan()
    XCTAssertEqual(model.devices, published)
    XCTAssertEqual(model.selection, "192.0.2.3")
    XCTAssertEqual(model.phase, "Scan stopped")
    XCTAssertNil(model.lastScan)
    model.scan();
    await model.waitForScan()
    XCTAssertEqual(model.phase, "Scan complete")
    XCTAssertEqual(model.devices.map(\.id), ["192.0.2.1", "192.0.2.2", "192.0.2.3"])
    XCTAssertNil(model.selection)
  }

  func testAddedBonjourTypesMatchAppDeclarations() throws {
    let expected = ["_elg._tcp.", "_workstation._tcp.", "_sftp-ssh._tcp.", "_rfb._tcp."]
    for type in expected { XCTAssertTrue(BonjourDiscovery.serviceTypes.contains(type), type) }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let plist = try PropertyListSerialization.propertyList(
      from: Data(contentsOf: root.appendingPathComponent("Resources/Info.plist")), format: nil)
    let metadata = try XCTUnwrap(plist as? [String: Any])
    let declared = try XCTUnwrap(metadata["NSBonjourServices"] as? [String])
    XCTAssertEqual(Set(declared), Set(BonjourDiscovery.serviceTypes.map { String($0.dropLast()) }))
  }

  func testCastFriendlyNameTXTTrimmingAndProtocolSpecificExtraction() {
    let browser = FixtureBrowser()
    let bonjour = BonjourDiscovery(
      fingerprints: try! RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture")), makeBrowser: { browser }, resolve: { _ in }
    )
    bonjour.start()
    defer { bonjour.stop() }
    let service = FixtureService(domain: "local.", type: "_googlecast._tcp.", name: "Cast-id", port: 8009)
    service.fixtureAddresses = [address("192.0.2.10")]
    service.fixtureTXT = ["fn": Data(" Kitchen speaker ".utf8), "md": Data("Speaker model".utf8)]
    bonjour.netServiceDidResolveAddress(service)
    XCTAssertEqual(bonjour.observations[IPv4("192.0.2.10")!]?.first?.friendlyName, "Kitchen speaker")
    XCTAssertEqual(bonjour.observations[IPv4("192.0.2.10")!]?.first?.name, "Cast-id")
    XCTAssertEqual(bonjour.observations[IPv4("192.0.2.10")!]?.first?.model, "Speaker model")
    service.fixtureTXT = ["fn": Data(String(repeating: "x", count: 200).utf8)]
    bonjour.netServiceDidResolveAddress(service)
    XCTAssertEqual(bonjour.observations[IPv4("192.0.2.10")!]?.last?.friendlyName?.count, 200)
    service.fixtureTXT = ["fn": Data(" \t\n ".utf8)]
    bonjour.netServiceDidResolveAddress(service)
    XCTAssertNil(bonjour.observations[IPv4("192.0.2.10")!]?.last?.friendlyName)
    XCTAssertEqual(bonjour.observations[IPv4("192.0.2.10")!]?.last?.name, "Cast-id")
    let other = FixtureService(domain: "local.", type: "_http._tcp.", name: "Web", port: 80)
    other.fixtureAddresses = [address("192.0.2.11")]
    other.fixtureTXT = ["fn": Data("Not a Cast name".utf8)]
    bonjour.netServiceDidResolveAddress(other)
    XCTAssertNil(bonjour.observations[IPv4("192.0.2.11")!]?.first?.friendlyName)
  }

  func testSingleBonjourSuccessClearsPendingWarning() {
    let browser = FixtureBrowser()
    let bonjour = BonjourDiscovery(
      fingerprints: try! RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture")), makeBrowser: { browser }, resolve: { _ in }
    )
    bonjour.start()
    defer { bonjour.stop() }
    let service = FixtureService(domain: "local.", type: "_ssh._tcp.", name: "Desk", port: 22)
    service.fixtureAddresses = [address("192.0.2.1")]
    bonjour.netServiceBrowser(browser, didFind: service, moreComing: false)
    XCTAssertTrue(bonjour.snapshotDiagnostics.contains { $0.contains("still resolving") })
    bonjour.netServiceDidResolveAddress(service)
    XCTAssertTrue(bonjour.snapshotDiagnostics.isEmpty)
    XCTAssertEqual(bonjour.observations.count, 1)
  }

  func testSingleBonjourFailureClearsPendingWarning() {
    let browser = FixtureBrowser()
    let bonjour = BonjourDiscovery(
      fingerprints: try! RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture")), makeBrowser: { browser }, resolve: { _ in }
    )
    bonjour.start()
    defer { bonjour.stop() }
    let service = FixtureService(domain: "local.", type: "_ssh._tcp.", name: "Desk", port: 22)
    bonjour.netServiceBrowser(browser, didFind: service, moreComing: false)
    XCTAssertTrue(bonjour.snapshotDiagnostics.contains { $0.contains("still resolving") })
    bonjour.netService(service, didNotResolve: [:])
    XCTAssertEqual(bonjour.snapshotDiagnostics, ["Some Bonjour services could not be resolved."])
  }

  func testBonjourActiveGuardsCapDecodingDedupAndErrors() {
    let browser = FixtureBrowser()
    var resolutions = 0
    let bonjour = BonjourDiscovery(
      fingerprints: try! RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture")), makeBrowser: { browser },
      resolve: { _ in resolutions += 1 })
    let service = FixtureService(domain: "local.", type: "_ssh._tcp.", name: "Desk", port: 22)
    service.fixtureAddresses = [Data([1]), ipv6Address(), address("192.0.2.1"), address("192.0.2.1")]
    bonjour.netServiceBrowser(browser, didFind: service, moreComing: false)
    bonjour.netServiceDidResolveAddress(service)
    bonjour.netService(service, didNotResolve: [:])
    XCTAssertEqual(resolutions, 0);
    XCTAssertTrue(bonjour.observations.isEmpty);
    XCTAssertTrue(bonjour.diagnostics.isEmpty)
    bonjour.start()
    bonjour.netServiceBrowser(browser, didFind: service, moreComing: false)
    bonjour.netServiceDidResolveAddress(service);
    bonjour.netServiceDidResolveAddress(service)
    XCTAssertEqual(bonjour.observations.keys.map(\.description), ["192.0.2.1"])
    XCTAssertEqual(bonjour.observations[IPv4("192.0.2.1")!]?.count, 1)
    for index in 1..<1024 {
      bonjour.netServiceBrowser(
        browser, didFind: FixtureService(domain: "local.", type: "_ssh._tcp.", name: String(index), port: 22), moreComing: true)
    }
    bonjour.netServiceBrowser(browser, didFind: service, moreComing: false)
    XCTAssertEqual(resolutions, 1024)
    XCTAssertTrue(bonjour.diagnostics.contains { $0.contains("limit reached") })
    bonjour.netService(service, didNotResolve: [:])
    bonjour.netServiceBrowser(browser, didNotSearch: [NetService.errorCode: -42])
    XCTAssertTrue(bonjour.diagnostics.contains { $0.contains("could not be resolved") })
    XCTAssertTrue(bonjour.diagnostics.contains { $0.contains("-42") })
    bonjour.stop()
    XCTAssertNil(service.delegate)
    bonjour.start()
    XCTAssertTrue(bonjour.observations.isEmpty);
    XCTAssertTrue(bonjour.snapshotDiagnostics.isEmpty)
    bonjour.stop()
  }

  private func ipv6Address() -> Data {
    var socket = sockaddr_in6()
    socket.sin6_family = UInt8(AF_INET6)
    return withUnsafeBytes(of: &socket) { Data($0) }
  }

  private func address(_ text: String, family: UInt8 = UInt8(AF_INET)) -> Data {
    var socket = sockaddr_in()
    socket.sin_family = family
    socket.sin_addr.s_addr = IPv4(text)!.value.bigEndian
    return withUnsafeBytes(of: &socket) { Data($0) }
  }
}
