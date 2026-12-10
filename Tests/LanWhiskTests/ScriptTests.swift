import Foundation
import XCTest

/// `scripts/coverage.sh` run as a copy against stand-ins for `swift` and `xcrun`, because the real script runs the whole
/// suite, this test included.
final class CoverageRunTests: XCTestCase {
  private static func report(percent: Int) -> String {
    let metrics = ["lines", "functions", "regions"].map { #""\#($0)": {"percent": \#(percent), "covered": \#(percent), "count": 100}"# }
    return #"{"data": [{"totals": {"# + metrics.joined(separator: ", ") + "}}]}"
  }

  /// Runs a copy of the script against stand-ins for `swift` and `xcrun` and returns the test binaries `xcrun` was handed.
  /// The stand-in `swift` builds and tests nothing; it only answers where the coverage report would be.
  private func runCoverage(bundles: [String], profile: Bool = true, percent: Int = 95) throws -> (
    result: ScriptResult, root: URL, binaries: [String]
  ) {
    let root = try ScriptFixture.makeTemporaryDirectory(prefix: "CoverageRun")
    defer { try? FileManager.default.removeItem(at: root) }
    let scripts = root.appendingPathComponent("scripts")
    let commands = root.appendingPathComponent("bin")
    let coverage = root.appendingPathComponent("build/codecov")
    for directory in [scripts, commands, coverage] { try ScriptFixture.makeDirectory(directory) }
    for name in ["coverage.sh", "check-coverage.sh"] {
      try FileManager.default.copyItem(at: ScriptFixture.script(name), to: scripts.appendingPathComponent(name))
    }
    try ScriptFixture.writeExecutable(
      "#!/bin/bash\nif [[ \"$*\" == \"test --show-codecov-path\" ]]; then echo \"$FIXTURE_ROOT/build/codecov/LanWhisk.json\"; fi\n",
      to: commands.appendingPathComponent("swift"))
    try ScriptFixture.writeExecutable(
      "#!/bin/bash\necho \"$3\" >> \"$FIXTURE_ROOT/binaries.log\"\necho '\(Self.report(percent: percent))'\n",
      to: commands.appendingPathComponent("xcrun"))
    if profile { try Data().write(to: coverage.appendingPathComponent("default.profdata")) }
    for bundle in bundles {
      let directory = root.appendingPathComponent("build/\(bundle).xctest/Contents/MacOS")
      try ScriptFixture.makeDirectory(directory)
      try Data().write(to: directory.appendingPathComponent(bundle))
    }
    let result = try ScriptFixture.bash(
      [scripts.appendingPathComponent("coverage.sh").path],
      environment: ["PATH": "\(commands.path):/usr/bin:/bin", "FIXTURE_ROOT": root.path, "TMPDIR": root.path])
    let log = (try? String(contentsOf: root.appendingPathComponent("binaries.log"), encoding: .utf8)) ?? ""
    return (result, root, log.split(separator: "\n").map(String.init))
  }

  func testCoverageRunMeasuresTheTestBundleTheBuildSystemProduced() throws {
    for bundle in ["LanWhiskTests", "LanWhiskPackageTests"] {
      let run = try runCoverage(bundles: [bundle])
      XCTAssertEqual(run.result.status, 0, run.result.standardError)
      let binary = run.root.appendingPathComponent("build/\(bundle).xctest/Contents/MacOS/\(bundle)").path
      XCTAssertEqual(run.binaries, [binary, binary], bundle)
      XCTAssertEqual(
        run.result.standardOutput.split(separator: "\n").map { $0.prefix { $0 != ":" } },
        ["Core, system and application model", "Maintenance tooling"])
    }
  }

  /// Constructed: each build system has its own build directory, so both bundles are never there together. The bundle
  /// named after the test target is the one preferred.
  func testCoverageRunPrefersTheTestTargetBundleWhenBothExist() throws {
    let run = try runCoverage(bundles: ["LanWhiskTests", "LanWhiskPackageTests"])
    XCTAssertEqual(run.result.status, 0, run.result.standardError)
    let binary = run.root.appendingPathComponent("build/LanWhiskTests.xctest/Contents/MacOS/LanWhiskTests").path
    XCTAssertEqual(run.binaries, [binary, binary])
  }

  func testCoverageRunFailsAtTheFirstAreaBelowItsFloor() throws {
    let run = try runCoverage(bundles: ["LanWhiskTests"], percent: 89)
    XCTAssertEqual(run.result.status, 1)
    XCTAssertEqual(
      run.result.standardError.split(separator: "\n").map(String.init),
      ["lines", "functions", "regions"].map { "error: Core, system and application model \($0) coverage 89.00% is below 90%" })
    XCTAssertFalse(run.result.standardOutput.contains("Maintenance tooling"), run.result.standardOutput)
  }

  func testCoverageRunStopsBeforeMeasuringWhenAnInputIsMissing() throws {
    let withoutBundle = try runCoverage(bundles: [])
    XCTAssertEqual(withoutBundle.result.status, 1)
    XCTAssertEqual(
      withoutBundle.result.standardError,
      "error: coverage input is missing: \(withoutBundle.root.path)/build/LanWhiskTests.xctest/Contents/MacOS/LanWhiskTests\n")
    XCTAssertEqual(withoutBundle.binaries, [])
    let withoutProfile = try runCoverage(bundles: ["LanWhiskTests"], profile: false)
    XCTAssertEqual(withoutProfile.result.status, 1)
    XCTAssertEqual(
      withoutProfile.result.standardError, "error: coverage input is missing: \(withoutProfile.root.path)/build/codecov/default.profdata\n")
    XCTAssertEqual(withoutProfile.binaries, [])
  }

}

final class AppMetadataTests: XCTestCase {
  private func metadata() throws -> [String: Any] {
    let data = try Data(contentsOf: ScriptFixture.repository.appendingPathComponent("Resources/Info.plist"))
    return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
  }

