import Foundation
import os
import WaypointCore

/// `LocationSimulating` backed by the Rust core (`WaypointCore.xcframework`).
///
/// Every `wp_*` call blocks until the phone answers, so they all run on one private
/// serial queue and are bridged to async with continuations. Serial matters: it means
/// the session pointer is only ever touched from that queue, so no locks on this side.
final class RustLocationService: LocationSimulating, DeviceDiagnosing, @unchecked Sendable {
    let events: AsyncStream<SessionEvent>
    private let continuation: AsyncStream<SessionEvent>.Continuation

    private let queue = DispatchQueue(label: "waypoint.rust", qos: .userInitiated)
    private let endpoint: @Sendable () throws -> DeviceEndpoint
    /// Only touched on `queue`.
    private var session: OpaquePointer?
    private var watchdog: DispatchSourceTimer?
    /// Only touched on `queue`. The DDI stays mounted until the phone reboots, so
    /// checking once per app launch is enough; a failed open re-checks.
    private var ddiChecked = false

    /// `endpoint` is read at every (re)connect, so importing a new pairing file or
    /// changing the address takes effect on the next Start without recreating this.
    /// Since iOS 26 the phone may pick its RemotePairing port at boot, and finding it
    /// means a port scan (up to a minute). Remember the last good one across launches.
    private static let rpPortKey = "rpPort"
    static func rememberRPPort() {
        let p = wp_rp_get_port()
        if p != 0 { UserDefaults.standard.set(Int(p), forKey: rpPortKey) }
    }

    init(endpoint: @escaping @Sendable () throws -> DeviceEndpoint) {
        wp_rp_set_port(UInt16(clamping: UserDefaults.standard.integer(forKey: Self.rpPortKey)))
        self.endpoint = endpoint
        (events, continuation) = AsyncStream.makeStream(of: SessionEvent.self)
        RustLog.install()
    }

    func setLocation(_ coordinate: Coordinate) async throws {
        try await run {
            try self.openIfNeeded()
            do {
                try self.sendSet(coordinate)
            } catch LocationSimulationError.backend(code: WP_ERR_CLOSED, _) {
                // The connection died since the last call (VPN blip, phone slept).
                // One transparent reconnect; a second failure goes to the UI.
                self.closeSession()
                try self.openIfNeeded()
                try self.sendSet(coordinate)
            }
        }
    }

    func clearLocation() async throws {
        try await run {
            guard let s = self.session else { return }
            // The session stays open on purpose: iOS only lets a new connection
            // in while Wi-Fi is joined, but an open one keeps working without it.
            var err: UnsafeMutablePointer<CChar>?
            let code = wp_session_clear(s, &err)
            // If the connection is already gone the phone has reverted anyway.
            if code != WP_OK && code != WP_ERR_CLOSED {
                throw Self.error(code, err)
            }
            wp_string_free(err)
        }
    }

    /// One-shot device check, for the Setup screen.
    func probe() async throws -> String {
        try await run {
            let ep = try self.endpoint()
            var json: UnsafeMutablePointer<CChar>?
            var err: UnsafeMutablePointer<CChar>?
            let code = ep.rpPairingFile.map { wp_rp_probe(ep.host, $0.path, &json, &err) }
                ?? wp_probe(ep.host, ep.pairingFile.path, &json, &err)
            guard code == WP_OK, let json else { throw Self.error(code, err) }
            defer { wp_string_free(json) }
            Self.rememberRPPort()
            return String(cString: json)
        }
    }

    /// Mount the DDI from `ep.ddiDirectory` if it is not mounted. Returns true if it
    /// had to mount.
    func ensureDDI() async throws -> Bool {
        try await run {
            let ep = try self.endpoint()
            var err: UnsafeMutablePointer<CChar>?
            let code = Self.ensureDDI(ep, &err)
            guard code >= 0 else { throw Self.error(code, err) }
            self.ddiChecked = true
            return code == 1
        }
    }

    // MARK: - queue-only helpers

    private func openIfNeeded() throws {
        if let s = session, !wp_session_is_closed(s) { return }
        closeSession()
        let ep = try endpoint()
        var code: Int32 = 0
        var err: UnsafeMutablePointer<CChar>?
        let started = Date()
        if !ddiChecked {
            try mountDDI(ep)
            ddiChecked = true
        }
        let opened = ep.rpPairingFile.map { wp_rp_session_open(ep.host, $0.path, &code, &err) }
            ?? wp_session_open(ep.host, ep.pairingFile.path, &code, &err)
        guard let s = opened else {
            ddiChecked = false
            throw Self.error(code, err)
        }
        Self.rememberRPPort()
        Logger.rust.info("session open in \(Date().timeIntervalSince(started), format: .fixed(precision: 2)) s")
        session = s
        startWatchdog()
    }

