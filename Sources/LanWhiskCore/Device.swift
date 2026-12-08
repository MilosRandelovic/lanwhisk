import Foundation

public struct AdvertisedService: Hashable, Sendable {
  public var name: String
  public var type: String
  public var port: Int
  public var hostname: String
  public var model: String?
  public var friendlyName: String?
  public var recognition: ModelRecognition?

  public init(
    name: String, type: String, port: Int, hostname: String, model: String? = nil, friendlyName: String? = nil,
    recognition: ModelRecognition? = nil
  ) {
    self.name = name
    self.type = type
    self.port = port
    self.hostname = hostname
    self.model = model
    self.friendlyName = friendlyName
    self.recognition = recognition
  }

  public var label: String {
    switch type {
    case "_airplay._tcp.": "AirPlay"
    case "_raop._tcp.": "AirPlay audio"
    case "_smb._tcp.": "File sharing"
    case "_ssh._tcp.": "SSH"
    case "_sftp-ssh._tcp.": "SFTP"
    case "_workstation._tcp.": "Workstation"
    case "_rfb._tcp.": "Screen sharing"
    case "_elg._tcp.": "Elgato accessory"
    case "_http._tcp.": "Web server"
    case "_https._tcp.": "Secure web server"
    case "_ipp._tcp.", "_ipps._tcp.", "_printer._tcp.": "Printer"
    case "_googlecast._tcp.": "Google Cast"
    case "_hap._tcp.": "HomeKit"
    case "_companion-link._tcp.": "Apple companion"
    case "_device-info._tcp.": "Device information"
    default: type
    }
  }
}

public enum DevicePresence: String, Sendable {
  case responded = "Responded"
  case advertised = "Bonjour"
  case ssdp = "SSDP"
  case neighbor = "Unconfirmed"
  case thisMac = "This Mac"
}

public struct Device: Identifiable, Sendable, Equatable {
  public var address: IPAddress
  public var additionalAddresses: [IPAddress] = []
  public var upnp: [UPnPEvidence] = []
  public var fingerbank: FingerbankRecognition?
  public var allAddresses: [IPAddress] { [address] + additionalAddresses }
  public var mac: String?
  public var hostname: String?
  public var vendor: String?
  public var presence: DevicePresence
  public var services: [AdvertisedService]
  public var id: String { address.description }
  public var identityKey: String { mac.map { "mac:\($0)" } ?? "ip:\(address)" }
  public var discoveredName: String {
    if let hostname = DeviceNaming.nonempty(hostname), !DeviceNaming.isOpaque(hostname) { return hostname }
    for service in services {
      for candidate in [service.friendlyName, service.name] {
        if let name = DeviceNaming.nonempty(candidate), !DeviceNaming.isOpaque(name) { return name }
      }
    }
    if let name = upnp.compactMap(\.friendlyName).first { return name }
    return DeviceNaming.nonempty(hostname) ?? services.lazy.compactMap {
      DeviceNaming.nonempty($0.friendlyName) ?? DeviceNaming.nonempty($0.name)
    }.first ?? "Unidentified device"
  }
  public var model: String? { services.compactMap(\.model).first }
  public var recognitions: [ModelRecognition] {
    Array(Set(services.compactMap(\.recognition))).sorted { ($0.product, $0.advertisedModel) < ($1.product, $1.advertisedModel) }
  }
  public var category: DeviceCategory {
    if services.contains(where: { ["_ipp._tcp.", "_ipps._tcp.", "_printer._tcp."].contains($0.type) }) { return .printer }
    if services.contains(where: { $0.type == "_googlecast._tcp." }) { return .cast }
    if services.contains(where: { $0.type == "_airplay._tcp." || $0.type == "_raop._tcp." }) { return .airplay }
    if services.contains(where: { $0.type == "_hap._tcp." }) { return .homeKit }
    if services.contains(where: { $0.type == "_smb._tcp." }) { return .fileServer }
    return .device
  }
  public var symbol: String { category == .device && presence == .thisMac ? "laptopcomputer" : category.symbol }

  public init(
    address: IPv4, mac: String? = nil, hostname: String? = nil, vendor: String? = nil, presence: DevicePresence,
    services: [AdvertisedService] = []
  ) {
    self.address = .v4(address)
    self.mac = mac
    self.hostname = hostname
    self.vendor = vendor
    self.presence = presence
    self.services = services
  }
}

