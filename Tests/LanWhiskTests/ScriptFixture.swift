import Foundation
import XCTest

struct ScriptResult {
  let status: Int32
  let standardOutput: String
  let standardError: String
}

enum ScriptFixture {
  static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()

  static func script(_ name: String) -> URL { repository.appendingPathComponent("scripts").appendingPathComponent(name) }

  /// Runs bash with exactly the environment given, so a script under test sees no variable of the machine it runs on.
  static func bash(_ arguments: [String], environment: [String: String] = ["PATH": "/usr/bin:/bin"]) throws -> ScriptResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = arguments
    process.environment = environment
    // A command that reads standard input gets an immediate end of input, as it does in CI, not the runner's terminal.
    process.standardInput = FileHandle.nullDevice
    // Standard error goes to a file, not a second pipe: a script that fills an unread pipe would wait forever.
    let errorFile = FileManager.default.temporaryDirectory.appendingPathComponent("script-\(UUID().uuidString).stderr")
    XCTAssertTrue(FileManager.default.createFile(atPath: errorFile.path, contents: nil))
    defer { try? FileManager.default.removeItem(at: errorFile) }
    let output = Pipe()
    process.standardOutput = output
    process.standardError = try FileHandle(forWritingTo: errorFile)
    try process.run()
    let standardOutput = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let standardError = try Data(contentsOf: errorFile)
    return ScriptResult(
      status: process.terminationStatus, standardOutput: String(decoding: standardOutput, as: UTF8.self),
      standardError: String(decoding: standardError, as: UTF8.self))
  }

  /// The lines of a file without its whole-line `#` comments. Everything else is kept as written, `//` comments included.
  static func activeLines(_ url: URL) throws -> [String] {
    try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter {
      !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#")
    }
  }

  static func writeExecutable(_ contents: String, to url: URL) throws {
    try Data(contents.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
  }

  static func makeDirectory(_ url: URL) throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }

  static func makeTemporaryDirectory(prefix: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix) \(UUID().uuidString)")
    try makeDirectory(directory)
    return directory
  }
}
