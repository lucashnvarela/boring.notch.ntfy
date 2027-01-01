import AppKit
import Combine
import CryptoKit
import Foundation
import Security

/// Stores the bounded snapshots supplied by the topic model, including its replay cursor.
@MainActor
final class NtfyHistory: ObservableObject {
    static let shared = NtfyHistory()

    @Published private(set) var errors: [String: String] = [:]

    private lazy var storage = Storage { [weak self] account, error in
        Task { @MainActor [weak self] in
            self?.errors[account] = error
        }
    }

    private init() {}

    func load(account: String) async throws -> [String: NtfyTopic.Snapshot] {
        try await storage.load(account: account)
    }

    enum SavePolicy {
        case incomingMessage
        case stateChange
        case immediate
    }

    func save(account: String, topics: [String: NtfyTopic.Snapshot], policy: SavePolicy) {
        storage.save(account: account, topics: topics, policy: policy)
    }

    private struct Archive: Codable {
        let version: Int
        let topics: [String: NtfyTopic.Snapshot]
    }

    private enum HistoryError: LocalizedError {
        case invalidArchive
        case keyUnavailable(OSStatus)
        case archiveTooLarge

        var errorDescription: String? {
            switch self {
            case .invalidArchive:
                return String(localized: "Saved message history could not be opened.")
            case .keyUnavailable(let status):
                return String(localized: "Message history key is unavailable (\(String(status))).")
            case .archiveTooLarge:
                return String(localized: "Message history is too large to save.")
            }
        }
    }

    /// Mutable state is confined to this queue. Loads join the same queue as writes.
    private final class Storage: @unchecked Sendable {
        private let queue = DispatchQueue(label: "theboringteam.boringnotch.ntfy-history", qos: .utility)
        private let report: @Sendable (String, String?) -> Void
        private var pending: [String: [String: NtfyTopic.Snapshot]] = [:]
        private var flushDeadline: DispatchTime?
        private var quietUntil = DispatchTime.now()
        private let quietPeriod = DispatchTimeInterval.milliseconds(500)
        private let maximumBatchDelay = DispatchTimeInterval.seconds(2)
        private var terminationObserver: NSObjectProtocol?
        private let maximumArchiveBytes = 32 * 1024 * 1024

        init(report: @escaping @Sendable (String, String?) -> Void) {
            self.report = report
            terminationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                // Normal application termination must drain already queued changes.
                self.queue.sync { self.flushPending() }
            }
        }

        deinit {
            if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
        }

        func save(account: String, topics: [String: NtfyTopic.Snapshot], policy: SavePolicy) {
            queue.async { [self] in
                pending[account] = topics
                if policy == .immediate {
                    flush(account: account)
                    return
                }

                // Only incoming messages may extend the batch. Read state, deletes and
                // cursor changes keep the next scheduled flush even if more messages arrive.
                let now = DispatchTime.now()
                quietUntil = now + quietPeriod
                if flushDeadline == nil {
                    flushDeadline = now + maximumBatchDelay
                    scheduleFlush(at: quietUntil)
                }
                if policy == .stateChange { flushDeadline = now }
            }
        }

        private func scheduleFlush(at time: DispatchTime) {
            queue.asyncAfter(deadline: time) { [weak self] in
                guard let self, let deadline = self.flushDeadline else { return }
                let next = min(deadline, self.quietUntil)
                if next > .now() {
                    self.scheduleFlush(at: next)
                } else {
                    self.flushPending()
                }
            }
        }

        func load(account: String) async throws -> [String: NtfyTopic.Snapshot] {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    do {
                        // Persist a pending snapshot before reading the account again.
                        if let topics = pending[account] {
                            try write(account: account, topics: topics)
                            pending.removeValue(forKey: account)
                        }
                        let topics = try read(account: account)
                        report(account, nil)
                        continuation.resume(returning: topics)
                    } catch {
                        report(account, error.localizedDescription)
                        continuation.resume(throwing: error)
                    }
                }
            }
        }

        private func flushPending() {
            flushDeadline = nil
            for account in Array(pending.keys) { flush(account: account) }
        }

        private func flush(account: String) {
            guard let topics = pending[account] else { return }
            do {
                try write(account: account, topics: topics)
                pending.removeValue(forKey: account)
                report(account, nil)
            } catch {
                // Retain the newest snapshot for the next save, load or termination.
                report(account, error.localizedDescription)
            }
        }

        private func fileURL(account: String, createDirectory: Bool) throws -> URL {
            let manager = FileManager.default
            let support = try manager.url(
                for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: createDirectory
            )
            let directory = support.appendingPathComponent("theboringteam.boringnotch/NtfyHistory", isDirectory: true)
            if createDirectory {
                try manager.createDirectory(
                    at: directory, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            return directory.appendingPathComponent(accountID(account) + ".sealed")
        }

        private func accountID(_ account: String) -> String {
            SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        private func key(account: String, create: Bool) throws -> SymmetricKey {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "theboringteam.boringnotch.ntfy-history",
                kSecAttrAccount as String: accountID(account)
            ]
            var lookup = query
            lookup[kSecReturnData as String] = true
            lookup[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(lookup as CFDictionary, &result)
            if status == errSecSuccess, let bytes = result as? Data, bytes.count == 32 {
                return SymmetricKey(data: bytes)
            }
            guard status == errSecItemNotFound, create else {
                throw HistoryError.keyUnavailable(status == errSecSuccess ? errSecDecode : status)
            }
            let generated = SymmetricKey(size: .bits256)
            var item = query
            item[kSecValueData as String] = generated.withUnsafeBytes { Data($0) }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addition = SecItemAdd(item as CFDictionary, nil)
            if addition == errSecDuplicateItem { return try key(account: account, create: false) }
            guard addition == errSecSuccess else { throw HistoryError.keyUnavailable(addition) }
            return generated
        }

        private func write(account: String, topics: [String: NtfyTopic.Snapshot]) throws {
            let url = try fileURL(account: account, createDirectory: true)
            // NtfyMessage decodes the wire timestamp as seconds since the Unix epoch.
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            let plaintext = try encoder.encode(Archive(version: 1, topics: topics))
            guard plaintext.count <= maximumArchiveBytes else { throw HistoryError.archiveTooLarge }
            // Never replace a missing key while an existing encrypted archive depends on it.
            let secret = try key(account: account, create: !FileManager.default.fileExists(atPath: url.path))
            guard let sealed = try AES.GCM.seal(
                plaintext, using: secret, authenticating: Data(account.utf8)
            ).combined else { throw HistoryError.invalidArchive }
            try sealed.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }

        private func read(account: String) throws -> [String: NtfyTopic.Snapshot] {
            let url = try fileURL(account: account, createDirectory: false)
            guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= maximumArchiveBytes + 1024 else { throw HistoryError.archiveTooLarge }
            let sealed = try Data(contentsOf: url)
            let secret = try key(account: account, create: false)
            let plaintext = try AES.GCM.open(
                AES.GCM.SealedBox(combined: sealed), using: secret,
                authenticating: Data(account.utf8)
            )
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            let archive = try decoder.decode(Archive.self, from: plaintext)
            guard archive.version == 1 else { throw HistoryError.invalidArchive }
            return archive.topics
        }
    }
}
