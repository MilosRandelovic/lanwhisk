import Foundation

public struct FingerbankEvidence: Encodable, Hashable, Sendable {
  public let mac: String?
  public let hostname: String?
  public let mdnsServices: [String]
  public let upnpServerStrings: [String]
  enum CodingKeys: String, CodingKey {
    case mac, hostname
    case mdnsServices = "mdns_services"
    case upnpServerStrings = "upnp_server_strings"
  }
  public init(device: Device) {
    mac = device.mac.flatMap(MACAddress.normalize)
    hostname = EvidenceText.bounded(device.hostname, limit: 255)
    mdnsServices = Array(
      Set(
        device.services.compactMap { service in
          EvidenceText.bounded(service.type.trimmingCharacters(in: CharacterSet(charactersIn: ".")) + ".local", limit: 255)
        })
    ).sorted().prefix(5).map { $0 }
    upnpServerStrings = Array(Set(device.upnp.compactMap { EvidenceText.bounded($0.server, limit: 512) })).sorted().prefix(5).map { $0 }
  }
  public var isEmpty: Bool { mac == nil && hostname == nil && mdnsServices.isEmpty && upnpServerStrings.isEmpty }
}

public struct FingerbankRecognition: Equatable, Sendable {
  public let name: String
  public let manufacturer: String?
  public let operatingSystem: String?
  public let score: Int
  public var source: String { "Fingerbank cloud" }
  public static func decode(_ data: Data) throws -> Self {
    struct Named: Decodable { var name: String? }
    struct Response: Decodable {
      var device: Named
      var manufacturer: Named?
      var operatingSystem: Named?
      var score: Int
      enum CodingKeys: String, CodingKey {
        case device, manufacturer, score;
        case operatingSystem = "operating_system"
      }
    }
    let result = try JSONDecoder().decode(Response.self, from: data)
    guard let name = EvidenceText.bounded(result.device.name, limit: 512), (0...100).contains(result.score) else {
      throw FingerbankError.invalidResponse
    }
    return Self(
      name: name, manufacturer: EvidenceText.bounded(result.manufacturer?.name, limit: 256),
      operatingSystem: EvidenceText.bounded(result.operatingSystem?.name, limit: 256), score: result.score)
  }
}

public enum FingerbankError: LocalizedError, Equatable {
  case invalidKey, forbidden, rateLimited, unavailable, invalidResponse
  public var errorDescription: String? {
    switch self {
    case .invalidKey: "Fingerbank rejected the API key. Update it in Identification settings."
    case .forbidden: "Fingerbank denied access for this account."
    case .rateLimited: "Fingerbank’s request budget was reached. Try again later."
    case .unavailable: "Fingerbank is unavailable. Local discovery results are still available."
    case .invalidResponse: "Fingerbank returned an invalid response."
    }
  }
}

public protocol FingerbankIdentifying: Sendable {
  func identify(_ evidence: FingerbankEvidence, key: String) async throws -> FingerbankRecognition?
  func clearCache() async
}
