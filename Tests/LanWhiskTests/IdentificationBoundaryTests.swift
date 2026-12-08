import Darwin
import Foundation
import LanWhiskCore
import XCTest

@testable import LanWhiskSystem

// Reads and writes use the lock because client requests read time off the test executor.
final class FixtureClock: @unchecked Sendable {
  private let lock = NSLock()
  private var seconds: TimeInterval = 0
  func set(_ value: TimeInterval) { lock.withLock { seconds = value } }
  func now() -> Date { lock.withLock { Date(timeIntervalSince1970: seconds) } }
}

actor BoundaryHTTP: HTTPRequesting {
  var requests: [URLRequest] = []
  var active = 0
  var maximum = 0
  let gate: Suspension?
  let body: Data
  let status: Int
  let fail: Bool
  init(
    gate: Suspension? = nil, body: String = "<root><device><modelName>Fixture</modelName></device></root>", status: Int = 200,
    fail: Bool = false
  ) {
    self.gate = gate;
    self.body = Data(body.utf8);
    self.status = status;
    self.fail = fail
  }
  func send(_ request: URLRequest, limit: Int) async throws -> HTTPResult {
    requests.append(request);
    active += 1;
    maximum = max(active, maximum)
    if let gate { await gate.wait() }
    active -= 1
    if fail { throw URLError(.timedOut) }
    return HTTPResult(status: status, data: body)
  }
}

