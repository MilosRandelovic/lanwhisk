import Foundation
import LanWhiskCore

public struct LiveScanClient: ScanClient {
  private let runner: any CommandExecuting
  private let neighborTable: any NeighborTableReading
  public init(runner: any CommandExecuting, neighborTable: any NeighborTableReading) {
    self.runner = runner
    self.neighborTable = neighborTable
  }

  public func probe(address: IPv4, source: IPv4) async throws -> ProbeResult {
    do {
      let output = try await runner.run(
        executable: "/sbin/ping",
        arguments: ["-S", source.description, "-n", "-q", "-c", "1", "-W", "500", "-t", "1", address.description], timeout: .seconds(2))
      switch output.status {
      case 0: return .responded
      case 2: return .silent
      default: return .unavailable(output.text)
      }
    } catch is CancellationError { throw CancellationError() } catch CommandError.timedOut { return .silent } catch {
      return .unavailable(error.localizedDescription)
    }
  }

  public func neighbors(interface: String) async throws -> [Neighbor] { try await neighborTable.neighbors(interface: interface) }

  public func hostname(address: IPv4) async throws -> String? {
    let output = try await runner.run(
      executable: "/usr/bin/dscacheutil", arguments: ["-q", "host", "-a", "ip_address", address.description], timeout: .seconds(2))
    guard output.status == 0 else {
      throw NSError(domain: "DNS", code: Int(output.status), userInfo: [NSLocalizedDescriptionKey: output.text])
    }
    return DiscoveryParser.hostname(output.text)
  }
}
