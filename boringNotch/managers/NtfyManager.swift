//
//  NtfyManager.swift
//  boringNotch
//
//  Created by Lucas Varela on 26/04/2026.
//

import Combine
import Defaults
import Foundation
import Network
import SwiftUI

@MainActor
final class NtfyManager: ObservableObject {
    enum AuthenticationState: Equatable {
        case unauthorized
        case authenticated(username: String?)
        case failed(String)
    }

    static let shared = NtfyManager()

    @Published private(set) var networkStatus: NWPath.Status?
    @Published private(set) var authState: AuthenticationState?

    struct HistoryFailure {
        let reason: String
    }
    @Published private(set) var historyFailures: [String: HistoryFailure] = [:]

    @Published private(set) var readSyncFailures: [String: String] = [:]
    private var readTasks: [String: Task<Void, Never>] = [:]

    private let viewModel = NtfyStateViewModel.shared
    private let notifications = NtfyNotifications()
    private let workspace = NSWorkspace.shared
    private let networkMonitor = NWPathMonitor()
    @Published private var sleeping = false
    @Published private(set) var accountKey: String?
    private var canConnect: Bool {
        Defaults[.boringNtfy] && !sleeping && networkStatus == .satisfied
    }

    @Published private var sessionAuthTask: Task<Void, Never>?
    var isRefreshing: Bool { sessionAuthTask != nil }
    var isOffline: Bool { sleeping || (networkStatus != nil && networkStatus != .satisfied) }
    private var httpClient: NtfyHTTPClient?
    private struct TopicConnection {
        let generation = UUID()
        var listener: Task<Void, Never>?
        var caughtUp = false
        var historyRetry: Task<Void, Never>?
        var openedAt: ContinuousClock.Instant?
    }
    private var connections: [String: TopicConnection] = [:]
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        setupSettingsObserver()
        setupSystemStateObservers()
    }

    private func setupSettingsObserver() {
        Defaults.publisher(.boringNtfy)
            .sink { [weak self] state in
                Task { @MainActor [weak self] in
                    if state.newValue {
                        self?.resumeConnections()
                    } else {
                        self?.suspendConnections()
                        self?.notifications.cancel()
                    }
                }
            }
            .store(in: &cancellables)
    }

    private func setupSystemStateObservers() {
        workspace.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sleeping = true
                self?.suspendConnections()
            }
        }

        workspace.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sleeping = false
                self?.resumeConnections()
            }
        }

        networkMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.networkStatus = path.status

                switch path.status {
                case .satisfied:
                    self?.resumeConnections()
                default:
                    self?.suspendConnections()
                }
            }
        }
        networkMonitor.start(queue: DispatchQueue.main)
    }

    func saveAndConnect(server: String, auth: NtfyAuthConfig) async throws {
        let config = try NtfyCredentials.configuration(server: server, auth: auth)
        let client = NtfyHTTPClient(configuration: config)
        let account = try await client.fetchAccount()
        try Task.checkCancellation()
        guard canConnect else { throw URLError(.notConnectedToInternet) }

        // Do not change the active account until validation and the Keychain write succeed.
        try NtfyCredentials.save(config)
        suspendConnections()
        resetAccount()
        sessionAuthTask = Task { [weak self] in
            guard let self else { return }
            await activate(client: client, account: account)
            if !Task.isCancelled { sessionAuthTask = nil }
        }
    }

    func refreshTopics() {
        guard canConnect, !isRefreshing, !Defaults[.ntfyServerURL].isEmpty else { return }
        sessionAuthTask = Task { [weak self] in await self?.loadSubscriptions(manual: true) }
    }

    private func resetAccount() {
        for topic in Array(connections.keys) { disconnect(from: topic) }
        notifications.cancel()
        viewModel.unsubscribeAll()
        httpClient = nil
        historyFailures.removeAll()
        accountKey = nil
        authState = nil
    }

    private func activate(client: NtfyHTTPClient, account: NtfyAccount) async {
        guard !Task.isCancelled, canConnect else { return }
        let key = client.urlBuilder.configuration.origin + "/" + account.username
        let enabled = Set(Defaults[.ntfyEnabledTopics][key] ?? [])
        let subscriptions = account.subscriptions ?? []
        if accountKey == key {
            let current = Set(subscriptions.map(\.id))
            for topic in viewModel.topics where !current.contains(topic.id) {
                disconnect(from: topic.id)
                notifications.discard(topic.id)
                historyFailures.removeValue(forKey: topic.id)
            }
            viewModel.updateSubscriptions(subscriptions, enabled: enabled)
        } else {
            if httpClient != nil { resetAccount() }
            await viewModel.restore(account: key, subscriptions: subscriptions, enabled: enabled)
            guard !Task.isCancelled, canConnect else { return }
        }
        httpClient = client
        authState = .authenticated(username: client.urlBuilder.configuration.auth == .none ? nil : account.username)
        accountKey = key
        resumeConnections()
        for topic in viewModel.topics where topic.isConnected {
            if let connection = connections[topic.id], historyFailures[topic.id] != nil,
               connection.historyRetry == nil {
                let generation = connection.generation
                connections[topic.id]?.historyRetry = Task { [weak self] in
                    await self?.catchUp(topic.id, generation: generation, delay: 1)
                }
            } else {
                flushReads(for: topic.id)
            }
        }
    }

    private func loadSubscriptions(manual: Bool = false) async {
        defer { if !Task.isCancelled { sessionAuthTask = nil } }
        var delay = 1
        while canConnect && !Task.isCancelled {
            do {
                let server = Defaults[.ntfyServerURL]
                let config = try NtfyCredentials.load(server: server)
                let client = NtfyHTTPClient(configuration: config)
                let account = try await client.fetchAccount()
                await activate(client: client, account: account)
                return
            } catch NtfyError.unauthorized {
                if !Task.isCancelled { authState = .unauthorized }
                return
            } catch {
                guard !Task.isCancelled else { return }
                authState = .failed(NtfyError.describe(error))
                guard !manual, Self.retryable(error) else { return }
                await Self.waitBeforeRetry(delay)
                delay = min(delay * 2, 60)
            }
        }
    }

    private static func waitBeforeRetry(_ ceiling: Int) async {
        // Spread reconnects across the upper half of the backoff window.
        let milliseconds = Int.random(in: (ceiling * 500)...(ceiling * 1000))
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }

    private static func retryable(_ error: Error) -> Bool {
        if case NtfyError.httpError(let code) = error { return code == 429 || code >= 500 }
        guard let transport = error as? URLError else { return false }
        switch transport.code {
        case .badURL, .unsupportedURL, .userAuthenticationRequired, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot, .secureConnectionFailed:
            return false
        default:
            return true
        }
    }

    private func suspendConnections() {
        sessionAuthTask?.cancel()
        sessionAuthTask = nil
        for topic in Array(connections.keys) {
            disconnect(from: topic)
        }
    }

    private func resumeConnections() {
        guard canConnect else { return }
        guard httpClient != nil else {
            guard sessionAuthTask == nil, !Defaults[.ntfyServerURL].isEmpty else { return }
            sessionAuthTask = Task { [weak self] in await self?.loadSubscriptions() }
            return
        }
        for topic in viewModel.topics where !topic.isDisabled && connections[topic.id] == nil {
            connect(to: topic.id)
        }
    }

    private func cancelReadSync(for topic: String) {
        readTasks.removeValue(forKey: topic)?.cancel()
        readSyncFailures.removeValue(forKey: topic)
    }

    // Drain in order only after history catches up. A newer message can reuse a sequence.
    func flushReads(for topic: String) {
        guard readTasks[topic] == nil, canConnect, let httpClient,
              connections[topic]?.caughtUp == true,
              viewModel.messages(from: topic).contains(where: \.pendingReadSync) else { return }
        readTasks[topic] = Task {
            defer {
                if !Task.isCancelled { readTasks.removeValue(forKey: topic) }
            }
            var backoff = 2
            while !Task.isCancelled, canConnect,
                  let message = viewModel.messages(from: topic).first(where: \.pendingReadSync) {
                do {
                    try await httpClient.markRead(topic: topic, sequence: message.sequenceKey)
                    guard !Task.isCancelled else { return }
                    viewModel.finishReadSync(topic: topic, id: message.id)
                    readSyncFailures.removeValue(forKey: topic)
                    backoff = 2
                } catch {
                    guard !Task.isCancelled else { return }
                    readSyncFailures[topic] = NtfyError.describe(error)
                    guard Self.retryable(error) else { return }
                    await Self.waitBeforeRetry(backoff)
                    backoff = min(backoff * 2, 60)
                }
            }
        }
    }

    func clearAllHistory(account: String) {
        guard account == accountKey, viewModel.historyAccount == account else { return }
        notifications.cancel()
        for topic in viewModel.topics { cancelReadSync(for: topic.id) }
        historyFailures.removeAll()
        viewModel.clearAllHistory()
    }

    func clearHistory(for topic: String, account: String) {
        guard account == accountKey, viewModel.historyAccount == account else { return }
        cancelReadSync(for: topic)
        notifications.discard(topic)
        historyFailures.removeValue(forKey: topic)
        viewModel.clearHistory(for: topic)
    }

    func toggleConnection(_ isOn: Bool, for topic: String) {
        guard let accountKey else { return }
        var enabled = Set(Defaults[.ntfyEnabledTopics][accountKey] ?? [])
        if isOn {
            enabled.insert(topic)
            viewModel.updateConnectionState(.disconnected, for: topic)
            connect(to: topic)
        } else {
            enabled.remove(topic)
            notifications.discard(topic)
            disconnect(from: topic)
            viewModel.updateConnectionState(.disabled, for: topic)
        }
        Defaults[.ntfyEnabledTopics][accountKey] = enabled.sorted()
    }

    private func disconnect(from topic: String) {
        cancelReadSync(for: topic)
        guard let connection = connections.removeValue(forKey: topic) else { return }
        connection.historyRetry?.cancel()
        connection.listener?.cancel()
        viewModel.updateConnectionState(.disconnected, for: topic)
    }

    private func connect(to topic: String) {
        guard let httpClient, canConnect else { return }
        disconnect(from: topic)
        let connection = TopicConnection()
        let generation = connection.generation
        connections[topic] = connection
        viewModel.updateConnectionState(.connecting, for: topic)

        connections[topic]?.listener = Task { [weak self, httpClient] in
            guard let self else { return }
            var delay = 1
            while !Task.isCancelled, canConnect, connections[topic]?.generation == generation {
                viewModel.updateConnectionState(.connecting, for: topic)
                do {
                    let request = try httpClient.urlBuilder.webSocketRequest(topic: topic)
                    let client = NtfyWebSocketClient(session: httpClient.session)
                    try await client.run(request: request) { [weak self] in
                        await self?.didOpen(topic, generation: generation)
                    } onMessage: { [weak self] data in
                        await self?.handleResponse(data, topic: topic, generation: generation)
                    }
                    return
                } catch {
                    guard !Task.isCancelled, connections[topic]?.generation == generation else { return }
                    connections[topic]?.historyRetry?.cancel()
                    connections[topic]?.historyRetry = nil
                    connections[topic]?.caughtUp = false
                    cancelReadSync(for: topic)
                    viewModel.updateConnectionState(.failed(NtfyError.describe(error)), for: topic)
                    guard Self.retryable(error) else {
                        connections.removeValue(forKey: topic)
                        return
                    }
                    if let opened = connections[topic]?.openedAt, opened.duration(to: .now) >= .seconds(60) {
                        delay = 1
                    }
                    connections[topic]?.openedAt = nil
                    await Self.waitBeforeRetry(delay)
                    delay = min(delay * 2, 60)
                }
            }
        }
    }

    private func didOpen(_ topic: String, generation: UUID) async {
        guard connections[topic]?.generation == generation else { return }
        connections[topic]?.openedAt = .now
        viewModel.updateConnectionState(.connected, for: topic)
        // Drain history before reading queued live frames. Both streams can contain the same event.
        // A live message must not advance the retry cursor past a gap in history.
        await catchUp(topic, generation: generation, delay: 1)
    }

    private func catchUp(_ topic: String, generation: UUID, delay: Int) async {
        guard !Task.isCancelled, let httpClient, connections[topic]?.generation == generation else { return }
        let since = viewModel.historyCursor(for: topic)
        do {
            for try await data in httpClient.streamMessages(topic: topic, since: since) {
                try Task.checkCancellation()
                handleResponse(data, topic: topic, generation: generation)
            }
            guard !Task.isCancelled, connections[topic]?.generation == generation else { return }
            viewModel.setRetryCursor(nil, for: topic)
            historyFailures.removeValue(forKey: topic)
            connections[topic]?.historyRetry = nil
            connections[topic]?.caughtUp = true
            flushReads(for: topic)
        } catch {
            guard !Task.isCancelled, connections[topic]?.generation == generation else { return }
            viewModel.setRetryCursor(since, for: topic)
            historyFailures[topic] = HistoryFailure(reason: NtfyError.describe(error))
            // Keep consuming live frames while retrying the original history cursor.
            connections[topic]?.historyRetry = nil
            guard Self.retryable(error) else { return }
            connections[topic]?.historyRetry = Task { [weak self] in
                await Self.waitBeforeRetry(delay)
                await self?.catchUp(topic, generation: generation, delay: min(delay * 2, 60))
            }
        }
    }

    private func handleResponse(_ data: Data, topic: String, generation: UUID) {
        guard connections[topic]?.generation == generation else { return }
        guard let message = try? JSONDecoder().decode(NtfyMessage.self, from: data), message.topic == topic else { return }

        if viewModel.apply(message), let accountKey {
            notifications.enqueue(message, account: accountKey)
        }
    }
}
