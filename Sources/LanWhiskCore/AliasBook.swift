import Foundation

public enum AliasError: LocalizedError {
  case invalidData
  case capacity
  public var errorDescription: String? {
    switch self {
    case .invalidData: "Saved device names could not be loaded. Existing preferences were left untouched."
    case .capacity: "The saved-name limit has been reached. Remove a saved name before adding another."
    }
  }
}

public struct AliasBook: Sendable {
  public private(set) var entries: [String: String]
  public init(entries: [String: String]) throws {
    guard entries.count <= 1024, entries.allSatisfy({ $0.key.count <= 256 && $0.value.count <= 128 }) else { throw AliasError.invalidData }
    self.entries = entries
  }
  public mutating func set(_ name: String, for key: String) throws {
    guard key.count <= 256 else { throw AliasError.invalidData }
    let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(128))
    if name.isEmpty {
      entries.removeValue(forKey: key);
      return
    }
    guard entries[key] != nil || entries.count < 1024 else { throw AliasError.capacity }
    entries[key] = name
  }
}
