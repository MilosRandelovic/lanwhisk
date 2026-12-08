import XCTest

@testable import LanWhiskCore

private enum FixtureError: Error { case unavailable }

private actor FixtureClient: ScanClient {
  let neighborError: Bool
  let lookupError: Bool
  let cancelProbe: Bool
  var probed: [IPv4] = []
  var neighborCalls = 0
  init(neighborError: Bool = false, lookupError: Bool = false, cancelProbe: Bool = false) {
    self.neighborError = neighborError;
    self.lookupError = lookupError;
    self.cancelProbe = cancelProbe
  }
  func probe(address: IPv4, source: IPv4) async throws -> ProbeResult {
    probed.append(address)
    if cancelProbe { throw CancellationError() }
    return address.description == "192.0.2.1" ? .responded : .silent
  }
  func neighbors(interface: String) async throws -> [Neighbor] {
    neighborCalls += 1
    if neighborError { throw FixtureError.unavailable }
    return [
      Neighbor(address: IPv4("192.0.2.1")!, mac: "00:11:22:33:44:55"), Neighbor(address: IPv4("192.0.2.2")!, mac: "02:11:22:33:44:66"),
      Neighbor(address: IPv4("192.0.3.1")!, mac: "00:11:22:33:44:77"),
    ]
  }
  func hostname(address: IPv4) async throws -> String? {
    if lookupError { throw FixtureError.unavailable }
    return address.description == "192.0.2.1" ? "fixture.local" : nil
  }
}

@MainActor final class ScanEngineTests: XCTestCase {
  func testDiscoveryKeepsStaleNeighborsDistinctAndFiltersOutsideRange() async throws {
    let client = FixtureClient()
    let engine = ScanEngine(client: client, vendors: VendorDatabase(entries: ["001122": "Fixture Vendor"]))
    let result = try await engine.scan(
      range: IPv4Subnet("192.0.2.0/29"), interfaceSubnet: IPv4Subnet("192.0.2.0/24"), interfaceName: "fixture",
      localAddress: IPv4("192.0.2.3")!
    ) { _, _ in }
    XCTAssertEqual(result.devices.map(\.id), ["192.0.2.1", "192.0.2.2", "192.0.2.3"])
    XCTAssertEqual(result.devices.map(\.presence), [.responded, .neighbor, .thisMac])
    XCTAssertEqual(result.devices[0].hostname, "fixture.local")
    XCTAssertEqual(result.devices[0].vendor, "Fixture Vendor")
    XCTAssertNil(result.devices[1].vendor)
    XCTAssertTrue(result.diagnostics.isEmpty)
    let probed = await client.probed
    XCTAssertEqual(probed.count, 6)
  }

  func testPartialFailureIsVisibleWithoutDroppingResponders() async throws {
    let engine = ScanEngine(client: FixtureClient(neighborError: true, lookupError: true), vendors: VendorDatabase(entries: [:]))
    let result = try await engine.scan(
      range: IPv4Subnet("192.0.2.0/30"), interfaceSubnet: IPv4Subnet("192.0.2.0/24"), interfaceName: "fixture",
      localAddress: IPv4("192.0.3.1")!
    ) { _, _ in }
    XCTAssertEqual(result.devices.map(\.id), ["192.0.2.1"])
    XCTAssertEqual(result.diagnostics.count, 2)
    XCTAssertTrue(result.diagnostics[0].contains("neighbor table"))
    XCTAssertTrue(result.diagnostics[1].contains("Hostname lookup"))
  }

  func testInvalidRangeStopsBeforeAnyNetworkCall() async throws {
    let client = FixtureClient()
    let engine = ScanEngine(client: client, vendors: VendorDatabase(entries: [:]))
    do {
      _ = try await engine.scan(
        range: IPv4Subnet("192.0.3.0/24"), interfaceSubnet: IPv4Subnet("192.0.2.0/24"), interfaceName: "fixture",
        localAddress: IPv4("192.0.2.1")!
      ) { _, _ in }
      XCTFail("Expected range rejection")
    } catch { XCTAssertEqual(error as? RangeError, .outsideInterface) }
    let probed = await client.probed
    XCTAssertTrue(probed.isEmpty)
  }

  func testCancellationDoesNotContinueIntoNeighborLookup() async throws {
    let client = FixtureClient(cancelProbe: true)
    let engine = ScanEngine(client: client, vendors: VendorDatabase(entries: [:]))
    do {
      _ = try await engine.scan(
        range: IPv4Subnet("192.0.2.0/30"), interfaceSubnet: IPv4Subnet("192.0.2.0/24"), interfaceName: "fixture",
        localAddress: IPv4("192.0.2.1")!
      ) { _, _ in }
      XCTFail("Expected cancellation")
    } catch { XCTAssertTrue(error is CancellationError) }
    let neighborCalls = await client.neighborCalls
    XCTAssertEqual(neighborCalls, 0)
  }
}

