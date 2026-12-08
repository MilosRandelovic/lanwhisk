import Foundation
import LanWhiskSystem
import LanWhiskTooling
import XCTest

final class ToolCommandTests: XCTestCase {
  private static let beforeExpiry = Date(timeIntervalSince1970: 1_767_225_600)
  private static let expiry = beforeExpiry.addingTimeInterval(86_400)
  private static let afterExpiry = expiry.addingTimeInterval(86_400)
  private let now = ToolCommandTests.beforeExpiry
  private let registryBody = "Assignment,Organization Name\n"
  private static let prefixesByFilename = ["oui": "001122", "mam": "0011223", "oui36": "001122334"]

  private struct Outcome {
    var status: Int32
    var output: [String] = []
    var errors: [String] = []
    var commands: [[String]] = []
    var downloads: [String] = []
  }

  private func run(
    _ arguments: [String], now: Date? = nil,
    command: @escaping (_ command: [String]) throws -> CommandResult = { _ in CommandResult(status: 0, output: Data()) },
    download: @escaping (_ url: URL) throws -> DownloadResult = { _ in DownloadResult(status: 500, body: Data()) }
  ) async -> Outcome {
    var outcome = Outcome(status: -1)
    outcome.status = await ToolCommand.run(
      arguments: arguments,
      runCommand: {
        outcome.commands.append($0)
        return try command($0)
      },
      download: {
        outcome.downloads.append($0.absoluteString)
        return try download($0)
      }, now: now ?? self.now, output: { outcome.output.append($0) }, errorOutput: { outcome.errors.append($0) })
    return outcome
  }

  private func registry(_ url: URL) -> DownloadResult {
    let prefix = Self.prefixesByFilename[url.deletingPathExtension().lastPathComponent] ?? ""
    return DownloadResult(status: 200, body: Data((registryBody + prefix + ",Vendor\n").utf8))
  }

  private func signedApp(provisionsAllDevices: Bool = false) throws -> (directory: URL, app: URL, outputs: [String: Data]) {
    let directory = try ScriptFixture.makeTemporaryDirectory(prefix: "ToolCommand")
    let app = directory.appendingPathComponent("Fixture.app")
    try ScriptFixture.makeDirectory(app.appendingPathComponent("Contents"))
    let entitlements: [String: Any] = [
      TopologySigning.capability: true, "com.apple.application-identifier": "TEAM.example.fixture",
      "com.apple.developer.team-identifier": "TEAM",
    ]
    var profile: [String: Any] = ["Entitlements": entitlements, "TeamIdentifier": ["TEAM"], "ExpirationDate": Self.expiry]
    if provisionsAllDevices { profile["ProvisionsAllDevices"] = true }
    func serialize(_ value: [String: Any]) throws -> Data {
      try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
    }
    try serialize(["CFBundleIdentifier": "example.fixture"]).write(to: app.appendingPathComponent("Contents/Info.plist"))
    return (directory, app, ["/usr/bin/codesign": try serialize(entitlements), "/usr/bin/security": try serialize(profile)])
  }

  func testAnythingButAKnownCommandWithItsArgumentsIsAUsageError() async {
    for arguments in [
      [], ["unknown"], ["verify-signing"], ["verify-signing", "a", "b"], ["verify-release"], ["verify-release", "a", "b"],
      ["update-vendors", "a", "b"],
    ] {
      let outcome = await run(arguments)
      XCTAssertEqual(outcome.status, 2, "\(arguments)")
      XCTAssertEqual(
        outcome.errors, ["usage: lanwhisk-tool update-vendors [DESTINATION] | verify-signing APP | verify-release APP"], "\(arguments)")
      XCTAssertEqual(outcome.output, [])
      XCTAssertEqual(outcome.commands, [])
      XCTAssertEqual(outcome.downloads, [])
    }
  }

  func testVerifySigningReadsTheAppThroughTheGivenCommandsAndClock() async throws {
    let fixture = try signedApp()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let command: (_ command: [String]) throws -> CommandResult = { CommandResult(status: 0, output: fixture.outputs[$0[0]] ?? Data()) }
    let verified = await run(["verify-signing", fixture.app.path], command: command)
    XCTAssertEqual(verified.status, 0, "\(verified.errors)")
    XCTAssertEqual(verified.output, ["Topology entitlement and provisioning profile verified"])
    XCTAssertEqual(verified.errors, [])
    XCTAssertEqual(verified.commands.map { $0[0] }, ["/usr/bin/codesign", "/usr/bin/security"])
    let expired = await run(["verify-signing", fixture.app.path], now: Self.afterExpiry, command: command)
    XCTAssertEqual(expired.status, 1)
    XCTAssertEqual(expired.errors, ["error: Provisioning profile has expired or has no expiration"])
    XCTAssertEqual(expired.output, [])
  }

