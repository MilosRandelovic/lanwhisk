import Foundation
import LanWhiskApplication
import LanWhiskCore
import LanWhiskSystem
import XCTest

private final class RestartBrowser: NetServiceBrowser {
  var serviceOnSearch: BoundaryService?
  override func searchForServices(ofType type: String, inDomain domain: String) {
    guard let service = serviceOnSearch, service.type == type else { return }
    delegate?.netServiceBrowser?(self, didFind: service, moreComing: false)
    service.delegate?.netServiceDidResolveAddress?(service)
  }
  override func stop() {}
}

private actor SharedMACClient: ScanClient {
  func probe(address: IPv4, source: IPv4) async throws -> ProbeResult { .responded }
  func neighbors(interface: String) async throws -> [Neighbor] {
    ["192.0.2.2", "192.0.2.3"].map { Neighbor(address: IPv4($0)!, mac: "00:11:22:33:44:55") }
  }
  func hostname(address: IPv4) async throws -> String? { nil }
}

@MainActor final class ProgressiveApplicationTests: XCTestCase {
  private struct Fixture {
    let model: ScanModel
    let preferences: UserDefaults
    let directory: URL
    let browser: RestartBrowser
  }

  private func fixture(
    client: any ScanClient, browse: Suspension? = nil, aliases: [String: String] = [:],
    beforeIPv4Publication: @escaping @Sendable (_ devices: [Device]) async -> Void = { _ in }
  ) throws -> Fixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let preferences = try XCTUnwrap(UserDefaults(suiteName: directory.appendingPathComponent("preferences").path))
    preferences.set(aliases, forKey: "deviceNames")
    let browser = RestartBrowser()
    let bonjour = BonjourDiscovery(
      fingerprints: try RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture")), makeBrowser: { browser }, resolve: { _ in })
    let interface = NetworkInterface(name: "fixture", address: IPv4("192.0.2.1")!, subnet: try IPv4Subnet("192.0.2.0/24"))
    let model = ScanModel(
      preferences: preferences, vendors: VendorDatabase(entries: [:]), client: client, bonjour: bonjour, loadInterfaces: { [interface] },
      sleep: { _ in if let browse { await browse.wait() } }, now: { Date(timeIntervalSince1970: 123) },
      beforeIPv4Publication: beforeIPv4Publication)
    model.rangeText = "192.0.2.0/29"
    return Fixture(model: model, preferences: preferences, directory: directory, browser: browser)
  }

  func testStopRejectsPublicationAlreadyPastEngineCancellationCheck() async throws {
    let publication = Suspension()
    let fixture = try fixture(client: CancellationCountingClient()) { devices in
      if devices.contains(where: { $0.id != "192.0.2.1" }) { await publication.wait() }
    }
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    fixture.model.scan()
    for _ in 0..<10000 {
      if await publication.calls > 0 { break };
      await Task.yield()
    }
    let calls = await publication.calls
    let published = fixture.model.devices
    XCTAssertGreaterThan(calls, 0)
    XCTAssertEqual(published.map(\.id), ["192.0.2.1"])
    XCTAssertTrue(fixture.model.isScanning)
    fixture.model.cancel()
    XCTAssertTrue(fixture.model.isStopping)
    await publication.release()
    await fixture.model.waitForScan()
    XCTAssertEqual(fixture.model.devices, published)
    XCTAssertEqual(fixture.model.phase, "Scan stopped")
    XCTAssertNil(fixture.model.lastScan)
  }

  func testBonjourRetainsUnadvertisedResponderAndRestartClearsCachedSnapshot() async throws {
    let client = ProgressiveClient()
    let fixture = try fixture(client: client)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    fixture.model.scan()
    for _ in 0..<10000 {
      if fixture.model.devices.contains(where: { $0.id == "192.0.2.3" }) { break }
      await Task.yield()
    }
    XCTAssertEqual(fixture.model.devices.map(\.id), ["192.0.2.1", "192.0.2.3"])
    let advertised = BoundaryService(addresses: [fixtureIPv4Socket("192.0.2.4")])
    fixture.browser.delegate?.netServiceBrowser?(fixture.browser, didFind: advertised, moreComing: false)
    advertised.delegate?.netServiceDidResolveAddress?(advertised)
    XCTAssertEqual(fixture.model.devices.map(\.id), ["192.0.2.1", "192.0.2.3", "192.0.2.4"])
    XCTAssertEqual(fixture.model.devices.first { $0.id == "192.0.2.3" }?.presence, .responded)
    XCTAssertEqual(fixture.model.devices.last?.services.map(\.name), ["Fixture"])
    await client.probeGate.release();
    await client.nameGate.release();
    await fixture.model.waitForScan()
    XCTAssertEqual(fixture.model.phase, "Scan complete")
    fixture.model.rangeText = "192.0.2.4/30"
    fixture.browser.serviceOnSearch = BoundaryService(addresses: [fixtureIPv4Socket("192.0.2.5")])
    fixture.model.scan()
    let beforeEnginePublication = fixture.model.devices
    await fixture.model.waitForScan()
    XCTAssertEqual(beforeEnginePublication.map(\.id), ["192.0.2.5"])
    XCTAssertEqual(beforeEnginePublication.first?.services.map(\.name), ["Fixture"])
    XCTAssertEqual(fixture.model.phase, "Scan complete")
  }

