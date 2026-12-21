import Foundation
import UIKit
import WaypointCore

/// Turns the WireGuard "Waypoint" tunnel on before Waypoint connects.
///
/// Why a Shortcut: iOS doesn't let one app start another app's VPN profile. The
/// Shortcuts app can ("Set VPN" action), and Waypoint can run a shortcut by URL and
/// get control back through an x-callback. The user makes the shortcut once.
@MainActor
enum VPNSwitcher {
    static let defaultShortcutName = "Waypoint VPN"

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "autoVPN") as? Bool ?? true
    }
    static var shortcutName: String {
        let n = UserDefaults.standard.string(forKey: "vpnShortcutName")?.trimmingCharacters(in: .whitespaces) ?? ""
        return n.isEmpty ? defaultShortcutName : n
    }

    private static var pending: CheckedContinuation<Bool, Never>?

    /// Is 10.7.0.1 traffic reaching our reflector right now?
    static func tunnelUp(timeoutMs: UInt32 = 1500) async -> Bool {
        await Task.detached { wp_loopback_tunnel_up(timeoutMs) == 1 }.value
    }

    /// Make sure the tunnel is up, running the shortcut if needed and allowed.
    /// Returns whether the tunnel is up afterwards.
    static func ensureTunnel() async -> Bool {
        Loopback.start()
        if await tunnelUp() { return true }
        guard enabled, UIApplication.shared.applicationState == .active else { return false }
        LogStore.shared.append("[vpn] tunnel down; running shortcut \"\(shortcutName)\"")
        guard await runShortcut() else { return false }
        // iOS needs a moment to bring the tunnel up after the shortcut returns.
        for _ in 0..<6 {
            if await tunnelUp(timeoutMs: 1000) { return true }
        }
        return false
    }

    private static func runShortcut() async -> Bool {
        var c = URLComponents(string: "shortcuts://x-callback-url/run-shortcut")!
        c.queryItems = [
            URLQueryItem(name: "name", value: shortcutName),
            URLQueryItem(name: "x-success", value: "waypoint://vpn-ready"),
            URLQueryItem(name: "x-error", value: "waypoint://vpn-failed"),
            URLQueryItem(name: "x-cancel", value: "waypoint://vpn-failed"),
        ]
        guard let url = c.url else { return false }
        pending?.resume(returning: false)
        return await withCheckedContinuation { cont in
            pending = cont
            UIApplication.shared.open(url) { opened in
                if !opened { finish(false) }
            }
            // Don't hang Start forever if the callback never comes back.
            Task {
                try? await Task.sleep(for: .seconds(30))
                finish(false)
            }
        }
    }

    /// Called from `onOpenURL` with waypoint://vpn-ready or waypoint://vpn-failed.
    static func handle(_ url: URL) {
        guard url.scheme == "waypoint" else { return }
        switch url.host() {
        case "vpn-ready": finish(true)
        case "vpn-failed": finish(false)
        default: break
        }
    }

    private static func finish(_ ok: Bool) {
        pending?.resume(returning: ok)
        pending = nil
    }
}
