import Darwin
import Foundation
import LanWhiskCore

public protocol NeighborTableReading: Sendable { func neighbors(interface: String) async throws -> [Neighbor] }

public enum NeighborTableError: LocalizedError, Equatable {
  case interfaceUnavailable
  case systemFailure(Int32)
  case oversizedSnapshot
  case changingSnapshot
  case malformedSnapshot
  case noUsableEntries

  public var errorDescription: String? {
    switch self {
    case .interfaceUnavailable: "The selected network interface is no longer available."
    case .systemFailure(let code):
      "macOS could not provide the network topology (system error \(code)). Check Local Network permission and the app’s Network Topology Observation capability."
    case .oversizedSnapshot: "The network topology exceeded the safe snapshot size."
    case .changingSnapshot: "The network topology changed repeatedly while it was being read. Try scanning again."
    case .malformedSnapshot: "macOS returned an invalid network topology snapshot."
    case .noUsableEntries:
      "No usable neighbor MAC addresses were returned for this interface. The cache may be empty, or macOS may be limiting topology access."
    }
  }
}

public struct NativeNeighborTable: NeighborTableReading {
  private let snapshot: @Sendable () throws -> Data
  private let interfaceIndex: @Sendable (_ interface: String) -> UInt32

  public init(snapshot: @escaping @Sendable () throws -> Data, interfaceIndex: @escaping @Sendable (_ interface: String) -> UInt32) {
    self.snapshot = snapshot
    self.interfaceIndex = interfaceIndex
  }

  public func neighbors(interface: String) async throws -> [Neighbor] {
    try Task.checkCancellation()
    let index = interfaceIndex(interface)
    guard index > 0 else { throw NeighborTableError.interfaceUnavailable }
    let data = try snapshot()
    try Task.checkCancellation()
    let neighbors = try Self.parse(data, interfaceIndex: index)
    guard !neighbors.isEmpty else { throw NeighborTableError.noUsableEntries }
    return neighbors
  }

  public static func systemInterfaceIndex(_ interface: String) -> UInt32 { if_nametoindex(interface) }

  // Read in the app process so access is governed by its provisioned topology entitlement.
  public static func systemSnapshot() throws -> Data { try systemSnapshot(family: AF_INET) }

  public static func systemSnapshot(family: Int32) throws -> Data {
    try readSnapshot { buffer, size in
      var query: [Int32] = [CTL_NET, PF_ROUTE, 0, family, NET_RT_FLAGS, RTF_LLINFO]
      let status = sysctl(&query, UInt32(query.count), buffer, &size, nil, 0)
      return (status, errno)
    }
  }

  static func readSnapshot(request: (_ buffer: UnsafeMutableRawPointer?, _ size: inout Int) -> (status: Int32, errorCode: Int32)) throws
    -> Data
  {
    for _ in 0..<3 {
      try Task.checkCancellation()
      var size = 0
      let estimate = request(nil, &size)
      guard estimate.status == 0 else { throw NeighborTableError.systemFailure(estimate.errorCode) }
      guard size <= 8 * 1_024 * 1_024 else { throw NeighborTableError.oversizedSnapshot }
      guard size > 0 else { return Data() }
      var data = Data(count: size)
      let result = data.withUnsafeMutableBytes { buffer in request(buffer.baseAddress, &size) }
      if result.status == 0 {
        guard size <= data.count else { throw NeighborTableError.malformedSnapshot }
        data.count = size
        return data
      }
      guard result.errorCode == ENOMEM else { throw NeighborTableError.systemFailure(result.errorCode) }
    }
    throw NeighborTableError.changingSnapshot
  }

  public static func parse(_ data: Data, interfaceIndex: UInt32) throws -> [Neighbor] {
    try parseAddresses(data, interfaceIndex: interfaceIndex, interfaceName: "").compactMap {
      guard let address = $0.address.ipv4 else { return nil }
      return Neighbor(address: address, mac: $0.mac)
    }
  }

