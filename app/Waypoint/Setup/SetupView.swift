import SwiftUI
import UniformTypeIdentifiers
import WaypointCore

/// One-time setup: pairing file, VPN, DDI, and a connection test.
struct SetupView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var hasPairing = AppFiles.hasPairingFile
    @State private var importing = false
    @State private var importError: String?
    @State private var checking = false
    @State private var result: CheckResult?
    @State private var host = AppFiles.host
    @AppStorage("holdConnection") private var holdConnection = true
    @AppStorage("autoConnect") private var autoConnect = true
    @State private var reminderState: String?
    @AppStorage("autoVPN") private var autoVPN = true
    @AppStorage("vpnShortcutName") private var vpnShortcutName = VPNSwitcher.defaultShortcutName

    enum CheckResult {
        case ok(String)
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if AppFiles.hasRPPairingFile {
                        Label("RemotePairing identity imported (iOS 27 route)", systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                    }
                    Label(hasPairing ? "Pairing file imported" : "No pairing file",
                          systemImage: hasPairing ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(hasPairing ? .green : .orange)
                    Button(hasPairing ? "Replace pairing file…" : "Import pairing file…") { importing = true }
                    if let importError {
                        Text(importError).font(.footnote).foregroundStyle(.red)
                    }
                } header: {
                    Text("1. Pairing file")
                } footer: {
                    Text("Made once on the Mac with `waypoint export-pairing -o waypoint.mobiledevicepairing`, then AirDropped or saved to Files. It holds private keys: it stays on this phone and is excluded from backups.")
                }

                Section {
                    Label(Loopback.isRunning ? "Loopback reflector running on 127.0.0.1:\(Loopback.port)" : "Loopback reflector not running",
                          systemImage: Loopback.isRunning ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(Loopback.isRunning ? .green : .red)
                    if let file = try? Loopback.configFile() {
                        ShareLink(item: file) {
                            Label("Add tunnel to WireGuard…", systemImage: "square.and.arrow.up")
                        }
                    }
                    Link("Get WireGuard on the App Store",
                         destination: URL(string: "https://apps.apple.com/app/wireguard/id1441195209")!)
                    LabeledContent("Device address") {
                        TextField(DeviceEndpoint.loopbackHost, text: $host)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .onSubmit { AppFiles.host = host }
                            .onChange(of: host) { _, v in AppFiles.host = v }
                    }
                    if host != DeviceEndpoint.loopbackHost {
                        Button("Use loopback (\(DeviceEndpoint.loopbackHost))") {
                            host = DeviceEndpoint.loopbackHost
                            AppFiles.host = host
                        }
                    }
                } header: {
                    Text("2. Loopback VPN")
                } footer: {
                    Text("Share the tunnel to WireGuard once, then switch the \"Waypoint\" tunnel on in WireGuard. It sends traffic for \(DeviceEndpoint.loopbackHost) to Waypoint, which bounces it back into the phone. That's how Waypoint reaches the phone's own developer services. Only one VPN can be on at a time, so turn Mullvad and Tailscale off. (LocalDevVPN works too if you have it.)")
                }

                Section {
                    Label(AppFiles.hasDDI ? "Developer Disk Image bundled" : "No Developer Disk Image in this build",
                          systemImage: AppFiles.hasDDI ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(AppFiles.hasDDI ? .green : .red)
                    Button {
                        Task { await check() }
                    } label: {
                        HStack {
                            Text("Test connection and mount DDI")
                            Spacer()
                            if checking { ProgressView() }
                        }
                    }
                    .disabled(checking || !hasPairing || model.diagnostics == nil)
                    if checking, !stage.isEmpty {
                        Text(stage).font(.footnote).foregroundStyle(.secondary)
                    }
                    switch result {
                    case .ok(let s):
                        Text(s).font(.footnote.monospaced()).foregroundStyle(.green)
                    case .failed(let s):
                        Text(s).font(.footnote).foregroundStyle(.red)
                    case nil:
                        EmptyView()
                    }
                } header: {
                    Text("3. Check")
                } footer: {
                    Text("After each reboot the phone needs the Developer Disk Image mounted again. Waypoint does that by itself on Start (it needs internet once for Apple's signing server).")
                }

                Section {
                    Toggle("Stay connected after Stop", isOn: $holdConnection)
                    Toggle("Connect when the iPhone joins Wi-Fi", isOn: $autoConnect)
                        .disabled(!holdConnection)
                } header: {
                    Text("Away from Wi-Fi")
                } footer: {
                    Text("iOS only lets Waypoint connect while the iPhone is joined to a Wi-Fi network, but a connection made on Wi-Fi keeps working on mobile data. With this on, Stop restores your real location but stays connected, so you can Start again anywhere. Uses a little more battery until you tap Disconnect. Auto-connect only happens while Waypoint is open or running in the background, and only if the WireGuard tunnel is already on.")
                }

                Section {
                    Toggle("Switch VPN to WireGuard on Start", isOn: $autoVPN)
                    TextField("Shortcut name", text: $vpnShortcutName)
                        .autocorrectionDisabled()
                        .disabled(!autoVPN)
                } header: {
                    Text("VPN switching")
                } footer: {
                    Text("iOS won't let Waypoint turn on another app's VPN, but a Shortcut can. Make it once: Shortcuts app → + → Add Action → \"Set VPN\" → set it to Connect, VPN: Waypoint → name the shortcut \"\(vpnShortcutName)\". When the tunnel is off, Start runs it, then comes back here. Turning WireGuard on also turns Mullvad or Tailscale off.")
                }

                if let signing = SigningInfo.summary {
                    Section {
                        Label(signing, systemImage: (SigningInfo.daysLeft ?? 9) <= 1 ? "exclamationmark.triangle.fill" : "signature")
                            .foregroundStyle((SigningInfo.daysLeft ?? 9) <= 1 ? .red : .secondary)
                        Button(reminderState ?? "Remind me before it expires") {
                            Task { reminderState = await SigningInfo.scheduleReminders() }
                        }
                    } header: {
                        Text("Signing")
                    } footer: {
                        Text("A free Apple developer account signs apps for 7 days. Reinstalling from the Mac renews it.")
                    }
                }

                Section("Diagnostics") {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let st = wp_loopback_stats()
                        VStack(alignment: .leading, spacing: 4) {
                            Text("WireGuard → Waypoint datagrams: \(st.datagrams)")
                            Text("Handshakes answered: \(st.handshakes)")
                            Text("Packets reflected: \(st.reflected)")
                            Text("Errors: \(st.errors)")
                                .foregroundStyle(st.errors > 0 ? .red : .primary)
                            Text("Device address: \(AppFiles.host)")
                        }
                        .font(.footnote.monospaced())
                    }
                    NavigationLink("Log") { LogView() }
                }
            }
            .navigationTitle("Setup")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.propertyList, .xml, .data, .item]) { res in
                importError = nil
                do {
                    try AppFiles.importPairingFile(from: try res.get())
                    hasPairing = true
                } catch {
                    importError = error.localizedDescription
                }
            }
        }
    }

    @State private var stage = ""

    /// Probe first (15 s timeout): proves the loopback reaches lockdownd. Only then
    /// try the DDI, which can legitimately take a minute (upload + Apple signing).
    private func check() async {
        guard let d = model.diagnostics else { return }
        checking = true
        result = nil
        defer { checking = false; stage = "" }
        do {
            stage = "Connecting to \(AppFiles.host)…"
            LogStore.shared.append("[check] probe \(AppFiles.host)")
            let info = try await d.probe()
            LogStore.shared.append("[check] probe ok: \(info)")
            stage = "Connected. Checking / mounting DDI (can take a minute)…"
            let mountedNow = try await d.ensureDDI()
            LogStore.shared.append("[check] DDI \(mountedNow ? "mounted now" : "already mounted")")
            result = .ok((mountedNow ? "DDI mounted just now.\n" : "DDI already mounted.\n") + info)
        } catch {
            LogStore.shared.append("[check] failed: \(error.localizedDescription)")
            result = .failed("\(stage.isEmpty ? "" : "While: \(stage)\n")\(error.localizedDescription)")
        }
    }
}

struct LogView: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            ScrollView {
                Text(LogStore.shared.text.isEmpty ? "(empty)" : LogStore.shared.text)
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
        }
        .navigationTitle("Log")
        .toolbar {
            ShareLink(item: LogStore.shared.text)
        }
    }
}
