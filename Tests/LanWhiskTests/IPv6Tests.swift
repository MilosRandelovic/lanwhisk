import Darwin
import Foundation
import LanWhiskCore
import XCTest

@testable import LanWhiskSystem

private actor IPv6Runner: CommandExecuting {
  var calls: [(String, [String])] = []
  func run(executable: String, arguments: [String], timeout: Duration) async throws -> CommandOutput {
    calls.append((executable, arguments));
    return CommandOutput(status: 0, text: "")
  }
}

final class IPv6Tests: XCTestCase {
  private func route(scope: UInt32 = 7, embedded: UInt8 = 0, truncated: Bool = false) -> Data {
    var destination = sockaddr_in6()
    destination.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size);
    destination.sin6_family = UInt8(AF_INET6)
    destination.sin6_scope_id = scope
    var bytes = IPv6("fe80::2")!.bytes;
    bytes[3] = embedded
    withUnsafeMutableBytes(of: &destination.sin6_addr) { $0.copyBytes(from: bytes) }
    let address = withUnsafeBytes(of: &destination) { Data($0) }
    var header = rt_msghdr()
    header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + address.count + 16)
    header.rtm_version = UInt8(RTM_VERSION);
    header.rtm_type = UInt8(RTM_GET)
    header.rtm_flags = RTF_LLINFO;
    header.rtm_addrs = RTA_DST | RTA_GATEWAY
    let link: [UInt8] = [14, UInt8(AF_LINK), 7, 0, 6, 0, 6, 0, 0, 17, 34, 51, 68, 85, 0, 0]
    var data = withUnsafeBytes(of: &header) { Data($0) } + address + Data(link)
    if truncated { data[MemoryLayout<rt_msghdr>.size] = 16 }
    return data
  }
  func testAddressNormalizationScopesAndSubnet() throws {
    XCTAssertEqual(IPv6("2001:0db8::0002")?.description, "2001:db8::2")
    for invalid in ["::", "::1", "ff02::1", "::ffff:192.0.2.1", "fe80::2%", "fe80::2%a%b", "fe80::2%bad scope"] {
      XCTAssertNil(IPv6(invalid))
    }
    XCTAssertEqual(IPv6("fe80::2")?.scoped(to: "fixture")?.description, "fe80::2%fixture")
    XCTAssertNil(IPv6("fe80::2%other")?.scoped(to: "fixture"))
    let subnet = IPv6Subnet(address: IPv6("2001:db8:1::1")!, prefix: 64)!
    XCTAssertTrue(subnet.contains(IPv6("2001:db8:1::abcd")!))
    XCTAssertFalse(subnet.contains(IPv6("2001:db8:2::abcd")!))
    XCTAssertNil(IPv6Subnet(address: subnet.address, prefix: 0))
  }
  func testNativeIPv6RouteScopeAndBounds() throws {
    let parsed = try NativeNeighborTable.parseAddresses(route(embedded: 7), interfaceIndex: 7, interfaceName: "fixture")
    XCTAssertEqual(parsed.map(\.address), [.v6(IPv6("fe80::2%fixture")!)])
    XCTAssertEqual(parsed.map(\.mac), ["00:11:22:33:44:55"])
    for data in [route(scope: 8), route(embedded: 8)] {
      XCTAssertTrue(try NativeNeighborTable.parseAddresses(data, interfaceIndex: 7, interfaceName: "fixture").isEmpty)
    }
    XCTAssertTrue(try NativeNeighborTable.parseAddresses(route(), interfaceIndex: 8, interfaceName: "other").isEmpty)
    XCTAssertThrowsError(try NativeNeighborTable.parseAddresses(route(truncated: true), interfaceIndex: 7, interfaceName: "fixture"))
  }
  func testIPv6OnlyInterfaceUsesOnlyDiscoveredOnLinkAddresses() async throws {
    let interface = NetworkInterface(name: "fixture", ipv6Subnets: [IPv6Subnet(address: IPv6("fe80::1%fixture")!, prefix: 64)!], index: 7)
    XCTAssertNil(interface.address);
    XCTAssertEqual(interface.suggestedRange, "")
    let runner = IPv6Runner();
    let snapshot = route()
    let discovery = IPv6Discovery(snapshot: { snapshot }, runner: runner, vendors: VendorDatabase(entries: ["001122": "Fixture vendor"]))
    let service = AdvertisedService(name: "IPv6 device", type: "_ssh._tcp.", port: 22, hostname: "fixture.local")
    let result = try await discovery.discover(
      interface: interface, services: [IPv6("fe80::3")!: [service], IPv6("2001:db8::4")!: [service], IPv6("fe80::4%other")!: [service]])
    XCTAssertEqual(Set(result.devices.map(\.id)), ["fe80::1%fixture", "fe80::2%fixture", "fe80::3%fixture"])
    XCTAssertEqual(result.devices.first { $0.id == "fe80::2%fixture" }?.vendor, "Fixture vendor")
    XCTAssertEqual(result.devices.first { $0.id == "fe80::3%fixture" }?.presence, .responded)
    let calls = await runner.calls
    XCTAssertEqual(calls.count, 2)
    for call in calls {
      XCTAssertEqual(call.0, "/sbin/ping6");
      XCTAssertEqual(Array(call.1.prefix(6)), ["-B", "fixture", "-n", "-q", "-c", "1"])
    }
  }
  func testCrossFamilyMergeRequiresMACAndPreservesEvidence() {
    let v4 = Device(address: IPv4("192.0.2.2")!, mac: "00:11:22:33:44:55", hostname: "same", presence: .neighbor)
    let v6 = Device(
      address: .v6(IPv6("fe80::2%fixture")!), mac: v4.mac, presence: .advertised,
      services: [AdvertisedService(name: "IPv6", type: "_ssh._tcp.", port: 22, hostname: "same")])
    let unknown = Device(address: .v6(IPv6("fe80::3%fixture")!), hostname: "same", presence: .neighbor)
    let merged = DeviceMerger.merge([v6, unknown, v4])
    XCTAssertEqual(merged.count, 2);
    XCTAssertEqual(merged[0].address, .v4(IPv4("192.0.2.2")!))
    XCTAssertEqual(merged[0].additionalAddresses, [v6.address]);
    XCTAssertEqual(merged[0].services, v6.services)
    XCTAssertEqual(merged[0].presence, .advertised)
  }
}

