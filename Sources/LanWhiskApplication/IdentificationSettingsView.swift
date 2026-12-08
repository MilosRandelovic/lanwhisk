import SwiftUI

struct IdentificationSettingsView: View {
  @Bindable var model: ScanModel
  @State private var key = ""
  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Text("Identification").font(.title2.bold())
      Toggle("Recog · offline model recognition", isOn: Binding(get: { model.recogEnabled }, set: { model.setRecogEnabled($0) }))
      Text(
        "Matches supported Bonjour device-info model IDs using the bundled Rapid7 Recog database. After enabling it, scan again to recognize advertised models."
      ).font(.callout).foregroundStyle(.secondary)
      Divider()
      Toggle(
        "Enable Fingerbank and send device evidence",
        isOn: Binding(get: { model.fingerbankEnabled }, set: { model.setFingerbankEnabled($0) }))
      Text(
        "When enabled, a scan sends device MAC addresses, hostnames, Bonjour service types and SSDP server strings to Fingerbank over HTTPS. Your public IP is also visible to the service. Unknown attribute combinations may be retained by Fingerbank. Custom names and local IP addresses are not included in the request body."
      ).font(.callout)
      Text(
        "Uses your own account and quota. Results are inferences; the 0–100 score is Fingerbank’s score, not a verified probability. Switching off cancels pending lookups and removes their results."
      ).font(.callout).foregroundStyle(.secondary)
      HStack {
        Link("Get an API key", destination: URL(string: "https://api.fingerbank.org/login_landing")!)
        Link("Usage and data collection", destination: URL(string: "https://www.fingerbank.org/usage/")!)
      }
      SecureField(model.hasAPIKey ? "Replace saved API key" : "Your Fingerbank API key", text: $key).textFieldStyle(.roundedBorder)
      HStack {
        Button("Save key") {
          model.saveAPIKey(key);
          key = ""
        }.disabled(key.isEmpty)
        Button("Delete key", role: .destructive) { model.deleteAPIKey() }.disabled(!model.hasAPIKey)
        Text(model.hasAPIKey ? "Key stored in Keychain" : "No saved key").font(.caption).foregroundStyle(.secondary)
      }
      Text(model.identificationStatus).font(.callout).textSelection(.enabled)
      Text(
        "Basic discovery, IEEE vendor lookup and raw Bonjour/UPnP evidence remain available with both providers off. IPv6 uses discovered neighbors and Bonjour addresses on the selected interface; it does not sweep IPv6 ranges. SSDP collection currently uses IPv4."
      ).font(.caption).foregroundStyle(.secondary)
      HStack {
        Spacer();
        Button("Done") { model.showIdentificationSettings = false }.keyboardShortcut(.defaultAction)
      }
    }.padding(28).frame(width: 600).onAppear { model.refreshKeyStatus() }
  }
}
