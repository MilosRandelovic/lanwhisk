import Foundation

public enum DeviceMerger {
  public static func merge(_ devices: [Device]) -> [Device] {
    var result: [Device] = []
    for device in devices.sorted(by: { $0.address < $1.address }) {
      // A matching MAC is useful cross-family evidence; names alone cannot establish identity.
      if let mac = device.mac, let index = result.firstIndex(where: { $0.mac == mac }) {
        var existing = result[index]
        existing.additionalAddresses = Array(Set(existing.additionalAddresses + device.allAddresses)).filter { $0 != existing.address }
          .sorted()
        existing.services = Array(Set(existing.services + device.services)).sorted { ($0.type, $0.name) < ($1.type, $1.name) }
        existing.upnp = Array(Set(existing.upnp + device.upnp)).sorted {
          ($0.server ?? "", $0.model ?? "") < ($1.server ?? "", $1.model ?? "")
        }
        if existing.hostname == nil { existing.hostname = device.hostname }
        if device.presence == .thisMac || (existing.presence != .thisMac && device.presence == .responded)
          || (existing.presence == .neighbor && device.presence != .neighbor)
        {
          existing.presence = device.presence
        }
        result[index] = existing
      } else {
        result.append(device)
      }
    }
    return result
  }
}
