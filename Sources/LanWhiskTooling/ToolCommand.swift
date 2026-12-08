import Foundation

/// An error of the tooling library's own. Its localized description is its description. `run` prints the localized
/// description of every error it catches: these, the runner's and Foundation's.
protocol ToolingError: LocalizedError, CustomStringConvertible {}

extension ToolingError { public var errorDescription: String? { description } }

public struct ToolError: ToolingError, Equatable {
  public let description: String
  public init(description: String) { self.description = description }
}

/// What a finished subprocess left behind. The tooling library's own shape, so it needs no import of the runner
/// whose result the launcher copies into it.
public struct CommandResult: Sendable {
  public var status: Int32
  public var output: Data
  public var errorOutput: Data
  public init(status: Int32, output: Data, errorOutput: Data = Data()) {
    self.status = status
    self.output = output
    self.errorOutput = errorOutput
  }
}

/// What a download returned. `ToolCommand` checks the status and the size itself, so neither rests on the transport
/// the caller used.
public struct DownloadResult: Sendable {
  public var status: Int
  public var body: Data
  public init(status: Int, body: Data) {
    self.status = status
    self.body = body
  }
}

/// The `lanwhisk-tool` commands. The executable passes in how to start a subprocess and how to download, and exits with
/// the returned status.
public enum ToolCommand {
  public static let usage = "usage: lanwhisk-tool update-vendors [DESTINATION] | verify-signing APP | verify-release APP"
  /// Relative to the working directory, which is the repository root when `make vendors` runs.
  public static let defaultDestination = "Sources/LanWhiskCore/Resources/vendors.json"
  public static let downloadLimit = 32 * 1024 * 1024
  /// How long one subprocess may take. Reading a signature or decoding a profile is immediate; this bounds a hang.
  public static let commandTimeout: Duration = .seconds(60)
  /// What a registry download calls itself to the IEEE server.
  public static let userAgent = "LanWhisk vendor database updater"
  /// In seconds: how long a registry download may wait for data, and how long it may take in all. The MA-L registry
  /// is several megabytes, so these are longer than the app's.
  public static let downloadRequestTimeout: TimeInterval = 45
  public static let downloadResourceTimeout: TimeInterval = 120

  /// Runs one command and returns its exit status: 0 on success, 1 on a failure, 2 on wrong arguments.
  /// `runCommand` is given a command line: an executable path followed by its arguments.
  public static func run(
    arguments: [String], runCommand: (_ command: [String]) throws -> CommandResult, download: (_ url: URL) async throws -> DownloadResult,
    now: Date, output: (_ line: String) -> Void, errorOutput: (_ line: String) -> Void
  ) async -> Int32 {
    do {
      switch arguments.first {
      case "update-vendors" where arguments.count <= 2:
        var contents: [String: String] = [:]
        for (registry, filename, _) in VendorRegistry.registries {
          let url = VendorRegistry.url(registry: registry, filename: filename)
          contents[registry] = try text(try await download(url), from: url)
        }
        let destination = URL(fileURLWithPath: arguments.count == 2 ? arguments[1] : defaultDestination)
        try VendorRegistry.update(contents: contents, destination: destination)
        output("Updated bundled IEEE MA-L, MA-M and MA-S vendor registries")
      case "verify-signing" where arguments.count == 2, "verify-release" where arguments.count == 2:
        let release = arguments[0] == "verify-release"
        try TopologySigning.verify(
          app: URL(fileURLWithPath: arguments[1]), run: { try checked(try runCommand($0), command: $0) }, now: now, release: release)
        output(
          release
            ? "Topology entitlement and Developer ID provisioning profile verified"
            : "Topology entitlement and provisioning profile verified")
      default:
        errorOutput(usage)
        return 2
      }
      return 0
    } catch {
      // Printed directly, the runner's errors would show a case name and Foundation's an error dump.
      errorOutput("error: \(error.localizedDescription)")
      return 1
    }
  }

  /// A subprocess's output counts only when it exited cleanly; its standard error says why it did not.
  static func checked(_ result: CommandResult, command: [String]) throws -> Data {
    guard result.status == 0 else {
      let reason = String(decoding: result.errorOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      let name = command.first.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
      throw ToolError(description: "\(name) exited with status \(result.status)" + (reason.isEmpty ? "" : ": \(reason)"))
    }
    return result.output
  }

  /// A registry download counts only as a complete, bounded, valid UTF-8 body from a 200 response.
  static func text(_ result: DownloadResult, from url: URL) throws -> String {
    guard result.status == 200, result.body.count <= downloadLimit, let text = String(data: result.body, encoding: .utf8) else {
      throw ToolError(description: "Could not download \(url.absoluteString)")
    }
    return text
  }
}
