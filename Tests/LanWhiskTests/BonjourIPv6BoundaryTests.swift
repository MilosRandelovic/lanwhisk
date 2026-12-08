import Darwin
import Foundation
import LanWhiskApplication
import LanWhiskCore
import XCTest

final class BoundaryBrowser: NetServiceBrowser {
  var stopped = false
  override func searchForServices(ofType type: String, inDomain domain: String) {}
  override func stop() { stopped = true }
}
final class BoundaryService: NetService {
  let fixtureAddresses: [Data]
  init(addresses: [Data], type: String = "_device-info._tcp.") {
    self.fixtureAddresses = addresses
    super.init(domain: "local.", type: type, name: "Fixture", port: 0)
  }
  override var addresses: [Data]? { fixtureAddresses }
  override var hostName: String? { "fixture.local." }
  override func txtRecordData() -> Data? { NetService.data(fromTXTRecord: ["model": Data("MacBookPro18,3".utf8)]) }
  override func stop() {}
}
func fixtureIPv6Socket(_ text: String, scope: UInt32 = 7) -> Data {
  var socket = sockaddr_in6();
  socket.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size);
  socket.sin6_family = UInt8(AF_INET6)
  socket.sin6_scope_id = scope
  withUnsafeMutableBytes(of: &socket.sin6_addr) { $0.copyBytes(from: IPv6(text)!.bytes) }
  return withUnsafeBytes(of: &socket) { Data($0) }
}
func fixtureIPv4Socket(_ text: String) -> Data {
  var socket = sockaddr_in();
  socket.sin_len = UInt8(MemoryLayout<sockaddr_in>.size);
  socket.sin_family = UInt8(AF_INET)
  socket.sin_addr.s_addr = IPv4(text)!.value.bigEndian
  return withUnsafeBytes(of: &socket) { Data($0) }
}
@MainActor final class BonjourIPv6BoundaryTests: XCTestCase {
  func testActualIPv6CallbacksScopesMixedFamiliesDedupAndCaps() throws {
    let browser = BoundaryBrowser()
    let discovery = BonjourDiscovery(
      fingerprints: try RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture")), makeBrowser: { browser }, resolve: { _ in })
    discovery.start(interfaceName: "fixture", interfaceIndex: 7)
    let service = BoundaryService(addresses: [
      fixtureIPv6Socket("fe80::2"), fixtureIPv6Socket("fe80::3", scope: 0), fixtureIPv6Socket("fe80::4", scope: 8),
      fixtureIPv4Socket("192.0.2.2"),
    ])
    discovery.netServiceBrowser(browser, didFind: service, moreComing: false)
    discovery.netServiceDidResolveAddress(service);
    discovery.netServiceDidResolveAddress(service)
    XCTAssertEqual(Set(discovery.ipv6Observations.keys.map(\.description)), ["fe80::2%fixture", "fe80::3%fixture"])
    XCTAssertEqual(discovery.ipv6Observations.values.map(\.count), [1, 1]);
    XCTAssertEqual(discovery.observations.count, 1)
    XCTAssertEqual(discovery.ipv6Observations[IPv6("fe80::2%fixture")!]?.first?.recognition?.product, "MacBook Pro (14-Inch, M1, 2021)")
    discovery.start(interfaceName: "fixture", interfaceIndex: 7)
    let over = BoundaryService(addresses: (1...65).map { fixtureIPv6Socket("2001:db8::\(String($0, radix: 16))") })
    discovery.netServiceBrowser(browser, didFind: over, moreComing: false);
    discovery.netServiceDidResolveAddress(over)
    XCTAssertEqual(discovery.ipv6Observations.count, 64)
    XCTAssertTrue(discovery.diagnostics.contains("Bonjour service address limit reached; some addresses were omitted."))
    for batch in 1...17 {
      let service = BoundaryService(addresses: (1...64).map { fixtureIPv6Socket("2001:db8:\(batch)::\(String($0, radix: 16))") })
      discovery.netServiceBrowser(browser, didFind: service, moreComing: false);
      discovery.netServiceDidResolveAddress(service)
    }
    XCTAssertEqual(discovery.ipv6Observations.count, 1024)
    XCTAssertTrue(discovery.diagnostics.contains("Bonjour IPv6 address limit reached; some addresses were omitted."))
    let additional = BoundaryService(addresses: [fixtureIPv6Socket("2001:db8::1")], type: "_ssh._tcp.")
    discovery.netServiceBrowser(browser, didFind: additional, moreComing: false);
    discovery.netServiceDidResolveAddress(additional)
    XCTAssertEqual(discovery.ipv6Observations[IPv6("2001:db8::1")!]?.map(\.type), ["_device-info._tcp.", "_ssh._tcp."])
    discovery.stop()
  }
}
