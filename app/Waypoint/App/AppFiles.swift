import Foundation

/// Files the app keeps in Application Support (backed up, not user-visible).
enum AppFiles {
    static var support: URL {
        let url = URL.applicationSupportDirectory
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The imported pair record. Contains private keys; excluded from backups.
    static var pairingFile: URL { support.appending(path: "pairing.mobiledevicepairing") }

    /// Developer Disk Image (Xcode's iOS_DDI/Restore contents). Bundled at build time
    /// by scripts/bundle-ddi.sh; an imported copy in Application Support wins, so a
    /// newer DDI can be dropped in without rebuilding.
    static var importedDDIDirectory: URL { support.appending(path: "DDI", directoryHint: .isDirectory) }
    static var bundledDDIDirectory: URL? { Bundle.main.url(forResource: "DDI", withExtension: nil) }

    static var ddiDirectory: URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: importedDDIDirectory.appending(path: "BuildManifest.plist").path) {
            return importedDDIDirectory
        }
        return bundledDDIDirectory ?? importedDDIDirectory
    }

    /// RemotePairing identity for iOS 27 (made on the Mac with `waypoint-rp pair`).
    static var rpPairingFile: URL { support.appending(path: "rp-pairing.plist") }
    static var hasRPPairingFile: Bool { FileManager.default.fileExists(atPath: rpPairingFile.path) }

    static var hasPairingFile: Bool {
        FileManager.default.fileExists(atPath: pairingFile.path) || hasRPPairingFile
    }
    static var hasDDI: Bool {
        FileManager.default.fileExists(atPath: ddiDirectory.appending(path: "BuildManifest.plist").path)
    }

    /// Copy a user-picked pair record into place and keep it out of iCloud backups.
    static func importPairingFile(from source: URL) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: source)
        // Two kinds: a lockdown pair record (HostPrivateKey, DeviceCertificate) or a
        // RemotePairing identity from `waypoint-rp pair` (private_key, identifier).
        let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        let dest: URL
        if plist?["HostPrivateKey"] != nil, plist?["DeviceCertificate"] != nil {
            dest = pairingFile
        } else if plist?["private_key"] != nil, plist?["identifier"] != nil {
            dest = rpPairingFile
        } else {
            throw LocationSimulationError.backend(code: -2, message: "That file is neither a lockdown pairing record nor a RemotePairing identity.")
        }
        try data.write(to: dest, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var url = dest
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    /// Where lockdownd is reached. Default: the LocalDevVPN loopback address.
    /// Overridable in Setup (e.g. the phone's own Wi-Fi IP, for experiments).
    static var host: String {
        get {
            // Only accept a well-formed IPv4/IPv6 literal; anything else (half-typed,
            // garbage) falls back to the loopback address instead of failing later.
            let v = UserDefaults.standard.string(forKey: "deviceHost")?.trimmingCharacters(in: .whitespaces) ?? ""
            var v4 = in_addr(), v6 = in6_addr()
            let ok = inet_pton(AF_INET, v, &v4) == 1 || inet_pton(AF_INET6, v, &v6) == 1
            return ok ? v : DeviceEndpoint.loopbackHost
        }
        set { UserDefaults.standard.set(newValue, forKey: "deviceHost") }
    }

    /// Re-apply backup exclusion and data protection (a file copied in by devicectl or
    /// Finder lacks them).
    static func protectPairingFile() {
        for f in [pairingFile, rpPairingFile] where FileManager.default.fileExists(atPath: f.path) {
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: f.path)
            var url = f
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        }
    }

    static func endpoint() throws -> DeviceEndpoint {
        guard hasPairingFile else {
            throw LocationSimulationError.backend(code: -2, message: "No pairing file yet. Import one in Setup.")
        }
        return DeviceEndpoint(host: host, pairingFile: pairingFile,
                              rpPairingFile: hasRPPairingFile ? rpPairingFile : nil,
                              ddiDirectory: hasDDI ? ddiDirectory : nil)
    }
}
