import XCTest

@testable import LanWhiskCore

actor CancellationCountingClient: ScanClient {
  let cancelReturningNeighbors: Bool
  private(set) var probeCalls = 0
  private(set) var neighborCalls = 0
  private(set) var hostnameCalls = 0
  init(cancelReturningNeighbors: Bool = false) { self.cancelReturningNeighbors = cancelReturningNeighbors }
  func probe(address: IPv4, source: IPv4) async throws -> ProbeResult {
    probeCalls += 1
    return .responded
  }
  func neighbors(interface: String) async throws -> [Neighbor] {
    neighborCalls += 1
    if cancelReturningNeighbors { withUnsafeCurrentTask { $0?.cancel() } }
    return [Neighbor(address: IPv4("192.0.2.1")!, mac: "00:11:22:33:44:55")]
  }
  func hostname(address: IPv4) async throws -> String? {
    hostnameCalls += 1
    return "fixture.local"
  }
}

private actor CancellationPublications {
  enum Stage: Sendable { case none, responder, neighbor, hostname }
  let cancelAt: Stage
  private(set) var snapshots: [[Device]] = []
  private(set) var progressCalls = 0
  init(cancelAt: Stage = .none) { self.cancelAt = cancelAt }
  func record(_ devices: [Device]) {
    snapshots.append(devices)
    switch cancelAt {
    case .none: break
    case .responder: if snapshots.count == 2 { withUnsafeCurrentTask { $0?.cancel() } }
    case .neighbor: if devices.contains(where: { $0.mac != nil }) { withUnsafeCurrentTask { $0?.cancel() } }
    case .hostname: if devices.contains(where: { $0.hostname != nil }) { withUnsafeCurrentTask { $0?.cancel() } }
    }
  }
  func progress() { progressCalls += 1 }
}

@MainActor final class ProgressiveCancellationTests: XCTestCase {
  private func scan(
    _ client: CancellationCountingClient, publications: CancellationPublications, range: String = "192.0.2.1/32", preCancelled: Bool = false
  ) -> Task<ScanResult, Error> {
    Task {
      if preCancelled { withUnsafeCurrentTask { $0?.cancel() } }
      return try await ScanEngine(client: client, vendors: VendorDatabase(entries: [:])).scan(
        range: IPv4Subnet(range), interfaceSubnet: IPv4Subnet("192.0.2.0/24"), interfaceName: "fixture", localAddress: IPv4("192.0.2.1")!,
        devicesChanged: { await publications.record($0) }, progress: { _, _ in await publications.progress() })
    }
  }

  func testPreCancelledEntryPublishesNothingAndStartsNoWork() async {
    let client = CancellationCountingClient();
    let publications = CancellationPublications()
    let task = scan(client, publications: publications, preCancelled: true)
    do {
      _ = try await task.value;
      XCTFail("Expected cancellation")
    } catch { XCTAssertTrue(error is CancellationError) }
    let snapshots = await publications.snapshots;
    let probes = await client.probeCalls
    XCTAssertTrue(snapshots.isEmpty);
    XCTAssertEqual(probes, 0)
  }

  func testResponderCallbackCancellationStopsProgressAndFurtherEnqueue() async {
    let client = CancellationCountingClient();
    let publications = CancellationPublications(cancelAt: .responder)
    let task = scan(client, publications: publications, range: "192.0.2.0/26")
    do {
      _ = try await task.value;
      XCTFail("Expected cancellation")
    } catch { XCTAssertTrue(error is CancellationError) }
    let snapshots = await publications.snapshots;
    let progress = await publications.progressCalls
    let probes = await client.probeCalls;
    let neighbors = await client.neighborCalls
    XCTAssertEqual(snapshots.count, 2);
    XCTAssertEqual(progress, 0)
    XCTAssertEqual(probes, 32);
    XCTAssertEqual(neighbors, 0)
  }

  func testCancelledNeighborReturnCannotPublishOrStartHostnames() async {
    let client = CancellationCountingClient(cancelReturningNeighbors: true);
    let publications = CancellationPublications()
    let task = scan(client, publications: publications)
    do {
      _ = try await task.value;
      XCTFail("Expected cancellation")
    } catch { XCTAssertTrue(error is CancellationError) }
    let snapshots = await publications.snapshots;
    let names = await client.hostnameCalls;
    let neighbors = await client.neighborCalls
    XCTAssertEqual(neighbors, 1);
    XCTAssertEqual(snapshots.count, 2)
    XCTAssertTrue(snapshots.flatMap { $0 }.allSatisfy { $0.mac == nil });
    XCTAssertEqual(names, 0)
  }

  func testNeighborCallbackCancellationStartsNoHostnames() async {
    let client = CancellationCountingClient();
    let publications = CancellationPublications(cancelAt: .neighbor)
    let task = scan(client, publications: publications)
    do {
      _ = try await task.value;
      XCTFail("Expected cancellation")
    } catch { XCTAssertTrue(error is CancellationError) }
    let snapshots = await publications.snapshots;
    let names = await client.hostnameCalls
    XCTAssertEqual(snapshots.count, 3);
    XCTAssertEqual(snapshots.last?.first?.mac, "00:11:22:33:44:55")
    XCTAssertEqual(names, 0)
  }

  func testFinalHostnameCallbackCancellationCannotReturnSuccess() async {
    let client = CancellationCountingClient();
    let publications = CancellationPublications(cancelAt: .hostname)
    let task = scan(client, publications: publications)
    do {
      _ = try await task.value;
      XCTFail("Final hostname callback must cancel the scan")
    } catch { XCTAssertTrue(error is CancellationError) }
    let snapshots = await publications.snapshots;
    let names = await client.hostnameCalls
    XCTAssertEqual(names, 1);
    XCTAssertEqual(snapshots.count, 4)
    XCTAssertEqual(snapshots.last?.first?.hostname, "fixture.local")
  }

  func testRespondingLocalAddressRemainsThisMacInEveryPublicationAndFinalResult() async throws {
    let client = CancellationCountingClient();
    let publications = CancellationPublications()
    let result = try await scan(client, publications: publications).value
    let snapshots = await publications.snapshots;
    let probes = await client.probeCalls
    XCTAssertEqual(probes, 1);
    XCTAssertEqual(snapshots.count, 4)
    XCTAssertEqual(snapshots.map { $0.first?.presence }, [.thisMac, .thisMac, .thisMac, .thisMac])
    XCTAssertEqual(result.devices.first?.presence, .thisMac)
    XCTAssertEqual(result.devices.first?.hostname, "fixture.local")
  }
}
