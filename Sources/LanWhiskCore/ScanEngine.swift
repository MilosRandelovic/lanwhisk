import Foundation

public enum ProbeResult: Sendable {
  case responded
  case silent
  case unavailable(String)
}

public struct Neighbor: Sendable, Equatable {
  public let address: IPv4
  public let mac: String
  public init(address: IPv4, mac: String) {
    self.address = address;
    self.mac = mac
  }
}

public protocol ScanClient: Sendable {
  func probe(address: IPv4, source: IPv4) async throws -> ProbeResult
  func neighbors(interface: String) async throws -> [Neighbor]
  func hostname(address: IPv4) async throws -> String?
}

public struct ScanResult: Sendable {
  public var devices: [Device]
  public var diagnostics: [String]
  public init(devices: [Device], diagnostics: [String]) {
    self.devices = devices;
    self.diagnostics = diagnostics
  }
}

public struct ScanEngine: Sendable {
  private let client: any ScanClient
  private let vendors: VendorDatabase
  public init(client: any ScanClient, vendors: VendorDatabase) {
    self.client = client;
    self.vendors = vendors
  }

  public func scan(
    range: IPv4Subnet, interfaceSubnet: IPv4Subnet, interfaceName: String, localAddress: IPv4,
    devicesChanged: @escaping @Sendable (_ devices: [Device]) async -> Void = { _ in },
    progress: @escaping @Sendable (_ completed: Int, _ total: Int) async -> Void
  ) async throws -> ScanResult {
    let hosts = try range.hosts(inside: interfaceSubnet)
    try Task.checkCancellation()
    var devices: [IPv4: Device] = [:]
    var diagnostics: [String] = []
    var failures = 0
    if range.contains(localAddress) { devices[localAddress] = Device(address: localAddress, presence: .thisMac) }
    await devicesChanged(devices.values.sorted { $0.address < $1.address })
    try Task.checkCancellation()
    try await withThrowingTaskGroup(of: (IPv4, ProbeResult).self) { group in
      var iterator = hosts.makeIterator()
      func enqueue() {
        if let address = iterator.next() { group.addTask { (address, try await client.probe(address: address, source: localAddress)) } }
      }
      for _ in 0..<min(32, hosts.count) { enqueue() }
      var completed = 0
      for try await (address, result) in group {
        try Task.checkCancellation()
        switch result {
        case .responded:
          if address != localAddress { devices[address] = Device(address: address, presence: .responded) }
          await devicesChanged(devices.values.sorted { $0.address < $1.address })
          try Task.checkCancellation()
        case .silent: break
        case .unavailable: failures += 1
        }
        completed += 1
        await progress(completed, hosts.count)
        enqueue()
      }
    }
    if failures > 0 {
      diagnostics.append("Ping could not run for \(failures) addresses. Check Local Network permission and interface connectivity.")
    }
    do {
      for neighbor in try await client.neighbors(interface: interfaceName) where range.contains(neighbor.address) {
        var device = devices[neighbor.address] ?? Device(address: neighbor.address, presence: .neighbor)
        device.mac = neighbor.mac
        device.vendor = vendors.vendor(for: neighbor.mac)
        devices[neighbor.address] = device
      }
    } catch is CancellationError { throw CancellationError() } catch {
      diagnostics.append("Could not read the neighbor table: \(error.localizedDescription)")
    }
    try Task.checkCancellation()
    await devicesChanged(devices.values.sorted { $0.address < $1.address })
    try Task.checkCancellation()
    let candidates = devices.values.sorted { $0.address < $1.address }
    var resolved: [Device] = []
    var lookupFailures = 0
    try await withThrowingTaskGroup(of: (Device, Bool).self) { group in
      var iterator = candidates.makeIterator()
      func enqueue() {
        if let candidate = iterator.next() {
          group.addTask {
            var device = candidate
            do {
              device.hostname = try await client.hostname(address: candidate.address.ipv4!);
              return (device, false)
            } catch is CancellationError { throw CancellationError() } catch { return (device, true) }
          }
        }
      }
      for _ in 0..<min(16, candidates.count) { enqueue() }
      for try await (device, failed) in group {
        try Task.checkCancellation()
        resolved.append(device)
        devices[device.address.ipv4!] = device
        await devicesChanged(devices.values.sorted { $0.address < $1.address })
        try Task.checkCancellation()
        if failed { lookupFailures += 1 }
        enqueue()
      }
    }
    if lookupFailures > 0 { diagnostics.append("Hostname lookup was unavailable or timed out for \(lookupFailures) devices.") }
    return ScanResult(devices: resolved.sorted { $0.address < $1.address }, diagnostics: diagnostics)
  }
}

public enum DiscoveryParser {
  public static func hostname(_ output: String) -> String? {
    for line in output.split(separator: "\n") {
      if line.hasPrefix("name: ") {
        let name = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { return name }
      }
    }
    return nil
  }
}
