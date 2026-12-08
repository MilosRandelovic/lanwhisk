import Foundation

public enum VendorRegistryError: ToolingError, Equatable {
  case emptyRegistry(String)
  case invalidRow(String)

  public var description: String {
    switch self {
    case .emptyRegistry(let registry): "Empty registry: \(registry)"
    case .invalidRow(let registry): "Invalid registry row in \(registry)"
    }
  }
}

/// Builds the bundled vendor mapping from the IEEE registry CSV files. Normal builds and scans never download them.
public enum VendorRegistry {
  /// Each registry's path segment, file name and assignment length in hexadecimal digits. The path segment is also the
  /// registry's name in `update` and in the errors: `oui` is MA-L, `oui28` is MA-M and `oui36` is MA-S.
  public static let registries: [(registry: String, filename: String, length: Int)] = [
    ("oui", "oui", 6), ("oui28", "mam", 7), ("oui36", "oui36", 9),
  ]

  public static func url(registry: String, filename: String) -> URL {
    URL(string: "https://standards-oui.ieee.org/\(registry)/\(filename).csv")!
  }

  public static func ingest(_ content: String, registry: String, length: Int) throws -> [String: String] {
    guard var rows = parse(content.hasPrefix("\u{FEFF}") ? String(content.dropFirst()) : content) else {
      throw VendorRegistryError.invalidRow(registry)
    }
    guard !rows.isEmpty else { throw VendorRegistryError.emptyRegistry(registry) }
    let header = rows.removeFirst()
    guard !rows.isEmpty else { throw VendorRegistryError.emptyRegistry(registry) }
    guard let assignment = header.firstIndex(of: "Assignment"), let organization = header.firstIndex(of: "Organization Name") else {
      throw VendorRegistryError.invalidRow(registry)
    }
    var entries: [String: String] = [:]
    for row in rows {
      guard row.count > max(assignment, organization) else { throw VendorRegistryError.invalidRow(registry) }
      let prefix = row[assignment].trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
      let vendor = row[organization].trimmingCharacters(in: .whitespacesAndNewlines)
      guard prefix.count == length, prefix.allSatisfy({ $0.isASCII && $0.isHexDigit }), !vendor.isEmpty else {
        throw VendorRegistryError.invalidRow(registry)
      }
      entries[prefix] = vendor
    }
    return entries
  }

  /// Reads every registry's text from `contents`, keyed by registry name, before writing, so a failure leaves the
  /// destination as it was. A registry with no text is an empty registry.
  public static func update(contents: [String: String], destination: URL) throws {
    var entries: [String: String] = [:]
    for (registry, _, length) in registries {
      entries.merge(try ingest(contents[registry] ?? "", registry: registry, length: length)) { _, new in new }
    }
    // The new file is written outside the destination's directory, which the package bundles as resources, so an
    // interrupted refresh leaves nothing there. No test interrupts a refresh; only this placement holds that.
    let staging = try FileManager.default.url(
      for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination.deletingLastPathComponent(), create: true)
    defer { try? FileManager.default.removeItem(at: staging) }
    let replacement = staging.appendingPathComponent(destination.lastPathComponent)
    try encode(entries).write(to: replacement)
    _ = try FileManager.default.replaceItemAt(destination, withItemAt: replacement)
  }

  /// Sorted keys, two-space indent and a trailing newline, so a refresh changes only the entries that changed.
  static func encode(_ entries: [String: String]) throws -> Data {
    var lines: [String] = []
    for (key, vendor) in entries.sorted(by: { $0.key < $1.key }) {
      let value = try JSONSerialization.data(withJSONObject: vendor, options: [.fragmentsAllowed, .withoutEscapingSlashes])
      lines.append("  \"\(key)\": \(String(decoding: value, as: UTF8.self))")
    }
    return Data(("{\n" + lines.joined(separator: ",\n") + "\n}\n").utf8)
  }

  /// Splits CSV text into rows of fields, honouring quoted fields with embedded commas, quotes and line breaks.
  /// A quote opens a quoted field only at the start of a field; inside an unquoted field it is an ordinary character.
  /// Returns nil when a quoted field never closes, because the rest of the file would otherwise become one field, and
  /// when anything but a comma or a line ending follows a closing quotation mark, because a second quotation mark
  /// there would otherwise reopen the field and take the next comma into it.
  static func parse(_ text: String) -> [[String]]? {
    var rows: [[String]] = []
    var row: [String] = []
    var field = ""
    var quoted = false
    // The current row has a field to emit; an empty line has none and is dropped.
    var pending = false
    // The current field has unquoted content, so a quotation mark in it is literal.
    var started = false
    // The current field was quoted and has closed, so only a comma or a line ending may follow.
    var closed = false
    var index = text.unicodeScalars.startIndex
    let scalars = text.unicodeScalars
    func endRow() {
      if pending {
        row.append(field)
        rows.append(row)
      }
      row = []
      field = ""
      pending = false
      started = false
      closed = false
    }
    while index < scalars.endIndex {
      let scalar = scalars[index]
      let next = scalars.index(after: index)
      if quoted {
        if scalar == "\"" {
          if next < scalars.endIndex, scalars[next] == "\"" {
            field.unicodeScalars.append("\"")
            index = scalars.index(after: next)
            continue
          }
          quoted = false
          closed = true
        } else {
          field.unicodeScalars.append(scalar)
        }
      } else if scalar == "," {
        row.append(field)
        field = ""
        pending = true
        started = false
        closed = false
      } else if scalar == "\n" || scalar == "\r" {
        // A CRLF ends the row at its first character; the second ends an empty row, which is dropped.
        endRow()
      } else if closed {
        return nil
      } else if scalar == "\"", !started {
        quoted = true
        pending = true
      } else {
        field.unicodeScalars.append(scalar)
        pending = true
        started = true
      }
      index = scalars.index(after: index)
    }
    guard !quoted else { return nil }
    endRow()
    return rows
  }
}
