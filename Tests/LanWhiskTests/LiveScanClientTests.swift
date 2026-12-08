import Foundation
import LanWhiskCore
import LanWhiskSystem
import XCTest

private actor FixtureNeighbors: NeighborTableReading {
  var interfaces: [String] = []
  let failure: Bool
  init(failure: Bool = false) { self.failure = failure }
  func neighbors(interface: String) async throws -> [Neighbor] {
    interfaces.append(interface)
    if failure { throw NeighborTableError.noUsableEntries }
    return [Neighbor(address: IPv4("192.0.2.2")!, mac: "00:11:22:33:44:55")]
  }
}

private actor FixtureCommands: CommandExecuting {
  let status: Int32
  let text: String
  let failure: CommandError?
  var calls: [(String, [String])] = []
  init(status: Int32 = 0, text: String = "", failure: CommandError? = nil) {
    self.status = status;
    self.text = text;
    self.failure = failure
  }
  func run(executable: String, arguments: [String], timeout: Duration) async throws -> CommandOutput {
    calls.append((executable, arguments))
    if let failure { throw failure }
    return CommandOutput(status: status, text: text)
  }
}

@MainActor final class LiveScanClientTests: XCTestCase {
  func testPingBindsSelectedSourceAndClassifiesExitCodes() async throws {
    for status: Int32 in [0, 2, 64] {
      let commands = FixtureCommands(status: status)
      let client = LiveScanClient(runner: commands, neighborTable: FixtureNeighbors())
      let result = try await client.probe(address: IPv4("192.0.2.2")!, source: IPv4("192.0.2.1")!)
      switch (status, result) {
      case (0, .responded), (2, .silent), (64, .unavailable): break
      default: XCTFail("Unexpected ping result for \(status)")
      }
      let calls = await commands.calls
      XCTAssertEqual(calls.first?.0, "/sbin/ping")
      XCTAssertEqual(calls.first?.1, ["-S", "192.0.2.1", "-n", "-q", "-c", "1", "-W", "500", "-t", "1", "192.0.2.2"])
    }
    let result = try await LiveScanClient(runner: FixtureCommands(failure: .timedOut("ping")), neighborTable: FixtureNeighbors()).probe(
      address: IPv4("192.0.2.2")!, source: IPv4("192.0.2.1")!)
    guard case .silent = result else { return XCTFail("Ping timeout should mean no response") }
  }

  func testNativeNeighborsStayInProcessAndHostnameUsesTypedArguments() async throws {
    let commands = FixtureCommands()
    let table = FixtureNeighbors()
    let neighbors = try await LiveScanClient(runner: commands, neighborTable: table).neighbors(interface: "fixture")
    XCTAssertEqual(neighbors.first?.mac, "00:11:22:33:44:55")
    let calls = await commands.calls
    let interfaces = await table.interfaces
    XCTAssertTrue(calls.isEmpty, "Neighbor discovery must retain the signed app’s topology entitlement")
    XCTAssertEqual(interfaces, ["fixture"])
    let dns = FixtureCommands(text: "name: fixture.local\n")
    let hostname = try await LiveScanClient(runner: dns, neighborTable: FixtureNeighbors()).hostname(address: IPv4("192.0.2.2")!)
    XCTAssertEqual(hostname, "fixture.local")
    let dnsCalls = await dns.calls
    XCTAssertEqual(dnsCalls.first?.1, ["-q", "host", "-a", "ip_address", "192.0.2.2"])
  }

  func testCommandErrorsAreSurfacedForIdentityLookups() async throws {
    let client = LiveScanClient(runner: FixtureCommands(status: 1, text: "fixture failure"), neighborTable: FixtureNeighbors(failure: true))
    do {
      _ = try await client.neighbors(interface: "fixture");
      XCTFail("Expected native neighbor failure")
    } catch { XCTAssertEqual(error as? NeighborTableError, .noUsableEntries) }
    do {
      _ = try await client.hostname(address: IPv4("192.0.2.2")!);
      XCTFail("Expected DNS failure")
    } catch { XCTAssertTrue(error.localizedDescription.contains("fixture failure")) }
  }
}
