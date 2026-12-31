//
//  NtfyTopic.swift
//  boringNotch
//
//  Created by Lucas Varela on 28/04/2026.
//

import Foundation

struct NtfyTopic: Identifiable, Codable, Equatable {
    let name: String
    let displayName: String?
    var connectionState: NtfyConnectionState
    var messages: [NtfyMessage]
    private(set) var lastEventID: String?
    private var lastEventTime: Date?
    struct PendingRead: Codable, Equatable, Sendable {
        let id: String
        let sequence: String
        let time: Date

        init(_ message: NtfyMessage) {
            id = message.id
            sequence = message.sequenceKey
            time = message.time
        }
    }

    private(set) var pendingReads: [PendingRead] = []
    private var sequenceTimes: [String: Date] = [:]
    private var recentEventIDs: [String] = []
    private var clearBoundary: ClearBoundary?

    // ntfy timestamps have second precision. Allow new messages from the same
    // second while rejecting replays even after the rolling ID cache expires.
    struct ClearBoundary: Codable, Equatable, Sendable {
        let time: Date
        let ids: Set<String>
    }

    enum CodingKeys: String, CodingKey {
        case name = "topic"
        case displayName = "display_name"
    }

    var id: String { name }
    var isConnected: Bool { connectionState == .connected }
    var isDisabled: Bool { connectionState == .disabled }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
        connectionState = .disabled
        messages = []
    }

    // Archives contain message state only. The server and local preferences own subscriptions.
    struct Snapshot: Codable, Sendable {
        let messages: [NtfyMessage]
        // Keep local read flags separate from publisher-controlled wire fields.
        let readIDs: Set<String>?
        // Older archives tied pending work to the retained message IDs.
        var pendingReadIDs: Set<String>? = nil
        var pendingReads: [PendingRead]? = nil
        let lastEventID: String?
        let lastEventTime: Date?
        let sequenceTimes: [String: Date]
        let recentEventIDs: [String]
        let retrySince: String?
        let clearBoundary: ClearBoundary?

        func cleared() -> Snapshot {
            guard !messages.isEmpty else { return self }
            var boundary = clearBoundary
            if let time = lastEventTime {
                var ids = Set(messages.filter { $0.time == time }.map(\.id))
                if let previous = clearBoundary, previous.time == time {
                    ids.formUnion(previous.ids)
                }
                boundary = ClearBoundary(time: time, ids: ids)
            }
            return Snapshot(messages: [], readIDs: [], lastEventID: lastEventID,
                            lastEventTime: lastEventTime, sequenceTimes: sequenceTimes,
                            recentEventIDs: recentEventIDs, retrySince: nil, clearBoundary: boundary)
        }
    }

    var retrySince: String?

    var snapshot: Snapshot {
        Snapshot(messages: messages, readIDs: Set(messages.filter(\.isRead).map(\.id)),
                 pendingReads: pendingReads,
                 lastEventID: lastEventID, lastEventTime: lastEventTime,
                 sequenceTimes: sequenceTimes, recentEventIDs: recentEventIDs, retrySince: retrySince,
                 clearBoundary: clearBoundary)
    }

    mutating func restore(_ snapshot: Snapshot) {
        let topic = name
        messages = Array(snapshot.messages.lazy.filter { $0.topic == topic }.prefix(50))
        let read = snapshot.readIDs ?? []
        let legacy = snapshot.pendingReadIDs ?? []
        pendingReads = snapshot.pendingReads ?? messages.filter {
            read.contains($0.id) && legacy.contains($0.id)
        }.map(PendingRead.init)
        for i in messages.indices {
            messages[i].isRead = read.contains(messages[i].id)
        }
        lastEventID = snapshot.lastEventID
        lastEventTime = snapshot.lastEventTime
        sequenceTimes = snapshot.sequenceTimes
        recentEventIDs = Array(snapshot.recentEventIDs.suffix(512))
        retrySince = snapshot.retrySince
        clearBoundary = snapshot.clearBoundary
    }

    mutating func clearHistory() {
        restore(snapshot.cleared())
    }

    var unreadCount: Int {
        messages.filter({ !$0.isRead }).count
    }

    /// Applies a server event and returns whether it inserted a notification.
    @discardableResult
    mutating func apply(_ event: NtfyMessage) -> Bool {
        guard event.topic == name else { return false }
        switch event.event {
        case .message, .message_clear, .message_delete:
            break
        default:
            return false
        }
        if let boundary = clearBoundary, event.event == .message,
           event.time < boundary.time || boundary.ids.contains(event.id) {
            return false
        }
        guard !recentEventIDs.contains(event.id),
              !messages.contains(where: { $0.id == event.id }) else { return false }
        recentEventIDs.append(event.id)
        if recentEventIDs.count > 512 { recentEventIDs.removeFirst() }

        if lastEventTime.map({ event.time >= $0 }) ?? true {
            lastEventTime = event.time
            lastEventID = event.id
        }

        // Keep the latest action even after deletion, so older history cannot revive it.
        if let previous = sequenceTimes[event.sequenceKey], previous > event.time {
            return false
        }
        sequenceTimes[event.sequenceKey] = event.time
        if sequenceTimes.count > 512,
           let oldest = sequenceTimes.min(by: { $0.value < $1.value })?.key {
            sequenceTimes.removeValue(forKey: oldest)
        }

        // Ignore a replay of an evicted original. A newer revision supersedes its pending read.
        if let pending = pendingReads.first(where: { $0.sequence == event.sequenceKey }) {
            guard pending.id != event.id, pending.time <= event.time else { return false }
            pendingReads.removeAll { $0.sequence == event.sequenceKey }
        }
        switch event.event {
        case .message:
            messages.removeAll { $0.sequenceKey == event.sequenceKey }
            let insertAt = messages.firstIndex(where: { $0.time < event.time }) ?? messages.count
            messages.insert(event, at: insertAt)
            if messages.count > 50 { messages.removeLast() }
            return messages.contains { $0.id == event.id }
        case .message_clear:
            for index in messages.indices where messages[index].sequenceKey == event.sequenceKey {
                messages[index].isRead = true
            }
        case .message_delete:
            messages.removeAll { $0.sequenceKey == event.sequenceKey }
        default:
            break
        }
        return false
    }

    mutating func markRead(id: String?) -> Bool {
        var changed = false
        for index in messages.indices where !messages[index].isRead {
            guard id == nil || messages[index].id == id else { continue }
            messages[index].isRead = true
            pendingReads.append(PendingRead(messages[index]))
            changed = true
        }
        return changed
    }

    mutating func finishReadSync(id: String?) -> Bool {
        guard !pendingReads.isEmpty else { return false }
        if let id {
            guard let index = pendingReads.firstIndex(where: { $0.id == id }) else { return false }
            pendingReads.remove(at: index)
        } else {
            pendingReads.removeAll()
        }
        return true
    }
}
