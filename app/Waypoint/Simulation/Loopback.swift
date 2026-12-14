import CryptoKit
import Foundation
import WaypointCore

/// The in-app half of the loopback VPN. The official WireGuard app is the other half:
/// it gets a config whose only peer is this reflector on 127.0.0.1, and routes only
/// 10.7.0.1 into it. See rust-core/crates/waypoint-ffi/src/loopback.rs for why.
enum Loopback {
    static let port: UInt16 = 51830
    static let tunnelAddress = "10.7.0.10"

    struct Keys: Codable {
        /// Ours (the reflector's).
        var serverPrivate: Data
        /// The WireGuard app's. Only needed to write its config.
        var clientPrivate: Data

        var serverPublic: Data {
            (try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: serverPrivate))?.publicKey.rawRepresentation ?? Data()
        }
        var clientPublic: Data {
            (try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: clientPrivate))?.publicKey.rawRepresentation ?? Data()
        }
    }

    private static var keysURL: URL { AppFiles.support.appending(path: "loopback-keys.json") }

    /// Generated once per install. They only authenticate a tunnel that never leaves
    /// the phone, so a file (excluded from backup) is enough; no Keychain needed.
    static var keys: Keys {
        if let d = try? Data(contentsOf: keysURL), let k = try? JSONDecoder().decode(Keys.self, from: d) {
            return k
        }
        let k = Keys(serverPrivate: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
                     clientPrivate: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        if let d = try? JSONEncoder().encode(k) {
            try? d.write(to: keysURL, options: .atomic)
            var url = keysURL
            var v = URLResourceValues()
            v.isExcludedFromBackup = true
            try? url.setResourceValues(v)
        }
        return k
    }

    /// Start the reflector (idempotent). Call at launch and on returning to foreground.
    @discardableResult
    static func start() -> Bool {
        let k = keys
        let r = k.serverPrivate.withUnsafeBytes { sp in
            k.clientPublic.withUnsafeBytes { cp in
                wp_loopback_start(port, sp.bindMemory(to: UInt8.self).baseAddress,
                                  cp.bindMemory(to: UInt8.self).baseAddress)
            }
        }
        return r > 0
    }

    static var isRunning: Bool { wp_loopback_is_running() }

    /// The tunnel config to import into the WireGuard app.
    static var wireGuardConfig: String {
        let k = keys
        return """
        [Interface]
        PrivateKey = \(k.clientPrivate.base64EncodedString())
        Address = \(tunnelAddress)/32

        [Peer]
        PublicKey = \(k.serverPublic.base64EncodedString())
        AllowedIPs = \(DeviceEndpoint.loopbackHost)/32
        Endpoint = 127.0.0.1:\(port)
        PersistentKeepalive = 25

        """
    }

    /// Written to a temp file named so WireGuard shows the tunnel as "Waypoint".
    static func configFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "Waypoint.conf")
        try wireGuardConfig.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
