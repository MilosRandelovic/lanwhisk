import Foundation
import Security

@MainActor public protocol APIKeyStoring {
  func read() throws -> String?
  func save(_ key: String) throws
  func delete() throws
}

@MainActor public struct FingerbankKeyStore: APIKeyStoring {
  private let copy: (_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
  private let add: (_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
  private let update: (_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus
  private let remove: (_ query: CFDictionary) -> OSStatus
  public init(
    copy: @escaping (_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus,
    add: @escaping (_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus,
    update: @escaping (_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus, remove: @escaping (_ query: CFDictionary) -> OSStatus
  ) {
    self.copy = copy;
    self.add = add;
    self.update = update;
    self.remove = remove
  }
  private var query: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.milosrandelovic.lanwhisk.fingerbank",
      kSecAttrAccount as String: "api-key", kSecAttrSynchronizable as String: false,
    ]
  }
  public func read() throws -> String? {
    var query = query;
    query[kSecReturnData as String] = true;
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = copy(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    try check(status)
    guard let data = result as? Data, let key = String(data: data, encoding: .utf8) else { throw KeyStoreError() }
    return key
  }
  public func save(_ key: String) throws {
    let data = Data(key.utf8)
    let status = update(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if status == errSecItemNotFound {
      var item = query;
      item[kSecValueData as String] = data
      item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
      try check(add(item as CFDictionary, nil))
    } else {
      try check(status)
    }
  }
  public func delete() throws {
    let status = remove(query as CFDictionary);
    if status != errSecItemNotFound { try check(status) }
  }
  private func check(_ status: OSStatus) throws { if status != errSecSuccess { throw KeyStoreError() } }
}

public struct KeyStoreError: LocalizedError {
  public init() {}
  public var errorDescription: String? { "LanWhisk could not access its Fingerbank key in Keychain. Unlock Keychain and try again." }
}
