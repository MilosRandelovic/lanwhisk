import Darwin
import Foundation

public struct IPv6: Hashable, Comparable, Sendable, CustomStringConvertible {
  public let bytes: [UInt8]
  public let scope: String?

  public init?(_ text: String) {
    let parts = text.split(separator: "%", omittingEmptySubsequences: false)
    guard (1...2).contains(parts.count) else { return nil }
    var value = in6_addr()
    guard String(parts[0]).withCString({ inet_pton(AF_INET6, $0, &value) }) == 1 else { return nil }
    let bytes = withUnsafeBytes(of: value) { Array($0) }
    guard bytes[0] != 0xff, bytes.contains(where: { $0 != 0 }), bytes != Array(repeating: 0, count: 15) + [1],
      !(bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 255 && bytes[11] == 255)
    else { return nil }
    let scope = parts.count == 2 ? String(parts[1]) : nil
    if let scope {
      guard !scope.isEmpty, scope.utf8.count <= 32,
        scope.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
      else { return nil }
    }
    self.bytes = bytes
    self.scope = scope
  }

  public var isLinkLocal: Bool { bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 }
  public var unscoped: String {
    var value = in6_addr()
    withUnsafeMutableBytes(of: &value) { $0.copyBytes(from: bytes) }
    var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
    _ = inet_ntop(AF_INET6, &value, &buffer, socklen_t(buffer.count))
    return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }
  public var description: String { unscoped + (scope.map { "%" + $0 } ?? "") }
  public func scoped(to interface: String) -> Self? {
    guard scope == nil || scope == interface else { return nil }
    return Self(unscoped + (isLinkLocal ? "%" + interface : ""))
  }
  public static func < (left: Self, right: Self) -> Bool { left.description < right.description }
}

public enum IPAddress: Hashable, Comparable, Sendable, CustomStringConvertible {
  case v4(IPv4)
  case v6(IPv6)
  public var description: String {
    switch self {
    case .v4(let address): address.description;
    case .v6(let address): address.description
    }
  }
  public var ipv4: IPv4? { if case .v4(let value) = self { value } else { nil } }
  public static func < (left: Self, right: Self) -> Bool {
    switch (left, right) {
    case (.v4(let a), .v4(let b)): a < b
    case (.v4, .v6): true
    case (.v6, .v4): false
    case (.v6(let a), .v6(let b)): a < b
    }
  }
}

public struct IPv6Subnet: Hashable, Sendable {
  public let address: IPv6
  public let prefix: Int
  public init?(address: IPv6, prefix: Int) {
    guard (1...128).contains(prefix) else { return nil }
    self.address = address;
    self.prefix = prefix
  }
  public func contains(_ candidate: IPv6) -> Bool {
    for index in 0..<16 {
      let bits = max(0, min(8, prefix - index * 8))
      let mask: UInt8 = bits == 0 ? 0 : UInt8.max << (8 - bits)
      if address.bytes[index] & mask != candidate.bytes[index] & mask { return false }
    }
    return true
  }
}
