import Foundation
import LanWhiskCore
import XCTest

@testable import LanWhiskSystem

private actor FixtureHTTP: HTTPRequesting {
  var status: Int
  var body: Data
  var requests: [URLRequest] = []
  var limits: [Int] = []
  init(
    status: Int = 200,
    body: Data = Data(#"{"device":{"name":"Fixture TV"},"manufacturer":{"name":"Example"},"operating_system":{},"score":72}"#.utf8)
  ) {
    self.status = status;
    self.body = body
  }
  func send(_ request: URLRequest, limit: Int) async throws -> HTTPResult {
    requests.append(request);
    limits.append(limit);
    return HTTPResult(status: status, data: body)
  }
}

final class FingerbankTests: XCTestCase {
  private func device(_ hostname: String = "fixture.local") -> Device {
    var device = Device(address: IPv4("192.0.2.2")!, mac: "00:11:22:33:44:55", hostname: hostname, presence: .advertised)
    device.services = (0..<8).map { AdvertisedService(name: "Private name", type: "_fixture\($0)._tcp.", port: 80, hostname: hostname) }
    device.upnp = [UPnPEvidence(server: "Fixture/1 UPnP/1.0", friendlyName: "Private room")]
    return device
  }
  func testEvidenceRequestKeyHeaderAndCache() async throws {
    let http = FixtureHTTP()
    let client = FingerbankClient(http: http, now: { Date(timeIntervalSince1970: 100) })
    let evidence = FingerbankEvidence(device: device())
    let result = try await client.identify(evidence, key: "fixture-key")
    XCTAssertEqual(result?.name, "Fixture TV");
    XCTAssertEqual(result?.score, 72)
    _ = try await client.identify(evidence, key: "fixture-key")
    let requests = await http.requests
    XCTAssertEqual(requests.count, 1)
    let request = try XCTUnwrap(requests.first)
    XCTAssertEqual(request.url?.absoluteString, "https://api.fingerbank.org/api/v2/combinations/interrogate")
    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-key")
    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    XCTAssertEqual(Set(body.keys), ["mac", "hostname", "mdns_services", "upnp_server_strings"])
    XCTAssertEqual(body["mac"] as? String, "00:11:22:33:44:55")
    XCTAssertEqual(body["hostname"] as? String, "fixture.local")
    XCTAssertEqual(body["mdns_services"] as? [String], (0..<5).map { "_fixture\($0)._tcp.local" })
    XCTAssertEqual(body["upnp_server_strings"] as? [String], ["Fixture/1 UPnP/1.0"])
    XCTAssertFalse(String(data: request.httpBody!, encoding: .utf8)!.contains("192.0.2"))
    let limits = await http.limits;
    XCTAssertEqual(limits, [131072])
    _ = try await client.identify(evidence, key: "replacement")
    let rotated = await http.requests;
    XCTAssertEqual(rotated.count, 2)
    await client.clearCache()
    _ = try await client.identify(evidence, key: "replacement")
    let cleared = await http.requests;
    XCTAssertEqual(cleared.count, 3)
  }
  func testStatusAndMalformedResponses() async throws {
    for (status, expected) in [
      (401, FingerbankError.invalidKey), (403, .forbidden), (429, .rateLimited), (502, .unavailable), (302, .unavailable),
    ] {
      let client = FingerbankClient(http: FixtureHTTP(status: status), now: { Date(timeIntervalSince1970: 100) })
      do {
        _ = try await client.identify(FingerbankEvidence(device: device()), key: "fixture");
        XCTFail()
      } catch { XCTAssertEqual(error as? FingerbankError, expected) }
    }
    let http = FixtureHTTP(status: 404)
    let client = FingerbankClient(http: http, now: { Date(timeIntervalSince1970: 100) })
    let absent = try await client.identify(FingerbankEvidence(device: device()), key: "fixture")
    XCTAssertNil(absent)
    _ = try await client.identify(FingerbankEvidence(device: device()), key: "fixture")
    let requests = await http.requests;
    XCTAssertEqual(requests.count, 1)
    for json in [#"{"device":{"name":"TV"},"score":101}"#, #"{"device":{},"score":20}"#, "{}", "not json"] {
      XCTAssertThrowsError(try FingerbankRecognition.decode(Data(json.utf8)))
    }
  }
  func testBudgetAndEmptyEvidence() async throws {
    let http = FixtureHTTP()
    let client = FingerbankClient(http: http, now: { Date(timeIntervalSince1970: 100) })
    let empty = Device(address: IPv4("192.0.2.2")!, presence: .neighbor)
    _ = try await client.identify(FingerbankEvidence(device: empty), key: "fixture")
    let before = await http.requests;
    XCTAssertTrue(before.isEmpty)
    for index in 0..<100 { _ = try await client.identify(FingerbankEvidence(device: device("host\(index)")), key: "fixture") }
    do {
      _ = try await client.identify(FingerbankEvidence(device: device("over-budget")), key: "fixture");
      XCTFail()
    } catch { XCTAssertEqual(error as? FingerbankError, .rateLimited) }
    let requests = await http.requests;
    XCTAssertEqual(requests.count, 100)
  }
  func testEvidenceRejectsOversizedAndControlStringsAndCSVShowsAttribution() throws {
    var device = device(String(repeating: "x", count: 256))
    device.upnp = [UPnPEvidence(server: "bad\nheader")]
    let evidence = FingerbankEvidence(device: device)
    XCTAssertNil(evidence.hostname);
    XCTAssertTrue(evidence.upnpServerStrings.isEmpty)
    device.fingerbank = try FingerbankRecognition.decode(Data(#"{"device":{"name":"=formula"},"score":55}"#.utf8))
    device.additionalAddresses = [.v6(IPv6("fe80::2%fixture")!)]
    let csv = CSVExport.render(devices: [device], names: [:])
    XCTAssertTrue(csv.contains("\"'=formula\""));
    XCTAssertTrue(csv.contains("Fingerbank cloud"))
    XCTAssertTrue(csv.contains("\"55\""));
    XCTAssertTrue(csv.contains("fe80::2%fixture"))
  }
  func testSSDPDestinationValidationAndDescriptionBounds() throws {
    let address = IPv4("192.0.2.2")!
    let range = try IPv4Subnet("192.0.2.0/24")
    let packet = Data("HTTP/1.1 200 OK\r\nSERVER: Device/1 UPnP/1.0\r\nLOCATION: http://192.0.2.2:1234/desc.xml\r\n\r\n".utf8)
    let response = try XCTUnwrap(SSDPResponse(data: packet, address: address, range: range))
    XCTAssertEqual(response.server, "Device/1 UPnP/1.0")
    XCTAssertEqual(response.location?.port, 1234)
    for location in [
      "http://evil.example/", "http://192.0.2.3/", "http://user@192.0.2.2/", "file:///tmp/test", "http://192.0.2.2:0/",
      "http://192.0.2.2/#part", "https://192.0.2.2/",
    ] { XCTAssertNil(SSDPResponse.validatedLocation(location, address: address), location) }
    XCTAssertNil(SSDPResponse(data: packet, address: IPv4("198.51.100.2")!, range: range))
    XCTAssertNil(
      SSDPResponse(
        data: Data(("HTTP/1.1 200 OK\r\nX-Padding: " + String(repeating: "a", count: 8193) + "\r\n\r\n").utf8), address: address,
        range: range))
    let xml = Data(
      "<root><device><friendlyName>Living room</friendlyName><manufacturer>Example</manufacturer><modelName>TV 7</modelName></device></root>"
        .utf8)
    XCTAssertEqual(UPnPDescription.parse(xml), UPnPEvidence(friendlyName: "Living room", manufacturer: "Example", model: "TV 7"))
    for data in [
      Data("<!DOCTYPE root><root/>".utf8), Data("<root><!-- <!ENTITY x> --></root>".utf8), Data("<root>".utf8),
      Data(("<root><!--" + String(repeating: "a", count: 65537) + "--></root>").utf8),
    ] { XCTAssertNil(UPnPDescription.parse(data)) }
  }
  func testSSDPUsesOnlyValidatedDescriptionAndPreservesServer() async throws {
    let http = FixtureHTTP(body: Data("<root><device><modelName>Fixture model</modelName></device></root>".utf8))
    let scanner = SSDPDiscovery(
      exchange: { _ in
        [
          SSDPPacket(
            address: IPv4("192.0.2.2")!, data: Data("HTTP/1.1 200 OK\r\nSERVER: Fixture/1\r\nLOCATION: http://192.0.2.2/desc\r\n\r\n".utf8)),
          SSDPPacket(
            address: IPv4("192.0.2.3")!, data: Data("HTTP/1.1 200 OK\r\nSERVER: Other/1\r\nLOCATION: http://outside.example/\r\n\r\n".utf8)),
        ]
      }, http: http)
    let result = try await scanner.discover(source: IPv4("192.0.2.1")!, range: IPv4Subnet("192.0.2.0/24"))
    XCTAssertEqual(result.observations[IPv4("192.0.2.2")!]?.compactMap(\.server), ["Fixture/1"])
    XCTAssertEqual(result.observations[IPv4("192.0.2.2")!]?.compactMap(\.model), ["Fixture model"])
    let requests = await http.requests;
    XCTAssertEqual(requests.map { $0.url?.host }, ["192.0.2.2"])
    XCTAssertNil(requests.first?.value(forHTTPHeaderField: "Authorization"))
  }
}
