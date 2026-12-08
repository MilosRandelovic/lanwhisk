import Foundation

public enum TopologySigningError: ToolingError, Equatable {
  case capabilityNotAuthorized
  case applicationIdentifiersDiffer
  case teamOrBundleMismatch
  case profileExpired
  case profileNotForRelease

  public var description: String {
    switch self {
    case .capabilityNotAuthorized: "Topology observation must be authorized by both signature and profile"
    case .applicationIdentifiersDiffer: "Signature and profile application identifiers differ"
    case .teamOrBundleMismatch: "Signing team or bundle identifier does not match profile"
    case .profileExpired: "Provisioning profile has expired or has no expiration"
    case .profileNotForRelease: "Provisioning profile is not a Developer ID profile"
    }
  }
}

/// Checks that a signed app and its embedded provisioning profile authorize topology observation.
public enum TopologySigning {
  public static let capability = "com.apple.developer.networking.topology-observation"

  /// A release runs on Macs its profile never listed, so `release` also requires a profile that provisions all devices,
  /// which a Developer ID profile does and a development profile does not.
  public static func verify(metadata: [String: Any], entitlements: [String: Any], profile: [String: Any], now: Date, release: Bool) throws {
    let granted = profile["Entitlements"] as? [String: Any] ?? [:]
    guard isTrue(entitlements[capability]), isTrue(granted[capability]) else { throw TopologySigningError.capabilityNotAuthorized }
    let application = entitlements["com.apple.application-identifier"] as? String ?? ""
    guard !application.isEmpty, application == granted["com.apple.application-identifier"] as? String else {
      throw TopologySigningError.applicationIdentifiersDiffer
    }
    let identifier = metadata["CFBundleIdentifier"] as? String ?? ""
    let team = entitlements["com.apple.developer.team-identifier"] as? String ?? ""
    let teams = profile["TeamIdentifier"] as? [String] ?? []
    guard !team.isEmpty, application == "\(team).\(identifier)", teams.contains(team) else {
      throw TopologySigningError.teamOrBundleMismatch
    }
    guard let expiration = profile["ExpirationDate"] as? Date, expiration > now else { throw TopologySigningError.profileExpired }
    guard !release || isTrue(profile["ProvisionsAllDevices"]) else { throw TopologySigningError.profileNotForRelease }
  }

  /// Reads the app's metadata, its signed entitlements and its decoded profile through `run`, then verifies them.
  /// `run` is given a command line, an executable path followed by its arguments, and returns its standard output.
  public static func verify(app: URL, run: (_ command: [String]) throws -> Data, now: Date, release: Bool) throws {
    let metadata = try plist(Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")))
    // An app signed without entitlements prints nothing, which is an absent capability and not a malformed list.
    let signed = try run(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", app.path])
    let entitlements = signed.isEmpty ? [:] : try plist(signed)
    let profile = try plist(
      run(["/usr/bin/security", "cms", "-D", "-i", app.appendingPathComponent("Contents/embedded.provisionprofile").path]))
    try verify(metadata: metadata, entitlements: entitlements, profile: profile, now: now, release: release)
  }

  private static func plist(_ data: Data) throws -> [String: Any] {
    try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] ?? [:]
  }

  /// Only a property-list boolean `true` counts; the integer 1 and the string "true" do not.
  private static func isTrue(_ value: Any?) -> Bool {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
    return number.boolValue
  }
}
