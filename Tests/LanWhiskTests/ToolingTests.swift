import Foundation
import LanWhiskTooling
import XCTest

final class VendorRegistryTests: XCTestCase {
  private static let prefixes = ["oui": "00AABB", "oui28": "00AABBC", "oui36": "00AABBCCD"]
  private static let header = "Assignment,Organization Name\n"
  /// One valid row for each registry.
  private static let valid = prefixes.mapValues { header + $0 + ",Vendor\n" }

  private func destination() throws -> (URL, URL) {
    let directory = try ScriptFixture.makeTemporaryDirectory(prefix: "VendorRegistry")
    return (directory, directory.appendingPathComponent("vendors.json"))
  }

  func testValidRegistriesAreMergedNormalizedAndWrittenInStableOrder() throws {
    let (directory, path) = try destination()
    defer { try? FileManager.default.removeItem(at: directory) }
    // The bundled file always exists already, so the refresh replaces a destination.
    try Data("previous destination".utf8).write(to: path)
    // Lower-case assignments with spaces around them, which the written keys must not keep.
    try VendorRegistry.update(
      contents: Self.prefixes.mapValues { "\u{FEFF}" + Self.header + " " + $0.lowercased() + " , Vendor \n" }, destination: path)
    XCTAssertEqual(
      try String(contentsOf: path, encoding: .utf8),
      "{\n  \"00AABB\": \"Vendor\",\n  \"00AABBC\": \"Vendor\",\n  \"00AABBCCD\": \"Vendor\"\n}\n")
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["vendors.json"])
  }

  func testRegistryNamesItsDownloadAddress() {
    XCTAssertEqual(VendorRegistry.registries.map(\.length), [6, 7, 9])
    XCTAssertEqual(
      VendorRegistry.registries.map { VendorRegistry.url(registry: $0.registry, filename: $0.filename).absoluteString },
      [
        "https://standards-oui.ieee.org/oui/oui.csv", "https://standards-oui.ieee.org/oui28/mam.csv",
        "https://standards-oui.ieee.org/oui36/oui36.csv",
      ])
  }

  func testQuotedOrganizationKeepsCommasQuotesAndSlashes() throws {
    let content =
      "Registry,Assignment,Organization Name,Organization Address\r\nMA-L,AABBCC,\"Acme, \"\"Labs\"\" A/S\",\"1 Road\nTown\"\r\n"
    XCTAssertEqual(try VendorRegistry.ingest(content, registry: "oui", length: 6), ["AABBCC": "Acme, \"Labs\" A/S"])
    let (directory, path) = try destination()
    defer { try? FileManager.default.removeItem(at: directory) }
    try VendorRegistry.update(contents: Self.valid.merging(["oui": content]) { _, replacement in replacement }, destination: path)
    XCTAssertTrue(try String(contentsOf: path, encoding: .utf8).hasSuffix("  \"AABBCC\": \"Acme, \\\"Labs\\\" A/S\"\n}\n"))
  }

  func testQuoteInsideAnUnquotedFieldIsAnOrdinaryCharacter() throws {
    let content = Self.header + "AABBCC,5\" Displays, Inc\nAABBCD,Next\n"
    XCTAssertEqual(try VendorRegistry.ingest(content, registry: "oui", length: 6), ["AABBCC": "5\" Displays", "AABBCD": "Next"])
  }

  /// Constructed: the IEEE files end every row with the address, so their carriage return lands in a column nobody reads.
  func testCarriageReturnEndsARowWhoseLastFieldIsRead() throws {
    let content = "Assignment,Organization Name\r\nAABBCC,First\r\nAABBCD,Second\r\n"
    XCTAssertEqual(try VendorRegistry.ingest(content, registry: "oui", length: 6), ["AABBCC": "First", "AABBCD": "Second"])
    XCTAssertEqual(
      try VendorRegistry.ingest("Assignment,Organization Name\rAABBCC,First\r", registry: "oui", length: 6), ["AABBCC": "First"])
  }

  func testLastRowIsReadWithoutALineEnding() throws {
    XCTAssertEqual(
      try VendorRegistry.ingest(Self.header + "AABBCC,First\nAABBCD,\"Last, Inc\"", registry: "oui", length: 6),
      ["AABBCC": "First", "AABBCD": "Last, Inc"])
  }

  func testQuotedFieldAtTheEndOfARowLeavesTheNextRowUnquoted() throws {
    XCTAssertEqual(
      try VendorRegistry.ingest(Self.header + "AABBCC,\"First, Inc\"\nAABBCD,Next\n", registry: "oui", length: 6),
      ["AABBCC": "First, Inc", "AABBCD": "Next"])
  }

  /// Constructed: the IEEE files start every row with an unquoted registry name.
  func testQuotedFieldAtTheStartOfARowIsRead() throws {
    let content = "Organization Name,Assignment\n\"Acme, Inc\",AABBCC\n\"Other, Ltd\",AABBCD\n"
    XCTAssertEqual(try VendorRegistry.ingest(content, registry: "oui", length: 6), ["AABBCC": "Acme, Inc", "AABBCD": "Other, Ltd"])
  }

  func testFailedReplaceLeavesNoTemporaryFileInTheResourceDirectory() throws {
    let (directory, path) = try destination()
    defer {
      try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: path.path)
      try? FileManager.default.removeItem(at: directory)
    }
    try Data("previous destination".utf8).write(to: path)
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: path.path)
    XCTAssertThrowsError(try VendorRegistry.update(contents: Self.valid, destination: path)) {
      // The registries are valid, so the failure is the replace and not the parse.
      XCTAssertNil($0 as? VendorRegistryError)
      XCTAssertEqual(($0 as NSError).domain, NSCocoaErrorDomain)
    }
    XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "previous destination")
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["vendors.json"])
  }

  func testErrorsNameTheRegistry() {
    XCTAssertEqual("\(VendorRegistryError.emptyRegistry("oui"))", "Empty registry: oui")
    XCTAssertEqual("\(VendorRegistryError.invalidRow("oui28"))", "Invalid registry row in oui28")
  }

  func testInvalidRegistryPreservesDestination() throws {
    for (failedRegistry, prefix) in Self.prefixes {
      let shortened = String(prefix.dropLast())
      let cases: [(String, VendorRegistryError)] = [
        ("", .emptyRegistry(failedRegistry)), (Self.header, .emptyRegistry(failedRegistry)),
        (Self.header + shortened + ",Vendor\n", .invalidRow(failedRegistry)),
        (Self.header + shortened + "Z,Vendor\n", .invalidRow(failedRegistry)), (Self.header + prefix + ", \n", .invalidRow(failedRegistry)),
        // A fullwidth digit is a hexadecimal digit to Unicode but not to a MAC address.
        (Self.header + shortened + "\u{FF11},Vendor\n", .invalidRow(failedRegistry)),
        (Self.header + prefix + ",\"Vendor\n", .invalidRow(failedRegistry)), ("Assignment\n" + prefix + "\n", .invalidRow(failedRegistry)),
        (Self.header + prefix + "\n", .invalidRow(failedRegistry)),
        // A row that is one quoted field alone, after a valid row so the registry is not simply empty.
        (Self.header + prefix + ",Vendor\n\"" + prefix + "\"\n", .invalidRow(failedRegistry)),
        // No assignment column, with a first column that would pass as one.
        ("Prefix,Organization Name\n" + prefix + ",Vendor\n", .invalidRow(failedRegistry)),
        // No organization column, with a second column that would pass as one.
        ("Assignment,Name\n" + prefix + ",Vendor\n", .invalidRow(failedRegistry)),
        // A row too short for the assignment column when that column comes second.
        ("Organization Name,Assignment\nVendor\n", .invalidRow(failedRegistry)),
        // Text after a closing quotation mark, and a second quotation mark that would reopen the field.
        (Self.header + prefix + ",\"Ven\"dor\n", .invalidRow(failedRegistry)),
        (Self.header + prefix + ",\"Ven\"\"dor,x\"\n" + prefix + ",\"Ven\"d\"or,x\"\n", .invalidRow(failedRegistry)),
        // A row that is a comma alone: two empty fields, not an empty line.
        (Self.header + prefix + ",Vendor\n,\n", .invalidRow(failedRegistry)),
      ]
      for (bad, expected) in cases {
        let (directory, path) = try destination()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("previous destination".utf8).write(to: path)
        XCTAssertThrowsError(
          try VendorRegistry.update(
            contents: Self.valid.merging([failedRegistry: bad]) { _, replacement in replacement }, destination: path), bad
        ) { XCTAssertEqual($0 as? VendorRegistryError, expected, bad) }
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "previous destination")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["vendors.json"])
      }
    }
  }

  func testRefreshWritesADestinationThatDoesNotExistYet() throws {
    let (directory, path) = try destination()
    defer { try? FileManager.default.removeItem(at: directory) }
    try VendorRegistry.update(contents: Self.valid, destination: path)
    XCTAssertTrue(try String(contentsOf: path, encoding: .utf8).hasPrefix("{\n  \"00AABB\": \"Vendor\","))
  }

  func testRegistryWithNoTextIsAnEmptyRegistry() throws {
    let (directory, path) = try destination()
    defer { try? FileManager.default.removeItem(at: directory) }
    XCTAssertThrowsError(try VendorRegistry.update(contents: Self.valid.filter { $0.key != "oui28" }, destination: path)) {
      XCTAssertEqual($0 as? VendorRegistryError, .emptyRegistry("oui28"))
    }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
  }
}