  public static func parseAddresses(_ data: Data, interfaceIndex: UInt32, interfaceName: String) throws -> [IPNeighbor] {
    guard data.count <= 8 * 1_024 * 1_024 else { throw NeighborTableError.oversizedSnapshot }
    let bytes = [UInt8](data)
    let headerSize = MemoryLayout<rt_msghdr>.size
    var offset = 0
    var neighbors: [IPAddress: IPNeighbor] = [:]
    while offset < bytes.count {
      try Task.checkCancellation()
      guard bytes.count - offset >= headerSize else { throw NeighborTableError.malformedSnapshot }
      let header = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: rt_msghdr.self) }
      let length = Int(header.rtm_msglen)
      guard length >= headerSize, length <= bytes.count - offset else { throw NeighborTableError.malformedSnapshot }
      let end = offset + length
      defer { offset = end }
      guard header.rtm_version == RTM_VERSION, header.rtm_type == RTM_GET, header.rtm_flags & RTF_LLINFO != 0,
        header.rtm_flags & (RTF_GATEWAY | RTF_MULTICAST | RTF_BROADCAST) == 0
      else { continue }
      var cursor = offset + headerSize
      var destination: Range<Int>?
      var gateway: Range<Int>?
      for slot in 0..<Int(RTAX_MAX) where header.rtm_addrs & (1 << slot) != 0 {
        guard end - cursor >= 2 else { throw NeighborTableError.malformedSnapshot }
        let addressLength = Int(bytes[cursor])
        // Darwin route sockaddrs use 32-bit alignment, including an empty netmask slot.
        let stride = max(4, (addressLength + 3) & ~3)
        guard addressLength != 1, stride <= end - cursor else { throw NeighborTableError.malformedSnapshot }
        if slot == RTAX_DST { destination = cursor..<(cursor + addressLength) }
        if slot == RTAX_GATEWAY { gateway = cursor..<(cursor + addressLength) }
        cursor += stride
      }
      guard let destination, let gateway else { continue }
      guard destination.count >= 8, gateway.count >= 8 else { throw NeighborTableError.malformedSnapshot }
      // Darwin sockaddr_in stores sin_addr at byte 4. sockaddr_dl stores sdl_index at 2,
      // sdl_nlen/alen/slen at 5/6/7 and sdl_data at 8; the index is native little-endian
      // on supported macOS architectures.
      let addressStart = destination.lowerBound
      let linkStart = gateway.lowerBound
      guard bytes[linkStart + 1] == AF_LINK else { continue }
      let linkIndex = UInt32(bytes[linkStart + 2]) | UInt32(bytes[linkStart + 3]) << 8
      guard linkIndex == interfaceIndex else { continue }
      let nameLength = Int(bytes[linkStart + 5])
      let macLength = Int(bytes[linkStart + 6])
      let selectorLength = Int(bytes[linkStart + 7])
      guard 8 + nameLength + macLength + selectorLength <= gateway.count else { throw NeighborTableError.malformedSnapshot }
      guard macLength == 6 else { continue }
      let macStart = linkStart + 8 + nameLength
      let rawMAC = bytes[macStart..<(macStart + 6)].map { String($0, radix: 16) }.joined(separator: ":")
      guard let mac = MACAddress.normalize(rawMAC), mac != "02:00:00:00:00:00" else { continue }
      let address: IPAddress
      switch Int32(bytes[addressStart + 1]) {
      case AF_INET:
        let value = bytes[(addressStart + 4)..<(addressStart + 8)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard value != 0, value < 0xE000_0000 else { continue }
        address = .v4(IPv4(value: value))
      case AF_INET6:
        guard destination.count >= MemoryLayout<sockaddr_in6>.size else { throw NeighborTableError.malformedSnapshot }
        var socket = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: addressStart, as: sockaddr_in6.self) }
        // Darwin route snapshots can embed a link-local interface index in bytes 2–3.
        var octets = withUnsafeBytes(of: socket.sin6_addr) { Array($0) }
        if octets[0] == 0xfe && octets[1] & 0xc0 == 0x80 {
          let embedded = UInt32(octets[2]) << 8 | UInt32(octets[3])
          guard embedded == 0 || embedded == interfaceIndex, socket.sin6_scope_id == 0 || socket.sin6_scope_id == interfaceIndex else {
            continue
          }
          octets[2] = 0;
          octets[3] = 0
          withUnsafeMutableBytes(of: &socket.sin6_addr) { $0.copyBytes(from: octets) }
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        _ = inet_ntop(AF_INET6, &socket.sin6_addr, &buffer, socklen_t(buffer.count))
        guard
          let ipv6 = IPv6(String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))?.scoped(
            to: interfaceName)
        else { continue }
        address = .v6(ipv6)
      default: continue
      }
      neighbors[address] = IPNeighbor(address: address, mac: mac)
    }
    return neighbors.values.sorted { $0.address < $1.address }
  }
}
