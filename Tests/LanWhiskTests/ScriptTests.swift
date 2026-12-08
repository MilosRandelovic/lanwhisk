import Foundation
import XCTest

final class CoverageGateTests: XCTestCase {
  /// The floors differ from each other on purpose, so a swapped argument fails a case.
  private func runGate(_ totals: String, floors: [String] = ["90", "80", "75"]) throws -> ScriptResult {
    let directory = try ScriptFixture.makeTemporaryDirectory(prefix: "CoverageGate")
    defer { try? FileManager.default.removeItem(at: directory) }
    let report = directory.appendingPathComponent("coverage.json")
    try Data("{\"data\": [{\"totals\": \(totals)}]}".utf8).write(to: report)
    return try ScriptFixture.bash([ScriptFixture.script("check-coverage.sh").path, "Test", report.path] + floors)
  }

  private func totals(_ percentages: [String: String]) -> String {
    let metrics = ["lines", "functions", "regions"].map { metric in
      "\"\(metric)\": {\"percent\": \(percentages[metric] ?? "0"), \"covered\": 7, \"count\": 100}"
    }
    return "{" + metrics.joined(separator: ", ") + "}"
  }

  func testEachBelowFloorMetricFailsIndependently() throws {
    for (metric, belowFloor) in [("lines", "89.99"), ("functions", "79.99"), ("regions", "74.99")] {
      var percentages = ["lines": "95.0", "functions": "85.0", "regions": "80.0"]
      percentages[metric] = belowFloor
      let result = try runGate(totals(percentages))
      XCTAssertEqual(result.status, 1, metric)
      XCTAssertEqual(
        result.standardError,
        "error: Test \(metric) coverage \(belowFloor)% is below \(["lines": 90, "functions": 80, "regions": 75][metric] ?? 0)%\n")
      XCTAssertTrue(result.standardOutput.hasPrefix("Test: lines "), result.standardOutput)
    }
  }

  func testEveryMetricBelowItsFloorIsReportedInOneRun() throws {
    let result = try runGate(totals(["lines": "95.0", "functions": "79.99", "regions": "74.99"]))
    XCTAssertEqual(result.status, 1)
    XCTAssertEqual(
      result.standardError, "error: Test functions coverage 79.99% is below 80%\nerror: Test regions coverage 74.99% is below 75%\n")
  }

  /// A value just below a floor is shown truncated, so it never prints as the floor it failed.
  func testValueJustBelowAFloorIsNotShownAsTheFloor() throws {
    let result = try runGate(totals(["lines": "89.996", "functions": "85.0", "regions": "80.0"]))
    XCTAssertEqual(result.status, 1)
    XCTAssertEqual(result.standardError, "error: Test lines coverage 89.99% is below 90%\n")
  }

  func testExactFloorPassesAndReportsEveryMeasurement() throws {
    let result = try runGate(totals(["lines": "90", "functions": "80", "regions": "75"]))
    XCTAssertEqual(result.status, 0, result.standardError)
    XCTAssertEqual(
      result.standardOutput,
      "Test: lines 90.00% (7/100, minimum 90%); functions 80.00% (7/100, minimum 80%); regions 75.00% (7/100, minimum 75%)\n")
    XCTAssertEqual(result.standardError, "")
  }

  func testWrongArgumentsReportUsage() throws {
    for arguments in [[], ["Test", "/nonexistent/coverage.json", "90", "80", "75", "70"]] {
      let result = try ScriptFixture.bash([ScriptFixture.script("check-coverage.sh").path] + arguments)
      XCTAssertEqual(result.status, 2, "\(arguments)")
      XCTAssertTrue(result.standardError.contains("usage:"), result.standardError)
    }
  }

  /// Without the check a floor of `abc` is read as zero, which every coverage passes.
  func testFloorThatIsNotANonNegativeDecimalNumberReportsUsage() throws {
    let belowEveryFloor = totals(["lines": "1", "functions": "1", "regions": "1"])
    for floors in [
      ["abc", "80", "75"], ["90", "abc", "75"], ["90", "80", "abc"], ["-1", "80", "75"], ["", "80", "75"], ["90.", "80", "75"],
    ] {
      let result = try runGate(belowEveryFloor, floors: floors)
      XCTAssertEqual(result.status, 2, "\(floors)")
      XCTAssertTrue(result.standardError.contains("usage: check-coverage.sh LABEL REPORT LINES FUNCTIONS REGIONS"), result.standardError)
      XCTAssertEqual(result.standardOutput, "", "\(floors)")
    }
  }

