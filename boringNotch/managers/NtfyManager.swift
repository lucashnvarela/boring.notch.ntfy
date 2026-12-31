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
        case authenticated
        case failed(String)
    }

    static let shared = NtfyManager()

    @Published private(set) var networkStatus: NWPath.Status?
    @Published private(set) var authState: AuthenticationState?

    private let viewModel = NtfyStateViewModel.shared
    private let coordinator = BoringViewCoordinator.shared
    private let workspace = NSWorkspace.shared
    private let networkMonitor = NWPathMonitor()
    private var sleeping = false
    private var accountKey: String?
    private var canConnect: Bool {
        Defaults[.boringNtfy] && !sleeping && networkStatus == .satisfied
    }

    private var sessionAuthTask: Task<Void, Never>?
    private var httpClient: NtfyHTTPClient?
    private struct TopicConnection {
        let generation = UUID()
        var listener: Task<Void, Never>?
        var openedAt: ContinuousClock.Instant?
    }
    private var connections: [String: TopicConnection] = [:]
    private var messagesQueue: [NtfyMessage] = []
    private let flushSignal = PassthroughSubject<Void, Never>()
    private var flushQueueTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        setupSettingsObserver()
        setupSystemStateObservers()
        setupMessagesQueue()
    }

    private func setupSettingsObserver() {
        Defaults.publisher(.boringNtfy)
            .sink { [weak self] state in
                Task { @MainActor [weak self] in
                    if state.newValue {
                        self?.resumeConnections()
                    } else {
                        self?.suspendConnections()
                        self?.cancelMessagesQueue()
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

    private func setupMessagesQueue() {
        flushSignal
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] in
                Task { @MainActor [weak self] in
                    guard case nil = self?.flushQueueTask else { return }

                    self?.flushQueueTask = Task { @MainActor [weak self] in
                        defer { self?.flushQueueTask = nil }
                        await self?.flushQueue()
                    }
                }
            }
            .store(in: &cancellables)
    }

    private func cancelMessagesQueue() {
        flushQueueTask?.cancel()
        flushQueueTask = nil

        messagesQueue.removeAll()
        viewModel.resetBatch()
    }

    private func flushQueue() async {
        while !Task.isCancelled, !messagesQueue.isEmpty {
            defer { viewModel.resetBatch() }

            guard let topic = messagesQueue.first?.topic else { break }
            let batch = messagesQueue.filter { $0.topic == topic }

            let shouldNotify = viewModel.commitBatch(batch)
            messagesQueue.removeAll { $0.topic == topic }

            if shouldNotify && Defaults[.ntfyEnableSneakPeek] { await showSneakPeek() }
        }
    }

    func restartSession() {
        suspendConnections()
        cancelMessagesQueue()
        viewModel.unsubscribeAll()
        httpClient = nil
        accountKey = nil
        authState = nil
        resumeConnections()
    }

    private func showSneakPeek() async {
        defer { coordinator.toggleSneakPeek(status: false, type: .ntfy) }

        for await sneakPeek in coordinator.$sneakPeek.values {
            guard !Task.isCancelled else { return }
            if !sneakPeek.show { break }
        }

        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled else { return }

        AudioPlayer().play(fileName: "ding", fileExtension: "mp3")
        coordinator.toggleSneakPeek(status: true, type: .ntfy, duration: 3)

        var didSeeNtfySneakPeek = false
        for await sneakPeek in coordinator.$sneakPeek.values {
            guard !Task.isCancelled else { return }
            if !didSeeNtfySneakPeek {
                if sneakPeek.show && sneakPeek.type == .ntfy {
                    didSeeNtfySneakPeek = true
                }
            } else if !sneakPeek.show {
                break
            }
        }
    }

    private func loadSubscriptions() async {
        defer { if !Task.isCancelled { sessionAuthTask = nil } }
        var delay = 1
        while canConnect && !Task.isCancelled {
            do {
                let server = Defaults[.ntfyServerURL]
                let auth = try NtfyCredentials.load(server: server)
                let origin = try NtfyCredentials.canonicalServer(server)
                let client = NtfyHTTPClient(baseURL: origin, auth: auth)
                let account = try await client.fetchAccount()
                guard !Task.isCancelled, canConnect else { return }

                httpClient = client
                authState = .authenticated
                let key = origin + "/" + account.username
                accountKey = key
                let enabled = Set(Defaults[.ntfyEnabledTopics][key] ?? [])
                for var topic in account.subscriptions ?? [] {
                    if enabled.contains(topic.id) { topic.connectionState = .disconnected }
                    viewModel.subscribe(to: topic)
                }
                resumeConnections()
                return
            } catch NtfyError.unauthorized {
                if !Task.isCancelled { authState = .unauthorized }
                return
            } catch {
                guard !Task.isCancelled else { return }
                authState = .failed(error.localizedDescription)
                guard Self.retryable(error) else { return }
                try? await Task.sleep(for: .seconds(delay))
                delay = min(delay * 2, 60)
            }
        }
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

    func toggleConnection(_ isOn: Bool, for topic: String) {
        guard let accountKey else { return }
        var enabled = Set(Defaults[.ntfyEnabledTopics][accountKey] ?? [])
        if isOn {
            enabled.insert(topic)
            viewModel.updateConnectionState(.disconnected, for: topic)
            connect(to: topic)
        } else {
            enabled.remove(topic)
            disconnect(from: topic)
            viewModel.updateConnectionState(.disabled, for: topic)
        }
        Defaults[.ntfyEnabledTopics][accountKey] = enabled.sorted()
    }

    private func disconnect(from topic: String) {
        guard let connection = connections.removeValue(forKey: topic) else { return }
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
                    let client = NtfyWebSocketClient(session: httpClient.sharedSession)
                    try await client.run(request: request) { [weak self] in
                        try await self?.didOpen(topic, generation: generation)
                    } onMessage: { [weak self] data in
                        await self?.handleResponse(data, topic: topic, generation: generation)
                    }
                    return
                } catch {
                    guard !Task.isCancelled, connections[topic]?.generation == generation else { return }
                    viewModel.updateConnectionState(.failed(error.localizedDescription), for: topic)
                    guard Self.retryable(error) else {
                        connections.removeValue(forKey: topic)
                        return
                    }
                    if let opened = connections[topic]?.openedAt, opened.duration(to: .now) >= .seconds(60) {
                        delay = 1
                    }
                    connections[topic]?.openedAt = nil
                    try? await Task.sleep(for: .seconds(delay))
                    delay = min(delay * 2, 60)
                }
            }
        }
    }

    private func didOpen(_ topic: String, generation: UUID) async throws {
        guard let httpClient, connections[topic]?.generation == generation else { return }
        connections[topic]?.openedAt = .now
        viewModel.updateConnectionState(.connected, for: topic)
        // Drain history before reading queued live frames. Both streams can contain the same event.
        let since = viewModel.lastEventID(for: topic) ?? "12h"
        for try await data in httpClient.streamMessages(topic: topic, since: since) {
            try Task.checkCancellation()
            handleResponse(data, topic: topic, generation: generation)
        }
    }

    private func handleResponse(_ data: Data, topic: String, generation: UUID) {
        guard connections[topic]?.generation == generation else { return }
        guard let message = try? JSONDecoder().decode(NtfyMessage.self, from: data), message.topic == topic else { return }

        switch message.event {
        case .message, .message_clear, .message_delete:
            messagesQueue.append(message)
            flushSignal.send()
        default:
            return
        }
    }
}
