import Foundation
import XCTest

@testable import LanWhiskCore

final class RecogTests: XCTestCase {
  func testBundledRulesRecognizeRepresentativeHardwareAndRetainEvidence() throws {
    let database = try RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture"))
    for (model, product) in [
      ("MacBookPro18,3", "MacBook Pro (14-Inch, M1, 2021)"), ("N71AP", "iPhone 6s"), ("AirPort4,104", "AirPort Express"),
      ("N112AP", "iPod Touch (7th generation)"),
    ] {
      let result = try XCTUnwrap(database.recognize(model: model), model)
      XCTAssertEqual(result.product, product)
      XCTAssertEqual(result.vendor, "Apple")
      XCTAssertEqual(result.advertisedModel, model)
      XCTAssertEqual(result.source, "Rapid7 Recog (Bonjour model)")
    }
    for model in ["FutureMac999,1", "", "macbookpro18,3", "MacBookPro18,3.extra", "😀"] {
      XCTAssertNil(database.recognize(model: model), model)
    }
  }

  func testInvalidDatabasesFailRatherThanGuess() {
    let valid = fixtureXML()
    for xml in [
      "<", valid.replacingOccurrences(of: "mdns.device-info.txt", with: "http.server"),
      valid.replacingOccurrences(of: "^model=X$", with: "["), valid.replacingOccurrences(of: "pattern=\"^model=X$\"", with: ""),
      valid.replacingOccurrences(of: "pattern=\"^model=X$\"", with: "pattern=\"\""),
      valid.replacingOccurrences(of: "<fingerprint ", with: "<fingerprint flags=\"REG_ICASE\" "),
      valid.replacingOccurrences(of: "pos=\"0\"", with: "pos=\"1\""),
      valid.replacingOccurrences(of: "value=\"Fixture hardware\"", with: "value=\"\""),
      valid.replacingOccurrences(of: "hw.product", with: "os.product"),
    ] {
      XCTAssertThrowsError(try RecogDatabase(xml: Data(xml.utf8)), xml) { error in
        XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
        XCTAssertEqual((error as NSError).code, CocoaError.fileReadCorruptFile.rawValue)
      }
    }
  }

  func testMixedUnsupportedHardwareRulesRejectTheWholeDatabase() throws {
    let valid = fixtureXML()
    let hardware = valid.replacingOccurrences(of: "<fingerprints matches=\"mdns.device-info.txt\">", with: "").replacingOccurrences(
      of: "</fingerprints>", with: "")
    let unsupported = [
      hardware.replacingOccurrences(of: "hw.product", with: "hw.vendor"),
      hardware.replacingOccurrences(of: "value=\"Fixture hardware\"", with: "value=\"\""),
      hardware.replacingOccurrences(of: "^model=X$", with: "["), hardware.replacingOccurrences(of: "pattern=\"^model=X$\"", with: ""),
      hardware.replacingOccurrences(of: "pattern=\"^model=X$\"", with: "pattern=\"\""),
      hardware.replacingOccurrences(of: "<fingerprint ", with: "<fingerprint flags=\"REG_ICASE\" "),
      hardware.replacingOccurrences(of: "pos=\"0\"", with: "pos=\"1\""),
    ]
    for rule in unsupported {
      let xml = valid.replacingOccurrences(of: "</fingerprints>", with: rule + "</fingerprints>")
      XCTAssertThrowsError(try RecogDatabase(xml: Data(xml.utf8)), rule) { error in
        XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
        XCTAssertEqual((error as NSError).code, CocoaError.fileReadCorruptFile.rawValue)
      }
    }
    let osOnly = hardware.replacingOccurrences(of: "hw.product", with: "os.product").replacingOccurrences(of: "^model=X$", with: "[")
    let database = try RecogDatabase(xml: Data(valid.replacingOccurrences(of: "</fingerprints>", with: osOnly + "</fingerprints>").utf8))
    XCTAssertEqual(database.recognize(model: "X")?.product, "Fixture hardware")
  }

  func testMalformedXMLAfterValidHardwareRejectsPartialLoad() {
    let xml = fixtureXML().replacingOccurrences(of: "</fingerprints>", with: "<fingerprint")
    XCTAssertThrowsError(try RecogDatabase(xml: Data(xml.utf8))) { error in
      XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
      XCTAssertEqual((error as NSError).code, CocoaError.fileReadCorruptFile.rawValue)
    }
  }

