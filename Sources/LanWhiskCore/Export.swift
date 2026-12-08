import Foundation

public enum CSVExport {
  public static func render(devices: [Device], names: [String: String]) -> String {
    let header = [
      "IP address", "Custom name", "Hostname", "MAC address", "Vendor", "Evidence", "Category", "Model", "Services", "Recognized hardware",
      "Recognition source", "Recognition model evidence", "Other IP addresses", "UPnP evidence", "Fingerbank identification",
      "Fingerbank source", "Fingerbank score",
    ]
    let rows = devices.sorted { $0.address < $1.address }.map { device in
      [
        device.address.description, names[device.identityKey] ?? "", device.hostname ?? "", device.mac ?? "", device.vendor ?? "",
        device.presence.rawValue, device.category.label, device.model ?? "",
        device.services.map { service in
          let name = service.friendlyName.map { "\($0) [\(service.name)]" } ?? service.name
          return "\(name) (\(service.type):\(service.port))"
        }.joined(separator: "; "), device.recognitions.map(\.product).joined(separator: "; "),
        device.recognitions.map(\.source).joined(separator: "; "), device.recognitions.map(\.advertisedModel).joined(separator: "; "),
        device.additionalAddresses.map(\.description).joined(separator: "; "),
        device.upnp.map { [$0.server, $0.friendlyName, $0.manufacturer, $0.model].compactMap { $0 }.joined(separator: " | ") }.joined(
          separator: "; "), device.fingerbank?.name ?? "", device.fingerbank?.source ?? "",
        device.fingerbank.map { String($0.score) } ?? "",
      ]
    }
    return ([header] + rows).map { $0.map(escape).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
  }

  private static func escape(_ value: String) -> String {
    // Spreadsheet apps evaluate formula prefixes even inside quoted CSV fields.
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    let safe = trimmed.first.map { "=+-@".contains($0) } == true || value.first == "\t" || value.first == "\r" ? "'" + value : value
    return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
  }
}
