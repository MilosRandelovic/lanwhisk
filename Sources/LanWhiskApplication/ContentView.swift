import AppKit
import LanWhiskCore
import SwiftUI

/// The main window: scan controls, the device table, the inspector and the status bar.
public struct ContentView: View {
  @Bindable var model: ScanModel

  public init(model: ScanModel) { self.model = model }

  public var body: some View {
    VStack(spacing: 0) {
      scanControls
      Divider()
      HSplitView {
        VStack(alignment: .leading, spacing: 0) {
          summary.padding(20)
          deviceTable
        }.frame(minWidth: 640, maxWidth: .infinity, maxHeight: .infinity)
        if model.showInspector {
          VStack(spacing: 0) {
            HStack {
              Text("Device details").font(.headline)
              Spacer()
              Button {
                model.showInspector = false
              } label: {
                Label("Hide device details", systemImage: "sidebar.right").labelStyle(.iconOnly)
              }.buttonStyle(.borderless).help("Hide device details")
            }.padding(16)
            Divider()
            if let device = model.selectedDevice {
              DeviceInspector(device: device, name: model.customName(device), isScanning: model.isScanning) {
                model.saveName($0, device: device)
              }.id(device.id)
            } else {
              ContentUnavailableView(
                "No device selected", systemImage: "sidebar.right",
                description: Text("Select a device to see its identity and advertised services."))
            }
          }.frame(minWidth: 280, idealWidth: 320, maxWidth: 420, maxHeight: .infinity).background(.background.secondary)
        }
      }
      Divider()
      statusBar
    }.navigationTitle("LanWhisk").toolbar {
      ToolbarItemGroup {
        Button {
          model.showIdentificationSettings = true
        } label: {
          Label("Identification settings", systemImage: "slider.horizontal.3")
        }
        Button {
          model.showSavedNames = true
        } label: {
          Label("Saved names", systemImage: "tag")
        }
        Button {
          model.showHelp = true
        } label: {
          Label("Identification help", systemImage: "questionmark.circle")
        }
        Button {
          model.export()
        } label: {
          Label("Export CSV", systemImage: "square.and.arrow.up")
        }.disabled(!model.canExport)
        Button {
          model.showInspector.toggle()
        } label: {
          Label("Toggle inspector", systemImage: "sidebar.right")
        }
      }
    }.searchable(text: $model.search, prompt: "Name, IP, vendor or service").alert(
      "LanWhisk", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
    ) {
      Button("OK") { model.errorMessage = nil }
    } message: {
      Text(model.errorMessage ?? "")
    }.sheet(isPresented: $model.showIdentificationSettings) { IdentificationSettingsView(model: model) }.sheet(isPresented: $model.showHelp)
    { identificationHelp }.sheet(isPresented: $model.showSavedNames) { savedNames }
  }

