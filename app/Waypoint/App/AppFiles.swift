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

    /// Unpacked Developer Disk Image (Xcode's iOS_DDI/Restore contents).
    static var ddiDirectory: URL { support.appending(path: "DDI", directoryHint: .isDirectory) }

    static var hasPairingFile: Bool { FileManager.default.fileExists(atPath: pairingFile.path) }
    static var hasDDI: Bool {
        FileManager.default.fileExists(atPath: ddiDirectory.appending(path: "BuildManifest.plist").path)
    }

    static func endpoint() throws -> DeviceEndpoint {
        guard hasPairingFile else {
            throw LocationSimulationError.backend(code: -2, message: "No pairing file yet. Import one in Setup.")
        }
        return DeviceEndpoint(pairingFile: pairingFile, ddiDirectory: hasDDI ? ddiDirectory : nil)
    }
}