  func testNamesCannotBeSavedOrClearedUntilScanStopsOrCompletes() async throws {
    let saved = ["192.0.2.0/24:ip:192.0.2.3": "IP name", "mac:00:11:22:33:44:55": "MAC name"]
    for stop in [true, false] {
      let client = ProgressiveClient()
      let fixture = try fixture(client: client, aliases: saved)
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      fixture.model.scan()
      for _ in 0..<10000 {
        if fixture.model.devices.contains(where: { $0.id == "192.0.2.3" }) { break }
        await Task.yield()
      }
      let early = fixture.model.devices.first { $0.id == "192.0.2.3" }
      XCTAssertNotNil(early);
      XCTAssertNil(early?.mac)
      if let early {
        fixture.model.saveName("Too early", device: early)
        XCTAssertEqual(fixture.model.customName(early), "IP name")
        fixture.model.saveName("", device: early)
        XCTAssertEqual(fixture.model.customName(early), "IP name")
      }
      XCTAssertEqual(fixture.preferences.dictionary(forKey: "deviceNames") as? [String: String], saved)
      await client.probeGate.release()
      for _ in 0..<10000 {
        if fixture.model.devices.contains(where: { $0.id == "192.0.2.3" && $0.mac != nil }) { break }
        await Task.yield()
      }
      let enriched = fixture.model.devices.first { $0.id == "192.0.2.3" }
      XCTAssertEqual(enriched?.mac, "00:11:22:33:44:55")
      if let enriched {
        fixture.model.saveName("Still scanning", device: enriched)
        XCTAssertEqual(fixture.model.customName(enriched), "MAC name")
      }
      if stop { fixture.model.cancel() }
      await client.nameGate.release();
      await fixture.model.waitForScan()
      XCTAssertEqual(fixture.model.phase, stop ? "Scan stopped" : "Scan complete")
      XCTAssertEqual(fixture.preferences.dictionary(forKey: "deviceNames") as? [String: String], saved)
      let final = try XCTUnwrap(fixture.model.devices.first { $0.id == "192.0.2.3" })
      fixture.model.saveName("Stable name", device: final)
      XCTAssertEqual(fixture.model.customName(final), "Stable name")
      XCTAssertEqual(
        fixture.preferences.dictionary(forKey: "deviceNames") as? [String: String],
        ["192.0.2.0/24:ip:192.0.2.3": "IP name", "mac:00:11:22:33:44:55": "Stable name"])
      fixture.model.saveName("", device: final)
      XCTAssertEqual(fixture.model.customName(final), "")
    }
  }

  func testFinalMergeRemapsSelectedAddressAndPreservesNoSelection() async throws {
    for selection: String? in [nil, "192.0.2.2", "192.0.2.3"] {
      let browse = Suspension()
      let fixture = try fixture(client: SharedMACClient(), browse: browse)
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      fixture.model.scan()
      for _ in 0..<10000 {
        if fixture.model.phase == "Gathering device details…" { break }
        await Task.yield()
      }
      XCTAssertEqual(fixture.model.phase, "Gathering device details…")
      XCTAssertTrue(fixture.model.devices.contains { $0.id == "192.0.2.2" })
      XCTAssertTrue(fixture.model.devices.contains { $0.id == "192.0.2.3" })
      fixture.model.selection = selection
      await browse.release();
      await fixture.model.waitForScan()
      XCTAssertEqual(fixture.model.phase, "Scan complete")
      XCTAssertFalse(fixture.model.devices.contains { $0.id == "192.0.2.3" })
      XCTAssertEqual(fixture.model.selection, selection == nil ? nil : "192.0.2.2")
      if selection != nil { XCTAssertEqual(fixture.model.selectedDevice?.allAddresses.map(\.description), ["192.0.2.2", "192.0.2.3"]) }
    }
  }
}
