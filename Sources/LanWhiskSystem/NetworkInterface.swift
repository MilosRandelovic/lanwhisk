import Darwin
import Foundation
import LanWhiskCore

public struct NetworkInterface: Identifiable, Hashable, Sendable {
  public var name: String
  public var address: IPv4?
  public var subnet: IPv4Subnet?
  public var ipv6Subnets: [IPv6Subnet] = []
  public var index: UInt32 = 0
  public init(name: String, address: IPv4, subnet: IPv4Subnet) {
    self.name = name;
    self.address = address;
    self.subnet = subnet
  }
  public var id: String { "\(name):\(address?.description ?? "IPv6")" }
  public var title: String { "\(name) · \(address?.description ?? "IPv6")" }
  public var suggestedRange: String {
    guard let address, let subnet else { return "" }
    return (try? IPv4Subnet(address: address, prefix: max(24, subnet.prefix)).description) ?? subnet.description
  }

  static func validated(name: String, address: IPv4, mask: UInt32, family: UInt8, flags: UInt32) throws -> Self? {
    guard family == UInt8(AF_INET), flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0 else { return nil }
    let prefix = mask.nonzeroBitCount
    guard prefix > 0, mask == (UInt32.max << (32 - prefix)) else { return nil }
    return try Self(name: name, address: address, subnet: IPv4Subnet(address: address, prefix: prefix))
  }

  public init(name: String, ipv6Subnets: [IPv6Subnet], index: UInt32) {
    self.name = name;
    self.address = nil;
    self.subnet = nil;
    self.ipv6Subnets = ipv6Subnets;
    self.index = index
  }

  public func accepts(_ address: IPv6) -> IPv6? {
    guard let scoped = address.scoped(to: name), ipv6Subnets.contains(where: { $0.contains(scoped) }) else { return nil }
    return scoped
  }

  struct Record {
    var name: String
    var address: IPAddress
    var mask: [UInt8]
    var flags: UInt32
    var index: UInt32
  }

  static func from(records: [Record]) throws -> [Self] {
    var interfaces: [Self] = []
    var ipv6: [String: [IPv6Subnet]] = [:]
    for record in records {
      guard record.flags & UInt32(IFF_UP) != 0, record.flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0 else { continue }
      switch record.address {
      case .v4(let address):
        guard record.mask.count == 4 else { continue }
        let mask = record.mask.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        if var interface = try validated(name: record.name, address: address, mask: mask, family: UInt8(AF_INET), flags: record.flags) {
          interface.index = record.index;
          interfaces.append(interface)
        }
      case .v6(let raw):
        guard record.mask.count == 16 else { continue }
        let prefix = record.mask.reduce(0) { $0 + $1.nonzeroBitCount }
        guard
          record.mask.enumerated().allSatisfy({ index, byte in
            let bits = max(0, min(8, prefix - index * 8));
            return byte == (bits == 0 ? 0 : UInt8.max << (8 - bits))
          }), let address = raw.scoped(to: record.name), let subnet = IPv6Subnet(address: address, prefix: prefix)
        else { continue }
        ipv6[record.name, default: []].append(subnet)
      }
    }
    for index in interfaces.indices { interfaces[index].ipv6Subnets = ipv6[interfaces[index].name] ?? [] }
    for (name, subnets) in ipv6 where !interfaces.contains(where: { $0.name == name }) {
      interfaces.append(Self(name: name, ipv6Subnets: subnets, index: records.first { $0.name == name }!.index))
    }
    return interfaces.sorted { left, right in
      if left.name.hasPrefix("en") != right.name.hasPrefix("en") { return left.name.hasPrefix("en") }
      return left.id < right.id
    }
  }

  public static func available() throws -> [Self] {
    var pointer: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&pointer) == 0 else { throw POSIXError(.ENETDOWN) }
    defer { freeifaddrs(pointer) }
    var records: [Record] = []
    var cursor = pointer
    while let entry = cursor {
      defer { cursor = entry.pointee.ifa_next }
      let item = entry.pointee
      guard let raw = item.ifa_addr, let mask = item.ifa_netmask else { continue }
      let name = String(cString: item.ifa_name)
      let address: IPAddress
      let maskBytes: [UInt8]
      switch Int32(raw.pointee.sa_family) {
      case AF_INET:
        address = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
          .v4(IPv4(value: UInt32(bigEndian: $0.pointee.sin_addr.s_addr)))
        }
        maskBytes = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { value in
          withUnsafeBytes(of: value.pointee.sin_addr) { Array($0) }
        }
      case AF_INET6:
        var socket = raw.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        _ = inet_ntop(AF_INET6, &socket.sin6_addr, &buffer, socklen_t(buffer.count))
        guard let parsed = IPv6(String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)) else { continue }
        address = .v6(parsed)
        maskBytes = mask.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { value in
          withUnsafeBytes(of: value.pointee.sin6_addr) { Array($0) }
        }
      default: continue
      }
      records.append(Record(name: name, address: address, mask: maskBytes, flags: item.ifa_flags, index: if_nametoindex(name)))
    }
    return try from(records: records)
  }
}