  func testEmptyModelIsRejectedEvenWhenThePatternAllowsIt() throws {
    let database = try RecogDatabase(xml: Data(fixtureXML(pattern: "^model=.*$").utf8))
    XCTAssertNotNil(database.recognize(model: "X"))
    XCTAssertNil(database.recognize(model: ""))
  }

  func testEveryBundledHardwareExampleMatchesItsDeclaredProduct() throws {
    let url = try CoreResources.url(name: "recog-mdns", extension: "xml", mainBundleURL: URL(fileURLWithPath: "/fixture"))
    let document = try XMLDocument(data: Data(contentsOf: url))
    let database = try RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture"))
    let fingerprints = try document.nodes(forXPath: "//fingerprint[param[@name='hw.product']]")
    XCTAssertFalse(fingerprints.isEmpty)
    for fingerprint in fingerprints {
      let product = try XCTUnwrap((fingerprint.nodes(forXPath: "param[@name='hw.product']/@value")).first?.stringValue)
      let examples = try fingerprint.nodes(forXPath: "example")
      XCTAssertFalse(examples.isEmpty)
      for example in examples {
        let input = try XCTUnwrap(example.stringValue)
        XCTAssertTrue(input.hasPrefix("model="))
        XCTAssertEqual(database.recognize(model: String(input.dropFirst(6)))?.product, product, input)
      }
    }
    let license = try CoreResources.url(name: "Recog-LICENSE", extension: "txt", mainBundleURL: URL(fileURLWithPath: "/fixture"))
    XCTAssertTrue(try String(contentsOf: license, encoding: .utf8).contains("Redistribution and use in source and binary forms"))
  }

  func testInputByteBoundAndMissingOptionalMetadata() throws {
    let database = try RecogDatabase(xml: Data(fixtureXML(pattern: "^model=.+$").utf8))
    XCTAssertNotNil(database.recognize(model: String(repeating: "x", count: 255)))
    XCTAssertNil(database.recognize(model: String(repeating: "x", count: 256)))
    XCTAssertNil(database.recognize(model: String(repeating: "é", count: 128)))
    XCTAssertNil(database.recognize(model: ""))
    let match = try XCTUnwrap(database.recognize(model: "X"))
    XCTAssertEqual(match.vendor, "")
    XCTAssertEqual(match.deviceType, "")
  }

