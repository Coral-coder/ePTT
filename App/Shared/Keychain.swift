import Foundation
import Security
import EPTTCore

/// Stores the device identity's private keys. They never leave this device
/// (`ThisDeviceOnly`) and are readable after first unlock so pushes can wake a locked phone.
enum IdentityKeychain {
    private static let service = "app.eptt.identity"
    private static let account = "local-identity-v1"

    /// The Keychain couldn't be read (locked since the phone started): the identity in use is a
    /// throwaway, and nothing may be saved over the real one.
    private(set) static var unavailable = false

    static func loadOrCreate() -> LocalIdentity {
        switch load() {
        case .found(let stored):
            return stored
        case .missing:
            let identity = LocalIdentity.generate()
            save(identity)
            return identity
        case .unreadable:
            unavailable = true
            return LocalIdentity.generate()
        }
    }

    private enum Lookup {
        case found(LocalIdentity), missing, unreadable
    }

    private static func load() -> Lookup {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess else { return .unreadable }
        // Read fine but damaged: nothing to protect, start over.
        guard let data = result as? Data, data.count == 64,
              let identity = try? LocalIdentity(signingSeed: data.prefix(32), keyAgreementSeed: data.suffix(32))
        else { return .missing }
        return .found(identity)
    }

    private static func save(_ identity: LocalIdentity) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        var item = base
        item[kSecValueData as String] = identity.signingSeed + identity.keyAgreementSeed
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }
}

/// An APNs signing key shared among a group of friends, so builds published on a public page do
/// not have to carry it (docs/SETUP.md, "Sharing the push key").
struct PushKey: Codable, Equatable {
    static let uriPrefix = LinkScheme.current + "pushkey/"

    var teamID: String
    var keyID: String
    var pem: String

    init(teamID: String, keyID: String, pem: String) {
        self.teamID = teamID
        self.keyID = keyID
        self.pem = pem
    }

    init(uri: String) throws {
        let uri = LinkScheme.normalize(uri)   // old eptt:// links still work
        guard uri.hasPrefix(PushKey.uriPrefix),
              let data = Data(base64URLEncoded: String(uri.dropFirst(PushKey.uriPrefix.count))) else {
            throw EPTTCore.DecodingError.invalid("push key link")
        }
        self = try JSONDecoder().decode(PushKey.self, from: data)
        _ = try APNsCredentials(teamID: teamID, keyID: keyID, p8PEM: pem) // validate before storing
    }

    var uri: String {
        PushKey.uriPrefix + ((try? JSONEncoder().encode(self)) ?? Data()).base64URLEncoded
    }

    /// The key bundled into this build (TestFlight builds carry one), if any.
    static func fromBundle(_ bundle: Bundle = .main) -> PushKey? {
        guard let teamID = bundle.object(forInfoDictionaryKey: "EPTTAPNsTeamID") as? String, !teamID.isEmpty,
              let keyID = bundle.object(forInfoDictionaryKey: "EPTTAPNsKeyID") as? String, !keyID.isEmpty,
              let url = bundle.url(forResource: "APNsAuthKey", withExtension: "p8"),
              let pem = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return PushKey(teamID: teamID, keyID: keyID, pem: pem)
    }
}

enum PushKeyKeychain {
    private static let service = "app.eptt.pushkey"
    private static let account = "apns-v1"

    static func load() -> PushKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(PushKey.self, from: data)
    }

    static func save(_ key: PushKey?) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard let key, let data = try? JSONEncoder().encode(key) else { return }
        var item = base
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }
}

/// Session prekeys (private keys). Device-only; deleting old ones is what gives forward secrecy.
enum PrekeyKeychain {
    private static let service = "app.eptt.prekeys"
    private static let account = "prekeys-v1"

    static func load() -> PrekeyStore {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
              let store = try? JSONDecoder().decode(PrekeyStore.self, from: data) else { return PrekeyStore() }
        return store
    }

    static func save(_ store: PrekeyStore) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard let data = try? JSONEncoder().encode(store) else { return }
        var item = base
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }
}

/// One-time prekeys (private keys). Device-only, like the prekeys; each is deleted after use.
enum OneTimeKeyKeychain {
    private static let service = "app.eptt.onetimekeys"
    private static let account = "onetimekeys-v1"

    static func load() -> OneTimeKeyStore {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
              let store = try? JSONDecoder().decode(OneTimeKeyStore.self, from: data) else { return OneTimeKeyStore() }
        return store
    }

    static func save(_ store: OneTimeKeyStore) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard let data = try? JSONEncoder().encode(store) else { return }
        var item = base
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }
}

/// The install marker of the one-time pads (docs/PADLINK.md §6.1): 16 random bytes that never
/// leave this device, copied into every pad file. A pad file that carries another marker was
/// made by another install or copied from another phone, and is deleted before any use.
///
/// Not a secret, and it protects nothing by itself: it only tells pad files that belong to
/// this install from ones that do not. Unlike the other items here, every result is checked.
/// Reading "there is no marker" as "the marker could not be read", or the other way round,
/// would either delete good pads or let a restored one be used a second time.
enum PadMarkerKeychain {
    private static let service = "app.eptt.pad"
    private static let account = "install-marker-v1"
    static let length = 16

    enum Lookup: Equatable {
        case found(Data)
        /// No such item: nothing on this install has made a pad yet.
        case missing
        /// The Keychain did not answer (locked since the phone started), or the item is not a
        /// marker. Pads are unavailable for this run: nothing is created, written or deleted.
        case unreadable
    }

    private static var base: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func load() -> Lookup {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess, let data = result as? Data, data.count == length else { return .unreadable }
        return .found(data)
    }

    /// Makes the marker when there is none, and returns the one that is stored: read back
    /// after the write, so what the pad files get is what a later launch will find. Nil if it
    /// could not be stored and read; then no pad is made in this run. Never replaces one.
    static func create() -> Data? {
        var item = base
        item[kSecValueData as String] = Data.random(count: length)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem, case .found(let stored) = load() else { return nil }
        return stored
    }
}

/// A copy of the display name the user chose, so it survives anything that resets the app's
/// saved state (a failed migration, an offload and reinstall). Not secret; the Keychain is just
/// the one store iOS keeps across all of those.
enum NameKeychain {
    private static let service = "app.eptt.profile"
    private static let account = "display-name-v1"

    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let name = String(data: data, encoding: .utf8), !name.isEmpty else { return nil }
        return name
    }

    static func save(_ name: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        var item = base
        item[kSecValueData as String] = Data(name.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }
}
