import Darwin
import Foundation
import XCTest

@testable import LanWhiskSystem

@MainActor final class CommandRunnerTests: XCTestCase {
  func testCapturesExitStatusAndLiteralArguments() async throws {
    let output = try await CommandRunner().run(executable: "/usr/bin/printf", arguments: ["%s", "literal $(false)"], timeout: .seconds(2))
    XCTAssertEqual(output.status, 0)
    XCTAssertEqual(output.text, "literal $(false)")
  }

  func testTimeoutKillsAndReapsHangingFixture() async throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    do {
      _ = try await CommandRunner().run(
        executable: "/bin/sh", arguments: [fixture.script.path, fixture.pid.path], timeout: .milliseconds(200))
      XCTFail("Expected timeout")
    } catch CommandError.timedOut {}
    let pid = try readPID(fixture.pid)
    XCTAssertEqual(kill(pid, 0), -1)
    XCTAssertEqual(errno, ESRCH)
  }

  func testCancellationKillsAndReapsRunningFixture() async throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let task = Task {
      try await CommandRunner().run(executable: "/bin/sh", arguments: [fixture.script.path, fixture.pid.path], timeout: .seconds(5))
    }
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(3))
    while !FileManager.default.fileExists(atPath: fixture.pid.path), clock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    task.cancel()
    do {
      _ = try await task.value;
      XCTFail("Expected cancellation")
    } catch { XCTAssertTrue(error is CancellationError) }
    let pid = try readPID(fixture.pid)
    XCTAssertEqual(kill(pid, 0), -1)
    XCTAssertEqual(errno, ESRCH)
  }

  func testOutputLimitRejectsLargeOutput() async throws {
    do {
      _ = try await CommandRunner().run(
        executable: "/bin/sh",
        arguments: ["-c", "i=0; while [ $i -lt 60000 ]; do printf '012345678901234567890123456789\\n'; i=$((i+1)); done"],
        timeout: .seconds(5))
      XCTFail("Expected output rejection")
    } catch CommandError.outputLimit {}
  }

  func testKnownNonzeroExitCapturesStderr() async throws {
    let output = try await CommandRunner().run(
      executable: "/bin/sh", arguments: ["-c", "printf fixture-error >&2; exit 37"], timeout: .seconds(2))
    XCTAssertEqual(output.status, 37)
    XCTAssertEqual(output.text, "fixture-error")
  }

  func testPreCancelledCommandDoesNotLaunch() async throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    try "echo $$ > \"$1\"\n".write(to: fixture.script, atomically: true, encoding: .utf8)
    let runner = CommandRunner(beforePolling: { $0.waitUntilExit() })
    _ = try await runner.run(executable: "/bin/sh", arguments: [fixture.script.path, fixture.pid.path], timeout: .seconds(1))
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.pid.path))
    try FileManager.default.removeItem(at: fixture.pid)
    let gate = Suspension()
    let task = Task {
      await gate.wait()
      return try await runner.run(executable: "/bin/sh", arguments: [fixture.script.path, fixture.pid.path], timeout: .seconds(1))
    }
    task.cancel()
    await gate.release()
    do {
      _ = try await task.value;
      XCTFail("Expected pre-start cancellation")
    } catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.pid.path))
  }

  func testRunningOversizedOutputKillsAndReapsBeforeTimeout() async throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    try
      "echo $$ > \"$1\"\ni=0; while [ $i -lt 40000 ]; do printf '01234567890123456789012345678901'; i=$((i+1)); done\nwhile :; do :; done\n"
      .write(to: fixture.script, atomically: true, encoding: .utf8)
    do {
      _ = try await CommandRunner().run(executable: "/bin/sh", arguments: [fixture.script.path, fixture.pid.path], timeout: .seconds(5))
      XCTFail("Expected running output rejection")
    } catch CommandError.outputLimit {}
    XCTAssertEqual(kill(try readPID(fixture.pid), 0), -1)
    XCTAssertEqual(errno, ESRCH)
  }

  func testCommandAcceptsExactOutputByteBoundary() async throws {
    let output = try await CommandRunner().run(
      executable: "/bin/sh",
      arguments: ["-c", "i=0; while [ $i -lt 32768 ]; do printf '01234567890123456789012345678901'; i=$((i+1)); done"], timeout: .seconds(5)
    )
    XCTAssertEqual(output.status, 0)
    XCTAssertEqual(output.text.utf8.count, 1_048_576)
    XCTAssertEqual(output.text, String(repeating: "01234567890123456789012345678901", count: 32768))
  }

  func testFinishedProcessRejectsOversizedCollectedOutput() async throws {
    let runner = CommandRunner(beforePolling: { $0.waitUntilExit() })
    do {
      _ = try await runner.run(
        executable: "/bin/sh",
        arguments: ["-c", "i=0; while [ $i -lt 32769 ]; do printf '01234567890123456789012345678901'; i=$((i+1)); done"],
        timeout: .seconds(5))
      XCTFail("Expected final collected output rejection")
    } catch CommandError.outputLimit {}
  }

  func testSeparatedRunKeepsStandardErrorOutOfStandardOutput() throws {
    let streams = try CommandRunner().runSeparatingStandardError(
      executable: "/bin/sh", arguments: ["-c", "printf fixture-output; printf fixture-error >&2; exit 37"], timeout: .seconds(2))
    XCTAssertEqual(streams.status, 37)
    XCTAssertEqual(String(decoding: streams.output, as: UTF8.self), "fixture-output")
    XCTAssertEqual(String(decoding: streams.errorOutput, as: UTF8.self), "fixture-error")
  }

  func testSeparatedRunTimesOutKillsAndReaps() throws {
    let fixture = try makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    XCTAssertThrowsError(
      try CommandRunner().runSeparatingStandardError(
        executable: "/bin/sh", arguments: [fixture.script.path, fixture.pid.path], timeout: .milliseconds(200))
    ) { guard case CommandError.timedOut("sh") = $0 else { return XCTFail("\($0)") } }
    XCTAssertEqual(kill(try readPID(fixture.pid), 0), -1)
    XCTAssertEqual(errno, ESRCH)
  }

  /// Each stream is checked while the command runs: the first fixture writes past the limit on standard error, the
  /// second on standard output.
  func testSeparatedRunKillsACommandThatIsStillWritingEitherStreamPastTheLimit() throws {
    for redirection in [" >&2", ""] {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      try
        "echo $$ > \"$1\"\ni=0; while [ $i -lt 40000 ]; do printf '01234567890123456789012345678901'\(redirection); i=$((i+1)); done\nwhile :; do :; done\n"
        .write(to: fixture.script, atomically: true, encoding: .utf8)
      XCTAssertThrowsError(
        try CommandRunner().runSeparatingStandardError(
          executable: "/bin/sh", arguments: [fixture.script.path, fixture.pid.path], timeout: .seconds(5)), redirection
      ) {
        // The command never exits, so a refusal that is not a timeout came from the limit checked while it ran.
        guard case CommandError.outputLimit = $0 else { return XCTFail("\($0)") }
      }
      XCTAssertEqual(kill(try readPID(fixture.pid), 0), -1, redirection)
      XCTAssertEqual(errno, ESRCH, redirection)
    }
  }

  /// Standard output stays empty here, so only the error stream can be what is refused. The first runner may refuse
  /// while the command runs or after it exits; the second has always exited first.
  func testSeparatedRunRefusesStandardErrorOverTheLimitAndAcceptsItAtTheLimit() throws {
    let overLimit = "i=0; while [ $i -lt 32769 ]; do printf '01234567890123456789012345678901' >&2; i=$((i+1)); done"
    for runner in [CommandRunner(), CommandRunner(beforePolling: { $0.waitUntilExit() })] {
      XCTAssertThrowsError(
        try runner.runSeparatingStandardError(executable: "/bin/sh", arguments: ["-c", overLimit], timeout: .seconds(5))
      ) { guard case CommandError.outputLimit = $0 else { return XCTFail("\($0)") } }
    }
    let atLimit = overLimit.replacingOccurrences(of: "32769", with: "32768")
    let streams = try CommandRunner().runSeparatingStandardError(executable: "/bin/sh", arguments: ["-c", atLimit], timeout: .seconds(5))
    XCTAssertEqual(streams.errorOutput.count, 1_048_576)
    XCTAssertEqual(streams.output, Data())
  }

  /// A command that has written exactly the limit and is still running is not over it, so it runs on to its timeout.
  /// The marker shows the command had written all of it before the timeout, which is what makes the timeout mean that.
  func testSeparatedRunAllowsARunningCommandExactlyAtTheLimit() throws {
    let directory = try ScriptFixture.makeTemporaryDirectory(prefix: "CommandRunner")
    defer { try? FileManager.default.removeItem(at: directory) }
    let marker = directory.appendingPathComponent("written")
    // 32768 writes of 32 bytes are exactly the 1 MiB limit.
    let atLimitThenHang =
      "i=0; while [ $i -lt 32768 ]; do printf '01234567890123456789012345678901' >&2; i=$((i+1)); done; : > \"$0\"; while :; do :; done"
    XCTAssertThrowsError(
      try CommandRunner().runSeparatingStandardError(
        executable: "/bin/sh", arguments: ["-c", atLimitThenHang, marker.path], timeout: .seconds(5))
    ) { guard case CommandError.timedOut("sh") = $0 else { return XCTFail("\($0)") } }
    XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
  }

  /// Each stream has the limit to itself: together these exceed it, and neither does alone.
  func testSeparatedRunBoundsEachStreamOnItsOwn() throws {
    let both =
      "i=0; while [ $i -lt 20000 ]; do printf '01234567890123456789012345678901'; printf '01234567890123456789012345678901' >&2; i=$((i+1)); done"
    let streams = try CommandRunner().runSeparatingStandardError(executable: "/bin/sh", arguments: ["-c", both], timeout: .seconds(5))
    XCTAssertEqual(streams.output.count, 640_000)
    XCTAssertEqual(streams.errorOutput.count, 640_000)
  }

  func testErrorsDescribeWhatFailed() {
    XCTAssertEqual(CommandError.timedOut("ping").localizedDescription, "ping timed out.")
    XCTAssertEqual(CommandError.outputLimit.localizedDescription, "A system command exceeded its output limit.")
  }

  private func makeFixture() throws -> (directory: URL, script: URL, pid: URL) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let script = directory.appendingPathComponent("hang.sh")
    try "echo $$ > \"$1\"\nwhile :; do :; done\n".write(to: script, atomically: true, encoding: .utf8)
    return (directory, script, directory.appendingPathComponent("pid"))
  }

  private func readPID(_ url: URL) throws -> Int32 {
    try XCTUnwrap(Int32(String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
  }
}
