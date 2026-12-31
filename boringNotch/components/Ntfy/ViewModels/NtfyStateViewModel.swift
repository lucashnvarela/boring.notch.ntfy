//
//  NtfyStateViewModel.swift
//  boringNotch
//
//  Created by Lucas Varela on 26/04/2026.
//

import Foundation

@MainActor
final class NtfyStateViewModel: ObservableObject {
    static let shared = NtfyStateViewModel()

    @Published private(set) var topics: [NtfyTopic] = []
    
    @Published private(set) var messagesBatch: [NtfyMessage]?

    private init() {}

    @Published private(set) var historyAccount: String?
    // Do not lose other topics when saving a partial subscription list.
    private var inactiveHistory: [String: NtfyTopic.Snapshot] = [:]

    func restore(account: String, subscriptions: [NtfyTopic], enabled: Set<String>) async {
        // A locked Keychain or unreadable archive must not block live delivery or
        // allow a new, empty session to overwrite a recoverable archive.
        let saved = try? await NtfyHistory.shared.load(account: account)
        guard !Task.isCancelled else { return }
        historyAccount = saved == nil ? nil : account
        inactiveHistory = saved ?? [:]
        updateSubscriptions(subscriptions, enabled: enabled)
    }

    func updateSubscriptions(_ subscriptions: [NtfyTopic], enabled: Set<String>) {
        let previous = Dictionary(uniqueKeysWithValues: topics.map { ($0.id, $0) })
        let current = Set(subscriptions.map(\.id))
        for topic in topics where !current.contains(topic.id) {
            inactiveHistory[topic.id] = topic.snapshot
        }
        var seen = Set<String>()
        topics = subscriptions.compactMap { subscription in
            var topic = subscription
            guard seen.insert(topic.id).inserted else { return nil }
            if let existing = previous[topic.id] {
                topic.restore(existing.snapshot)
                topic.connectionState = existing.connectionState
                return topic
            }
            if enabled.contains(topic.id) { topic.connectionState = .disconnected }
            if let snapshot = inactiveHistory.removeValue(forKey: topic.id) { topic.restore(snapshot) }
            return topic
        }
    }

    private func persist(immediately: Bool = false) {
        guard let historyAccount else { return }
        var snapshots = inactiveHistory
        for topic in topics { snapshots[topic.id] = topic.snapshot }
        NtfyHistory.shared.save(account: historyAccount, topics: snapshots, immediately: immediately)
    }

    var hasStoredMessages: Bool {
        topics.contains { !$0.messages.isEmpty } || inactiveHistory.values.contains { !$0.messages.isEmpty }
    }

    func clearAllHistory() {
        for index in topics.indices { topics[index].clearHistory() }
        inactiveHistory = inactiveHistory.mapValues { $0.cleared() }
        persist(immediately: true)
    }

    func clearHistory(for topic: String) {
        guard let index = topics.firstIndex(where: { $0.id == topic }) else { return }
        topics[index].clearHistory()
        persist(immediately: true)
    }

    func unsubscribeAll() {
        historyAccount = nil
        inactiveHistory.removeAll()
        topics.removeAll()
    }

    func updateConnectionState(_ newState: NtfyConnectionState, for topic: String) {
        guard let idx = topics.firstIndex(where: { $0.id == topic }) else { return }
        topics[idx].connectionState = newState
    }
    
    var inboxTopics: [NtfyTopic] {
        topics.filter { $0.isConnected || (!$0.isDisabled && !$0.messages.isEmpty) }
    }

    func apply(_ message: NtfyMessage) -> Bool {
        guard let index = topics.firstIndex(where: { $0.id == message.topic }) else { return false }
        switch message.event {
        case .message, .message_delete, .message_clear:
            let inserted = topics[index].apply(message)
            persist()
            return inserted
        default:
            return false
        }
    }

    func historyCursor(for topic: String) -> String {
        guard let value = topics.first(where: { $0.id == topic }) else { return "12h" }
        return value.retrySince ?? value.lastEventID ?? "12h"
    }

    func setRetryCursor(_ cursor: String?, for topic: String) {
        guard let index = topics.firstIndex(where: { $0.id == topic }),
              topics[index].retrySince != cursor else { return }
        topics[index].retrySince = cursor
        persist()
    }

    func present(_ messages: [NtfyMessage]?) {
        messagesBatch = messages
    }
    
    var sneakPeekContent: (label: String, priority: NtfyMessagePriority)? {
        guard let messages = messagesBatch, !messages.isEmpty else { return nil }
        
        guard let priority = messages.map(\.priority).max(by: { $0.rawValue < $1.rawValue }) else { return nil }
        
        guard let topic = topics.first(where: { $0.id == messages.first?.topic }) else { return nil }
        let label = "New \(messages.count > 1 ? "messages" : "message") on \(topic.displayName ?? topic.name)"
        
        return (label, priority)
    }

    func markRead(_ message: NtfyMessage) {
        guard let idx = topics.firstIndex(where: { $0.id == message.topic }) else { return }
        guard topics[idx].markRead(message) else { return }
        persist()
        NtfyManager.shared.flushReads(for: message.topic)
    }

    func nextPendingRead(for topic: String) -> NtfyTopic.PendingRead? {
        topics.first { $0.id == topic }?.pendingReads.first
    }

    func discardPendingReads(for topic: String) {
        guard let index = topics.firstIndex(where: { $0.id == topic }),
              !topics[index].pendingReads.isEmpty else { return }
        topics[index].pendingReads.removeAll()
        persist()
    }

    func finishReadSync(topic: String, id: String) {
        guard let index = topics.firstIndex(where: { $0.id == topic }),
              let row = topics[index].pendingReads.firstIndex(where: { $0.id == id }) else { return }
        topics[index].pendingReads.remove(at: row)
        persist()
    }

    func markAllRead(in topic: String?) {
        var changed = false
        for index in topics.indices {
            guard !topics[index].isDisabled, topic == nil || topics[index].id == topic else { continue }
            var messages = topics[index].messages
            guard messages.contains(where: { !$0.isRead }) else { continue }
            let name = topics[index].id
            for i in messages.indices where !messages[i].isRead {
                messages[i].isRead = true
                topics[index].pendingReads.append(NtfyTopic.PendingRead(messages[i]))
            }
            topics[index].messages = messages
            NtfyManager.shared.flushReads(for: name)
            changed = true
        }
        if changed { persist() }
    }

    func messages(from topic: String?) -> [NtfyMessage] {
        guard let topic else { return inboxTopics.flatMap(\.messages).sorted(by: { $0.time > $1.time }) }
        return topics.first(where: { $0.id == topic })?.messages ?? []
    }

    var unreadCountAll: Int {
        inboxTopics.reduce(0) { $0 + $1.unreadCount }
    }
}