final class TopologySigningTests: XCTestCase {
  private typealias Fixture = (metadata: [String: Any], entitlements: [String: Any], profile: [String: Any])
  private let now = Date(timeIntervalSince1970: 1_767_225_600)
  private let later = Date(timeIntervalSince1970: 1_893_456_000)
  private let earlier = Date(timeIntervalSince1970: 1_735_689_600)

  private func fixtures() -> Fixture {
    let entitlements: [String: Any] = [
      TopologySigning.capability: true, "com.apple.application-identifier": "TEAM.example.fixture",
      "com.apple.developer.team-identifier": "TEAM",
    ]
    return (
      ["CFBundleIdentifier": "example.fixture"], entitlements,
      ["Entitlements": entitlements, "TeamIdentifier": ["TEAM"], "ExpirationDate": later]
    )
  }

  private func assertRejected(_ fixture: Fixture, _ expected: TopologySigningError, _ message: String = "") {
    XCTAssertThrowsError(
      try TopologySigning.verify(
        metadata: fixture.metadata, entitlements: fixture.entitlements, profile: fixture.profile, now: now, release: false), message
    ) { XCTAssertEqual($0 as? TopologySigningError, expected, message) }
  }

  private func settingProfileEntitlement(_ fixture: inout Fixture, _ key: String, _ value: Any?) {
    var granted = fixture.profile["Entitlements"] as? [String: Any] ?? [:]
    granted[key] = value
    fixture.profile["Entitlements"] = granted
  }

