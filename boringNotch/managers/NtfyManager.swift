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
    private var resumeConnectionsWorkItem: DispatchWorkItem?
    private var sessionAuthTask: Task<Void, Never>?
    private var httpClient: NtfyHTTPClient
    private struct TopicConnection {
        let generation = UUID()
        var listener: Task<Void, Never>?
        var sync: Task<Void, Never>?
    }
    private var connections: [String: TopicConnection] = [:]
    private var messagesQueue: [NtfyMessage] = []
    private let flushSignal = PassthroughSubject<Void, Never>()
    private var flushQueueTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        httpClient = Self.makeClient()
        setupSettingsObserver()
        setupSystemStateObservers()
        setupMessagesQueue()
    }

    private static func makeClient() -> NtfyHTTPClient {
        NtfyHTTPClient(baseURL: Defaults[.ntfyServerURL], auth: Defaults[.ntfyAuthentication])
    }

    private func setupSettingsObserver() {
        Defaults.publisher(.boringNtfy)
            .debounce(for: .milliseconds(150), scheduler: DispatchQueue.main)
            .sink { [weak self] state in
                Task { @MainActor [weak self] in
                    state.newValue ? self?.resumeConnections() : self?.suspendConnections()
                }
            }
            .store(in: &cancellables)
    }

    private func setupSystemStateObservers() {
        workspace.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.suspendConnections()
            }
        }

        workspace.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                self?.resumeConnections()
            }
        }

        networkMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.networkStatus = path.status

                switch path.status {
                case .satisfied:
                    try? await Task.sleep(for: .seconds(5))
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

            viewModel.commitBatch(batch)
            messagesQueue.removeAll { $0.topic == topic }

            if Defaults[.ntfyEnableSneakPeek] { await showSneakPeek() }
        }
    }

    private func cancelAuthSession() {
        sessionAuthTask?.cancel()
        sessionAuthTask = nil
    }

    private func startAuthSession() {
        sessionAuthTask?.cancel()
        sessionAuthTask = Task { @MainActor [weak self] in
            await self?.loadSubscriptions()
        }
    }

    func restartSession() {
        cancelAuthSession()
        suspendConnections()
        cancelMessagesQueue()
        viewModel.unsubscribeAll()
        httpClient = Self.makeClient()
        startAuthSession()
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
        guard case .satisfied = networkStatus else {
            authState = .failed(NtfyError.networkUnavailable.localizedDescription)
            return
        }

        do {
            let account = try await httpClient.fetchAccount()

            guard !Task.isCancelled else { return }

            authState = .authenticated
            account.subscriptions?.forEach { viewModel.subscribe(to: $0) }
        } catch NtfyError.unauthorized {
            guard !Task.isCancelled else { return }
            authState = .unauthorized
        } catch {
            guard !Task.isCancelled else { return }

            authState = .failed(error.localizedDescription)
            NSLog("managers.NtfyManager.loadSubscriptions: \(error)")
        }
    }

    private func suspendConnections() {
        resumeConnectionsWorkItem?.cancel()
        resumeConnectionsWorkItem = nil

        for topic in Array(connections.keys) {
            disconnect(from: topic)
        }
    }

    private func resumeConnections() {
        guard Defaults[.boringNtfy] else { return }

        resumeConnectionsWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard case .satisfied = self?.networkStatus else { return }

            self?.viewModel.topics.forEach {
                switch $0.connectionState {
                case .disconnected, .failed(_):
                    self?.connect(to: $0.id)
                default:
                    return
                }
            }
        }

        resumeConnectionsWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500), execute: work)
    }

    func toggleConnection(_ isOn: Bool, for topic: String) {
        if isOn {
            viewModel.updateConnectionState(.disconnected, for: topic)
            connect(to: topic)
        } else {
            disconnect(from: topic)
            viewModel.updateConnectionState(.disabled, for: topic)
        }
    }

    private func disconnect(from topic: String) {
        guard let connection = connections.removeValue(forKey: topic) else { return }
        connection.listener?.cancel()
        connection.sync?.cancel()
        viewModel.updateConnectionState(.disconnected, for: topic)
    }

    private func connect(to topic: String) {
        guard Defaults[.boringNtfy], networkStatus == .satisfied else { return }
        disconnect(from: topic)
        let connection = TopicConnection()
        let generation = connection.generation
        connections[topic] = connection
        viewModel.updateConnectionState(.connecting, for: topic)

        connections[topic]?.listener = Task { [weak self, httpClient] in
            do {
                try Task.checkCancellation()
                let request = try httpClient.urlBuilder.webSocketRequest(topic: topic)
                let client = NtfyWebSocketClient(session: httpClient.sharedSession)
                try await client.run(request: request) { [weak self] in
                    await self?.didOpen(topic, generation: generation)
                } onMessage: { [weak self] data in
                    await self?.handleResponse(data, topic: topic, generation: generation)
                }
            } catch {
                guard let self, !Task.isCancelled,
                      connections[topic]?.generation == generation else { return }
                disconnect(from: topic)
                viewModel.updateConnectionState(.failed(error.localizedDescription), for: topic)
            }
        }
    }

    private func didOpen(_ topic: String, generation: UUID) {
        guard connections[topic]?.generation == generation else { return }
        viewModel.updateConnectionState(.connected, for: topic)
        connections[topic]?.sync = Task { [weak self] in
            await self?.syncMessages(for: topic, generation: generation)
        }
    }

    private func syncMessages(for topic: String, generation: UUID) async {
        guard connections[topic]?.generation == generation else { return }

        let latestMessageID = viewModel.messages(from: topic).first?.id
        let since = latestMessageID ?? "12h"

        do {
            for try await data in httpClient.streamMessages(topic: topic, since: since) {
                guard !Task.isCancelled else { return }
                handleResponse(data, topic: topic, generation: generation)
            }
        } catch {
            guard !Task.isCancelled else { return }
            NSLog("managers.NtfyManager.syncMessages(for: \(topic)): \(error)")
        }
    }

    private func handleResponse(_ data: Data, topic: String, generation: UUID) {
        guard connections[topic]?.generation == generation else { return }
        guard let message = try? JSONDecoder().decode(NtfyMessage.self, from: data), message.topic == topic else { return }

        switch message.event {
        case .message:
            messagesQueue.append(message)
            flushSignal.send()
        default:
            return
        }
    }
}
