import Defaults
import Foundation
import Security

@MainActor
enum NtfyCredentials {
    enum CredentialError: LocalizedError {
        case invalidServer
        case insecureServer
        case migrationRequired
        case keychain(OSStatus)

        var errorDescription: String? {
            switch self {
            case .invalidServer:
                return "Enter an HTTP or HTTPS server URL without a path, query or embedded credentials."
            case .insecureServer:
                return "Use HTTPS when sending a password or token."
            case .migrationRequired:
                return "Re-enter your ntfy credentials and save them for the displayed server."
            case .keychain(let status):
                return "Could not access ntfy credentials in Keychain (\(status))."
            }
        }
    }

    private static let service = "theboringteam.boringnotch.ntfy"
    private static let legacyAccount = "legacy-unbound-credentials"

    static func canonicalServer(_ server: String) throws -> String {
        let input = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var url = URLComponents(string: input),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/",
              url.port.map({ (1...65535).contains($0) }) ?? true else {
            throw CredentialError.invalidServer
        }
        url.scheme = scheme
        url.host = host.lowercased()
        url.path = ""
        if url.port == (scheme == "https" ? 443 : 80) { url.port = nil }
        guard let result = url.url?.absoluteString else { throw CredentialError.invalidServer }
        return result
    }

    static func load(server input: String) throws -> NtfyAuthConfig {
        // Legacy settings have no trustworthy server association. Preserve them in
        // Keychain, remove plaintext only after success, and require re-entry.
        let legacy = Defaults[.ntfyAuthentication]
        if legacy != .none {
            try write(try JSONEncoder().encode(legacy), account: legacyAccount)
            Defaults[.ntfyAuthentication] = .none
        }
        let server = try canonicalServer(input)
        if let data = try read(account: server) {
            let auth = try JSONDecoder().decode(NtfyAuthConfig.self, from: data)
            try validate(auth: auth, server: server)
            return auth
        }
        if try read(account: legacyAccount) != nil { throw CredentialError.migrationRequired }
        return .none
    }

    static func save(server: String, auth: NtfyAuthConfig) throws {
        let canonical = try canonicalServer(server)
        try validate(auth: auth, server: canonical)
        // Persist an explicit anonymous configuration too, so it remains distinct
        // from an account whose legacy credentials still require confirmation.
        try write(try JSONEncoder().encode(auth), account: canonical)
        // The newly saved configuration supersedes the legacy secret.
        let status = SecItemDelete(query(account: legacyAccount) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialError.keychain(status)
        }
        Defaults[.ntfyServerURL] = canonical
        Defaults[.ntfyAuthentication] = .none
    }

    private static func validate(auth: NtfyAuthConfig, server: String) throws {
        if auth != .none, URLComponents(string: server)?.scheme != "https" {
            throw CredentialError.insecureServer
        }
    }

    private static func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func read(account: String) throws -> Data? {
        var attributes = query(account: account)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw CredentialError.keychain(status)
        }
        return data
    }

    private static func write(_ data: Data, account: String) throws {
        let attributes = query(account: account)
        let update = [kSecValueData as String: data]
        var status = SecItemUpdate(attributes as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var item = attributes
            item[kSecValueData as String] = data
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CredentialError.keychain(status) }
    }
}
