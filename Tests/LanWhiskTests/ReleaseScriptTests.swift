import CryptoKit
import Foundation
import XCTest

/// Offline caller fixtures for the release script; the command stand-ins never sign, notarize or contact Apple.
final class ReleaseScriptTests: XCTestCase {
  private static let identity = "Developer ID Application: Fixture (FIXTURETEAM)"
  private static let profile = Data("fixture provisioning profile".utf8)

  private static let standIn = #"""
    #!/bin/bash
    name="$(/usr/bin/basename "$0")"
    {
      printf '%s' "$name"
      for argument in "$@"; do printf '\t%s' "$argument"; done
      printf '\n'
    } >> "$FIXTURE_LOG"
    case "$name" in
      security)
        if [ "$1" = find-identity ]; then
          echo '  1) 0000000000000000000000000000000000000001 "Apple Development: Fixture (DEVELOPMENT)"'
          if [ "$FIXTURE_FAILURE" != identity ]; then
            echo '  2) 0000000000000000000000000000000000000002 "Developer ID Application: Fixture (FIXTURETEAM)"'
            echo '  3) 0000000000000000000000000000000000000003 "Developer ID Application: Second (SECONDTEAM)"'
          fi
          echo '     3 valid identities found'
        else
          if [ "$FIXTURE_FAILURE" = decode ]; then exit 1; fi
          /bin/cat "$FIXTURE_ROOT/decoded-profile.plist"
        fi ;;
      codesign)
        if [ "$1" = --verify ]; then
          if [ "$FIXTURE_FAILURE" = signature ]; then exit 1; fi
        elif [ "$1" = -dv ]; then
          # As the real command does, the description goes to standard error.
          echo "Identifier=com.milosrandelovic.lanwhisk" >&2
          if [ "$FIXTURE_FAILURE" = adhoc ]; then echo "TeamIdentifier=not set" >&2; fi
          if [ "$FIXTURE_FAILURE" = team ]; then echo "TeamIdentifier=SECONDTEAM" >&2; fi
          # The real command fails on a bundle it cannot describe, and says why on standard error.
          if [ "$FIXTURE_FAILURE" = unsigned ]; then
            echo "code object is not signed at all" >&2
            exit 1
          fi
          if [ "$FIXTURE_FAILURE" != adhoc ] && [ "$FIXTURE_FAILURE" != team ]; then echo "TeamIdentifier=FIXTURETEAM" >&2; fi
        else
          if [ "$FIXTURE_FAILURE" = sign ]; then exit 1; fi
          # What the signature would seal: the entitlements it was handed and the profile in the bundle at that moment.
          /bin/cp "$8" "$FIXTURE_ROOT/signed.entitlements"
          /bin/cp "$9/Contents/embedded.provisionprofile" "$FIXTURE_ROOT/profile-at-signing"
        fi ;;
      swift)
        if [ "$FIXTURE_FAILURE" = profile ]; then exit 1; fi ;;
      xcrun)
        if [ "$1" = notarytool ] && [ "$FIXTURE_FAILURE" = notary ]; then exit 1; fi
        if [ "$1 $2" = "stapler staple" ]; then
          if [ "$FIXTURE_FAILURE" = staple ]; then exit 1; fi
          echo ticket > "$3/Contents/stapled"
        fi
        if [ "$1 $2" = "stapler validate" ] && [ "$FIXTURE_FAILURE" = validate ]; then exit 1; fi ;;
      ditto)
        # A stand-in archive: the names in the bundle, so an archive made before stapling differs from one made after.
        /bin/ls "$4/Contents" > "$5" ;;
    esac
    exit 0

    """#

  private static let cask = """
    cask "lanwhisk" do
      version "0.0.1"
      sha256 "0000000000000000000000000000000000000000000000000000000000000000"

      url "https://example.invalid/v#{version}/LanWhisk.zip"
      app "LanWhisk.app"
    end

    """

  private struct Run {
    var result: ScriptResult
    /// Every stand-in call, with the script's temporary directory written as `<work>`.
    var calls: [[String]]
    var app: String
    var profilePath: String
    var signedEntitlements: [String: Any]?
    var profileAtSigning: Data?
    var archive: Data?
    var cask: String?
    var leftovers: [String]
    var diagnostics: String { result.standardOutput + result.standardError }
  }

  /// Runs a copy of the script with one step made to fail. `failure` names the step: `identity` leaves no Developer ID
  /// certificate to find, `decode` is `security cms`, `sign` is the signing `codesign`, `signature` is `codesign --verify`,
  /// `team`, `adhoc` and `unsigned` make the signed bundle report another team, no team or nothing,
  /// `profile` is the whole `lanwhisk-tool verify-release` step, `notary` is the submission, `staple` and `validate` are
  /// the two `stapler` calls, and an empty string fails nothing. `environment` is added to, or replaces, the variables a
  /// workflow run sets; a nil value removes one.
  private func runFixture(_ failure: String = "", environment changes: [String: String?] = [:], defaultCask: Bool = false) throws -> Run {
    let files = FileManager.default
    let root = try ScriptFixture.makeTemporaryDirectory(prefix: "release fixture")
    defer { try? files.removeItem(at: root) }
    let repository = root.appendingPathComponent("repository")
    let scripts = repository.appendingPathComponent("scripts")
    let commands = root.appendingPathComponent("bin")
    let temporary = root.appendingPathComponent("tmp")
    let caskFile = root.appendingPathComponent(defaultCask ? "homebrew-lanwhisk/Casks/lanwhisk.rb" : "tap/Casks/lanwhisk.rb")
    for directory in [scripts, repository.appendingPathComponent("Resources"), commands, temporary, caskFile.deletingLastPathComponent()] {
      try ScriptFixture.makeDirectory(directory)
    }
    try files.copyItem(at: ScriptFixture.script("release.sh"), to: scripts.appendingPathComponent("release.sh"))
    // The real bundle assembly builds the app, so the copy lays out a bundle with the committed Info.plist in its place.
    let assembly = #"""

      SHORT_VERSION="9.8.7"
      assemble_bundle() {
        printf 'assemble_bundle\n' >> "$FIXTURE_LOG"
        APP="$PWD/$APP_NAME.app"
        mkdir -p "$APP/Contents"
        cp "$FIXTURE_ROOT/Info.plist" "$APP/Contents/Info.plist"
      }

      """#
    let common = try String(contentsOf: ScriptFixture.script("common.sh"), encoding: .utf8) + assembly
    try Data(common.utf8).write(to: scripts.appendingPathComponent("common.sh"))
    for (source, destination) in [
      ("Resources/Info.plist", root.appendingPathComponent("Info.plist")),
      ("Resources/LanWhisk.entitlements", repository.appendingPathComponent("Resources/LanWhisk.entitlements")),
    ] { try files.copyItem(at: ScriptFixture.repository.appendingPathComponent(source), to: destination) }
    let decoded: [String: Any] = ["TeamIdentifier": ["FIXTURETEAM", "UNUSEDTEAM"]]
    try PropertyListSerialization.data(fromPropertyList: decoded, format: .xml, options: 0).write(
      to: root.appendingPathComponent("decoded-profile.plist"))
    let profile = root.appendingPathComponent("Fixture.provisionprofile")
    try Self.profile.write(to: profile)
    try Data(Self.cask.utf8).write(to: caskFile)
    for name in ["security", "codesign", "swift", "xcrun", "ditto"] {
      try ScriptFixture.writeExecutable(Self.standIn, to: commands.appendingPathComponent(name))
    }
    let log = root.appendingPathComponent("commands.log")
    var environment: [String: String] = [
      "PATH": commands.path + ":/usr/bin:/bin", "FIXTURE_FAILURE": failure, "FIXTURE_LOG": log.path, "FIXTURE_ROOT": root.path,
      "TMPDIR": temporary.path, "PROVISIONING_PROFILE": profile.path, "NOTARY_APPLE_ID": "fixture@example.invalid",
      "NOTARY_TEAM_ID": "NOTARYTEAM", "NOTARY_PASSWORD": "fixture-password",
    ]
    if !defaultCask { environment["TAP_CASK"] = caskFile.path }
    for (name, value) in changes { environment[name] = value }
    let result = try ScriptFixture.bash([scripts.appendingPathComponent("release.sh").path], environment: environment)

    let work = try NSRegularExpression(
      pattern: NSRegularExpression.escapedPattern(for: temporary.path) + #"/lanwhisk-release\.[A-Za-z0-9]{6}"#)
    let calls = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map { line in
      line.split(separator: "\t", omittingEmptySubsequences: false).map { argument in
        work.stringByReplacingMatches(in: String(argument), range: NSRange(argument.startIndex..., in: argument), withTemplate: "<work>")
      }
    }
    let signed = try? PropertyListSerialization.propertyList(
      from: Data(contentsOf: root.appendingPathComponent("signed.entitlements")), format: nil)
    return Run(
      result: result, calls: calls, app: repository.appendingPathComponent("LanWhisk.app").path, profilePath: profile.path,
      signedEntitlements: signed as? [String: Any],
      profileAtSigning: try? Data(contentsOf: root.appendingPathComponent("profile-at-signing")),
      archive: try? Data(contentsOf: repository.appendingPathComponent("LanWhisk.zip")),
      cask: try? String(contentsOf: caskFile, encoding: .utf8), leftovers: try files.contentsOfDirectory(atPath: temporary.path))
  }

  /// The calls of a whole release, in order, for a run given Apple ID notary credentials.
  private func expectedCalls(_ run: Run, identity: String = ReleaseScriptTests.identity) -> [[String]] {
    [
      ["security", "find-identity", "-v", "-p", "codesigning"], ["assemble_bundle"], ["security", "cms", "-D", "-i", run.profilePath],
      [
        "codesign", "--force", "--options", "runtime", "--timestamp", "--sign", identity, "--entitlements", "<work>/release.entitlements",
        run.app,
      ], ["codesign", "--verify", "--deep", "--strict", "--verbose=2", run.app], ["codesign", "-dv", run.app],
      ["swift", "run", "-c", "release", "lanwhisk-tool", "verify-release", run.app],
      ["ditto", "-c", "-k", "--keepParent", run.app, "LanWhisk.zip"],
      [
        "xcrun", "notarytool", "submit", "LanWhisk.zip", "--apple-id", "fixture@example.invalid", "--team-id", "NOTARYTEAM", "--password",
        "fixture-password", "--wait",
      ], ["xcrun", "stapler", "staple", run.app], ["xcrun", "stapler", "validate", run.app],
      ["ditto", "-c", "-k", "--keepParent", run.app, "LanWhisk.zip"],
    ]
  }

  private func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

  func testReleaseSignsWithTheProfilesIdentityNotarizesAndUpdatesTheCask() throws {
    let run = try runFixture()
    XCTAssertEqual(run.result.status, 0, run.diagnostics)
    XCTAssertEqual(run.calls, expectedCalls(run), run.diagnostics)
    // The signature names the application and team the profile was issued for, beside the committed capability.
    let entitlements = try XCTUnwrap(run.signedEntitlements)
    XCTAssertEqual(
      entitlements.keys.sorted(),
      ["com.apple.application-identifier", "com.apple.developer.networking.topology-observation", "com.apple.developer.team-identifier"])
    XCTAssertEqual(entitlements["com.apple.application-identifier"] as? String, "FIXTURETEAM.com.milosrandelovic.lanwhisk")
    XCTAssertEqual(entitlements["com.apple.developer.team-identifier"] as? String, "FIXTURETEAM")
    XCTAssertEqual(entitlements["com.apple.developer.networking.topology-observation"] as? Bool, true)
    // The profile is in the bundle before it is sealed; added afterwards it would break the signature.
    XCTAssertEqual(run.profileAtSigning, Self.profile)
    // The archive people download is the one made after stapling, and the cask carries its checksum.
    let archive = try XCTUnwrap(run.archive)
    XCTAssertEqual(String(decoding: archive, as: UTF8.self), "Info.plist\nembedded.provisionprofile\nstapled\n")
    XCTAssertEqual(
      run.cask,
      Self.cask.replacingOccurrences(of: #"version "0.0.1""#, with: #"version "9.8.7""#).replacingOccurrences(
        of: String(repeating: "0", count: 64), with: sha256(archive)))
    XCTAssertTrue(run.result.standardOutput.contains("    version: 9.8.7\n    sha256:  \(sha256(archive))\n"), run.diagnostics)
    XCTAssertEqual(run.leftovers, [])
  }

  func testEachFailingStepStopsTheReleaseAndLeavesTheCask() throws {
    for (failure, completed) in [
      ("identity", 1), ("decode", 3), ("sign", 4), ("signature", 5), ("adhoc", 6), ("team", 6), ("unsigned", 6), ("profile", 7),
      ("notary", 9), ("staple", 10), ("validate", 11),
    ] {
      let run = try runFixture(failure)
      XCTAssertNotEqual(run.result.status, 0, failure)
      XCTAssertEqual(run.calls, Array(expectedCalls(run).prefix(completed)), "\(failure): \(run.diagnostics)")
      XCTAssertEqual(run.cask, Self.cask, failure)
      XCTAssertEqual(run.leftovers, [], failure)
    }
  }

  func testNoDeveloperIDCertificateIsReportedBeforeAnythingIsBuilt() throws {
    let run = try runFixture("identity")
    XCTAssertEqual(run.result.status, 1)
    XCTAssertEqual(
      run.result.standardError, "ERROR: No Developer ID Application certificate found. A release is always signed and notarized.\n")
  }

  /// The signature's identifiers are written from the profile, so only this comparison sees a certificate of another team.
  func testCertificateOfAnotherTeamThanTheProfilesIsRefused() throws {
    for (failure, signedBy) in [("team", "SECONDTEAM"), ("adhoc", "not set"), ("unsigned", "(none)")] {
      let run = try runFixture(failure)
      XCTAssertEqual(run.result.status, 1, failure)
      XCTAssertEqual(
        run.result.standardError, "ERROR: Signed by team \(signedBy), but the provisioning profile belongs to team FIXTURETEAM\n", failure)
    }
  }

  func testMissingProvisioningProfileStopsBeforeAnyCommand() throws {
    for value in [nil, ""] as [String?] {
      let run = try runFixture(environment: ["PROVISIONING_PROFILE": value])
      XCTAssertNotEqual(run.result.status, 0)
      XCTAssertTrue(run.result.standardError.contains("Set PROVISIONING_PROFILE"), run.diagnostics)
      XCTAssertEqual(run.calls, [])
    }
    let absent = try runFixture(environment: ["PROVISIONING_PROFILE": "/nonexistent/Fixture.provisionprofile"])
    XCTAssertEqual(absent.result.status, 1)
    XCTAssertEqual(absent.result.standardError, "ERROR: No provisioning profile at /nonexistent/Fixture.provisionprofile\n")
    XCTAssertEqual(absent.calls, [])
    XCTAssertEqual(absent.cask, Self.cask)
  }

  func testNamedSigningIdentityIsUsedWithoutSearchingTheKeychain() throws {
    let run = try runFixture(environment: ["SIGN_IDENTITY": "Developer ID Application: Named (NAMEDTEAM)"])
    XCTAssertEqual(run.result.status, 0, run.diagnostics)
    XCTAssertEqual(
      run.calls, Array(expectedCalls(run, identity: "Developer ID Application: Named (NAMEDTEAM)").dropFirst()), run.diagnostics)
  }

  func testStoredNotaryProfileIsUsedWithoutAppleIDCredentials() throws {
    for (name, expected) in [(nil, "LanWhisk-notary"), ("Fixture-notary", "Fixture-notary")] as [(String?, String)] {
      let run = try runFixture(environment: ["NOTARY_APPLE_ID": nil, "NOTARY_PROFILE": name])
      XCTAssertEqual(run.result.status, 0, run.diagnostics)
      var calls = expectedCalls(run)
      let submission = try XCTUnwrap(calls.firstIndex { $0.starts(with: ["xcrun", "notarytool"]) })
      calls[submission] = ["xcrun", "notarytool", "submit", "LanWhisk.zip", "--keychain-profile", expected, "--wait"]
      XCTAssertEqual(run.calls, calls, run.diagnostics)
    }
  }

  func testCaskBesideTheRepositoryIsUpdatedWhenNoneIsNamed() throws {
    let run = try runFixture(defaultCask: true)
    XCTAssertEqual(run.result.status, 0, run.diagnostics)
    XCTAssertTrue(run.cask?.contains(#"  version "9.8.7""#) == true, run.cask ?? "")
    XCTAssertTrue(run.result.standardOutput.contains("==> Updated ../homebrew-lanwhisk/Casks/lanwhisk.rb\n"), run.diagnostics)
  }

  /// A local release with no tap checked out still produces the archive and prints its checksum.
  func testAbsentCaskIsNotAnError() throws {
    let run = try runFixture(environment: ["TAP_CASK": "/nonexistent/lanwhisk.rb"])
    XCTAssertEqual(run.result.status, 0, run.diagnostics)
    XCTAssertEqual(run.calls, expectedCalls(run), run.diagnostics)
    XCTAssertEqual(run.cask, Self.cask)
    XCTAssertFalse(run.result.standardOutput.contains("Updated"), run.diagnostics)
    XCTAssertTrue(run.result.standardOutput.contains("    version: 9.8.7\n"), run.diagnostics)
  }
}
