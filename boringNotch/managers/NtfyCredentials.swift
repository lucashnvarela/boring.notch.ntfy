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
        try retireLegacySecrets()
        let origin = try canonicalServer(input)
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
        try write(try JSONEncoder().encode(config.auth), account: config.origin)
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
        let deletion = SecItemDelete(legacy)
        guard deletion == errSecSuccess || deletion == errSecItemNotFound else {
            throw CredentialError.keychain(deletion)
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
