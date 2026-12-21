import SwiftUI
import UIKit

/// Bottom sheet-ish panel: coordinates, status, Start / Stop.
struct ControlPanel: View {
    @Environment(AppModel.self) private var model
    @State private var naming = false
    @State private var newName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            statusLine

            if let pin = model.pin {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        if let title = model.pinTitle {
                            Text(title).font(.headline).lineLimit(1)
                        }
                        Text(pin.formatted)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button {
                        newName = model.pinTitle ?? ""
                        naming = true
                    } label: {
                        Image(systemName: model.places.contains(pin) ? "star.fill" : "star")
                    }
                    .disabled(model.places.contains(pin))
                    .accessibilityLabel("Save place")
                    Button {
                        UIPasteboard.general.string = pin.formatted
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .accessibilityLabel("Copy coordinates")
                    Button(role: .destructive) { model.clearPin() } label: {
                        Image(systemName: "mappin.slash")
                    }
                    .accessibilityLabel("Remove pin")
                }
            } else {
                Text("Tap the map or search to drop a pin.")
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Button {
                    Task { await model.start() }
                } label: {
                    Label(startTitle, systemImage: "location.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canStart)

                Button(role: .destructive) {
                    Task {
                        if model.status == .standby { await model.disconnect() } else { await model.stop() }
                    }
                } label: {
                    Label(model.status == .standby ? "Disconnect" : "Stop",
                          systemImage: model.status == .standby ? "link.badge.minus" : "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!canStop)
            }
            .controlSize(.large)

            if let route = model.route {
                RouteControls(route: route)
            }

            if let warning = SigningInfo.warning {
                Text(warning)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let warning = model.backgroundWarning {
                Text(warning)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(radius: 4, y: 2)
        .alert("Save place", isPresented: $naming) {
            TextField("Name", text: $newName)
            Button("Save") {
                if let pin = model.pin {
                    let name = newName.trimmingCharacters(in: .whitespaces)
                    model.places.add(pin, name: name.isEmpty ? pin.formatted : name)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder private var statusLine: some View {
        switch model.status {
        case .idle:
            Label("Real location", systemImage: "location").foregroundStyle(.secondary)
        case .starting:
            HStack { ProgressView(); Text("Setting location…") }
        case .active(let c):
            Label("Simulating \(c.formatted)", systemImage: "location.fill")
                .foregroundStyle(.green)
        case .reconnecting(let attempt, _):
            HStack { ProgressView(); Text("Reconnecting (try \(attempt))…") }
                .foregroundStyle(.orange)
        case .stopping:
            HStack { ProgressView(); Text("Restoring real location…") }
        case .standby:
            Label("Real location · still connected", systemImage: "link")
                .foregroundStyle(.secondary)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        }
    }

    private var startTitle: String {
        model.status.activeCoordinate == nil ? "Start" : "Move here"
    }

    private var canStart: Bool {
        guard let pin = model.pin, !model.status.isBusy else { return false }
        return model.status.activeCoordinate != pin
    }

    private var canStop: Bool {
        // Allowed after a failure too, so you can always try to restore.
        switch model.status {
        case .active, .failed, .reconnecting, .standby: true
        default: false
        }
    }
}

struct RouteControls: View {
    @Environment(AppModel.self) private var model
    let route: GPXRoute

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                Text(route.name).font(.subheadline.bold()).lineLimit(1)
                Spacer()
                Text(String(format: "%.1f / %.1f km", model.routeProgress / 1000, route.length / 1000))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button { model.clearRoute() } label: { Image(systemName: "xmark.circle.fill") }
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Remove route")
            }
            ProgressView(value: route.length > 0 ? model.routeProgress / route.length : 0)
            HStack {
                Picker("Speed", selection: $model.routeSpeed) {
                    ForEach(RouteSpeed.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                Toggle(isOn: $model.routeLoops) { Image(systemName: "repeat") }
                    .toggleStyle(.button)
                Button {
                    if model.isPlayingRoute { model.stopRoute() } else { model.playRoute() }
                } label: {
                    Image(systemName: model.isPlayingRoute ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.status.isBusy)
            }
        }
    }
}
