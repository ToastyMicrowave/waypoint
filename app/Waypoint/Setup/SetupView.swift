import SwiftUI
import UniformTypeIdentifiers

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

    enum CheckResult {
        case ok(String)
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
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

    private func check() async {
        guard let d = model.diagnostics else { return }
        checking = true
        defer { checking = false }
        do {
            let mountedNow = try await d.ensureDDI()
            let info = try await d.probe()
            result = .ok((mountedNow ? "DDI mounted just now.\n" : "DDI already mounted.\n") + info)
        } catch {
            result = .failed(error.localizedDescription)
        }
    }
}
