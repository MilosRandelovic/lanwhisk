import Darwin
import Foundation
import XCTest

@testable import LanWhiskCore
@testable import LanWhiskSystem

final class PolicyTests: XCTestCase {
  func testAliasExactErrorsAndBoundaries() throws {
    let key = String(repeating: "k", count: 256)
    let value = String(repeating: "v", count: 128)
    var book = try AliasBook(entries: [key: value])
    XCTAssertEqual(book.entries[key], value)
    try book.set(value, for: key)
    XCTAssertEqual(book.entries[key], value)
    for entries in [[key + "k": value], [key: value + "v"], Dictionary(uniqueKeysWithValues: (0...1024).map { (String($0), "v") })] {
      XCTAssertThrowsError(try AliasBook(entries: entries)) { guard case AliasError.invalidData = $0 else { return XCTFail("\($0)") } }
    }
    XCTAssertThrowsError(try book.set("v", for: key + "k")) { guard case AliasError.invalidData = $0 else { return XCTFail("\($0)") } }
    var full = try AliasBook(entries: Dictionary(uniqueKeysWithValues: (0..<1024).map { (String($0), "v") }))
    XCTAssertThrowsError(try full.set("v", for: "new")) { guard case AliasError.capacity = $0 else { return XCTFail("\($0)") } }
    try full.set("updated", for: "0")
    try full.set("", for: "0")
    try full.set("v", for: "new")
    XCTAssertEqual(full.entries.count, 1024)
  }

  func testCategoryLiteralLabelsSymbolsAndLocalMacOverride() {
    let cases: [(DeviceCategory, String, String)] = [
      (.printer, "Printer", "printer"), (.cast, "Cast device", "airplay.video"), (.airplay, "AirPlay device", "airplay.video"),
      (.homeKit, "HomeKit accessory", "house"), (.fileServer, "File server", "externaldrive.connected.to.line.below"),
      (.device, "Device", "network"),
    ]
    for (category, label, symbol) in cases {
      XCTAssertEqual(category.label, label)
      XCTAssertEqual(category.symbol, symbol)
    }
    let address = IPv4("192.0.2.1")!
    XCTAssertEqual(Device(address: address, presence: .thisMac).symbol, "laptopcomputer")
    XCTAssertEqual(Device(address: address, presence: .responded).symbol, "network")
    let printer = AdvertisedService(name: "Desk", type: "_ipp._tcp.", port: 631, hostname: "")
    XCTAssertEqual(Device(address: address, presence: .thisMac, services: [printer]).symbol, "printer")
  }

  func testLiteralIdentityKeys() {
    XCTAssertEqual(Device(address: IPv4("192.0.2.9")!, mac: "00:11:22:33:44:55", presence: .neighbor).identityKey, "mac:00:11:22:33:44:55")
    XCTAssertEqual(Device(address: IPv4("192.0.2.9")!, presence: .neighbor).identityKey, "ip:192.0.2.9")
  }

  func testCSVTabCarriageReturnAndFormulaPrefixes() {
    for (input, expected) in [
      ("\tplain", "'\tplain"), ("\rplain", "'\rplain"), ("+plain", "'+plain"), ("-plain", "'-plain"), ("plain", "plain"),
    ] {
      let device = Device(address: IPv4("192.0.2.1")!, hostname: input, presence: .responded)
      XCTAssertEqual(
        CSVExport.render(devices: [device], names: [:]).components(separatedBy: "\r\n")[1],
        "\"192.0.2.1\",\"\",\"\(expected)\",\"\",\"\",\"Responded\",\"Device\",\"\",\"\",\"\",\"\",\"\",\"\",\"\",\"\",\"\",\"\"")
    }
  }

  func testExactCSVColumnsAndNumericRows() {
    let service = AdvertisedService(name: "Desk", type: "_ipp._tcp.", port: 631, hostname: "printer", model: "Model")
    let device = Device(
      address: IPv4("192.0.2.2")!, mac: "00:11:22:33:44:55", hostname: "printer", vendor: "Vendor", presence: .advertised,
      services: [service])
    let later = Device(address: IPv4("192.0.2.10")!, presence: .neighbor)
    XCTAssertEqual(
      CSVExport.render(devices: [later, device], names: ["mac:00:11:22:33:44:55": "Office"]),
      "\"IP address\",\"Custom name\",\"Hostname\",\"MAC address\",\"Vendor\",\"Evidence\",\"Category\",\"Model\",\"Services\",\"Recognized hardware\",\"Recognition source\",\"Recognition model evidence\",\"Other IP addresses\",\"UPnP evidence\",\"Fingerbank identification\",\"Fingerbank source\",\"Fingerbank score\"\r\n"
        + "\"192.0.2.2\",\"Office\",\"printer\",\"00:11:22:33:44:55\",\"Vendor\",\"Bonjour\",\"Printer\",\"Model\",\"Desk (_ipp._tcp.:631)\",\"\",\"\",\"\",\"\",\"\",\"\",\"\",\"\"\r\n"
        + "\"192.0.2.10\",\"\",\"\",\"\",\"\",\"Unconfirmed\",\"Device\",\"\",\"\",\"\",\"\",\"\",\"\",\"\",\"\",\"\",\"\"\r\n")
  }

