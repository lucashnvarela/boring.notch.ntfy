import Defaults
import Foundation
import Security

struct NtfyServerConfiguration: Sendable {
    let origin: String
    let auth: NtfyAuthConfig

    fileprivate init(origin: String, auth: NtfyAuthConfig) throws {
        if auth != .none, URLComponents(string: origin)?.scheme != "https" {
            throw NtfyCredentials.CredentialError.insecureServer
        }
        self.origin = origin
        self.auth = auth
    }
}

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
                return String(localized: "Enter only the server URL, e.g. https://ntfy.sh")
            case .insecureServer:
                return String(localized: "Passwords and tokens require HTTPS.")
            case .migrationRequired:
                return String(localized: "Re-enter your credentials for this server.")
            case .keychain(let status):
                return String(localized: "Keychain error (\(String(status)))")
            }
        }
    }

    private static let service = "theboringteam.boringnotch.ntfy"
    private static let legacyAccount = "legacy-unbound-credentials"

    private static func canonicalServer(_ server: String) throws -> String {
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

    static func load(server input: String) throws -> NtfyServerConfiguration {
        let origin = try canonicalServer(input)
        guard origin == (try canonicalServer(Defaults[.ntfyServerURL])) else {
            throw CredentialError.migrationRequired
        }
        try retireLegacySecrets()
        let auth: NtfyAuthConfig
        if let data = try read(account: origin) {
            auth = try JSONDecoder().decode(NtfyAuthConfig.self, from: data)
        } else if Defaults[.ntfyNeedsCredentials] {
            throw CredentialError.migrationRequired
        } else {
            auth = .none
        }
        return try NtfyServerConfiguration(origin: origin, auth: auth)
    }

    static func configuration(server: String, auth: NtfyAuthConfig) throws -> NtfyServerConfiguration {
        try NtfyServerConfiguration(origin: canonicalServer(server), auth: auth)
    }

    static func save(_ config: NtfyServerConfiguration) throws {
        try retireLegacySecrets()
        let current = try? canonicalServer(Defaults[.ntfyServerURL])
        // An older installation may already have a record at the destination.
        // Never reuse it, especially when switching to anonymous access.
        if current != config.origin { try delete(account: config.origin) }
        if config.auth == .none {
            if let current { try delete(account: current) }
        } else {
            try write(try JSONEncoder().encode(config.auth), from: current, to: config.origin)
        }
        Defaults[.ntfyServerURL] = config.origin
        Defaults[.ntfyNeedsCredentials] = false
    }

    // Unbound secrets cannot safely authenticate any origin. Retain only the
    // re-entry requirement, including across interruptions during migration.
    private static func retireLegacySecrets() throws {
        if Defaults[.ntfyAuthentication] != .none {
            Defaults[.ntfyNeedsCredentials] = true
            Defaults[.ntfyAuthentication] = .none
        }
        let legacy = query(account: legacyAccount) as CFDictionary
        let status = SecItemCopyMatching(legacy, nil)
        if status == errSecItemNotFound { return }
        guard status == errSecSuccess else { throw CredentialError.keychain(status) }
        Defaults[.ntfyNeedsCredentials] = true
        try delete(account: legacyAccount)
    }

    private static func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func delete(account: String) throws {
        let status = SecItemDelete(query(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialError.keychain(status)
        }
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

    private static func write(_ data: Data, from current: String?, to origin: String) throws {
        // Replace the origin and secret together. A failed update leaves the
        // previous server usable and never pairs its credentials with a new URL.
        if let current {
            let update: [String: Any] = [kSecAttrAccount as String: origin, kSecValueData as String: data]
            let status = SecItemUpdate(query(account: current) as CFDictionary, update as CFDictionary)
            if status == errSecSuccess { return }
            guard status == errSecItemNotFound else { throw CredentialError.keychain(status) }
        }
        var item = query(account: origin)
        item[kSecValueData as String] = data
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw CredentialError.keychain(status) }
    }
}