  func testMatchingSignedProfile() throws {
    let fixture = fixtures()
    try TopologySigning.verify(
      metadata: fixture.metadata, entitlements: fixture.entitlements, profile: fixture.profile, now: now, release: false)
  }

  func testRejectsMissingSignatureOrProfileCapability() {
    var signature = fixtures()
    signature.entitlements[TopologySigning.capability] = nil
    assertRejected(signature, .capabilityNotAuthorized)
    var profile = fixtures()
    settingProfileEntitlement(&profile, TopologySigning.capability, nil)
    assertRejected(profile, .capabilityNotAuthorized)
  }

  func testCapabilitiesRequireExactBooleanTrue() throws {
    let values: [Any] = [false, 1, "true"]
    for value in values {
      var signature = fixtures()
      signature.entitlements[TopologySigning.capability] = value
      var profile = fixtures()
      settingProfileEntitlement(&profile, TopologySigning.capability, value)
      for var fixture in [signature, profile] {
        assertRejected(fixture, .capabilityNotAuthorized, "\(value)")
        // The same values after a property-list round trip, which is how the real ones arrive.
        fixture.entitlements = try roundTrip(fixture.entitlements)
        fixture.profile = try roundTrip(fixture.profile)
        assertRejected(fixture, .capabilityNotAuthorized, "\(value) after round trip")
      }
    }
  }