private actor BoundaryIPv6Runner: CommandExecuting {
  let gate: Suspension?
  var calls = 0
  var active = 0
  var maximum = 0
  let started: (@Sendable () -> Void)?
  init(gate: Suspension? = nil, started: (@Sendable () -> Void)? = nil) {
    self.gate = gate;
    self.started = started
  }
  func run(executable: String, arguments: [String], timeout: Duration) async throws -> CommandOutput {
    calls += 1;
    active += 1;
    maximum = max(maximum, active)
    if calls == 16 { started?() }
    if let gate { await gate.wait() }
    active -= 1
    switch arguments.last {
    case "fe80::2%fixture": return CommandOutput(status: 2, text: "")
    case "fe80::3%fixture": throw CommandError.timedOut("fixture")
    case "fe80::4%fixture": throw POSIXError(.ENETDOWN)
    case "fe80::5%fixture": return CommandOutput(status: 1, text: "")
    default: return CommandOutput(status: 0, text: "")
    }
  }
}

extension IPv6Tests {
  func testEmptyAndFilteredNeighborDiagnosticsPreserveLocalAndBonjourRows() async throws {
    let interface = NetworkInterface(name: "fixture", ipv6Subnets: [IPv6Subnet(address: IPv6("2001:db8::1")!, prefix: 64)!], index: 7)
    let snapshot = route()
    let service = AdvertisedService(name: "Fixture", type: "_ssh._tcp.", port: 22, hostname: "fixture.local")
    for data in [Data(), snapshot] {
      let result = try await IPv6Discovery(snapshot: { data }, runner: BoundaryIPv6Runner(), vendors: VendorDatabase(entries: [:]))
        .discover(interface: interface, services: [IPv6("2001:db8::2")!: [service]])
      XCTAssertEqual(Set(result.devices.map(\.id)), ["2001:db8::1", "2001:db8::2"])
      XCTAssertEqual(
        result.diagnostics, ["IPv6 neighbor cache had no usable entries; it may be empty or topology access may be restricted."])
    }
  }
  func testProbeFailuresRetainCachedAndAdvertisedEvidence() async throws {
    let interface = NetworkInterface(name: "fixture", ipv6Subnets: [IPv6Subnet(address: IPv6("fe80::1%fixture")!, prefix: 64)!], index: 7)
    let snapshot = route()
    let service = AdvertisedService(name: "Fixture", type: "_ssh._tcp.", port: 22, hostname: "fixture.local")
    let services = Dictionary(uniqueKeysWithValues: (3...6).map { (IPv6("fe80::\($0)")!, [service]) })
    let result = try await IPv6Discovery(snapshot: { snapshot }, runner: BoundaryIPv6Runner(), vendors: VendorDatabase(entries: [:]))
      .discover(interface: interface, services: services)
    XCTAssertEqual(result.devices.first { $0.id == "fe80::2%fixture" }?.presence, .neighbor)
    for index in 3...5 { XCTAssertEqual(result.devices.first { $0.id == "fe80::\(index)%fixture" }?.presence, .advertised) }
    XCTAssertEqual(result.devices.first { $0.id == "fe80::6%fixture" }?.presence, .responded)
    XCTAssertEqual(result.diagnostics, ["Some discovered IPv6 addresses could not be probed; cached or advertised evidence was retained."])
  }
  func testAddressCapConcurrencyAndCancellation() async throws {
    let interface = NetworkInterface(name: "fixture", ipv6Subnets: [IPv6Subnet(address: IPv6("2001:db8::1")!, prefix: 64)!], index: 7)
    let service = AdvertisedService(name: "Fixture", type: "_ssh._tcp.", port: 22, hostname: "fixture.local")
    let services = Dictionary(uniqueKeysWithValues: (2...301).map { (IPv6("2001:db8::\(String($0, radix: 16))")!, [service]) })
    for cancel in [false, true] {
      let started = expectation(description: "sixteen IPv6 probes started")
      let gate = Suspension();
      let runner = BoundaryIPv6Runner(gate: gate, started: { started.fulfill() })
      let discovery = IPv6Discovery(snapshot: { Data() }, runner: runner, vendors: VendorDatabase(entries: [:]))
      let task = Task { try await discovery.discover(interface: interface, services: services) }
      await fulfillment(of: [started], timeout: 2)
      for _ in 0..<1000 { await Task.yield() }
      let active = await runner.active;
      XCTAssertEqual(active, 16)
      if cancel { task.cancel() }
      await gate.release()
      if cancel {
        do {
          _ = try await task.value;
          XCTFail()
        } catch { XCTAssertTrue(error is CancellationError) }
      } else {
        let result = try await task.value;
        XCTAssertEqual(result.devices.count, 256)
        let calls = await runner.calls;
        XCTAssertEqual(calls, 255)
        XCTAssertTrue(result.diagnostics.contains { $0.contains("256") })
      }
      let maximum = await runner.maximum;
      XCTAssertEqual(maximum, 16)
    }
  }
}
