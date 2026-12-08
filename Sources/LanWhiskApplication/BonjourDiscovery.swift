import Darwin
import Foundation
import LanWhiskCore

@MainActor public final class BonjourDiscovery: NSObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
  public static let serviceTypes = [
    "_airplay._tcp.", "_raop._tcp.", "_smb._tcp.", "_ssh._tcp.", "_http._tcp.", "_https._tcp.", "_ipp._tcp.", "_ipps._tcp.",
    "_printer._tcp.", "_googlecast._tcp.", "_hap._tcp.", "_companion-link._tcp.", "_device-info._tcp.", "_elg._tcp.", "_workstation._tcp.",
    "_sftp-ssh._tcp.", "_rfb._tcp.",
  ]
  private var browsers: [NetServiceBrowser] = []
  private var resolving: [NetService] = []
  private var active = false
  private var onChange: (@MainActor () -> Void)?
  public var recogEnabled = true
  private var interfaceName: String?
  private var interfaceIndex: UInt32 = 0
  public private(set) var ipv6Observations: [IPv6: [AdvertisedService]] = [:]
  private var pending: Set<ObjectIdentifier> = []
  private let fingerprints: RecogDatabase
  private let makeBrowser: @MainActor () -> NetServiceBrowser
  private let resolve: @MainActor (_ service: NetService) -> Void

  public init(
    fingerprints: RecogDatabase, makeBrowser: @escaping @MainActor () -> NetServiceBrowser,
    resolve: @escaping @MainActor (_ service: NetService) -> Void
  ) {
    self.fingerprints = fingerprints
    self.makeBrowser = makeBrowser
    self.resolve = resolve
  }

  public var snapshotDiagnostics: Set<String> {
    var messages = diagnostics
    if !pending.isEmpty {
      messages.insert("Some Bonjour services were still resolving when the scan finished. Scan again for more identification.")
    }
    return messages
  }
  public private(set) var observations: [IPv4: [AdvertisedService]] = [:]
  public private(set) var diagnostics: Set<String> = []

  public func start(interfaceName: String? = nil, interfaceIndex: UInt32 = 0, onChange: (@MainActor () -> Void)? = nil) {
    self.interfaceName = interfaceName
    self.interfaceIndex = interfaceIndex
    ipv6Observations = [:]
    stop()
    self.onChange = onChange
    observations = [:]
    pending = []
    diagnostics = []
    active = true
    for type in Self.serviceTypes {
      let browser = makeBrowser()
      browser.delegate = self
      browsers.append(browser)
      browser.searchForServices(ofType: type, inDomain: "local.")
    }
  }

  public func stop() {
    active = false
    onChange = nil
    browsers.forEach {
      $0.stop();
      $0.delegate = nil
    }
    resolving.forEach {
      $0.stop();
      $0.delegate = nil
    }
    browsers = []
    resolving = []
    pending = []
  }

  public func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
    guard active else { return }
    guard resolving.count < 1024 else {
      diagnostics.insert("Bonjour service limit reached; some services were omitted.");
      return
    }
    resolving.append(service)
    pending.insert(ObjectIdentifier(service))
    service.delegate = self
    resolve(service)
  }

  public func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
    diagnostics.insert(
      "Bonjour discovery was unavailable (\(errorDict[NetService.errorCode]?.intValue ?? 0)). Check Local Network permission in System Settings."
    )
  }

  public func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
    guard active else { return }
    pending.remove(ObjectIdentifier(sender))
    diagnostics.insert("Some Bonjour services could not be resolved.")
  }

  public func netServiceDidResolveAddress(_ sender: NetService) {
    guard active else { return }
    pending.remove(ObjectIdentifier(sender))
    var model: String?
    var recognitionModel: String?
    var friendlyName: String?
    if let data = sender.txtRecordData() {
      let record = NetService.dictionary(fromTXTRecord: data)
      recognitionModel = record["model"].flatMap { String(data: $0, encoding: .utf8) }
      if sender.type == "_googlecast._tcp.", let value = record["fn"], let text = String(data: value, encoding: .utf8) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { friendlyName = trimmed }
      }
      for key in ["model", "md", "ty"] {
        if let value = record[key], let text = String(data: value, encoding: .utf8), !text.isEmpty {
          model = String(text.prefix(256));
          break
        }
      }
    }
    let service = AdvertisedService(
      name: sender.name, type: sender.type, port: sender.port,
      hostname: sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: ".")) ?? "", model: model, friendlyName: friendlyName,
      recognition: recogEnabled && sender.type == "_device-info._tcp."
        ? recognitionModel.flatMap { fingerprints.recognize(model: $0) } : nil)
    let addresses = sender.addresses ?? []
    if addresses.count > 64 { diagnostics.insert("Bonjour service address limit reached; some addresses were omitted.") }
    for data in addresses.prefix(64) {
      if let interfaceName, data.count >= MemoryLayout<sockaddr_in6>.size {
        var socket = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in6.self) }
        if socket.sin6_family == UInt8(AF_INET6) {
          guard socket.sin6_scope_id == 0 || socket.sin6_scope_id == interfaceIndex else { continue }
          var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
          _ = inet_ntop(AF_INET6, &socket.sin6_addr, &buffer, socklen_t(buffer.count))
          if let address = IPv6(String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))?.scoped(
            to: interfaceName)
          {
            guard ipv6Observations[address] != nil || ipv6Observations.count < 1024 else {
              diagnostics.insert("Bonjour IPv6 address limit reached; some addresses were omitted.");
              continue
            }
            if !(ipv6Observations[address] ?? []).contains(service) { ipv6Observations[address, default: []].append(service) }
          }
          continue
        }
      }
      let address: IPv4? = data.withUnsafeBytes { buffer in
        guard buffer.count >= MemoryLayout<sockaddr_in>.size else { return nil }
        let socket = buffer.loadUnaligned(as: sockaddr_in.self)
        guard socket.sin_family == UInt8(AF_INET) else { return nil }
        return IPv4(value: UInt32(bigEndian: socket.sin_addr.s_addr))
      }
      if let address, !(observations[address] ?? []).contains(service) { observations[address, default: []].append(service) }
    }
    onChange?()
  }
}
