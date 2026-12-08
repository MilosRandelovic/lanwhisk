import Foundation

public struct IPv4: Hashable, Comparable, Sendable, CustomStringConvertible {
  public let value: UInt32

  public init?(_ text: String) {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return nil }
    var value: UInt32 = 0
    for part in parts {
      guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let byte = UInt8(part) else { return nil }
      value = (value << 8) | UInt32(byte)
    }
    self.value = value
  }

  public init(value: UInt32) { self.value = value }
  public var description: String { [24, 16, 8, 0].map { String((value >> $0) & 255) }.joined(separator: ".") }
  public static func < (left: Self, right: Self) -> Bool { left.value < right.value }
}

public enum RangeError: LocalizedError, Equatable {
  case invalidCIDR
  case tooLarge
  case outsideInterface

  public var errorDescription: String? {
    switch self {
    case .invalidCIDR: "Enter a valid IPv4 CIDR, such as 192.168.1.0/24."
    case .tooLarge: "Choose a range of /22 or smaller (at most 1,024 addresses)."
    case .outsideInterface: "The scan range must be inside the selected interface’s subnet."
    }
  }
}

public struct IPv4Subnet: Hashable, Sendable, CustomStringConvertible {
  public let network: IPv4
  public let prefix: Int
  public var mask: UInt32 { prefix == 0 ? 0 : UInt32.max << (32 - prefix) }
  public var last: IPv4 { IPv4(value: network.value | ~mask) }
  public var description: String { "\(network)/\(prefix)" }

  public init(address: IPv4, prefix: Int) throws {
    guard (0...32).contains(prefix) else { throw RangeError.invalidCIDR }
    self.prefix = prefix
    let mask: UInt32 = prefix == 0 ? 0 : UInt32.max << (32 - prefix)
    self.network = IPv4(value: address.value & mask)
  }

  public init(_ text: String) throws {
    let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, let address = IPv4(String(parts[0])), let prefix = Int(parts[1]) else { throw RangeError.invalidCIDR }
    try self.init(address: address, prefix: prefix)
  }

  public func contains(_ address: IPv4) -> Bool { address.value & mask == network.value }

  public func hosts(inside interface: IPv4Subnet) throws -> [IPv4] {
    guard prefix >= 22 else { throw RangeError.tooLarge }
    guard interface.contains(network), interface.contains(last) else { throw RangeError.outsideInterface }
    let start = prefix >= 31 ? network.value : network.value + 1
    let end = prefix >= 31 ? last.value : last.value - 1
    return (start...end).map { IPv4(value: $0) }
  }
}