  func testDecimalFloorIsComparedAsANumber() throws {
    let atFloor = try runGate(totals(["lines": "90.5", "functions": "85.0", "regions": "80.0"]), floors: ["90.5", "80", "75"])
    XCTAssertEqual(atFloor.status, 0, atFloor.standardError)
    XCTAssertTrue(atFloor.standardOutput.hasPrefix("Test: lines 90.50% (7/100, minimum 90.5%); "), atFloor.standardOutput)
    let belowFloor = try runGate(totals(["lines": "90.49", "functions": "85.0", "regions": "80.0"]), floors: ["90.5", "80", "75"])
    XCTAssertEqual(belowFloor.status, 1)
    XCTAssertEqual(belowFloor.standardError, "error: Test lines coverage 90.49% is below 90.5%\n")
    // A comparison of the text instead of the numbers gives the opposite answer in both of these.
    let belowLongerFloor = try runGate(totals(["lines": "96.0", "functions": "85.0", "regions": "80.0"]), floors: ["100", "80", "75"])
    XCTAssertEqual(belowLongerFloor.status, 1)
    XCTAssertEqual(belowLongerFloor.standardError, "error: Test lines coverage 96.00% is below 100%\n")
    let aboveShorterFloor = try runGate(totals(["lines": "10.0", "functions": "85.0", "regions": "80.0"]), floors: ["9.5", "80", "75"])
    XCTAssertEqual(aboveShorterFloor.status, 0, aboveShorterFloor.standardError)
  }

  func testUnreadableReportFails() throws {
    let result = try ScriptFixture.bash([
      ScriptFixture.script("check-coverage.sh").path, "Test", "/nonexistent/coverage.json", "90", "80", "75",
    ])
    XCTAssertEqual(result.status, 1)
    XCTAssertFalse(result.standardOutput.contains("Test:"), result.standardOutput)
  }

  /// The shape a changed report format would produce: a readable file without one of the three totals.
  func testReportWithoutAMetricFails() throws {
    let result = try runGate(
      #"{"lines": {"percent": 95, "covered": 7, "count": 100}, "functions": {"percent": 95, "covered": 7, "count": 100}}"#)
    XCTAssertEqual(result.status, 1)
    XCTAssertFalse(result.standardOutput.contains("Test:"), result.standardOutput)
  }
}

/// `scripts/coverage.sh` is where the gate is called: its flags, areas and floors are held here because nothing else reads them.
final class CoverageWiringTests: XCTestCase {
  private static let testFlags = "--parallel --explicit-target-dependency-import-check error"

