import Foundation

public struct ModelRecognition: Hashable, Sendable {
  public let product: String
  public let vendor: String
  public let deviceType: String
  public let advertisedModel: String
  public var source: String { "Rapid7 Recog (Bonjour model)" }
}

/// Matches the pinned Recog device-info rules against model TXT values, never hostnames or MACs.
public struct RecogDatabase: Sendable {
  private struct Rule: Sendable {
    let expression: NSRegularExpression
    let product: String
    let vendor: String
    let deviceType: String
  }
  private let rules: [Rule]

  public init(xml: Data) throws {
    let delegate = FingerprintParser()
    let parser = XMLParser(data: xml)
    parser.delegate = delegate
    guard parser.parse(), delegate.validRoot else { throw CocoaError(.fileReadCorruptFile) }
    rules = try delegate.fingerprints.map { fingerprint in
      guard !fingerprint.pattern.isEmpty, fingerprint.flags == nil, let product = fingerprint.parameters["hw.product"], !product.isEmpty,
        fingerprint.staticParameters, let expression = try? NSRegularExpression(pattern: fingerprint.pattern)
      else { throw CocoaError(.fileReadCorruptFile) }
      return Rule(
        expression: expression, product: product, vendor: fingerprint.parameters["hw.vendor"] ?? "",
        deviceType: fingerprint.parameters["hw.device"] ?? "")
    }
    guard !rules.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
  }

  public static func bundled(mainBundleURL: URL) throws -> Self {
    let url = try CoreResources.url(name: "recog-mdns", extension: "xml", mainBundleURL: mainBundleURL)
    return try Self(xml: Data(contentsOf: url))
  }

  public func recognize(model: String) -> ModelRecognition? {
    // A DNS-SD TXT constituent is at most 255 bytes; bound untrusted matching input as well.
    guard !model.isEmpty, model.utf8.count <= 255 else { return nil }
    let value = "model=" + model
    let range = NSRange(value.startIndex..<value.endIndex, in: value)
    guard let rule = rules.first(where: { $0.expression.firstMatch(in: value, range: range) != nil }) else { return nil }
    return ModelRecognition(product: rule.product, vendor: rule.vendor, deviceType: rule.deviceType, advertisedModel: model)
  }
}

private final class FingerprintParser: NSObject, XMLParserDelegate {
  struct Fingerprint {
    var pattern: String
    var flags: String?
    var parameters: [String: String] = [:]
    var staticParameters = true
  }
  var validRoot = false
  var fingerprints: [Fingerprint] = []
  private var current: Fingerprint?

  func parser(
    _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]
  ) {
    switch elementName {
    case "fingerprints": validRoot = attributes["matches"] == "mdns.device-info.txt"
    case "fingerprint": current = Fingerprint(pattern: attributes["pattern"] ?? "", flags: attributes["flags"])
    case "param":
      if let name = attributes["name"], name.hasPrefix("hw.") {
        current?.parameters[name] = attributes["value"] ?? ""
        if attributes["pos"] != "0" { current?.staticParameters = false }
      }
    default: break
    }
  }

  func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
    if elementName == "fingerprint" {
      if let current, !current.parameters.isEmpty { fingerprints.append(current) }
      current = nil
    }
  }
}