  /// The same app passes as a development build under either profile and as a release only under a Developer ID one.
  func testVerifyReleaseAlsoRequiresADeveloperIDProfile() async throws {
    for provisionsAllDevices in [false, true] {
      let fixture = try signedApp(provisionsAllDevices: provisionsAllDevices)
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let command: (_ command: [String]) throws -> CommandResult = { CommandResult(status: 0, output: fixture.outputs[$0[0]] ?? Data()) }
      let development = await run(["verify-signing", fixture.app.path], command: command)
      XCTAssertEqual(development.status, 0, "\(development.errors)")
      XCTAssertEqual(development.output, ["Topology entitlement and provisioning profile verified"])
      let release = await run(["verify-release", fixture.app.path], command: command)
      XCTAssertEqual(release.commands.map { $0[0] }, ["/usr/bin/codesign", "/usr/bin/security"])
      if provisionsAllDevices {
        XCTAssertEqual(release.status, 0, "\(release.errors)")
        XCTAssertEqual(release.output, ["Topology entitlement and Developer ID provisioning profile verified"])
        XCTAssertEqual(release.errors, [])
      } else {
        XCTAssertEqual(release.status, 1)
        XCTAssertEqual(release.errors, ["error: Provisioning profile is not a Developer ID profile"])
        XCTAssertEqual(release.output, [])
      }
    }
  }

  /// The launcher passes this bound to the runner for `codesign` and `security`; a copy of its value is held here.
  func testCommandTimeoutIsOneMinute() { XCTAssertEqual(ToolCommand.commandTimeout, .seconds(60)) }

  /// The launcher passes these to the download session and request; copies of their values are held here. Only review
  /// holds that the launcher passes each to the right place.
  func testDownloadTimeoutsAndUserAgent() {
    XCTAssertEqual(ToolCommand.userAgent, "LanWhisk vendor database updater")
    XCTAssertEqual(ToolCommand.downloadRequestTimeout, 45)
    XCTAssertEqual(ToolCommand.downloadResourceTimeout, 120)
  }

  func testVerifySigningRejectsOutputFromACommandThatFailed() async throws {
    let fixture = try signedApp()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    // The output is the valid one, so only the exit status can be what rejects it.
    for (errorOutput, message) in [
      ("  no signature\n", "error: codesign exited with status 3: no signature"), ("", "error: codesign exited with status 3"),
    ] {
      let outcome = await run(
        ["verify-signing", fixture.app.path],
        command: {
          CommandResult(
            status: $0[0] == "/usr/bin/codesign" ? 3 : 0, output: fixture.outputs[$0[0]] ?? Data(), errorOutput: Data(errorOutput.utf8))
        })
      XCTAssertEqual(outcome.status, 1)
      XCTAssertEqual(outcome.errors, [message])
      XCTAssertEqual(outcome.output, [])
      XCTAssertEqual(outcome.commands.map { $0[0] }, ["/usr/bin/codesign"])
    }
  }

  func testVerifySigningNamesTheMissingCapabilityForAnAppSignedWithoutEntitlements() async throws {
    let fixture = try signedApp()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let outcome = await run(
      ["verify-signing", fixture.app.path],
      command: { CommandResult(status: 0, output: $0[0] == "/usr/bin/codesign" ? Data() : fixture.outputs[$0[0]] ?? Data()) })
    XCTAssertEqual(outcome.status, 1)
    XCTAssertEqual(outcome.errors, ["error: Topology observation must be authorized by both signature and profile"])
  }

  func testVerifySigningReportsACommandThatCouldNotStart() async throws {
    let fixture = try signedApp()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let outcome = await run(["verify-signing", fixture.app.path], command: { _ in throw ToolError(description: "no such command") })
    XCTAssertEqual(outcome.status, 1)
    XCTAssertEqual(outcome.errors, ["error: no such command"])
  }

  /// The runner's errors carry their text as a localized description, which is what must be printed.
  func testVerifySigningReportsALocalizedErrorByItsDescription() async throws {
    let fixture = try signedApp()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let outcome = await run(["verify-signing", fixture.app.path], command: { _ in throw CommandError.timedOut("codesign") })
    XCTAssertEqual(outcome.status, 1)
    XCTAssertEqual(outcome.errors, ["error: codesign timed out."])
  }

  /// A Foundation error, here an app with no Info.plist, is reported in its own words and not as an error dump.
  func testVerifySigningReportsAnUnreadableAppInFoundationsWords() async throws {
    let directory = try ScriptFixture.makeTemporaryDirectory(prefix: "ToolCommand")
    defer { try? FileManager.default.removeItem(at: directory) }
    let outcome = await run(["verify-signing", directory.path])
    XCTAssertEqual(outcome.status, 1)
    XCTAssertEqual(outcome.errors.count, 1)
    // Foundation words the error in the test process's language, so the expected text is produced the same way here.
    XCTAssertThrowsError(try Data(contentsOf: directory.appendingPathComponent("Contents/Info.plist"))) {
      XCTAssertEqual(outcome.errors, ["error: \($0.localizedDescription)"])
    }
    XCTAssertFalse(outcome.errors.joined().contains("Error Domain"), outcome.errors.joined())
    XCTAssertEqual(outcome.commands, [])
  }

