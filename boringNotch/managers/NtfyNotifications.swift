import Combine
import Defaults
import Foundation

/// Presentation can wait for the notch without delaying history or live message updates.
@MainActor
final class NtfyNotifications {
    private let viewModel = NtfyStateViewModel.shared
    private let coordinator = BoringViewCoordinator.shared
    private var order: [String] = []
    private var pending: [String: Set<String>] = [:]
    private var worker: Task<Void, Never>?
    private var showingTopic: String?

    private func preferences(account: String, topic: String) -> NtfyTopicPreferences {
        let key = NtfyTopicPreferences.key(account: account, topic: topic)
        return Defaults[.ntfyTopicPreferences][key] ?? NtfyTopicPreferences()
    }

    func enqueue(_ message: NtfyMessage, account: String) {
        guard Defaults[.ntfyEnableSneakPeek] else { return }
        let topic = message.topic
        guard preferences(account: account, topic: topic).allows(message) else { return }
        if pending[topic] == nil { order.append(topic) }
        // Keep only IDs that still exist in the topic's bounded history.
        var ids = pending[topic] ?? []
        ids.formIntersection(viewModel.messages(from: topic).map(\.id))
        ids.insert(message.id)
        pending[topic] = ids
        guard worker == nil else { return }
        worker = Task { [weak self] in await self?.drain(account: account) }
    }

    func reconcile(_ topic: String) {
        guard showingTopic == topic, let batch = viewModel.messagesBatch else { return }
        let visible = Set(batch.map(\.id))
        let remaining = viewModel.messages(from: topic).filter { visible.contains($0.id) && !$0.isRead }
        if remaining.isEmpty {
            dismiss()
        } else if remaining != batch {
            viewModel.present(remaining)
        }
    }

    func discard(_ topic: String) {
        pending.removeValue(forKey: topic)
        order.removeAll { $0 == topic }
        if showingTopic == topic { dismiss() }
    }

    func cancel() {
        worker?.cancel()
        worker = nil
        pending.removeAll()
        order.removeAll()
        dismiss()
    }

    private func dismiss() {
        if showingTopic != nil, coordinator.sneakPeek.type == .ntfy {
            coordinator.toggleSneakPeek(status: false, type: .ntfy)
        }
        showingTopic = nil
        viewModel.present(nil)
    }

    private func drain(account: String) async {
        defer { if !Task.isCancelled { worker = nil } }
        while !order.isEmpty {
            // Fixed window from the first arrival. Later arrivals cannot reset the timer.
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            for await peek in coordinator.$sneakPeek.values {
                if !peek.show { break }
            }
            guard !Task.isCancelled, !order.isEmpty else { return }
            let topic = order.removeFirst()
            guard let ids = pending.removeValue(forKey: topic),
                  Defaults[.boringNtfy], Defaults[.ntfyEnableSneakPeek] else { continue }
            let settings = preferences(account: account, topic: topic)
            let unread = viewModel.messages(from: topic).filter {
                ids.contains($0.id) && !$0.isRead && settings.allows($0)
            }
            guard !unread.isEmpty else { continue }

            showingTopic = topic
            viewModel.present(unread)
            if settings.sound { AudioPlayer().play(fileName: "ding", fileExtension: "mp3") }
            let seconds = min(15, max(1, Defaults[.ntfyPreviewSeconds]))
            coordinator.toggleSneakPeek(status: true, type: .ntfy, duration: TimeInterval(seconds))
            // The coordinator schedules presentation on the main actor and owns the hide timer.
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled else { return }
            dismiss()
        }
    }
}
