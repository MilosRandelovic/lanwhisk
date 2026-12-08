import Foundation
import XCTest

@testable import LanWhiskCore

final class CoreTests: XCTestCase {
  func testReadableServiceNamesReplaceOpaqueHostnamesWithoutDiscardingEvidence() {
    let address = IPv4("192.0.2.10")!
    let opaqueHomeKit = "0123456789abcdef0123456789abcdef-hap.local"
    let services = [
      AdvertisedService(name: "0123456789abcdef0123456789abcdef", type: "_hap._tcp.", port: 1, hostname: opaqueHomeKit),
      AdvertisedService(name: "Archive NAS", type: "_smb._tcp.", port: 445, hostname: opaqueHomeKit),
    ]
    let nas = Device(address: address, hostname: opaqueHomeKit, presence: .advertised, services: services)
    XCTAssertEqual(nas.discoveredName, "Archive NAS")
    XCTAssertEqual(nas.hostname, opaqueHomeKit)
    let opaqueCast = "12345678-1234-5678-9abc-123456789abc.local"
    let cast = AdvertisedService(
      name: "Cast-12345678", type: "_googlecast._tcp.", port: 8009, hostname: opaqueCast, friendlyName: "Kitchen speaker")
    XCTAssertEqual(
      Device(address: address, hostname: opaqueCast, presence: .advertised, services: [cast]).discoveredName, "Kitchen speaker")
    for hostname in ["cafe.local", "workstation.local", "elgato-ab12cd.local"] {
      XCTAssertEqual(Device(address: address, hostname: hostname, presence: .advertised, services: [cast]).discoveredName, hostname)
    }
    XCTAssertEqual(Device(address: address, hostname: opaqueCast, presence: .responded).discoveredName, opaqueCast)
    XCTAssertEqual(Device(address: address, hostname: "  ", presence: .neighbor).discoveredName, "Unidentified device")
  }

  func testBonjourMergeSelectsReadableHostnameAndRetainsServiceEvidence() throws {
    let address = IPv4("192.0.2.10")!
    let opaque = AdvertisedService(name: "Accessory", type: "_hap._tcp.", port: 1, hostname: "0123456789abcdef0123456789abcdef-hap.local")
    let readable = AdvertisedService(name: "Archive NAS", type: "_smb._tcp.", port: 445, hostname: "archive.local")
    let result = IdentificationMerger.merge(devices: [], services: [address: [opaque, readable]], range: try IPv4Subnet("192.0.2.0/24"))
    XCTAssertEqual(result.first?.hostname, "archive.local")
    XCTAssertEqual(result.first?.services, [opaque, readable])
    XCTAssertEqual(result.first?.discoveredName, "archive.local")
  }

  func testAddedServiceLabelsAndOpaqueFallbacksWithoutHostname() {
    for (type, label) in [
      ("_sftp-ssh._tcp.", "SFTP"), ("_workstation._tcp.", "Workstation"), ("_rfb._tcp.", "Screen sharing"),
      ("_elg._tcp.", "Elgato accessory"),
    ] { XCTAssertEqual(AdvertisedService(name: "", type: type, port: 1, hostname: "").label, label) }
    let opaque = "0123456789abcdef"
    for friendly in [nil, "abcdef0123456789"] as [String?] {
      let service = AdvertisedService(name: opaque, type: "_googlecast._tcp.", port: 1, hostname: "", friendlyName: friendly)
      let device = Device(address: IPv4("192.0.2.10")!, presence: .advertised, services: [service])
      XCTAssertNil(device.hostname)
      XCTAssertEqual(device.discoveredName, friendly ?? opaque)
      XCTAssertEqual(device.services, [service])
    }
  }

  func testMergerWhitespaceAndOpaqueHostnameEvidence() throws {
    let address = IPv4("192.0.2.10")!
    let range = try IPv4Subnet("192.0.2.0/24")
    let opaque = "0123456789abcdef.local"
    let service = AdvertisedService(name: "Kitchen", type: "_googlecast._tcp.", port: 1, hostname: "kitchen.local")
    for hostname in ["", " \t\n "] {
      let device = Device(address: address, hostname: hostname, presence: .neighbor)
      let result = IdentificationMerger.merge(devices: [device], services: [address: [service]], range: range)[0]
      XCTAssertEqual(result.hostname, "kitchen.local")
      XCTAssertEqual(result.discoveredName, "kitchen.local")
      XCTAssertEqual(result.services, [service])
    }
    var opaqueService = service
    opaqueService.hostname = opaque
    let fallback = IdentificationMerger.merge(devices: [], services: [address: [opaqueService]], range: range)[0]
    XCTAssertEqual(fallback.hostname, opaque)
    XCTAssertEqual(fallback.discoveredName, "Kitchen")
    XCTAssertEqual(fallback.services, [opaqueService])
    let existing = Device(address: address, hostname: opaque, presence: .responded)
    let preserved = IdentificationMerger.merge(devices: [existing], services: [address: [service]], range: range)[0]
    XCTAssertEqual(preserved.hostname, opaque)
    XCTAssertEqual(preserved.discoveredName, "Kitchen")
    XCTAssertEqual(preserved.services, [service])
  }

