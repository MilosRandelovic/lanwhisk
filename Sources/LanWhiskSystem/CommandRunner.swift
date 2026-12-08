import Darwin
import Foundation

public struct CommandOutput: Sendable {
  public let status: Int32
  public let text: String
  public init(status: Int32, text: String) {
    self.status = status
    self.text = text
  }
}

/// What a command wrote to each stream, for a caller that parses standard output and reports standard error.
public struct CommandStreams: Sendable {
  public let status: Int32
  public let output: Data
  public let errorOutput: Data
}

public enum CommandError: LocalizedError {
  case timedOut(String)
  case outputLimit
  public var errorDescription: String? {
    switch self {
    case .timedOut(let name): "\(name) timed out."
    case .outputLimit: "A system command exceeded its output limit."
    }
  }
}

// NSLock protects every access to cancelled; no other mutable state crosses threads.
private final class CommandCancellation: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false
  func cancel() { lock.withLock { cancelled = true } }
  func check() throws { if lock.withLock({ cancelled }) { throw CancellationError() } }
}

public protocol CommandExecuting: Sendable {
  func run(executable: String, arguments: [String], timeout: Duration) async throws -> CommandOutput
}

public struct CommandRunner: CommandExecuting {
  private let beforePolling: @Sendable (_ process: Process) -> Void

  public init() { beforePolling = { _ in } }

  init(beforePolling: @escaping @Sendable (_ process: Process) -> Void) { self.beforePolling = beforePolling }

  public func run(executable: String, arguments: [String], timeout: Duration) async throws -> CommandOutput {
    let cancellation = CommandCancellation()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
          continuation.resume(
            with: Result {
              let streams = try execute(
                executable: executable, arguments: arguments, timeout: timeout, separatingStandardError: false, cancellation: cancellation)
              return CommandOutput(status: streams.status, text: String(decoding: streams.output, as: UTF8.self))
            })
        }
      }
    } onCancel: {
      cancellation.cancel()
    }
  }

  /// Runs a command on the calling thread with standard error kept apart from standard output, under the same timeout,
  /// kill and reap as `run`; the output limit applies to each stream. For a command-line caller, which has no task to
  /// cancel.
  public func runSeparatingStandardError(executable: String, arguments: [String], timeout: Duration) throws -> CommandStreams {
    try execute(
      executable: executable, arguments: arguments, timeout: timeout, separatingStandardError: true, cancellation: CommandCancellation())
  }

  /// The most bytes a command may write to one stream.
  static let outputLimit = 1_048_576

  static func validateOutputSize(_ count: Int) throws { guard count <= outputLimit else { throw CommandError.outputLimit } }

  private func execute(
    executable: String, arguments: [String], timeout: Duration, separatingStandardError: Bool, cancellation: CommandCancellation
  ) throws -> CommandStreams {
    try cancellation.check()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let outputURL = directory.appendingPathComponent("output")
    let errorURL = directory.appendingPathComponent("error")
    // Unless the caller wants them apart, both streams share one file, in the order the command wrote them.
    let collected = separatingStandardError ? [outputURL, errorURL] : [outputURL]
    for url in collected { _ = FileManager.default.createFile(atPath: url.path, contents: nil) }
    let handle = try FileHandle(forWritingTo: outputURL)
    defer { try? handle.close() }
    let errorHandle = separatingStandardError ? try FileHandle(forWritingTo: errorURL) : handle
    defer { try? errorHandle.close() }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = handle
    process.standardError = errorHandle
    process.standardInput = FileHandle.nullDevice
    try process.run()
    defer {
      // Process run and reap stay on one thread: waitUntilExit uses that thread's run loop on macOS.
      if process.isRunning { kill(process.processIdentifier, SIGKILL) }
      process.waitUntilExit()
    }
    beforePolling(process)
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while process.isRunning {
      try cancellation.check()
      if clock.now >= deadline { throw CommandError.timedOut(URL(fileURLWithPath: executable).lastPathComponent) }
      for url in collected {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        if (attributes[.size] as? NSNumber)?.intValue ?? 0 > Self.outputLimit { throw CommandError.outputLimit }
      }
      usleep(25_000)
    }
    try cancellation.check()
    let streams = try collected.map { url in
      let reader = try FileHandle(forReadingFrom: url)
      defer { try? reader.close() }
      let data = try reader.read(upToCount: Self.outputLimit + 1) ?? Data()
      try Self.validateOutputSize(data.count)
      return data
    }
    return CommandStreams(status: process.terminationStatus, output: streams[0], errorOutput: separatingStandardError ? streams[1] : Data())
  }
}