  /// The whole script, without its comments: a line added around the two checks (an early exit, a condition) changes
  /// what the gate does as surely as a changed floor, so every line is held.
  func testCoverageRunMeasuresBothAreasAgainstTheFloors() throws {
    let expected = #"""
      set -euo pipefail

      script_directory="$(cd "$(dirname "$0")" && pwd)"
      repository_root="$(dirname "$script_directory")"
      cd "$repository_root"

      swift test --parallel --enable-code-coverage --explicit-target-dependency-import-check error

      coverage_json="$(swift test --show-codecov-path)"
      coverage_directory="$(dirname "$coverage_json")"
      build_directory="$(dirname "$coverage_directory")"
      profile="$coverage_directory/default.profdata"
      test_binary="$build_directory/LanWhiskTests.xctest/Contents/MacOS/LanWhiskTests"
      package_test_binary="$build_directory/LanWhiskPackageTests.xctest/Contents/MacOS/LanWhiskPackageTests"
      if [[ ! -e "$test_binary" && -e "$package_test_binary" ]]; then
        test_binary="$package_test_binary"
      fi

      for required_file in "$profile" "$test_binary"; do
        if [[ ! -e "$required_file" ]]; then
          echo "error: coverage input is missing: $required_file" >&2
          exit 1
        fi
      done

      coverage_temporary_directory="$(mktemp -d "${TMPDIR:-/tmp}/lanwhisk-coverage.XXXXXX")"
      trap 'rm -rf "$coverage_temporary_directory"' EXIT

      library_report="$coverage_temporary_directory/library.json"
      tooling_report="$coverage_temporary_directory/tooling.json"

      xcrun llvm-cov export "$test_binary" \
        -instr-profile="$profile" \
        -summary-only \
        -ignore-filename-regex='(^|/)(Tests|\.build)/|/Sources/(LanWhisk|LanWhiskTool|LanWhiskTooling)/|/Sources/LanWhiskApplication/(ContentView|IdentificationSettingsView)\.swift' \
        > "$library_report"

      xcrun llvm-cov export "$test_binary" \
        -instr-profile="$profile" \
        -summary-only \
        -ignore-filename-regex='(^|/)(Tests|\.build)/|/Sources/(LanWhisk|LanWhiskTool|LanWhiskCore|LanWhiskSystem|LanWhiskApplication)/' \
        > "$tooling_report"

      "$script_directory/check-coverage.sh" "Core, system and application model" "$library_report" 90 90 90
      "$script_directory/check-coverage.sh" "Maintenance tooling" "$tooling_report" 90 90 90
      """#
    var lines = try ScriptFixture.activeLines(ScriptFixture.script("coverage.sh"))
    // The interpreter line starts with `#`, so the comparison below does not hold it.
    XCTAssertTrue(try String(contentsOf: ScriptFixture.script("coverage.sh"), encoding: .utf8).hasPrefix("#!/usr/bin/env bash\n"))
    while lines.last == "" { lines.removeLast() }
    XCTAssertEqual(lines, expected.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
    // The coverage run is `make test` with coverage switched on and nothing else changed.
    XCTAssertEqual(
      lines.filter { $0.hasPrefix("swift test --parallel") },
      ["swift test " + Self.testFlags.replacingOccurrences(of: "--parallel", with: "--parallel --enable-code-coverage")])
  }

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

  func testMakeRunsTheSuiteWithTheFlagsTheCoverageRunUses() throws {
    let makefile = try ScriptFixture.activeLines(ScriptFixture.repository.appendingPathComponent("Makefile"))
    XCTAssertEqual(makefile.filter { $0.contains("swift test") }, ["\tswift test \(Self.testFlags)"])
    XCTAssertEqual(makefile.filter { $0.contains("coverage.sh") }, ["\t./scripts/coverage.sh"])
    // Without --strict a lint finding is reported and the format job still passes.
    XCTAssertEqual(makefile.filter { $0.contains("swift format lint") }, ["\tswift format lint --strict --recursive $(FORMAT_PATHS)"])
    XCTAssertEqual(makefile.filter { $0.contains("lanwhisk-tool") }, ["\tswift run -c release lanwhisk-tool update-vendors"])
  }

  /// The whole workflow, without its comments: which step carries the time limit, and that no step may fail or be
  /// skipped, are facts about where a line sits, so every line is held. This test runs inside the workflow's own test
  /// step, so an edit that lets that step fail without failing the job, or be skipped, is caught by a local run, not by CI.
  func testWorkflowRunsTheGateUnderItsTimeLimit() throws {
    let expected = """
      name: CI

      on:
        pull_request:
          branches: [main]

      permissions:
        contents: read

      jobs:
        format:
          runs-on: ubuntu-latest
          steps:
            - uses: actions/checkout@v7
            - name: Check formatting
              run: make lint

        build-test:
          runs-on: macos-latest
          steps:
            - uses: actions/checkout@v7
            - name: Test and enforce coverage
              timeout-minutes: 15
              run: make coverage
            - name: Assemble app bundle
              run: make app
      """
    var workflow = try ScriptFixture.activeLines(ScriptFixture.repository.appendingPathComponent(".github/workflows/ci.yml"))
    while workflow.last == "" { workflow.removeLast() }
    XCTAssertEqual(workflow, expected.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
  }

  /// The import check only rejects undeclared imports, so the list of what the tests may declare is held here.
  func testTestTargetDependsOnLibrariesOnly() throws {
    let package = try String(contentsOf: ScriptFixture.repository.appendingPathComponent("Package.swift"), encoding: .utf8)
    XCTAssertEqual(
      package.split(separator: "\n").map(String.init).filter { $0.contains(".testTarget(") },
      [
        #"    .testTarget(name: "LanWhiskTests", dependencies: ["LanWhiskCore", "LanWhiskSystem", "LanWhiskApplication", "LanWhiskTooling"]),"#
      ])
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

  func testIconIsASourceInResourcesBuildPhaseAndSpecNamesNoTeam() throws {
    let spec = try String(contentsOf: ScriptFixture.repository.appendingPathComponent("project.yml"), encoding: .utf8)
    let lines = try ScriptFixture.activeLines(ScriptFixture.repository.appendingPathComponent("project.yml"))
    XCTAssertFalse(lines.contains("    resources:"))
    let start = try XCTUnwrap(lines.firstIndex(of: "    sources:"))
    let end = try XCTUnwrap(lines[start...].firstIndex(of: "    settings:"))
    XCTAssertTrue(lines[start..<end].joined(separator: "\n").contains("      - path: .build/AppIcon.icns\n        buildPhase: resources"))
    XCTAssertFalse(spec.contains("DEVELOPMENT_TEAM"))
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
