import Foundation

enum CoreResources {
  static func url(name: String, extension fileExtension: String, mainBundleURL: URL) throws -> URL {
    let resources: Bundle?
    if mainBundleURL.pathExtension == "app" {
      resources = Bundle(url: mainBundleURL)?.resourceURL.flatMap { Bundle(url: $0.appendingPathComponent("LanWhisk_LanWhiskCore.bundle")) }
    } else {
      resources = Bundle.module
    }
    guard let url = resources?.url(forResource: name, withExtension: fileExtension) else { throw CocoaError(.fileNoSuchFile) }
    return url
  }
}