  func testPackagedResourceLookupUsesSuppliedAppAndFailsWhenAbsent() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let app = directory.appendingPathComponent("Fixture.app")
    let resources = app.appendingPathComponent("Contents/Resources/LanWhisk_LanWhiskCore.bundle")
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    try Data(
      "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>example.fixture</string></dict></plist>"
        .utf8
    ).write(to: app.appendingPathComponent("Contents/Info.plist"))
    try Data(fixtureXML().utf8).write(to: resources.appendingPathComponent("recog-mdns.xml"))
    let database = try RecogDatabase.bundled(mainBundleURL: app)
    XCTAssertEqual(database.recognize(model: "X")?.product, "Fixture hardware")
    XCTAssertNil(database.recognize(model: "MacBookPro18,3"))
    XCTAssertThrowsError(try RecogDatabase.bundled(mainBundleURL: directory.appendingPathComponent("Missing.app"))) { error in
      XCTAssertEqual((error as NSError).code, CocoaError.fileNoSuchFile.rawValue)
    }
  }

  func testPackagedResourceLookupReadsNestedXcodeCoreBundle() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let app = directory.appendingPathComponent("Fixture.app")
    let bundle = app.appendingPathComponent("Contents/Resources/LanWhisk_LanWhiskCore.bundle")
    let resources = bundle.appendingPathComponent("Contents/Resources")
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    for (url, identifier, name, packageType) in [
      (app, "example.fixture.app", "Fixture", "APPL"), (bundle, "example.fixture.core", "LanWhisk_LanWhiskCore", "BNDL"),
    ] {
      let metadata = [
        "CFBundleIdentifier": identifier, "CFBundleName": name, "CFBundlePackageType": packageType, "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1",
      ]
      try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0).write(
        to: url.appendingPathComponent("Contents/Info.plist"))
    }
    let xml = fixtureXML().replacingOccurrences(of: "Fixture hardware", with: "Nested Xcode fixture hardware")
    try Data(xml.utf8).write(to: resources.appendingPathComponent("recog-mdns.xml"))
    let database = try RecogDatabase.bundled(mainBundleURL: app)
    XCTAssertEqual(database.recognize(model: "X")?.product, "Nested Xcode fixture hardware")
    XCTAssertNil(database.recognize(model: "MacBookPro18,3"))
  }

  func testRecognitionSurvivesMergeDeduplicatesAndExportsWithoutChangingRawModel() throws {
    let database = try RecogDatabase.bundled(mainBundleURL: URL(fileURLWithPath: "/fixture"))
    let recognition = try XCTUnwrap(database.recognize(model: "MacBookPro18,3"))
    let service = AdvertisedService(
      name: "Desk", type: "_device-info._tcp.", port: 0, hostname: "desk.local", model: "MacBookPro18,3", recognition: recognition)
    let address = IPv4("192.0.2.2")!
    let devices = IdentificationMerger.merge(
      devices: [Device(address: address, vendor: "Adapter vendor", presence: .neighbor)], services: [address: [service, service]],
      range: try IPv4Subnet("192.0.2.0/24"))
    let device = try XCTUnwrap(devices.first)
    XCTAssertEqual(device.recognitions, [recognition])
    XCTAssertEqual(device.model, "MacBookPro18,3")
    XCTAssertEqual(device.vendor, "Adapter vendor")
    XCTAssertEqual(device.presence, .advertised)
    let csv = CSVExport.render(devices: devices, names: [:])
    XCTAssertTrue(csv.contains("\"MacBook Pro (14-Inch, M1, 2021)\",\"Rapid7 Recog (Bonjour model)\",\"MacBookPro18,3\""))
    XCTAssertTrue(csv.contains("\"Device\",\"MacBookPro18,3\""))
  }

  func testConflictingProductsAndSharedProductModelsHaveOrderedAlignedEvidence() throws {
    let xml = fixtureXML(pattern: "^model=[XY]$").replacingOccurrences(of: "Fixture hardware", with: "Alpha hardware").replacingOccurrences(
      of: "</fingerprints>",
      with: """
        <fingerprint pattern="^model=Z$"><param name="hw.product" pos="0" value="Zulu hardware"/></fingerprint></fingerprints>
        """)
    let database = try RecogDatabase(xml: Data(xml.utf8))
    let services = try ["Z", "Y", "Z", "X", "Y"].map { raw in
      AdvertisedService(
        name: raw, type: "_device-info._tcp.", port: 0, hostname: "", model: raw, recognition: try XCTUnwrap(database.recognize(model: raw))
      )
    }
    let address = IPv4("192.0.2.2")!
    let devices = IdentificationMerger.merge(devices: [], services: [address: services], range: try IPv4Subnet("192.0.2.0/24"))
    let device = try XCTUnwrap(devices.first)
    XCTAssertEqual(
      device.recognitions.map { [$0.product, $0.source, $0.advertisedModel] },
      [
        ["Alpha hardware", "Rapid7 Recog (Bonjour model)", "X"], ["Alpha hardware", "Rapid7 Recog (Bonjour model)", "Y"],
        ["Zulu hardware", "Rapid7 Recog (Bonjour model)", "Z"],
      ])
    XCTAssertEqual(device.model, "X")
    XCTAssertTrue(
      CSVExport.render(devices: devices, names: [:]).contains(
        "\"Alpha hardware; Alpha hardware; Zulu hardware\",\"Rapid7 Recog (Bonjour model); Rapid7 Recog (Bonjour model); Rapid7 Recog (Bonjour model)\",\"X; Y; Z\""
      ))
  }

  private func fixtureXML(pattern: String = "^model=X$") -> String {
    """
    <fingerprints matches="mdns.device-info.txt"><fingerprint pattern="\(pattern)">
    <param name="hw.product" pos="0" value="Fixture hardware"/>
    </fingerprint></fingerprints>
    """
  }
}