  private var scanControls: some View {
    HStack(alignment: .bottom, spacing: 16) {
      Image(systemName: "dot.radiowaves.left.and.right").font(.title2).foregroundStyle(.teal).accessibilityHidden(true).frame(height: 28)
      VStack(alignment: .leading, spacing: 4) {
        Text("NETWORK INTERFACE").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
        HStack(spacing: 8) {
          Picker("Network interface", selection: $model.interfaceID) {
            if model.interfaces.isEmpty { Text("No interface available").tag("") }
            ForEach(model.interfaces) { Text($0.title).tag($0.id) }
          }.labelsHidden().fixedSize(horizontal: true, vertical: false).disabled(model.isScanning).onChange(of: model.interfaceID) {
            model.interfaceChanged()
          }
          Button {
            model.refreshInterfaces()
          } label: {
            Image(systemName: "arrow.clockwise")
          }.help("Refresh interfaces").accessibilityLabel("Refresh interfaces").disabled(model.isScanning)
        }.frame(height: 28)
      }
      Divider().frame(height: 48)
      VStack(alignment: .leading, spacing: 4) {
        Text("IPV4 RANGE").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
        TextField("192.168.1.0/24", text: $model.rangeText).textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced)).frame(
          width: 180
        ).accessibilityLabel("IPv4 scan range").disabled(model.isScanning || model.selectedInterface?.address == nil).onSubmit {
          model.scan()
        }.frame(height: 28)
      }
      Spacer()
      Button {
        if model.isScanning { model.cancel() } else { model.scan() }
      } label: {
        Label(
          model.isScanning ? (model.isStopping ? "Stopping…" : "Stop scan") : "Scan network",
          systemImage: model.isScanning ? "stop.fill" : "play.fill"
        ).frame(minWidth: 115)
      }.buttonStyle(.borderedProminent).tint(.teal).disabled(model.selectedInterface == nil || model.isStopping).frame(height: 28)
    }.padding(20)
  }

  private var summary: some View {
    HStack(alignment: .firstTextBaseline) {
      Text("Devices").font(.title2.bold())
      Text("\(model.devices.count)").font(.title2.monospacedDigit()).foregroundStyle(.secondary)
      Spacer()
      if model.isScanning {
        ProgressView().controlSize(.small)
        Text(model.phase).font(.callout).foregroundStyle(.secondary)
      } else if !model.devices.isEmpty {
        Text("\(model.identifiedCount) with identification").font(.callout).foregroundStyle(.secondary)
      }
    }
  }

  private var deviceTable: some View {
    Table(model.filteredDevices, selection: $model.selection) {
      TableColumn("Device") { device in
        HStack(spacing: 10) {
          Image(systemName: device.symbol).foregroundStyle(.teal).frame(width: 22).accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 3) {
            Text(model.displayName(device)).lineLimit(1)
            Text(device.category.label).font(.caption).foregroundStyle(.secondary)
          }.padding(.vertical, 5)
        }
      }.width(min: 170, ideal: 220)
      TableColumn("IP address") { Text($0.id).monospaced() }.width(min: 110, ideal: 120)
      TableColumn("Identification") { device in
        VStack(alignment: .leading, spacing: 3) {
          Text(device.fingerbank?.name ?? device.recognitions.first?.product ?? device.upnp.compactMap(\.model).first ?? "Unknown")
            .lineLimit(2)
          if device.fingerbank != nil {
            Text("Fingerbank cloud").font(.caption).foregroundStyle(.secondary)
          } else if !device.recognitions.isEmpty {
            Text("Recog match").font(.caption).foregroundStyle(.secondary)
          } else if device.upnp.contains(where: { $0.model != nil }) {
            Text("UPnP advertised model").font(.caption).foregroundStyle(.secondary)
          }
        }
      }.width(min: 120, ideal: 180)
      TableColumn("Vendor") { device in
        Text(device.vendor ?? (device.mac.map { MACAddress.isLocal($0) } == true ? "Private address" : "Unknown")).foregroundStyle(
          device.vendor == nil ? .secondary : .primary
        ).lineLimit(1)
      }.width(min: 120, ideal: 170)
      TableColumn("MAC address") { Text($0.mac ?? "Unavailable").font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary) }
        .width(min: 130, ideal: 145)
      TableColumn("Evidence") { device in Text(device.presence.rawValue).font(.caption).foregroundStyle(.secondary) }.width(
        min: 105, ideal: 115)
    }.overlay {
      if model.devices.isEmpty && !model.isScanning {
        ContentUnavailableView {
          Label("Your network, in view", systemImage: "network")
        } description: {
          Text("Choose an interface and scan to discover devices, names and services on your LAN.")
        } actions: {
          Button("Scan network") { model.scan() }.disabled(!model.canStartScan)
        }
      } else if model.filteredDevices.isEmpty && !model.devices.isEmpty {
        ContentUnavailableView.search(text: model.search)
      }
    }
  }

  private var statusBar: some View {
    VStack(alignment: .leading, spacing: 8) {
      if model.isScanning { ProgressView(value: model.progress).tint(.teal).accessibilityLabel("Scan progress") }
      if model.fingerbankEnabled { Text(model.identificationStatus).font(.caption).textSelection(.enabled) }
      ForEach(model.diagnostics, id: \.self) { message in
        Label(message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange).textSelection(.enabled)
      }
      HStack {
        Text(model.phase)
        Spacer()
        if let date = model.lastScan { Text("Last completed \(date.formatted(date: .omitted, time: .shortened))") }
      }.font(.caption).foregroundStyle(.secondary)
    }.padding(.horizontal, 20).padding(.vertical, 12)
  }

  private var savedNames: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Saved device names").font(.title2.bold())
      Text("Remove names for retired devices or old addresses without scanning their network.").foregroundStyle(.secondary)
      List {
        ForEach(model.savedNames, id: \.key) { entry in
          HStack {
            VStack(alignment: .leading) {
              Text(entry.name)
              Text(entry.key).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            Button("Remove", role: .destructive) { model.removeSavedName(key: entry.key) }
          }
        }
      }.overlay { if model.savedNames.isEmpty { Text("No saved names").foregroundStyle(.secondary) } }
      HStack {
        Spacer();
        Button("Done") { model.showSavedNames = false }.keyboardShortcut(.defaultAction)
      }
    }.padding(24).frame(width: 560, height: 420)
  }

  private var identificationHelp: some View {
    VStack(alignment: .leading, spacing: 18) {
      Label("Understanding identification", systemImage: "network").font(.title2.bold())
      Text(
        "LanWhisk combines reverse DNS, Bonjour names and services, advertised model strings, Recog Bonjour hardware fingerprints, and a bundled IEEE MAC vendor database."
      )
      Text(
        "Recog matches supported Apple device-info model IDs to hardware names. Coverage is incomplete, especially for newer models. Matches describe advertised information and can be incorrect or spoofed."
      )
      Link("Rapid7 Recog · BSD-2-Clause", destination: URL(string: "https://github.com/rapid7/recog")!)
      Text(
        "A vendor identifies the network adapter’s registered organization. It does not prove the device’s brand or model. Private or locally administered MAC addresses have no reliable vendor mapping."
      )
      Text(
        "Responded means a device answered ping in this scan. Bonjour means a service was resolved during this scan. Unconfirmed means macOS remembers the device, but this scan has not confirmed it is reachable. Sleeping devices, firewalls, guest Wi-Fi isolation and missing Local Network permission can hide devices or their names."
      )
      Text(
        "The scanner supports IPv4 ranges inside a connected interface’s subnet, up to /22. Bonjour browsing covers common advertised services, not every possible service. IPv6 discovery uses the selected interface’s neighbors and Bonjour addresses with bounded targeted probes. IPv6-only interfaces are supported; IPv6 ranges are never swept. SSDP/UPnP collection uses IPv4. SMB/NetBIOS name queries and active port scanning are not included."
      )
      Text(
        "Allow LanWhisk in System Settings → Privacy & Security → Local Network if macOS asks. Scan results stay in memory; custom names are saved locally. Fingerbank is optional and off by default. If enabled with your own API key, device evidence is sent to Fingerbank; review Identification settings for the fields and retention notice."
      )
      HStack {
        Spacer();
        Button("Done") { model.showHelp = false }.keyboardShortcut(.defaultAction)
      }
    }.padding(28).frame(width: 580)
  }
}