  func testInterfaceRecordEligibilityAndSuggestedRanges() throws {
    let address = IPv4("192.0.2.129")!
    let up = UInt32(IFF_UP)
    for (family, flags, mask) in [
      (UInt8(AF_INET6), up, UInt32.max), (UInt8(AF_INET), 0, UInt32.max), (UInt8(AF_INET), up | UInt32(IFF_LOOPBACK), UInt32.max),
      (UInt8(AF_INET), up | UInt32(IFF_POINTOPOINT), UInt32.max), (UInt8(AF_INET), up, 0), (UInt8(AF_INET), up, 0xFF00FF00),
    ] { XCTAssertNil(try NetworkInterface.validated(name: "fixture", address: address, mask: mask, family: family, flags: flags)) }
    for (mask, expected) in [(UInt32(0xFFFF0000), "192.0.2.0/24"), (0xFFFFFF80, "192.0.2.128/25"), (UInt32.max, "192.0.2.129/32")] {
      let interface = try XCTUnwrap(
        NetworkInterface.validated(name: "fixture", address: address, mask: mask, family: UInt8(AF_INET), flags: up))
      XCTAssertEqual(interface.suggestedRange, expected)
      XCTAssertEqual(interface.id, "fixture:192.0.2.129")
    }
  }

  func testFinalOutputSizePolicyAcceptsExactByteBoundary() throws {
    try CommandRunner.validateOutputSize(1_048_576)
    XCTAssertThrowsError(try CommandRunner.validateOutputSize(1_048_577)) {
      guard case CommandError.outputLimit = $0 else { return XCTFail("\($0)") }
    }
  }

  func testAppShapedVendorBundleAndMissingResource() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let app = directory.appendingPathComponent("Fixture.app")
    let resources = app.appendingPathComponent("Contents/Resources/LanWhisk_LanWhiskCore.bundle")
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    try Data("{\"001122\":\"Fixture vendor\"}".utf8).write(to: resources.appendingPathComponent("vendors.json"))
    XCTAssertEqual(try VendorDatabase.bundled(mainBundleURL: app).entries, ["001122": "Fixture vendor"])
    try FileManager.default.removeItem(at: resources.appendingPathComponent("vendors.json"))
    XCTAssertThrowsError(try VendorDatabase.bundled(mainBundleURL: app)) { XCTAssertEqual(($0 as NSError).code, NSFileReadNoSuchFileError) }
    let missingApp = directory.appendingPathComponent("Missing.app")
    try FileManager.default.createDirectory(at: missingApp.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
    XCTAssertThrowsError(try VendorDatabase.bundled(mainBundleURL: missingApp)) {
      XCTAssertEqual(($0 as NSError).code, NSFileNoSuchFileError)
    }
  }

  func testMergerOrderingFallbackAndCategoryPrecedence() throws {
    let address = IPv4("192.0.2.1")!
    let types = ["_smb._tcp.", "_hap._tcp.", "_airplay._tcp.", "_googlecast._tcp.", "_ipp._tcp."]
    let categories: [DeviceCategory] = [.fileServer, .homeKit, .airplay, .cast, .printer]
    var services: [AdvertisedService] = []
    for (type, category) in zip(types, categories) {
      services.append(AdvertisedService(name: "Z", type: type, port: 2, hostname: "", model: nil))
      XCTAssertEqual(Device(address: address, presence: .neighbor, services: services).category, category)
    }
    let first = AdvertisedService(name: "A", type: "_airplay._tcp.", port: 1, hostname: "", model: "")
    let next = AdvertisedService(name: "A", type: "_airplay._tcp.", port: 2, hostname: "later.local", model: "later")
    let result = IdentificationMerger.merge(devices: [], services: [address: [next, first]], range: try IPv4Subnet("192.0.2.0/24"))
    XCTAssertEqual(result[0].services, [first, next])
    XCTAssertEqual(result[0].hostname, "later.local")
    XCTAssertEqual(result[0].discoveredName, "later.local")
    XCTAssertEqual(result[0].model, "")
    var noModel = first;
    noModel.model = nil
    let fallback = IdentificationMerger.merge(devices: [], services: [address: [next, noModel]], range: try IPv4Subnet("192.0.2.0/24"))
    XCTAssertEqual(fallback[0].model, "later")
    let otherType = AdvertisedService(name: "0", type: "_ssh._tcp.", port: 1, hostname: "", model: nil)
    let otherName = AdvertisedService(name: "B", type: "_airplay._tcp.", port: 1, hostname: "", model: nil)
    XCTAssertEqual(
      IdentificationMerger.merge(
        devices: [], services: [address: [otherType, otherName, next, first]], range: try IPv4Subnet("192.0.2.0/24"))[0].services,
      [first, next, otherName, otherType])
    XCTAssertEqual(Device(address: address, presence: .neighbor).discoveredName, "Unidentified device")
  }
}
