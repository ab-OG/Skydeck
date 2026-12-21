import Foundation
import Testing
@testable import Skydeck

@Suite("Credential store")
struct CredentialStoreTests {
    private func makeTempStore() -> (CredentialStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydeck-credstest-\(UUID().uuidString)", isDirectory: true)
        return (CredentialStore(directory: dir), dir)
    }

    @Test func roundTripWithPrivatePermissions() throws {
        let (store, dir) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(!store.hasSecret())
        let empty = store.loadDetailed()
        #expect(empty.value == nil)
        #expect(empty.failure == nil)

        try store.save("sk-or-v1-abc123")
        #expect(store.hasSecret())
        #expect(store.loadDetailed().value == "sk-or-v1-abc123")

        let filePerms = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)[.posixPermissions] as? Int
        #expect(filePerms == 0o600)
        let dirPerms = try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int
        #expect(dirPerms == 0o700)

        // Saving again replaces the value in place.
        try store.save("sk-or-v1-xyz789")
        #expect(store.loadDetailed().value == "sk-or-v1-xyz789")

        try store.delete()
        #expect(!store.hasSecret())
        #expect(store.loadDetailed().value == nil)
        #expect(store.loadDetailed().failure == nil)
    }

    @Test func corruptFileIsReportedNotSwallowed() throws {
        let (store, dir) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: store.fileURL)

        #expect(!store.hasSecret())
        let outcome = store.loadDetailed()
        #expect(outcome.value == nil)
        #expect(outcome.failure != nil)
        #expect(throws: CredentialStore.StoreError.self) {
            try store.save("sk-or-v1-new")
        }
        // Deleting a corrupt file resets the store so the user can save again.
        try store.delete()
        try store.save("sk-or-v1-new")
        #expect(store.loadDetailed().value == "sk-or-v1-new")
    }

    @Test @MainActor func settingsKeepTheKeyAcrossRebuildsWithoutPrompts() {
        let suite = "skydeck.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let (store, dir) = makeTempStore()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let first = SettingsStore(defaults: defaults, credentials: store)
        #expect(!first.hasStoredAPIKey)
        first.apiKey = "sk-or-v1-once"
        #expect(first.hasStoredAPIKey)
        #expect(first.lastCredentialError == nil)
        #expect(store.loadDetailed().value == "sk-or-v1-once")

        // Simulate a rebuilt app: fresh objects over the same defaults + file.
        let second = SettingsStore(defaults: defaults, credentials: store)
        #expect(second.hasStoredAPIKey)
        second.reconcileAPIKeyState()
        #expect(second.hasStoredAPIKey)
        second.prepareForCredentialRead()
        #expect(second.apiKey == "sk-or-v1-once")
        #expect(second.lastCredentialError == nil)

        // If the file disappears (e.g. manually deleted), the mirror corrects itself.
        try? FileManager.default.removeItem(at: store.fileURL)
        second.reconcileAPIKeyState()
        #expect(!second.hasStoredAPIKey)

        // Clearing through the setter updates mirror and file.
        second.apiKey = "sk-or-v1-again"
        #expect(store.hasSecret())
        second.apiKey = nil
        #expect(!second.hasStoredAPIKey)
        #expect(!store.hasSecret())
    }

    @Test @MainActor func staleMirrorFromOldBuildIsCorrected() {
        let suite = "skydeck.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let (store, dir) = makeTempStore()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        // Old build said "configured" but the new credential file is empty.
        defaults.set(true, forKey: SettingsKeys.apiKeyConfigured)
        let settings = SettingsStore(defaults: defaults, credentials: store)
        #expect(settings.hasStoredAPIKey) // mirror rendered before reconcile
        settings.reconcileAPIKeyState()
        #expect(!settings.hasStoredAPIKey)
        settings.prepareForCredentialRead()
        #expect(settings.apiKey == nil)
        #expect(settings.lastCredentialError == nil)
    }
}