actor ProgressiveClient: ScanClient {
  let probeGate = Suspension()
  let nameGate = Suspension()
  let allNamesGate: Suspension?
  init(allNamesGate: Suspension? = nil) { self.allNamesGate = allNamesGate }
  private(set) var probeCalls = 0
  private(set) var neighborCalls = 0
  func probe(address: IPv4, source: IPv4) async throws -> ProbeResult {
    probeCalls += 1
    if address.description == "192.0.2.2" { await probeGate.wait() }
    try Task.checkCancellation()
    return address.description == "192.0.2.3" ? .responded : .silent
  }
  func neighbors(interface: String) async throws -> [Neighbor] {
    neighborCalls += 1
    return [
      Neighbor(address: IPv4("192.0.2.2")!, mac: "02:11:22:33:44:66"), Neighbor(address: IPv4("192.0.2.3")!, mac: "00:11:22:33:44:55"),
    ]
  }
  func hostname(address: IPv4) async throws -> String? {
    if let allNamesGate { await allNamesGate.wait() }
    if address.description == "192.0.2.2" { await nameGate.wait() }
    try Task.checkCancellation()
    return address.description == "192.0.2.3" ? "printer.local" : nil
  }
}

private actor DeviceSnapshots {
  var values: [[Device]] = []
  func record(_ devices: [Device]) { values.append(devices) }
}

extension ScanEngineTests {
  func testPublishesRespondersBeforeProbeCompletionAndEnrichesWithoutDroppingRows() async throws {
    let allNames = Suspension()
    let client = ProgressiveClient(allNamesGate: allNames);
    let snapshots = DeviceSnapshots()
    let engine = ScanEngine(client: client, vendors: VendorDatabase(entries: ["001122": "Fixture Vendor"]))
    let task = Task {
      try await engine.scan(
        range: IPv4Subnet("192.0.2.0/29"), interfaceSubnet: IPv4Subnet("192.0.2.0/24"), interfaceName: "fixture",
        localAddress: IPv4("192.0.2.1")!, devicesChanged: { await snapshots.record($0) }, progress: { _, _ in })
    }
    for _ in 0..<10000 {
      if await snapshots.values.last?.contains(where: { $0.id == "192.0.2.3" }) == true { break }
      await Task.yield()
    }
    let early = await snapshots.values
    XCTAssertEqual(early.first?.map(\.id), ["192.0.2.1"])
    XCTAssertEqual(early.last?.map(\.id), ["192.0.2.1", "192.0.2.3"])
    XCTAssertEqual(early.last?.map(\.presence), [.thisMac, .responded])
    let neighborsBeforeRelease = await client.neighborCalls
    XCTAssertEqual(neighborsBeforeRelease, 0)
    await client.probeGate.release()
    for _ in 0..<10000 {
      if await allNames.calls > 0 { break }
      await Task.yield()
    }
    let beforeNames = await snapshots.values.last
    let nameCalls = await allNames.calls
    XCTAssertGreaterThan(nameCalls, 0)
    XCTAssertEqual(beforeNames?.map(\.id), ["192.0.2.1", "192.0.2.2", "192.0.2.3"])
    XCTAssertEqual(beforeNames?.map(\.presence), [.thisMac, .neighbor, .responded])
    XCTAssertEqual(beforeNames?.last?.vendor, "Fixture Vendor")
    XCTAssertTrue(beforeNames?.allSatisfy { $0.hostname == nil } == true)
    await allNames.release()
    for _ in 0..<10000 {
      if await snapshots.values.last?.contains(where: { $0.hostname == "printer.local" }) == true { break }
      await Task.yield()
    }
    let enriched = await snapshots.values.last
    XCTAssertEqual(enriched?.map(\.id), ["192.0.2.1", "192.0.2.2", "192.0.2.3"])
    XCTAssertEqual(enriched?.map(\.presence), [.thisMac, .neighbor, .responded])
    XCTAssertEqual(enriched?.last?.hostname, "printer.local")
    XCTAssertEqual(enriched?.last?.vendor, "Fixture Vendor")
    await client.nameGate.release()
    let final = try await task.value
    let last = await snapshots.values.last
    XCTAssertEqual(last, final.devices)
  }

  func testCancellationFromInitialPublicationStopsBeforeNetworkWork() async throws {
    let client = CancellationCountingClient()
    let task = Task {
      try await ScanEngine(client: client, vendors: VendorDatabase(entries: [:])).scan(
        range: IPv4Subnet("192.0.2.0/29"), interfaceSubnet: IPv4Subnet("192.0.2.0/24"), interfaceName: "fixture",
        localAddress: IPv4("192.0.2.1")!, devicesChanged: { _ in withUnsafeCurrentTask { $0?.cancel() } },
        progress: { _, _ in XCTFail("Unexpected progress") })
    }
    do {
      _ = try await task.value;
      XCTFail("Expected cancellation")
    } catch { XCTAssertTrue(error is CancellationError) }
    let probes = await client.probeCalls;
    let neighbors = await client.neighborCalls
    XCTAssertEqual(probes, 0);
    XCTAssertEqual(neighbors, 0)
  }
}