struct DeviceInspector: View {
  let device: Device
  let name: String
  let isScanning: Bool
  let save: (_ name: String) -> Void
  @State private var draft = ""

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 22) {
        VStack(alignment: .leading, spacing: 12) {
          Image(systemName: device.symbol).font(.system(size: 38)).foregroundStyle(.teal)
          Text(name.isEmpty ? device.discoveredName : name).font(.title2.bold()).textSelection(.enabled)
          Text(device.id).font(.system(.body, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
        }
        Divider()
        VStack(alignment: .leading, spacing: 10) {
          Text("IDENTITY").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
          if !device.additionalAddresses.isEmpty {
            detail("Other addresses", device.additionalAddresses.map(\.description).joined(separator: "\n"))
          }
          if let recognition = device.fingerbank {
            detail("Fingerbank identification", recognition.name)
            detail("Source and score", "\(recognition.source) · \(recognition.score)/100")
            if let manufacturer = recognition.manufacturer { detail("Inferred manufacturer", manufacturer) }
            if let operatingSystem = recognition.operatingSystem { detail("Inferred OS", operatingSystem) }
          }
          ForEach(Array(device.upnp.enumerated()), id: \.offset) { _, evidence in
            if let server = evidence.server { detail("SSDP server", server) }
            if let name = evidence.friendlyName { detail("UPnP name", name) }
            if let manufacturer = evidence.manufacturer { detail("UPnP manufacturer", manufacturer) }
            if let model = evidence.model { detail("UPnP model", model) }
          }
          detail("Hostname", device.hostname ?? "Not advertised or resolved")
          detail("Vendor", device.vendor ?? "Unknown")
          detail("MAC address", device.mac ?? "Not available")
          detail("Evidence", device.presence.rawValue)
          if device.presence == .neighbor {
            Text("Known to macOS, but not confirmed by this scan. The device may be asleep, unreachable, or no longer on this network.")
              .font(.caption).foregroundStyle(.secondary)
          }
          if let model = device.model { detail("Advertised model", model) }
          ForEach(device.recognitions, id: \.self) { recognition in
            detail("Recognized hardware", recognition.product)
            detail("Fingerprint source", recognition.source)
            detail("Matched model", recognition.advertisedModel)
          }
          if !device.recognitions.isEmpty || device.fingerbank != nil {
            Text("Matched from advertised information; this is not a verified hardware identity.").font(.caption).foregroundStyle(
              .secondary)
          }
        }
        VStack(alignment: .leading, spacing: 10) {
          Text("CUSTOM NAME").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
          TextField("Give this device a name", text: $draft).textFieldStyle(.roundedBorder).onSubmit { save(draft) }.disabled(isScanning)
          HStack {
            Button("Save name") { save(draft) }.disabled(draft == name)
            if !name.isEmpty {
              Button("Clear") {
                draft = "";
                save("")
              }
            }
          }.disabled(isScanning)
          if isScanning { Text("Finish or stop the scan to edit names.").font(.caption).foregroundStyle(.secondary) }
          Text(
            device.mac == nil
              ? "Saved for this IPv4 address and subnet, or IPv6 address and interface. Address reassignment may assign this name to a different device."
              : "Saved for this MAC address. Private MAC addresses may change."
          ).font(.caption).foregroundStyle(.secondary)
        }
        Divider()
        VStack(alignment: .leading, spacing: 12) {
          Text("ADVERTISED SERVICES").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
          if device.services.isEmpty { Text("No services resolved in this scan.").font(.callout).foregroundStyle(.secondary) }
          ForEach(Array(device.services.enumerated()), id: \.offset) { _, service in
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Text(service.label).font(.callout.weight(.medium));
                Spacer();
                Text(":\(service.port)").monospaced().foregroundStyle(.secondary)
              }
              Text(service.name).font(.caption).textSelection(.enabled)
              Text(service.type).font(.caption2.monospaced()).foregroundStyle(.tertiary)
            }
          }
        }
        Button {
          NSPasteboard.general.clearContents();
          NSPasteboard.general.setString(device.id, forType: .string)
        } label: {
          Label("Copy IP address", systemImage: "doc.on.doc")
        }
      }.padding(24)
    }.onAppear { draft = name }.onChange(of: name) { _, name in draft = name }
  }

  private func detail(_ label: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(label).font(.caption).foregroundStyle(.secondary)
      Text(value).font(.callout).textSelection(.enabled)
    }
  }
}
