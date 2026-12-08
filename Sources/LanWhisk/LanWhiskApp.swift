import AppKit
import Darwin
import LanWhiskApplication
import LanWhiskCore
import LanWhiskSystem
import Security
import SwiftUI

@main struct LanWhiskApp: App {
  @State private var model: ScanModel?
  @State private var startupError: String?

  var body: some Scene {
    WindowGroup {
      Group {
        if let model {
          ContentView(model: model)
        } else if let startupError {
          ContentUnavailableView("LanWhisk couldn’t start", systemImage: "exclamationmark.triangle", description: Text(startupError))
        } else {
          ProgressView().task { configure() }
        }
      }.frame(minWidth: 980, minHeight: 600)
    }.defaultSize(width: 1280, height: 780).commands {
      CommandGroup(replacing: .newItem) {}
      CommandMenu("Scan") {
        Button("Start scan") { model?.scan() }.keyboardShortcut("r").disabled(model?.canStartScan != true)
        Button("Stop scan") { model?.cancel() }.keyboardShortcut(".").disabled(model?.isScanning != true)
        Divider()
        Button("Export CSV…") { model?.export() }.keyboardShortcut("e").disabled(model?.canExport != true)
      }
      CommandGroup(replacing: .help) { Button("About device identification") { model?.showHelp = true } }
    }
  }

  private func configure() {
    NSApplication.shared.setActivationPolicy(.regular)
    do {
      let vendors = try VendorDatabase.bundled(mainBundleURL: Bundle.main.bundleURL)
      let http = BoundedHTTP(session: BoundedHTTP.scanSession())
      model = ScanModel(
        preferences: .standard, vendors: vendors,
        client: LiveScanClient(
          runner: CommandRunner(),
          neighborTable: NativeNeighborTable(
            snapshot: { try NativeNeighborTable.systemSnapshot() }, interfaceIndex: { NativeNeighborTable.systemInterfaceIndex($0) })),
        bonjour: BonjourDiscovery(
          fingerprints: try RecogDatabase.bundled(mainBundleURL: Bundle.main.bundleURL), makeBrowser: { NetServiceBrowser() },
          resolve: { $0.resolve(withTimeout: 4) }), loadInterfaces: { try NetworkInterface.available() },
        sleep: { try await Task.sleep(for: $0) }, now: { Date() },
        keyStore: FingerbankKeyStore(copy: SecItemCopyMatching, add: SecItemAdd, update: SecItemUpdate, remove: SecItemDelete),
        fingerbank: FingerbankClient(http: http, now: { Date() }),
        ssdp: SSDPDiscovery(exchange: { try await SSDPDiscovery.exchange(source: $0) }, http: http),
        ipv6: IPv6Discovery(
          snapshot: { try NativeNeighborTable.systemSnapshot(family: AF_INET6) }, runner: CommandRunner(), vendors: vendors))
    } catch { startupError = "Could not load the bundled identification databases: \(error.localizedDescription)" }
  }
}
