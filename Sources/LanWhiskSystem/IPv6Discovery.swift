import Darwin
import Foundation
import LanWhiskCore

public struct IPNeighbor: Sendable {
  public let address: IPAddress
  public let mac: String
  public init(address: IPAddress, mac: String) {
    self.address = address;
    self.mac = mac
  }
}

public protocol IPv6Discovering: Sendable {
  func discover(interface: NetworkInterface, services: [IPv6: [AdvertisedService]]) async throws -> ScanResult
}

public struct IPv6Discovery: IPv6Discovering {
  private let snapshot: @Sendable () throws -> Data
  private let runner: any CommandExecuting
  private let vendors: VendorDatabase
  public init(snapshot: @escaping @Sendable () throws -> Data, runner: any CommandExecuting, vendors: VendorDatabase) {
    self.snapshot = snapshot;
    self.runner = runner;
    self.vendors = vendors
  }
  public func discover(interface: NetworkInterface, services: [IPv6: [AdvertisedService]]) async throws -> ScanResult {
    guard !interface.ipv6Subnets.isEmpty else { return ScanResult(devices: [], diagnostics: []) }
    try Task.checkCancellation()
    var devices: [IPv6: Device] = [:]
    var diagnostics: [String] = []
    do {
      for neighbor in try NativeNeighborTable.parseAddresses(snapshot(), interfaceIndex: interface.index, interfaceName: interface.name) {
        guard case .v6(let raw) = neighbor.address, let address = interface.accepts(raw) else { continue }
        devices[address] = Device(address: .v6(address), mac: neighbor.mac, vendor: vendors.vendor(for: neighbor.mac), presence: .neighbor)
      }
    } catch {
      try Task.checkCancellation();
      diagnostics.append("IPv6 neighbor cache was unavailable; Bonjour IPv6 discovery remains available.")
    }
    if devices.isEmpty {
      diagnostics.append("IPv6 neighbor cache had no usable entries; it may be empty or topology access may be restricted.")
    }
    for (raw, observations) in services {
      guard let address = interface.accepts(raw) else { continue }
      var device = devices[address] ?? Device(address: .v6(address), presence: .advertised)
      device.services = observations
      device.hostname = observations.map(\.hostname).first { !$0.isEmpty }
      device.presence = .advertised
      devices[address] = device
    }
    for subnet in interface.ipv6Subnets {
      var device = devices[subnet.address] ?? Device(address: .v6(subnet.address), presence: .thisMac)
      device.presence = .thisMac;
      devices[subnet.address] = device
    }
    if devices.count > 256 { diagnostics.append("IPv6 address limit reached; only the first 256 discovered addresses were examined.") }
    var result: [Device] = []
    var failures = 0
    try await withThrowingTaskGroup(of: (Device, Bool).self) { group in
      var iterator = devices.values.sorted { $0.address < $1.address }.prefix(256).makeIterator()
      func enqueue() {
        guard let device = iterator.next() else { return }
        group.addTask {
          var device = device
          guard device.presence != .thisMac else { return (device, false) }
          do {
            let output = try await runner.run(
              executable: "/sbin/ping6", arguments: ["-B", interface.name, "-n", "-q", "-c", "1", device.address.description],
              timeout: .seconds(2))
            if output.status == 0 { device.presence = .responded }
            return (device, output.status != 0 && output.status != 2)
          } catch is CancellationError { throw CancellationError() } catch CommandError.timedOut { return (device, false) } catch {
            return (device, true)
          }
        }
      }
      for _ in 0..<16 { enqueue() }
      for try await (device, failed) in group {
        try Task.checkCancellation();
        result.append(device);
        if failed { failures += 1 };
        enqueue()
      }
    }
    if failures > 0 {
      diagnostics.append("Some discovered IPv6 addresses could not be probed; cached or advertised evidence was retained.")
    }
    return ScanResult(devices: result.sorted { $0.address < $1.address }, diagnostics: diagnostics)
  }
}