  /// Saved names and settings live under the bundle identifier, so changing it loses them.
  func testBundleIdentifierPreservesPreferenceIdentity() throws {
    XCTAssertEqual(try metadata()["CFBundleIdentifier"] as? String, "com.milosrandelovic.lanwhisk")
    // The provisioned build signs under the specification's identifier while its bundle keeps Info.plist's, so both must agree.
    let specification = try ScriptFixture.activeLines(ScriptFixture.repository.appendingPathComponent("project.yml"))
    XCTAssertEqual(
      specification.filter { $0.contains("PRODUCT_BUNDLE_IDENTIFIER") }, ["        PRODUCT_BUNDLE_IDENTIFIER: com.milosrandelovic.lanwhisk"]
    )
  }

  /// The oldest macOS the app runs on is stated to SwiftPM, to the linker of the ad-hoc build, to Xcode and to Launch
  /// Services, and all of them must agree.
  func testDeploymentTargetIsTheSameWhereverItIsStated() throws {
    XCTAssertEqual(try metadata()["LSMinimumSystemVersion"] as? String, "14.0")
    let lines = { (path: String, marker: String) in
      try ScriptFixture.activeLines(ScriptFixture.repository.appendingPathComponent(path)).filter { $0.contains(marker) }
    }
    XCTAssertEqual(try lines("scripts/common.sh", "MIN_MACOS="), [#"MIN_MACOS="14.0""#])
    XCTAssertEqual(try lines("project.yml", "macOS:"), [#"    macOS: "14.0""#])
    XCTAssertEqual(try lines("Package.swift", "platforms:"), [#"  name: "LanWhisk", platforms: [.macOS(.v14)],"#])
  }

  func testCommittedInfoPlistCarriesVersionPlaceholders() throws {
    let metadata = try metadata()
    XCTAssertEqual(metadata["CFBundleShortVersionString"] as? String, "$(MARKETING_VERSION)")
    XCTAssertEqual(metadata["CFBundleVersion"] as? String, "$(CURRENT_PROJECT_VERSION)")
  }

  /// The ad-hoc build has no Xcode to resolve the placeholders, so its bundle must get the version written in.
  func testAdHocBundleGetsTheVersionWrittenIntoItsInfoPlist() throws {
    let directory = try ScriptFixture.makeTemporaryDirectory(prefix: "AppMetadata")
    defer { try? FileManager.default.removeItem(at: directory) }
    let written = directory.appendingPathComponent("Info.plist")
    let result = try ScriptFixture.bash([
      "-c", #"set -euo pipefail; source "$1"; SHORT_VERSION=9.8.7; BUILD_VERSION=42; write_info_plist "$2" "$3""#, "bash",
      ScriptFixture.script("common.sh").path, ScriptFixture.repository.appendingPathComponent("Resources/Info.plist").path, written.path,
    ])
    XCTAssertEqual(result.status, 0, result.standardError)
    let bundled = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: written), format: nil) as? [String: Any])
    XCTAssertEqual(bundled["CFBundleShortVersionString"] as? String, "9.8.7")
    XCTAssertEqual(bundled["CFBundleVersion"] as? String, "42")
    XCTAssertEqual(bundled["CFBundleIdentifier"] as? String, "com.milosrandelovic.lanwhisk")
    XCTAssertEqual(
      try ScriptFixture.activeLines(ScriptFixture.script("common.sh")).filter { $0.contains("write_info_plist ") },
      [#"  write_info_plist "$root/Resources/Info.plist" "$contents/Info.plist""#])
  }
}

/// Offline caller fixtures for the provisioned build script; the command stand-ins never sign or contact Apple.
final class SignedAppBuildScriptTests: XCTestCase {
  private static let resourceNames = ["vendors.json", "recog-mdns.xml", "Recog-LICENSE.txt", "Recog-SOURCE.txt"]

  private static let standIn = #"""
    #!/bin/bash
    name="$(/usr/bin/basename "$0")"
    {
      printf '%s' "$name"
      for argument in "$@"; do printf '\t%s' "$argument"; done
      printf '\n'
    } >> "$FIXTURE_LOG"
    case "$name" in
      codesign)
        if [ "$FIXTURE_FAILURE" = signature ]; then exit 1; fi ;;
      swift)
        if [ "${1:-}" = run ] && [ "$FIXTURE_FAILURE" = profile ]; then exit 1; fi ;;
      ditto)
        /bin/cp -R "$1" "$2"
        if [ "$FIXTURE_FAILURE" = copy ]; then exit 1; fi ;;
      mv)
        source_name="$(/usr/bin/basename "$1")"
        destination_name="$(/usr/bin/basename "$2")"
        if [ "$destination_name" = previous.app ] && [ "$FIXTURE_FAILURE" = backup ]; then exit 1; fi
        if [ "$source_name" = candidate.app ] && { [ "$FIXTURE_FAILURE" = install ] || [ "$FIXTURE_FAILURE" = restore ]; }; then exit 1; fi
        if [ "$source_name" = previous.app ] && [ "$FIXTURE_FAILURE" = restore ]; then exit 1; fi
        /bin/mv "$1" "$2" ;;
      rm)
        /bin/rm -rf "$2" ;;
    esac
    exit 0