  func testUpdateVendorsDownloadsEveryRegistryAndWritesTheNamedDestination() async throws {
    let directory = try ScriptFixture.makeTemporaryDirectory(prefix: "ToolCommand")
    defer { try? FileManager.default.removeItem(at: directory) }
    let destination = directory.appendingPathComponent("vendors.json")
    try Data("previous destination".utf8).write(to: destination)
    let outcome = await run(["update-vendors", destination.path], download: registry)
    XCTAssertEqual(outcome.status, 0, "\(outcome.errors)")
    XCTAssertEqual(outcome.output, ["Updated bundled IEEE MA-L, MA-M and MA-S vendor registries"])
    XCTAssertEqual(
      outcome.downloads,
      [
        "https://standards-oui.ieee.org/oui/oui.csv", "https://standards-oui.ieee.org/oui28/mam.csv",
        "https://standards-oui.ieee.org/oui36/oui36.csv",
      ])
    XCTAssertEqual(
      try String(contentsOf: destination, encoding: .utf8),
      "{\n  \"001122\": \"Vendor\",\n  \"0011223\": \"Vendor\",\n  \"001122334\": \"Vendor\"\n}\n")
  }

  /// Under `--parallel`, which `make test` and `make coverage` pass, each test runs in its own process, so changing the
  /// working directory here reaches no other test; in a shared process the `defer` puts it back.
  func testUpdateVendorsWithoutADestinationWritesTheBundledFileUnderTheWorkingDirectory() async throws {
    let directory = try ScriptFixture.makeTemporaryDirectory(prefix: "ToolCommand")
    let previous = FileManager.default.currentDirectoryPath
    defer {
      FileManager.default.changeCurrentDirectoryPath(previous)
      try? FileManager.default.removeItem(at: directory)
    }
    let bundled = directory.appendingPathComponent("Sources/LanWhiskCore/Resources/vendors.json")
    try ScriptFixture.makeDirectory(bundled.deletingLastPathComponent())
    XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath(directory.path))
    let outcome = await run(["update-vendors"], download: registry)
    XCTAssertEqual(outcome.status, 0, "\(outcome.errors)")
    XCTAssertTrue(try String(contentsOf: bundled, encoding: .utf8).hasPrefix("{\n  \"001122\": \"Vendor\","))
    // The default path is the repository's real bundled file, so a mistyped default fails here.
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: ScriptFixture.repository.appendingPathComponent(ToolCommand.defaultDestination).path))
  }

  func testUpdateVendorsRefusesAnIncompleteOversizedOrUndecodableDownload() async throws {
    XCTAssertEqual(ToolCommand.downloadLimit, 33_554_432)
    let oversized = Data(count: ToolCommand.downloadLimit + 1)
    let atLimit = Data(count: ToolCommand.downloadLimit)
    let cases: [(String, DownloadResult, String)] = [
      (
        "not found", DownloadResult(status: 404, body: Data((registryBody + "001122,Vendor\n").utf8)),
        "error: Could not download https://standards-oui.ieee.org/oui/oui.csv"
      ),
      ("oversized", DownloadResult(status: 200, body: oversized), "error: Could not download https://standards-oui.ieee.org/oui/oui.csv"),
      (
        "not UTF-8", DownloadResult(status: 200, body: Data([0x41, 0xFF, 0x42])),
        "error: Could not download https://standards-oui.ieee.org/oui/oui.csv"
      ),
      // A body exactly at the bound is read; it then fails as a registry, not as a download.
      ("at the bound", DownloadResult(status: 200, body: atLimit), "error: Empty registry: oui"),
    ]
    for (name, result, message) in cases {
      let directory = try ScriptFixture.makeTemporaryDirectory(prefix: "ToolCommand")
      defer { try? FileManager.default.removeItem(at: directory) }
      let destination = directory.appendingPathComponent("vendors.json")
      try Data("previous destination".utf8).write(to: destination)
      let outcome = await run(
        ["update-vendors", destination.path], download: { $0.lastPathComponent == "oui.csv" ? result : self.registry($0) })
      XCTAssertEqual(outcome.status, 1, name)
      XCTAssertEqual(outcome.errors, [message], name)
      XCTAssertEqual(outcome.output, [], name)
      XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "previous destination", name)
    }
  }

  /// How a body over the bound or a network failure arrives from the launcher's client: the download throws.
  func testUpdateVendorsLeavesTheDestinationWhenADownloadThrows() async throws {
    struct Failure: LocalizedError { var errorDescription: String? { "download failed" } }
    let directory = try ScriptFixture.makeTemporaryDirectory(prefix: "ToolCommand")
    defer { try? FileManager.default.removeItem(at: directory) }
    let destination = directory.appendingPathComponent("vendors.json")
    try Data("previous destination".utf8).write(to: destination)
    let outcome = await run(
      ["update-vendors", destination.path],
      download: {
        guard $0.lastPathComponent == "oui36.csv" else { return self.registry($0) }
        throw Failure()
      })
    XCTAssertEqual(outcome.status, 1)
    XCTAssertEqual(outcome.errors, ["error: download failed"])
    XCTAssertEqual(outcome.output, [])
    XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "previous destination")
  }
}