    /// RemotePairing when we have that identity (iOS 27: lockdown sessions are refused
    /// over the loopback), otherwise the lockdown route.
    private static func ensureDDI(_ ep: DeviceEndpoint, _ err: inout UnsafeMutablePointer<CChar>?) -> Int32 {
        if let rp = ep.rpPairingFile {
            return wp_rp_ensure_ddi(ep.host, rp.path, ep.ddiDirectory?.path, &err)
        }
        return wp_ensure_ddi(ep.host, ep.pairingFile.path, ep.ddiDirectory?.path, &err)
    }

    private func mountDDI(_ ep: DeviceEndpoint) throws {
        var err: UnsafeMutablePointer<CChar>?
        let code = Self.ensureDDI(ep, &err)
        guard code >= 0 else { throw Self.error(code, err) }
        if code == 1 { Logger.rust.info("DDI mounted") }
    }

    private func sendSet(_ c: Coordinate) throws {
        guard let s = session else { throw LocationSimulationError.notConnected }
        var err: UnsafeMutablePointer<CChar>?
        let code = wp_session_set(s, WpCoordinate(latitude: c.latitude, longitude: c.longitude), &err)
        guard code == WP_OK else { throw Self.error(code, err) }
    }

    func connect() async throws {
        try await run { try self.openIfNeeded() }
    }

    func disconnect() async {
        _ = try? await run { self.closeSession() }
    }

    private func closeSession() {
        watchdog?.cancel()
        watchdog = nil
        if let s = session {
            session = nil
            wp_session_free(s)
        }
    }

    /// The Rust side re-sends the location every 5 s and ends the session if that
    /// fails. Poll for that here so the UI stops saying "Simulating" when it isn't.
    private func startWatchdog() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in
            guard let self, let s = self.session, wp_session_is_closed(s) else { return }
            self.closeSession()
            self.continuation.yield(.dropped(reason: "the connection to the phone's developer services closed"))
        }
        t.resume()
        watchdog = t
    }

    private func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                cont.resume(with: Result { try work() })
            }
        }
    }

    private static func error(_ code: Int32, _ err: UnsafeMutablePointer<CChar>?) -> Error {
        let message = err.map { String(cString: $0) } ?? "unknown error"
        wp_string_free(err)
        switch code {
        case WP_ERR where message.contains("onnection refused") || message.contains("timed out") || message.contains("No route"):
            return LocationSimulationError.backend(code: code, message: "Can't reach the phone's developer services at \(DeviceEndpoint.loopbackHost). Is the WireGuard Waypoint tunnel on? If it is, toggle it off and on. (\(message))")
        case WP_ERR_DEV_MODE_OFF:
            return LocationSimulationError.backend(code: code, message: "Developer Mode is off. Settings > Privacy & Security > Developer Mode, then reboot.")
        default:
            return LocationSimulationError.backend(code: code, message: message)
        }
    }
}

/// Where the phone's own lockdownd is, and the files needed to talk to it.
struct DeviceEndpoint: Sendable {
    /// LocalDevVPN / StikDebug loopback address.
    static let loopbackHost = "10.7.0.1"

    var host: String = loopbackHost
    var pairingFile: URL
    /// RemotePairing identity (`waypoint-rp pair`). Preferred when present.
    var rpPairingFile: URL? = nil
    var ddiDirectory: URL?
}

enum RustLog {
    static func install() {
        _ = once
    }

    private static let once: Void = {
        // Info, also in Debug builds (which is what people sideload). At debug level
        // idevice dumps RSD handshakes and TSS replies, which carry the device's UDID,
        // ECID and signing tickets, and this log is shareable from Setup.
        let level: Int32 = 3
        _ = wp_set_log_callback({ level, msg in
            guard let msg else { return }
            let s = String(cString: msg)
            LogStore.shared.append(s)
            switch level {
            case 1: Logger.rust.error("\(s, privacy: .public)")
            case 2: Logger.rust.warning("\(s, privacy: .public)")
            case 3: Logger.rust.info("\(s, privacy: .public)")
            default: Logger.rust.debug("\(s, privacy: .public)")
            }
        }, level)
    }()
}

extension Logger {
    static let rust = Logger(subsystem: Bundle.main.bundleIdentifier ?? "waypoint", category: "rust")
}