  func testCSVPreservesFriendlyAndRawServiceNamesWithQuoting() {
    let service = AdvertisedService(
      name: "Cast-012345", type: "_googlecast._tcp.", port: 8009, hostname: "", friendlyName: "Kitchen \"speaker\", north")
    let device = Device(address: IPv4("192.0.2.10")!, presence: .advertised, services: [service])
    XCTAssertEqual(
      CSVExport.render(devices: [device], names: [:]).components(separatedBy: "\r\n")[1],
      "\"192.0.2.10\",\"\",\"\",\"\",\"\",\"Bonjour\",\"Cast device\",\"\",\"Kitchen \"\"speaker\"\", north [Cast-012345] (_googlecast._tcp.:8009)\",\"\",\"\",\"\",\"\",\"\",\"\",\"\",\"\""
    )
  }

  func testIPv4RejectsMalformedInputAndSortsNumerically() throws {
    for input in ["1.2.3", "1.2.3.256", "1..2.3", "-1.2.3.4", "1.2.3.4.", "１.2.3.4", " 1.2.3.4"] { XCTAssertNil(IPv4(input), input) }
    XCTAssertEqual(IPv4("192.168.1.10")?.description, "192.168.1.10")
    XCTAssertLessThan(try XCTUnwrap(IPv4("192.168.1.9")), try XCTUnwrap(IPv4("192.168.1.10")))
  }

  func testRangeNormalizesAndExcludesNetworkAndBroadcast() throws {
    let subnet = try IPv4Subnet("192.168.1.8/30")
    XCTAssertEqual(subnet.description, "192.168.1.8/30")
    XCTAssertEqual(try subnet.hosts(inside: IPv4Subnet("192.168.1.0/24")).map(\.description), ["192.168.1.9", "192.168.1.10"])
    XCTAssertEqual(try IPv4Subnet("192.168.1.9/24").description, "192.168.1.0/24")
    XCTAssertFalse(subnet.contains(try XCTUnwrap(IPv4("192.168.1.7"))))
    XCTAssertTrue(subnet.contains(try XCTUnwrap(IPv4("192.168.1.11"))))
  }

  func testRangeRejectsOversizeInvalidAndOutsideSubnet() throws {
    let interface = try IPv4Subnet("192.168.1.0/24")
    XCTAssertThrowsError(try IPv4Subnet("192.168.0.0/22").hosts(inside: IPv4Subnet("192.168.0.0/24"))) {
      XCTAssertEqual($0 as? RangeError, .outsideInterface)
    }
    for text in ["1.2.3.4", "1.2.3.4/33", "1.2.3.4/-1", "1.2.3.4/", "1.2.3.4/24/1"] {
      XCTAssertThrowsError(try IPv4Subnet(text)) { XCTAssertEqual($0 as? RangeError, .invalidCIDR) }
    }
    XCTAssertThrowsError(try IPv4Subnet("192.168.0.0/21").hosts(inside: interface)) { XCTAssertEqual($0 as? RangeError, .tooLarge) }
    XCTAssertThrowsError(try IPv4Subnet("192.168.2.0/24").hosts(inside: interface)) { XCTAssertEqual($0 as? RangeError, .outsideInterface) }
    XCTAssertThrowsError(try IPv4Subnet("192.168.0.0/22").hosts(inside: interface)) { XCTAssertEqual($0 as? RangeError, .outsideInterface) }
    XCTAssertEqual(try IPv4Subnet("10.0.0.0/22").hosts(inside: IPv4Subnet("10.0.0.0/16")).count, 1022)
    XCTAssertEqual(try IPv4Subnet("192.168.1.0/31").hosts(inside: interface).map(\.description), ["192.168.1.0", "192.168.1.1"])
    XCTAssertEqual(try IPv4Subnet("192.168.1.0/32").hosts(inside: interface).map(\.description), ["192.168.1.0"])
    XCTAssertEqual(try IPv4Subnet("255.255.255.255/32").hosts(inside: IPv4Subnet("0.0.0.0/0")).first?.description, "255.255.255.255")
  }

  func testMACNormalizationRejectsInvalidMulticastAndZero() {
    XCTAssertEqual(MACAddress.normalize("0:a:b:c:d:e"), "00:0A:0B:0C:0D:0E")
    for text in ["(incomplete)", "00:00:00:00:00:00", "ff:ff:ff:ff:ff:ff", "01:23:45:67:89:ab", "00:gg:00:00:00:00", "000:00:00:00:00:00"] {
      XCTAssertNil(MACAddress.normalize(text), text)
    }
  }