  func testRejectsIdentifierTeamAndExpirationMismatches() {
    var profileApplication = fixtures()
    settingProfileEntitlement(&profileApplication, "com.apple.application-identifier", "TEAM.other")
    assertRejected(profileApplication, .applicationIdentifiersDiffer)
    var bundle = fixtures()
    bundle.metadata["CFBundleIdentifier"] = "other"
    assertRejected(bundle, .teamOrBundleMismatch)
    var team = fixtures()
    team.entitlements["com.apple.developer.team-identifier"] = "OTHER"
    assertRejected(team, .teamOrBundleMismatch)
    var teamList = fixtures()
    teamList.profile["TeamIdentifier"] = [String]()
    assertRejected(teamList, .teamOrBundleMismatch)
    var expired = fixtures()
    expired.profile["ExpirationDate"] = earlier
    assertRejected(expired, .profileExpired)
    var expiringNow = fixtures()
    expiringNow.profile["ExpirationDate"] = now
    assertRejected(expiringNow, .profileExpired)
    var missingExpiration = fixtures()
    missingExpiration.profile["ExpirationDate"] = nil
    assertRejected(missingExpiration, .profileExpired)
  }

  func testRejectsMissingIdentityKeys() {
    var profileEntitlements = fixtures()
    profileEntitlements.profile["Entitlements"] = nil
    assertRejected(profileEntitlements, .capabilityNotAuthorized)
    var application = fixtures()
    application.entitlements["com.apple.application-identifier"] = nil
    assertRejected(application, .applicationIdentifiersDiffer)
    var bundle = fixtures()
    bundle.metadata["CFBundleIdentifier"] = nil
    assertRejected(bundle, .teamOrBundleMismatch)
    var team = fixtures()
    team.entitlements["com.apple.developer.team-identifier"] = nil
    assertRejected(team, .teamOrBundleMismatch)
    var teamList = fixtures()
    teamList.profile["TeamIdentifier"] = nil
    assertRejected(teamList, .teamOrBundleMismatch)
  }

  func testAppVerificationRejectsOutputThatIsNotADictionary() throws {
    let fixture = fixtures()
    let directory = try ScriptFixture.makeTemporaryDirectory(prefix: "TopologySigning")
    defer { try? FileManager.default.removeItem(at: directory) }
    let app = directory.appendingPathComponent("Fixture.app")
    try ScriptFixture.makeDirectory(app.appendingPathComponent("Contents"))
    try serialize(fixture.metadata).write(to: app.appendingPathComponent("Contents/Info.plist"))
    let list = try PropertyListSerialization.data(fromPropertyList: ["unexpected"], format: .xml, options: 0)
    XCTAssertThrowsError(try TopologySigning.verify(app: app, run: { _ in list }, now: now, release: false)) {
      XCTAssertEqual($0 as? TopologySigningError, .capabilityNotAuthorized)
    }
  }

  func testAppVerificationNeedsReadableMetadata() throws {
    let fixture = fixtures()
    let directory = try ScriptFixture.makeTemporaryDirectory(prefix: "TopologySigning")
    defer { try? FileManager.default.removeItem(at: directory) }
    let app = directory.appendingPathComponent("Fixture.app")
    try ScriptFixture.makeDirectory(app.appendingPathComponent("Contents"))
    let outputs = [try serialize(fixture.entitlements), try serialize(fixture.profile)]
    var calls = 0
    let run: (_ command: [String]) throws -> Data = { _ in
      calls += 1
      return outputs[calls - 1]
    }
    XCTAssertThrowsError(try TopologySigning.verify(app: app, run: run, now: now, release: false), "no Info.plist") {
      XCTAssertEqual(($0 as NSError).code, NSFileReadNoSuchFileError)
    }
    XCTAssertEqual(calls, 0, "nothing is run for an app whose metadata cannot be read")
    // Metadata that is a list has no bundle identifier, so the signed identifier cannot match it.
    try PropertyListSerialization.data(fromPropertyList: ["unexpected"], format: .xml, options: 0).write(
      to: app.appendingPathComponent("Contents/Info.plist"))
    XCTAssertThrowsError(try TopologySigning.verify(app: app, run: run, now: now, release: false)) {
      XCTAssertEqual($0 as? TopologySigningError, .teamOrBundleMismatch)
    }
  }

