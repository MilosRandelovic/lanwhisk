import Foundation

public enum EvidenceText {
  public static func bounded(_ text: String?, limit: Int) -> String? {
    guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.utf8.count <= limit,
      !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { return nil }
    return text
  }
}
