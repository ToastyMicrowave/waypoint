import SwiftUI
import UIKit

/// Bottom sheet-ish panel: coordinates, status, Start / Stop.
struct ControlPanel: View {
    @Environment(AppModel.self) private var model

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
                    Task { await model.stop() }
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!canStop)
            }
            .controlSize(.large)

            if let warning = model.backgroundWarning {
                Text(warning)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(radius: 4, y: 2)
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
        case .stopping:
            HStack { ProgressView(); Text("Restoring real location…") }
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
        case .active, .failed: true
        default: false
        }
    }
}
