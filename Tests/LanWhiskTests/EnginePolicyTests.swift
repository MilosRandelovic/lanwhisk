import XCTest

@testable import LanWhiskCore

private actor ControlledClient: ScanClient {
  enum Stage { case probe, neighbor, hostname }
  let probeGate: Suspension
  let lookupGate: Suspension
  let cancellationStage: Stage?
  let unavailable: Bool
  private(set) var addresses: [IPv4] = []
  private(set) var sources: [IPv4] = []
  private(set) var interfaces: [String] = []
  private(set) var lookups: [IPv4] = []
  private(set) var activeProbes = 0
  private(set) var activeLookups = 0
  private(set) var maximumProbes = 0
  private(set) var maximumLookups = 0
  init(probeGate: Suspension, lookupGate: Suspension, cancellationStage: Stage? = nil, unavailable: Bool = false) {
    self.probeGate = probeGate;
    self.lookupGate = lookupGate;
    self.cancellationStage = cancellationStage;
    self.unavailable = unavailable
  }
  func probe(address: IPv4, source: IPv4) async throws -> ProbeResult {
    addresses.append(address);
    sources.append(source)
    activeProbes += 1;
    maximumProbes = max(maximumProbes, activeProbes)
    await probeGate.wait()
    activeProbes -= 1
    if cancellationStage == .probe { throw CancellationError() }
    if unavailable {
      switch address.value % 3 {
      case 0: return .unavailable("fixture")
      case 1: return .responded
      default: return .silent
      }
    }
    return .responded
  }
  func neighbors(interface: String) async throws -> [Neighbor] {
    interfaces.append(interface)
    if cancellationStage == .neighbor { throw CancellationError() }
    return []
  }
  func hostname(address: IPv4) async throws -> String? {
    lookups.append(address)
    activeLookups += 1;
    maximumLookups = max(maximumLookups, activeLookups)
    await lookupGate.wait()
    activeLookups -= 1
    if cancellationStage == .hostname { throw CancellationError() }
    return "fixture"
  }
}

private actor ProgressRecorder {
  var values: [(Int, Int)] = []
  func record(_ completed: Int, _ total: Int) { values.append((completed, total)) }
}

@MainActor final class EnginePolicyTests: XCTestCase {
  private func scan(_ client: ControlledClient, range: String = "192.0.2.0/26", progress: ProgressRecorder = ProgressRecorder())
    async throws -> ScanResult
  {
    try await ScanEngine(client: client, vendors: VendorDatabase(entries: [:])).scan(
      range: IPv4Subnet(range), interfaceSubnet: IPv4Subnet("192.0.2.0/24"), interfaceName: "selected-fixture",
      localAddress: IPv4("192.0.2.254")!
    ) { await progress.record($0, $1) }
  }

  func testEngineRejectsIndependentEndCrossingAndOversizeBeforeClient() async throws {
    let probes = Suspension();
    let lookups = Suspension();
    await probes.release();
    await lookups.release()
    let client = ControlledClient(probeGate: probes, lookupGate: lookups)
    for (text, expected) in [("192.0.0.0/22", RangeError.outsideInterface), ("192.0.0.0/21", .tooLarge)] {
      do {
        _ = try await ScanEngine(client: client, vendors: VendorDatabase(entries: [:])).scan(
          range: IPv4Subnet(text), interfaceSubnet: IPv4Subnet("192.0.0.0/24"), interfaceName: "fixture", localAddress: IPv4("192.0.0.1")!
        ) { _, _ in };
        XCTFail("Expected rejection")
      } catch { XCTAssertEqual(error as? RangeError, expected) }
    }
    let addresses = await client.addresses;
    let interfaces = await client.interfaces
    XCTAssertTrue(addresses.isEmpty);
    XCTAssertTrue(interfaces.isEmpty)
  }

  func testEngineAcceptsMaximumRange() async throws {
    let probes = Suspension();
    let lookups = Suspension();
    await probes.release();
    await lookups.release()
    let client = ControlledClient(probeGate: probes, lookupGate: lookups)
    let result = try await ScanEngine(client: client, vendors: VendorDatabase(entries: [:])).scan(
      range: IPv4Subnet("192.0.0.0/22"), interfaceSubnet: IPv4Subnet("192.0.0.0/16"), interfaceName: "fixture",
      localAddress: IPv4("192.0.4.1")!
    ) { _, _ in }
    XCTAssertEqual(result.devices.count, 1022)
    XCTAssertEqual(result.devices.first?.id, "192.0.0.1")
    XCTAssertEqual(result.devices.last?.id, "192.0.3.254")
  }

