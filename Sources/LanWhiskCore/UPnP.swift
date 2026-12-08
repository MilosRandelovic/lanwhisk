import Foundation

public struct UPnPEvidence: Hashable, Sendable {
  public var server: String?
  public var friendlyName: String?
  public var manufacturer: String?
  public var model: String?
  public init(server: String? = nil, friendlyName: String? = nil, manufacturer: String? = nil, model: String? = nil) {
    self.server = server;
    self.friendlyName = friendlyName;
    self.manufacturer = manufacturer;
    self.model = model
  }
}

public struct SSDPResponse: Sendable {
  public let address: IPv4
  public let server: String?
  public let location: URL?
  public init?(data: Data, address: IPv4, range: IPv4Subnet) {
    guard range.contains(address), data.count <= 8192, let text = String(data: data, encoding: .utf8) else { return nil }
    let lines = text.components(separatedBy: "\r\n")
    guard lines.first?.uppercased() == "HTTP/1.1 200 OK" else { return nil }
    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      if line.isEmpty { break }
      guard let colon = line.firstIndex(of: ":") else { return nil }
      let key = line[..<colon].lowercased()
      guard headers[key] == nil else { return nil }
      headers[key] = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
    }
    self.address = address
    server = EvidenceText.bounded(headers["server"], limit: 512)
    location = headers["location"].flatMap { Self.validatedLocation($0, address: address) }
  }
  public static func validatedLocation(_ text: String, address: IPv4) -> URL? {
    guard text.utf8.count <= 2048, let components = URLComponents(string: text), components.scheme == "http", components.user == nil,
      components.password == nil, components.fragment == nil, components.host == address.description,
      (1...65535).contains(components.port ?? 80)
    else { return nil }
    return components.url
  }
}

public enum UPnPDescription {
  public static func parse(_ data: Data) -> UPnPEvidence? {
    guard data.count <= 65536, let text = String(data: data, encoding: .utf8), !text.localizedCaseInsensitiveContains("<!DOCTYPE"),
      !text.localizedCaseInsensitiveContains("<!ENTITY")
    else { return nil }
    let delegate = DescriptionParser()
    let parser = XMLParser(data: data)
    parser.shouldResolveExternalEntities = false
    parser.delegate = delegate
    guard parser.parse(), !delegate.invalid else { return nil }
    return delegate.result
  }
}

private final class DescriptionParser: NSObject, XMLParserDelegate {
  var path: [String] = []
  var text = ""
  var result = UPnPEvidence()
  var invalid = false
  func parser(
    _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]
  ) {
    path.append(name);
    text = ""
    if path.count > 32 {
      invalid = true;
      parser.abortParsing()
    }
  }
  func parser(_ parser: XMLParser, foundCharacters string: String) {
    guard text.utf8.count + string.utf8.count <= 2048 else {
      invalid = true;
      parser.abortParsing();
      return
    }
    text += string
  }
  func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
    if path.count == 3, path[0] == "root", path[1] == "device" {
      let value = EvidenceText.bounded(text, limit: 512)
      switch name {
      case "friendlyName": result.friendlyName = value
      case "manufacturer": result.manufacturer = value
      case "modelName": result.model = value
      default: break
      }
    }
    path.removeLast();
    text = ""
  }
}