  func testRejectsApplicationIdentifiersThatAreBothMissingOrEmpty() {
    for value in [nil, ""] as [String?] {
      var fixture = fixtures()
      fixture.entitlements["com.apple.application-identifier"] = value
      settingProfileEntitlement(&fixture, "com.apple.application-identifier", value)
      assertRejected(fixture, .applicationIdentifiersDiffer, "\(value ?? "missing")")
    }
  }

  func testRejectsConstructedEmptyTeamWithMatchingIdentifiers() {
    // A malformed shape that otherwise satisfies the identity comparisons.
    var fixture = fixtures()
    fixture.entitlements["com.apple.developer.team-identifier"] = ""
    fixture.entitlements["com.apple.application-identifier"] = ".example.fixture"
    settingProfileEntitlement(&fixture, "com.apple.application-identifier", ".example.fixture")
    fixture.profile["TeamIdentifier"] = [""]
    assertRejected(fixture, .teamOrBundleMismatch)
  }

  func testErrorsDescribeWhatFailed() {
    XCTAssertEqual(
      [
        TopologySigningError.capabilityNotAuthorized, .applicationIdentifiersDiffer, .teamOrBundleMismatch, .profileExpired,
        .profileNotForRelease,
      ].map(\.description),
      [
        "Topology observation must be authorized by both signature and profile", "Signature and profile application identifiers differ",
        "Signing team or bundle identifier does not match profile", "Provisioning profile has expired or has no expiration",
        "Provisioning profile is not a Developer ID profile",
      ])
  }

  /// A development profile lists the Macs it runs on and has no such key; only a release asks for it.
  func testReleaseRequiresAProfileThatProvisionsAllDevices() throws {
    var fixture = fixtures()
    let verify = { (fixture: Fixture, release: Bool) in
      try TopologySigning.verify(
        metadata: fixture.metadata, entitlements: fixture.entitlements, profile: fixture.profile, now: self.now, release: release)
    }
    try verify(fixture, false)
    for value in [nil, false, 1, "true"] as [Any?] {
      fixture.profile["ProvisionsAllDevices"] = value
      XCTAssertThrowsError(try verify(fixture, true), "\(String(describing: value))") {
        XCTAssertEqual($0 as? TopologySigningError, .profileNotForRelease)
      }
      try verify(fixture, false)
    }
    fixture.profile["ProvisionsAllDevices"] = true
    try verify(fixture, true)
    // Every check a development build passes still applies to a release.
    fixture.profile["ExpirationDate"] = earlier
    XCTAssertThrowsError(try verify(fixture, true)) { XCTAssertEqual($0 as? TopologySigningError, .profileExpired) }
  }

  func testAppVerificationReadsInjectedPropertyListsInOrder() throws {
    for valid in [true, false] {
      var fixture = fixtures()
      if !valid { settingProfileEntitlement(&fixture, TopologySigning.capability, false) }
      let directory = try ScriptFixture.makeTemporaryDirectory(prefix: "TopologySigning")
      defer { try? FileManager.default.removeItem(at: directory) }
      let app = directory.appendingPathComponent("Fixture.app")
      try ScriptFixture.makeDirectory(app.appendingPathComponent("Contents"))
      try serialize(fixture.metadata).write(to: app.appendingPathComponent("Contents/Info.plist"))
      let outputs = [try serialize(fixture.entitlements), try serialize(fixture.profile)]
      var calls: [[String]] = []
      let run: (_ command: [String]) throws -> Data = { arguments in
        calls.append(arguments)
        return outputs[calls.count - 1]
      }
      if valid {
        try TopologySigning.verify(app: app, run: run, now: now, release: false)
      } else {
        XCTAssertThrowsError(try TopologySigning.verify(app: app, run: run, now: now, release: false)) {
          XCTAssertEqual($0 as? TopologySigningError, .capabilityNotAuthorized)
        }
      }
      XCTAssertEqual(
        calls,
        [
          ["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", app.path],
          ["/usr/bin/security", "cms", "-D", "-i", app.appendingPathComponent("Contents/embedded.provisionprofile").path],
        ])
    }
  }

  private func serialize(_ value: [String: Any]) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
  }

  private func roundTrip(_ value: [String: Any]) throws -> [String: Any] {
    try XCTUnwrap(PropertyListSerialization.propertyList(from: serialize(value), format: nil) as? [String: Any])
  }
}
