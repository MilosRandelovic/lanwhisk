import Foundation
import LanWhiskSystem
import LanWhiskTooling

// How the commands start a subprocess and download a file. Everything that decides something is in LanWhiskTooling,
// where tests reach it.

func runCommand(_ command: [String]) throws -> CommandResult {
  // The app's runner: a timeout, an output limit, and the process killed and reaped before this returns.
  let streams = try CommandRunner().runSeparatingStandardError(
    executable: command.first ?? "", arguments: Array(command.dropFirst()), timeout: ToolCommand.commandTimeout)
  return CommandResult(status: streams.status, output: streams.output, errorOutput: streams.errorOutput)
}

func download(_ url: URL) async throws -> DownloadResult {
  // The app's bounded client: no redirects, no stored state, and a body over the limit is an error, not a truncation.
  let session = BoundedHTTP.ephemeralSession(
    requestTimeout: ToolCommand.downloadRequestTimeout, resourceTimeout: ToolCommand.downloadResourceTimeout)
  var request = URLRequest(url: url)
  request.setValue(ToolCommand.userAgent, forHTTPHeaderField: "User-Agent")
  let result = try await BoundedHTTP(session: session).send(request, limit: ToolCommand.downloadLimit)
  return DownloadResult(status: result.status, body: result.data)
}

exit(
  await ToolCommand.run(
    arguments: Array(CommandLine.arguments.dropFirst()), runCommand: runCommand, download: download, now: Date(), output: { print($0) },
    errorOutput: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }))