final class IdentificationBoundaryTests: XCTestCase {
  func evidence(_ index: Int) -> FingerbankEvidence {
    FingerbankEvidence(device: Device(address: IPv4("192.0.2.2")!, hostname: "fixture\(index)", presence: .advertised))
  }
  func testCredentialRejectionAndServerCap() async throws {
    let http = BoundaryHTTP();
    let clock = FixtureClock();
    let client = FingerbankClient(http: http, now: clock.now)
    for key in ["", " spaced", "tab\tkey", "é", String(repeating: "a", count: 513)] {
      do {
        _ = try await client.identify(evidence(0), key: key);
        XCTFail(key)
      } catch { XCTAssertEqual(error as? FingerbankError, .invalidKey) }
    }
    let requests = await http.requests;
    XCTAssertTrue(requests.isEmpty)
    var device = Device(address: IPv4("192.0.2.2")!, presence: .ssdp)
    device.upnp = (0..<7).map { UPnPEvidence(server: "Server\($0)") } + [UPnPEvidence(server: "Server0")]
    XCTAssertEqual(FingerbankEvidence(device: device).upnpServerStrings, (0..<5).map { "Server\($0)" })
  }
  func testCacheExpiryAndCapacity() async throws {
    let clock = FixtureClock();
    let http = BoundaryHTTP(body: #"{"device":{"name":"Fixture"},"score":50}"#)
    let client = FingerbankClient(http: http, now: clock.now)
    _ = try await client.identify(evidence(0), key: "key")
    clock.set(899.999);
    _ = try await client.identify(evidence(0), key: "key")
    var count = await http.requests.count;
    XCTAssertEqual(count, 1)
    clock.set(900);
    _ = try await client.identify(evidence(0), key: "key")
    count = await http.requests.count;
    XCTAssertEqual(count, 2)
    for index in 1...512 {
      clock.set(900 + Double(index) * 8);
      _ = try await client.identify(evidence(index), key: "key")
    }
    _ = try await client.identify(evidence(511), key: "key")
    count = await http.requests.count;
    XCTAssertEqual(count, 515)
  }
  func testMinuteAndHourlyBudgetRecoverExactlyAtBoundary() async throws {
    for hourly in [false, true] {
      let clock = FixtureClock();
      let http = BoundaryHTTP(body: #"{"device":{"name":"Fixture"},"score":50}"#)
      let client = FingerbankClient(http: http, now: clock.now)
      let limit = hourly ? 500 : 100
      for index in 0..<limit {
        clock.set(hourly ? Double(index) * 7 : 0);
        _ = try await client.identify(evidence(index), key: "key")
      }
      clock.set(hourly ? 3599.999 : 59.999)
      do {
        _ = try await client.identify(evidence(limit), key: "key");
        XCTFail()
      } catch { XCTAssertEqual(error as? FingerbankError, .rateLimited) }
      var count = await http.requests.count;
      XCTAssertEqual(count, limit)
      clock.set(hourly ? 3600 : 60)
      _ = try await client.identify(evidence(limit), key: "key")
      count = await http.requests.count;
      XCTAssertEqual(count, limit + 1)
    }
  }
  func testClientGenerationRejectsLateResponseAfterClearAndKeyChange() async throws {
    for changeKey in [false, true] {
      let gate = Suspension();
      let clock = FixtureClock()
      let http = BoundaryHTTP(gate: gate, body: #"{"device":{"name":"Fixture"},"score":50}"#)
      let client = FingerbankClient(http: http, now: clock.now)
      let firstEvidence = evidence(0)
      let task = Task { try await client.identify(firstEvidence, key: "first") }
      for _ in 0..<10000 {
        if await gate.calls == 1 { break };
        await Task.yield()
      }
      let started = await gate.calls;
      XCTAssertEqual(started, 1)
      if changeKey {
        let nextEvidence = evidence(1)
        let next = Task { try await client.identify(nextEvidence, key: "second") }
        for _ in 0..<10000 {
          if await gate.calls == 2 { break };
          await Task.yield()
        }
        let changed = await gate.calls;
        XCTAssertEqual(changed, 2)
        await gate.release();
        _ = try await next.value
      } else {
        await client.clearCache();
        await gate.release()
      }
      do {
        _ = try await task.value;
        XCTFail("Late result must be rejected")
      } catch { XCTAssertTrue(error is CancellationError) }
    }
  }
  func testHeadersLocationDepthAndTextBounds() throws {
    let address = IPv4("192.0.2.2")!;
    let range = try IPv4Subnet("192.0.2.0/24")
    XCTAssertNil(SSDPResponse(data: Data("HTTP/1.1 200 OK\r\nSERVER: A\r\nserver: B\r\n\r\n".utf8), address: address, range: range))
    let prefix = "http://192.0.2.2/"
    XCTAssertNotNil(SSDPResponse.validatedLocation(prefix + String(repeating: "a", count: 2048 - prefix.count), address: address))
    XCTAssertNil(SSDPResponse.validatedLocation(prefix + String(repeating: "a", count: 2049 - prefix.count), address: address))
    for depth in [32, 33] {
      let xml = String(repeating: "<a>", count: depth) + String(repeating: "</a>", count: depth)
      XCTAssertEqual(UPnPDescription.parse(Data(xml.utf8)) != nil, depth == 32)
    }
    for count in [2048, 2049] {
      XCTAssertEqual(UPnPDescription.parse(Data(("<root>" + String(repeating: "x", count: count) + "</root>").utf8)) != nil, count == 2048)
    }
  }
  func testSSDPReplyDescriptionCapsAndFirstValidLocation() async throws {
    let http = BoundaryHTTP()
    let source = IPv4("192.0.2.1")!
    let packets = (0..<300).map { index in
      let address = IPv4(value: source.value + UInt32(index))
      return SSDPPacket(address: address, data: Data("HTTP/1.1 200 OK\r\nSERVER: Fixture\r\nLOCATION: http://\(address)/desc\r\n\r\n".utf8))
    }
    let result = try await SSDPDiscovery(exchange: { _ in packets }, http: http).discover(source: source, range: IPv4Subnet("192.0.0.0/22"))
    XCTAssertEqual(result.observations.count, 256)
    let requests = await http.requests;
    XCTAssertEqual(requests.count, 32)
    XCTAssertEqual(result.diagnostics.count, 2)
    let first = SSDPPacket(
      address: source, data: Data("HTTP/1.1 200 OK\r\nSERVER: First\r\nLOCATION: http://outside.invalid/\r\n\r\n".utf8))
    let second = SSDPPacket(
      address: source, data: Data("HTTP/1.1 200 OK\r\nSERVER: Second\r\nLOCATION: http://192.0.2.1/accepted\r\n\r\n".utf8))
    let third = SSDPPacket(address: source, data: Data("HTTP/1.1 200 OK\r\nSERVER: Third\r\nLOCATION: http://192.0.2.1/later\r\n\r\n".utf8))
    let validHTTP = BoundaryHTTP()
    let valid = try await SSDPDiscovery(exchange: { _ in [first, second, third] }, http: validHTTP).discover(
      source: source, range: IPv4Subnet("192.0.2.0/24"))
    let urls = await validHTTP.requests.map { $0.url!.path };
    XCTAssertEqual(urls, ["/accepted"])
    XCTAssertEqual(valid.observations[source]?.compactMap(\.server), ["First", "Second", "Third"])
    XCTAssertEqual(valid.observations[source]?.compactMap(\.model), ["Fixture"])
  }
  func testSSDPConcurrencyIsFourAndCancellationPropagates() async throws {
    let gate = Suspension();
    let http = BoundaryHTTP(gate: gate);
    let source = IPv4("192.0.2.1")!
    let packets = (1...12).map { index in
      SSDPPacket(address: IPv4("192.0.2.\(index)")!, data: Data("HTTP/1.1 200 OK\r\nLOCATION: http://192.0.2.\(index)/\r\n\r\n".utf8))
    }
    let task = Task {
      try await SSDPDiscovery(exchange: { _ in packets }, http: http).discover(source: source, range: IPv4Subnet("192.0.2.0/24"))
    }
    for _ in 0..<10000 {
      if await gate.calls >= 4 { break };
      await Task.yield()
    }
    for _ in 0..<1000 { await Task.yield() }
    let active = await http.active;
    XCTAssertEqual(active, 4)
    task.cancel();
    await gate.release()
    do {
      _ = try await task.value;
      XCTFail()
    } catch { XCTAssertTrue(error is CancellationError) }
    let maximum = await http.maximum;
    XCTAssertEqual(maximum, 4)
  }
  func testInterfaceRecordsEligibilityMasksAndGrouping() throws {
    let v6 = IPAddress.v6(IPv6("fe80::1")!);
    let mask = [UInt8](repeating: 255, count: 8) + [UInt8](repeating: 0, count: 8)
    for flags in [UInt32(0), UInt32(IFF_UP | IFF_LOOPBACK), UInt32(IFF_UP | IFF_POINTOPOINT)] {
      XCTAssertTrue(try NetworkInterface.from(records: [.init(name: "fixture", address: v6, mask: mask, flags: flags, index: 7)]).isEmpty)
    }
    for invalid in [[UInt8](repeating: 255, count: 15), [UInt8](repeating: 0, count: 16), [255, 127] + [UInt8](repeating: 0, count: 14)] {
      XCTAssertTrue(
        try NetworkInterface.from(records: [.init(name: "fixture", address: v6, mask: invalid, flags: UInt32(IFF_UP), index: 7)]).isEmpty)
    }
    for invalid in [[UInt8](repeating: 255, count: 3), [255, 255, 0, 255]] {
      XCTAssertTrue(
        try NetworkInterface.from(records: [
          .init(name: "fixture", address: .v4(IPv4("192.0.2.1")!), mask: invalid, flags: UInt32(IFF_UP), index: 7)
        ]).isEmpty)
    }
    let ipv6 = NetworkInterface.Record(name: "fixture", address: v6, mask: mask, flags: UInt32(IFF_UP), index: 7)
    let only = try NetworkInterface.from(records: [ipv6]);
    XCTAssertEqual(only.count, 1);
    XCTAssertNil(only[0].address)
    XCTAssertEqual(only[0].ipv6Subnets.first?.address.description, "fe80::1%fixture");
    XCTAssertEqual(only[0].index, 7)
    let dual = try NetworkInterface.from(records: [
      ipv6, .init(name: "fixture", address: .v4(IPv4("192.0.2.1")!), mask: [255, 255, 255, 0], flags: UInt32(IFF_UP), index: 7),
    ])
    XCTAssertEqual(dual.count, 1);
    XCTAssertEqual(dual[0].address?.description, "192.0.2.1");
    XCTAssertEqual(dual[0].ipv6Subnets, only[0].ipv6Subnets)
  }
  func testNon200SSDPPacketProducesNoObservationOrDescriptionRequest() async throws {
    let source = IPv4("192.0.2.1")!;
    let http = BoundaryHTTP()
    let packet = SSDPPacket(
      address: source, data: Data("HTTP/1.1 404 Not Found\r\nSERVER: Fixture\r\nLOCATION: http://192.0.2.1/desc\r\n\r\n".utf8))
    let result = try await SSDPDiscovery(exchange: { _ in [packet] }, http: http).discover(
      source: source, range: IPv4Subnet("192.0.2.0/24"))
    XCTAssertTrue(result.observations.isEmpty)
    let requests = await http.requests;
    XCTAssertTrue(requests.isEmpty)
  }
  func testDescriptionsUseOnlyRootDeviceTopLevelFields() throws {
    let fields = "<friendlyName>Wrong name</friendlyName><manufacturer>Wrong maker</manufacturer><modelName>Wrong model</modelName>"
    for xml in [
      "<other><device>\(fields)</device></other>", "<root><other>\(fields)</other></root>",
      "<root><device><friendlyName>Right name</friendlyName><manufacturer>Right maker</manufacturer><modelName>Right model</modelName><deviceList><device>\(fields)</device></deviceList></device></root>",
    ] {
      let evidence = try XCTUnwrap(UPnPDescription.parse(Data(xml.utf8)))
      XCTAssertEqual(
        evidence,
        xml.contains("Right name")
          ? UPnPEvidence(friendlyName: "Right name", manufacturer: "Right maker", model: "Right model") : UPnPEvidence())
    }
  }
  func testFailedDescriptionsRetainServerAndDiagnose() async throws {
    let source = IPv4("192.0.2.1")!
    let packet = SSDPPacket(
      address: source, data: Data("HTTP/1.1 200 OK\r\nSERVER: Fixture\r\nLOCATION: http://192.0.2.1/desc\r\n\r\n".utf8))
    for http in [BoundaryHTTP(status: 404), BoundaryHTTP(status: 500), BoundaryHTTP(fail: true), BoundaryHTTP(body: "<root><device>")] {
      let result = try await SSDPDiscovery(exchange: { _ in [packet] }, http: http).discover(
        source: source, range: IPv4Subnet("192.0.2.0/24"))
      XCTAssertEqual(result.observations[source], [UPnPEvidence(server: "Fixture")])
      XCTAssertEqual(result.diagnostics, ["Some UPnP descriptions were unavailable or invalid; SSDP server evidence was retained."])
      let requests = await http.requests;
      XCTAssertEqual(requests.count, 1)
    }
  }
  func testIdenticalServerEvidenceDeduplicatesAndDistinctEvidenceSurvives() async throws {
    let source = IPv4("192.0.2.1")!;
    let http = BoundaryHTTP()
    let packets = ["First", "First", "Second", "Second"].map {
      SSDPPacket(address: source, data: Data("HTTP/1.1 200 OK\r\nSERVER: \($0)\r\n\r\n".utf8))
    }
    let result = try await SSDPDiscovery(exchange: { _ in packets }, http: http).discover(source: source, range: IPv4Subnet("192.0.2.0/24"))
    XCTAssertEqual(result.observations[source], [UPnPEvidence(server: "First"), UPnPEvidence(server: "Second")])
  }
  func testMergedEvidenceAndServicesAreDeduplicatedAndOrdered() throws {
    var first = Device(address: IPv4("192.0.2.1")!, mac: "00:11:22:33:44:55", presence: .ssdp)
    // The merge sorts a set, whose order changes from run to run. Several entries share a server, and several services
    // share a type, so an order that ignored the model or the name would have to fall into place by chance.
    let models = ["1", "2", "3", "4", "5", "6"].map { UPnPEvidence(server: "A", model: $0) }
    first.upnp = [UPnPEvidence(server: "B")] + models.suffix(3)
    var second = Device(address: .v6(IPv6("2001:db8::1")!), mac: "00:11:22:33:44:55", presence: .ssdp)
    second.upnp = [UPnPEvidence(model: "Zero")] + models.prefix(4) + [UPnPEvidence(server: "B")]
    // Alpha sorts before Cast by name and after it by type, so an order by name alone would put it first.
    let ipp = ["Alpha", "Bench", "Desk", "Printer"].map { AdvertisedService(name: $0, type: "_ipp._tcp.", port: 631, hostname: "") }
    let cast = AdvertisedService(name: "Cast", type: "_googlecast._tcp.", port: 8009, hostname: "")
    first.services = [ipp[3], cast, ipp[1]]
    second.services = [ipp[2], ipp[3], ipp[0]]
    let result = DeviceMerger.merge([first, second])
    XCTAssertEqual(result.count, 1)
    XCTAssertEqual(result[0].upnp, [UPnPEvidence(model: "Zero")] + models + [UPnPEvidence(server: "B")])
    XCTAssertEqual(result[0].services, [cast] + ipp)
  }
  func testCrossFamilyReachabilityPromotionAndThisMacPrecedence() throws {
    for (ipv4, ipv6, expected) in [
      (DevicePresence.responded, DevicePresence.thisMac, DevicePresence.thisMac), (.advertised, .responded, .responded),
      (.ssdp, .responded, .responded), (.thisMac, .responded, .thisMac), (.responded, .advertised, .responded),
      (.advertised, .ssdp, .advertised), (.ssdp, .advertised, .ssdp), (.neighbor, .advertised, .advertised),
    ] {
      let devices = [
        Device(address: IPv4("192.0.2.1")!, mac: "00:11:22:33:44:55", presence: ipv4),
        Device(address: .v6(IPv6("2001:db8::1")!), mac: "00:11:22:33:44:55", presence: ipv6),
      ]
      let result = DeviceMerger.merge(devices)
      XCTAssertEqual(result.count, 1);
      XCTAssertEqual(result[0].presence, expected, "\(ipv4) + \(ipv6)")
    }
  }

}