    """#

  private func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

  /// Runs the script with one step made to fail. `failure` names the step: `signature` is `codesign --verify`,
  /// `profile` is the whole `lanwhisk-tool verify-signing` step, `copy` is the `ditto` into staging, `backup` is moving
  /// the previous product aside, `install` is moving the candidate into place, `restore` is that and the move back,
  /// `icon` or a resource name leaves that file out of the product, and an empty string fails nothing.
  private func runFixture(_ failure: String = "", existing: Bool = true, team: String? = "FIXTURETEAM") throws {
    let files = FileManager.default
    let root = try ScriptFixture.makeTemporaryDirectory(prefix: "signed app fixture")
    defer { try? files.removeItem(at: root) }
    let scripts = root.appendingPathComponent("scripts")
    try ScriptFixture.makeDirectory(scripts)
    let script = scripts.appendingPathComponent("build-signed-app.sh")
    try files.copyItem(at: ScriptFixture.script("build-signed-app.sh"), to: script)
    let common =
      try String(contentsOf: ScriptFixture.script("common.sh"), encoding: .utf8) + "\nSHORT_VERSION=\"9.8.7\"\nBUILD_VERSION=\"42\"\n"
    try Data(common.utf8).write(to: scripts.appendingPathComponent("common.sh"))
    let commands = root.appendingPathComponent("bin")
    try ScriptFixture.makeDirectory(commands)
    let log = root.appendingPathComponent("commands.log")
    let product = root.appendingPathComponent(".build/signed/Build/Products/Release/LanWhisk.app")
    try ScriptFixture.makeDirectory(product.appendingPathComponent("Contents/Resources"))
    if failure != "icon" { try Data("fixture icon".utf8).write(to: product.appendingPathComponent("Contents/Resources/AppIcon.icns")) }
    let resources = product.appendingPathComponent("Contents/Resources/LanWhisk_LanWhiskCore.bundle/Contents/Resources")
    try ScriptFixture.makeDirectory(resources)
    for name in Self.resourceNames where failure != name {
      try Data("fixture \(name)".utf8).write(to: resources.appendingPathComponent(name))
    }
    try Data("copied".utf8).write(to: product.appendingPathComponent("Contents/replacement"))
    let installed = root.appendingPathComponent("LanWhisk.app")
    if existing {
      try ScriptFixture.makeDirectory(installed.appendingPathComponent("Contents"))
      try Data("keep".utf8).write(to: installed.appendingPathComponent("Contents/prior"))
    }
    for name in ["swift", "xcodegen", "xcodebuild", "codesign", "ditto", "mv", "rm"] {
      try ScriptFixture.writeExecutable(Self.standIn, to: commands.appendingPathComponent(name))
    }
    var environment = ["PATH": commands.path + ":/usr/bin:/bin", "FIXTURE_FAILURE": failure, "FIXTURE_LOG": log.path]
    if let team { environment["DEVELOPMENT_TEAM"] = team }
    let result = try ScriptFixture.bash([script.path], environment: environment)
    let diagnostics = result.standardOutput + result.standardError

    guard let team, !team.isEmpty else {
      XCTAssertNotEqual(result.status, 0, diagnostics)
      XCTAssertTrue(result.standardError.contains("Set DEVELOPMENT_TEAM"), diagnostics)
      XCTAssertFalse(files.fileExists(atPath: log.path))
      XCTAssertEqual(text(installed.appendingPathComponent("Contents/prior")), "keep")
      return
    }

    let calls = (text(log) ?? "").split(separator: "\n").map {
      $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
    }
    let opening = [
      ["swift", "scripts/make-icon.swift"], ["xcodegen", "generate", "--spec", "project.yml"],
      [
        "xcodebuild", "-project", "LanWhisk.xcodeproj", "-scheme", "LanWhiskDesktop", "-configuration", "Release", "-derivedDataPath",
        ".build/signed", "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration", "DEVELOPMENT_TEAM=\(team)",
        "MARKETING_VERSION=9.8.7", "CURRENT_PROJECT_VERSION=42", "clean", "build",
      ],
    ]
    guard calls.count > 3, calls[3].count == 3 else { return XCTFail("The script stopped before copying the product: \(diagnostics)") }
    XCTAssertEqual(Array(calls.prefix(3)), opening)
    let candidate = URL(fileURLWithPath: calls[3][2])
    let staging = candidate.deletingLastPathComponent()
    XCTAssertEqual(staging.deletingLastPathComponent().path, root.path)
    XCTAssertNotNil(staging.lastPathComponent.range(of: #"^\.lanwhisk-build\.[A-Za-z0-9]{6}$"#, options: .regularExpression))
    XCTAssertEqual(candidate.lastPathComponent, "candidate.app")

    let stoppedBeforeChecks = ["copy", "icon"].contains(failure) || Self.resourceNames.contains(failure)
    var expected = opening + [["ditto", ".build/signed/Build/Products/Release/LanWhisk.app", candidate.path]]
    if !stoppedBeforeChecks {
      expected.append(["codesign", "--verify", "--deep", "--strict", candidate.path])
      if failure != "signature" { expected.append(["swift", "run", "-c", "release", "lanwhisk-tool", "verify-signing", candidate.path]) }
    }
    if !stoppedBeforeChecks, !["signature", "profile"].contains(failure) {
      let previous = staging.appendingPathComponent("previous.app").path
      if existing { expected.append(["mv", installed.path, previous]) }
      if failure != "backup" {
        expected.append(["mv", candidate.path, installed.path])
        if ["install", "restore"].contains(failure), existing { expected.append(["mv", previous, installed.path]) }
      }
    }
    if failure != "restore" { expected.append(["rm", "-rf", staging.path]) }
    XCTAssertEqual(calls, expected, diagnostics)

    if failure.isEmpty {
      XCTAssertEqual(result.status, 0, diagnostics)
      XCTAssertFalse(files.fileExists(atPath: installed.appendingPathComponent("Contents/prior").path))
      XCTAssertEqual(text(installed.appendingPathComponent("Contents/replacement")), "copied")
      XCTAssertEqual(text(installed.appendingPathComponent("Contents/Resources/AppIcon.icns")), "fixture icon")
    } else {
      XCTAssertNotEqual(result.status, 0, diagnostics)
      let preserved = failure == "restore" ? staging.appendingPathComponent("previous.app") : installed
      XCTAssertEqual(text(preserved.appendingPathComponent("Contents/prior")), existing ? "keep" : nil)
      XCTAssertFalse(files.fileExists(atPath: preserved.appendingPathComponent("Contents/replacement").path))
      if Self.resourceNames.contains(failure) {
        XCTAssertTrue(result.standardError.contains("Missing identification resource: \(failure)"), diagnostics)
      }
      if failure == "restore" {
        XCTAssertFalse(files.fileExists(atPath: installed.path))
        XCTAssertTrue(
          result.standardError.contains("Could not restore the previous build; it is retained at \(preserved.path)"), diagnostics)
      }
    }
    let leftovers = try files.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".lanwhisk-build.") }
    XCTAssertEqual(leftovers, failure == "restore" ? [staging.lastPathComponent] : [])
  }

  func testMissingTeamStopsBeforeAnyCommand() throws { try runFixture(team: nil) }
  func testEmptyTeamStopsBeforeAnyCommand() throws { try runFixture(team: "") }
  func testSignatureFailurePreservesWorkspaceProduct() throws { try runFixture("signature") }
  func testProfileFailurePreservesWorkspaceProduct() throws { try runFixture("profile") }
  func testMissingIconPreservesWorkspaceProduct() throws { try runFixture("icon") }
  func testMissingEachIdentificationResourcePreservesWorkspaceProduct() throws {
    for resource in Self.resourceNames { try runFixture(resource) }
  }
  func testCopyFailurePreservesWorkspaceProduct() throws { try runFixture("copy") }
  func testBackupRenameFailurePreservesWorkspaceProduct() throws { try runFixture("backup") }
  func testInstallRenameFailureRestoresWorkspaceProduct() throws { try runFixture("install") }
  /// With no previous product there is nothing to restore, so the failure cleans up without trying to.
  func testInstallRenameFailureWithoutPreviousProductRestoresNothing() throws { try runFixture("install", existing: false) }
  func testRestoreFailureRetainsPreviousProductAndReportsRecoveryPath() throws { try runFixture("restore") }
  func testVerifiedCandidateReplacesWorkspaceProduct() throws { try runFixture() }
  func testVerifiedCandidateInstallsWithoutPreviousProduct() throws { try runFixture(existing: false) }
}