  func testBoundedConcurrencyCoverageSourceInterfaceAndProgress() async throws {
    let probes = Suspension();
    let lookups = Suspension()
    let client = ControlledClient(probeGate: probes, lookupGate: lookups)
    let progress = ProgressRecorder()
    let task = Task { try await self.scan(client, progress: progress) }
    for _ in 0..<10000 {
      if await client.addresses.count >= 32 { break };
      await Task.yield()
    }
    // Give excess scheduled operations a chance to enter before releasing the gate.
    for _ in 0..<100 { await Task.yield() }
    let activeProbes = await client.activeProbes;
    XCTAssertEqual(activeProbes, 32)
    await probes.release()
    for _ in 0..<10000 {
      if await client.lookups.count >= 16 { break };
      await Task.yield()
    }
    for _ in 0..<100 { await Task.yield() }
    let activeLookups = await client.activeLookups;
    XCTAssertEqual(activeLookups, 16)
    await lookups.release()
    let result = try await task.value
    let maximumProbes = await client.maximumProbes;
    let maximumLookups = await client.maximumLookups
    XCTAssertEqual(maximumProbes, 32);
    XCTAssertEqual(maximumLookups, 16)
    let addresses = await client.addresses;
    let sources = await client.sources;
    let interfaces = await client.interfaces;
    let lookedUp = await client.lookups
    let expected = try IPv4Subnet("192.0.2.0/26").hosts(inside: IPv4Subnet("192.0.2.0/24"))
    XCTAssertEqual(addresses.sorted(), expected);
    XCTAssertEqual(lookedUp.sorted(), expected)
    XCTAssertEqual(Set(sources), [IPv4("192.0.2.254")!]);
    XCTAssertEqual(interfaces, ["selected-fixture"])
    XCTAssertEqual(result.devices.map(\.address), expected.map(IPAddress.v4))
    let values = await progress.values
    XCTAssertEqual(values.map(\.0), Array(1...62));
    XCTAssertEqual(Set(values.map(\.1)), [62])
  }

  func testParentCancellationAtProbeAndLookupDiscardsNormalReturns() async throws {
    for stage in [ControlledClient.Stage.probe, .hostname] {
      let probes = Suspension();
      let lookups = Suspension()
      if stage == .hostname { await probes.release() }
      let client = ControlledClient(probeGate: probes, lookupGate: lookups)
      let task = Task { try await self.scan(client, range: "192.0.2.1/32") }
      for _ in 0..<10000 {
        let entered = stage == .probe ? await client.activeProbes : await client.activeLookups
        if entered > 0 { break };
        await Task.yield()
      }
      let entered = stage == .probe ? await client.activeProbes : await client.activeLookups
      XCTAssertGreaterThan(entered, 0, "Cancellation must reach \(stage)")
      task.cancel();
      await probes.release();
      await lookups.release()
      do {
        _ = try await task.value;
        XCTFail("Expected parent cancellation")
      } catch { XCTAssertTrue(error is CancellationError) }
      if stage == .probe {
        let interfaces = await client.interfaces;
        XCTAssertTrue(interfaces.isEmpty)
      }
    }
  }

  func testCancellationThrownAtNeighborAndHostnamePropagates() async throws {
    for stage in [ControlledClient.Stage.neighbor, .hostname] {
      let probes = Suspension();
      let lookups = Suspension();
      await probes.release();
      await lookups.release()
      let client = ControlledClient(probeGate: probes, lookupGate: lookups, cancellationStage: stage)
      do {
        _ = try await scan(client, range: "192.0.2.1/32");
        XCTFail("Expected stage cancellation")
      } catch { XCTAssertTrue(error is CancellationError) }
      if stage == .neighbor {
        let lookedUp = await client.lookups;
        XCTAssertTrue(lookedUp.isEmpty)
      }
    }
  }

  func testUnavailableProbeCountPreservesResponders() async throws {
    let probes = Suspension();
    let lookups = Suspension();
    await probes.release();
    await lookups.release()
    let client = ControlledClient(probeGate: probes, lookupGate: lookups, unavailable: true)
    let result = try await scan(client, range: "192.0.2.0/29")
    XCTAssertEqual(result.devices.map(\.id), ["192.0.2.2", "192.0.2.5"])
    XCTAssertEqual(result.diagnostics, ["Ping could not run for 2 addresses. Check Local Network permission and interface connectivity."])
  }

  func testControlledClientCountsSuspendedOperationsAndStageErrors() async throws {
    let probes = Suspension();
    let lookups = Suspension()
    let client = ControlledClient(probeGate: probes, lookupGate: lookups, cancellationStage: .probe)
    let task = Task { try await client.probe(address: IPv4("192.0.2.1")!, source: IPv4("192.0.2.9")!) }
    for _ in 0..<10000 {
      if await client.activeProbes == 1 { break };
      await Task.yield()
    }
    let active = await client.activeProbes;
    XCTAssertEqual(active, 1)
    await probes.release()
    do {
      _ = try await task.value;
      XCTFail("Expected fixture error")
    } catch { XCTAssertTrue(error is CancellationError) }
    let final = await client.activeProbes;
    XCTAssertEqual(final, 0)
  }
}