extension Device {
  public init(
    address: IPAddress, mac: String? = nil, hostname: String? = nil, vendor: String? = nil, presence: DevicePresence,
    services: [AdvertisedService] = []
  ) {
    self.address = address;
    self.mac = mac;
    self.hostname = hostname;
    self.vendor = vendor
    self.presence = presence;
    self.services = services
  }
}

public enum MACAddress {
  public static func normalize(_ text: String) -> String? {
    let parts = text.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 6 else { return nil }
    var bytes: [UInt8] = []
    for part in parts {
      guard (1...2).contains(part.count), let byte = UInt8(part, radix: 16) else { return nil }
      bytes.append(byte)
    }
    guard bytes != Array(repeating: 0, count: 6), bytes[0] & 1 == 0 else { return nil }
    return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
  }

  public static func isLocal(_ normalized: String) -> Bool {
    guard let first = UInt8(normalized.prefix(2), radix: 16) else { return false }
    return first & 2 != 0
  }
}

public struct VendorDatabase: Sendable {
  public let entries: [String: String]
  public init(entries: [String: String]) { self.entries = entries }
  public static func bundled(mainBundleURL: URL) throws -> Self {
    let url = try CoreResources.url(name: "vendors", extension: "json", mainBundleURL: mainBundleURL)
    return try Self(entries: JSONDecoder().decode([String: String].self, from: Data(contentsOf: url)))
  }

  public func vendor(for mac: String?) -> String? {
    guard let mac, let normalized = MACAddress.normalize(mac), !MACAddress.isLocal(normalized) else { return nil }
    let digits = normalized.replacingOccurrences(of: ":", with: "")
    for length in [9, 7, 6] { if let vendor = entries[String(digits.prefix(length))] { return vendor } }
    return nil
  }
}

public enum IdentificationMerger {
  public static func merge(devices: [Device], services: [IPv4: [AdvertisedService]], range: IPv4Subnet) -> [Device] {
    var discovered = Dictionary(uniqueKeysWithValues: devices.map { ($0.address, $0) })
    for (address, observations) in services where range.contains(address) && !observations.isEmpty {
      var device = discovered[.v4(address)] ?? Device(address: address, presence: .advertised)
      if device.presence == .neighbor { device.presence = .advertised }
      device.services = observations.sorted { ($0.type, $0.name, $0.port) < ($1.type, $1.name, $1.port) }
      if DeviceNaming.nonempty(device.hostname) == nil {
        let hostnames = device.services.compactMap { DeviceNaming.nonempty($0.hostname) }
        device.hostname = hostnames.first(where: { !DeviceNaming.isOpaque($0) }) ?? hostnames.first
      }
      discovered[.v4(address)] = device
    }
    return discovered.values.sorted { $0.address < $1.address }
  }
}

public enum DeviceCategory: String, Sendable {
  case printer, cast, airplay, homeKit, fileServer, device
  public var label: String {
    switch self {
    case .printer: "Printer"
    case .cast: "Cast device"
    case .airplay: "AirPlay device"
    case .homeKit: "HomeKit accessory"
    case .fileServer: "File server"
    case .device: "Device"
    }
  }
  public var symbol: String {
    switch self {
    case .printer: "printer"
    case .cast, .airplay: "airplay.video"
    case .homeKit: "house"
    case .fileServer: "externaldrive.connected.to.line.below"
    case .device: "network"
    }
  }
}

// Machine identifiers remain available as evidence, but are poor display names when a
// device also advertises a readable name. Limit detection to long hexadecimal IDs.
private enum DeviceNaming {
  static func nonempty(_ text: String?) -> String? {
    guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
    return trimmed
  }

  static func isOpaque(_ name: String) -> Bool {
    var label = name.lowercased().split(separator: ".").first.map(String.init) ?? ""
    if label.hasSuffix("-hap") { label.removeLast(4) }
    let digits = label.replacingOccurrences(of: "-", with: "")
    return digits.count >= 12 && digits.allSatisfy { $0.isASCII && $0.isHexDigit }
  }
}
