import Foundation

/// Stores the provider API key in a user-private file instead of the login
/// Keychain.
///
/// Why not the Keychain: Skydeck is signed with a local (not Apple-issued)
/// certificate. macOS pins a Keychain item's ACL to the exact binary that
/// created it in that case, so every rebuild popped an "enter the login
/// keychain password" dialog — even after "Always Allow". A file owned by the
/// user (`0600` inside a `0700` folder) is evaluated per user, so a rebuilt
/// app reads it silently. The protection is equivalent to a Keychain item that
/// any process running as this user may open, and the folder is excluded from
/// backups.
struct CredentialStore: Sendable {
    /// Store backed by `~/Library/Application Support/Skydeck`.
    static let live = CredentialStore(directory: CredentialStore.defaultDirectory)

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Skydeck", isDirectory: true)
    }

    static let defaultAccount = "provider.apiKey"

    let directory: URL

    var fileURL: URL {
        directory.appendingPathComponent("credentials.json", isDirectory: false)
    }

    struct LoadOutcome: Sendable {
        var value: String?
        /// Human-readable reason when the file could not be read or decoded.
        var failure: String?
    }

    enum StoreError: Error, LocalizedError {
        case unreadable

        var errorDescription: String? {
            switch self {
            case .unreadable:
                return "The saved key file could not be read. Paste your API key again to replace it."
            }
        }
    }

    private struct Payload: Codable {
        var version: Int
        var secrets: [String: String]
    }

    /// True when a key is present on disk. Cheap and silent.
    func hasSecret(account: String = CredentialStore.defaultAccount) -> Bool {
        guard let value = readPayload()?.secrets[account] else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func loadDetailed(account: String = CredentialStore.defaultAccount) -> LoadOutcome {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return LoadOutcome(value: nil, failure: nil)
        }
        guard let payload = readPayload() else {
            return LoadOutcome(value: nil, failure: StoreError.unreadable.errorDescription)
        }
        return LoadOutcome(value: payload.secrets[account], failure: nil)
    }

    func save(_ value: String, account: String = CredentialStore.defaultAccount) throws {
        var secrets: [String: String]
        if FileManager.default.fileExists(atPath: fileURL.path) {
            guard let payload = readPayload() else { throw StoreError.unreadable }
            secrets = payload.secrets
        } else {
            secrets = [:]
        }
        secrets[account] = value
        try write(Payload(version: 1, secrets: secrets))
    }

    func delete(account: String = CredentialStore.defaultAccount) throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        guard let payload = readPayload() else {
            // A corrupt file with no readable secrets is equivalent to empty.
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        var secrets = payload.secrets
        secrets.removeValue(forKey: account)
        try write(Payload(version: 1, secrets: secrets))
    }

    // MARK: - Private

    private func readPayload() -> Payload? {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return nil }
        return try? JSONDecoder().decode(Payload.self, from: data)
    }

    private func write(_ payload: Payload) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // Tighten an existing directory too.
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var mutableDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableDirectory.setResourceValues(values)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(payload)
        try data.write(to: fileURL, options: [.atomic])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
