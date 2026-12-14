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

    static var hasPairingFile: Bool { FileManager.default.fileExists(atPath: pairingFile.path) }
    static var hasDDI: Bool {
        FileManager.default.fileExists(atPath: ddiDirectory.appending(path: "BuildManifest.plist").path)
    }

    /// Copy a user-picked pair record into place and keep it out of iCloud backups.
    static func importPairingFile(from source: URL) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: source)
        // Sanity check: a pair record is a plist with these keys.
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["HostPrivateKey"] != nil, plist["DeviceCertificate"] != nil else {
            throw LocationSimulationError.backend(code: -2, message: "That file is not a pairing record (missing HostPrivateKey / DeviceCertificate).")
        }
        try data.write(to: pairingFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var url = pairingFile
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    /// Re-apply backup exclusion (a file copied in by devicectl or Finder lacks it).
    static func protectPairingFile() {
        guard hasPairingFile else { return }
        var url = pairingFile
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    static func endpoint() throws -> DeviceEndpoint {
        guard hasPairingFile else {
            throw LocationSimulationError.backend(code: -2, message: "No pairing file yet. Import one in Setup.")
        }
        return DeviceEndpoint(pairingFile: pairingFile, ddiDirectory: hasDDI ? ddiDirectory : nil)
    }
}