  func testVendorUsesLongestPrefixAndNeverGuessesPrivateAddresses() {
    let database = VendorDatabase(entries: ["001122": "Large", "0011223": "Medium", "001122334": "Small", "021122": "Wrong"])
    XCTAssertEqual(database.vendor(for: "00:11:22:33:44:55"), "Small")
    XCTAssertEqual(database.vendor(for: "00:11:22:30:00:00"), "Medium")
    XCTAssertEqual(database.vendor(for: "00:11:22:40:00:00"), "Large")
    XCTAssertNil(database.vendor(for: "02:11:22:33:44:55"))
    XCTAssertNil(database.vendor(for: "00:44:55:66:77:88"))
    XCTAssertNil(database.vendor(for: nil))
  }

  func testBundledDatabaseDecodes() throws {
    XCTAssertFalse(try VendorDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture/test-runner")).entries.isEmpty)
  }

  func testHostnameParserReadsNameAndRejectsBlank() {
    XCTAssertEqual(DiscoveryParser.hostname("name: living-room.local\nip_address: 192.0.2.1\n"), "living-room.local")
    XCTAssertNil(DiscoveryParser.hostname("name:    "))
  }

  func testCustomNamesAreBoundedAndCanBeCleared() throws {
    var aliases = try AliasBook(entries: [:])
    try aliases.set("  Desk Mac  ", for: "mac:00:11:22:33:44:55")
    XCTAssertEqual(aliases.entries["mac:00:11:22:33:44:55"], "Desk Mac")
    try aliases.set(String(repeating: "a", count: 129), for: "long")
    XCTAssertEqual(aliases.entries["long"]?.count, 128)
    try aliases.set(" ", for: "long")
    XCTAssertNil(aliases.entries["long"])
    var full = try AliasBook(entries: Dictionary(uniqueKeysWithValues: (0..<1024).map { (String($0), "Name") }))
    XCTAssertThrowsError(try full.set("Name", for: "new")) { guard case AliasError.capacity = $0 else { return XCTFail("\($0)") } }
    try full.set("Updated", for: "0")
    try full.set("", for: "0")
    try full.set("Name", for: "new")
    XCTAssertThrowsError(try AliasBook(entries: ["name": String(repeating: "x", count: 129)])) {
      guard case AliasError.invalidData = $0 else { return XCTFail("\($0)") }
    }
    XCTAssertThrowsError(try AliasBook(entries: [String(repeating: "x", count: 257): "name"])) {
      guard case AliasError.invalidData = $0 else { return XCTFail("\($0)") }
    }
    XCTAssertThrowsError(try full.set("Name", for: String(repeating: "x", count: 257))) {
      guard case AliasError.invalidData = $0 else { return XCTFail("\($0)") }
    }
  }

  func testCSVQuotesUntrustedFieldsAndNeutralizesSpreadsheetFormulas() {
    let device = Device(address: IPv4("192.0.2.1")!, hostname: "=SUM(1,2)", vendor: "Acme \"Lab\"\nWorks", presence: .neighbor)
    let csv = CSVExport.render(devices: [device], names: [device.identityKey: " @formula"])
    XCTAssertTrue(csv.contains("\"'=SUM(1,2)\""))
    XCTAssertTrue(csv.contains("\"' @formula\""))
    XCTAssertTrue(csv.contains("\"Acme \"\"Lab\"\"\nWorks\""))
    XCTAssertTrue(csv.hasSuffix("\r\n"))
    XCTAssertTrue(CSVExport.render(devices: [], names: [:]).hasPrefix("\"IP address\""))
  }
  func testBonjourMergePreservesRespondersPromotesNeighborsAndFiltersScope() throws {
    let first = IPv4("192.0.2.1")!
    let second = IPv4("192.0.2.2")!
    let third = IPv4("192.0.2.3")!
    let other = IPv4("192.0.3.1")!
    let service = AdvertisedService(
      name: "Living room", type: "_airplay._tcp.", port: 7000, hostname: "speaker.local", model: "AdvertisedModel")
    let devices = [Device(address: first, hostname: "dns.local", presence: .responded), Device(address: second, presence: .neighbor)]
    let result = IdentificationMerger.merge(
      devices: devices, services: [first: [service], second: [service], third: [service], other: [service]],
      range: try IPv4Subnet("192.0.2.0/24"))
    XCTAssertEqual(result.map(\.id), ["192.0.2.1", "192.0.2.2", "192.0.2.3"])
    XCTAssertEqual(result.map(\.presence), [.responded, .advertised, .advertised])
    XCTAssertEqual(result[0].hostname, "dns.local")
    XCTAssertEqual(result[1].hostname, "speaker.local")
    XCTAssertEqual(result[1].category, .airplay)
    XCTAssertEqual(result[1].model, "AdvertisedModel")
    XCTAssertEqual(IdentificationMerger.merge(devices: [], services: [first: []], range: try IPv4Subnet("192.0.2.0/24")), [])
  }

}
