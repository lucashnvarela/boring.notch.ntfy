import Foundation

@MainActor
final class NtfyReadSync: ObservableObject {
    @Published private(set) var failures: [String: String] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    private let viewModel: NtfyStateViewModel

    init(viewModel: NtfyStateViewModel) {
        self.viewModel = viewModel
    }

    func cancel(for topic: String) {
        tasks.removeValue(forKey: topic)?.cancel()
        failures.removeValue(forKey: topic)
    }

    // Drain in order only after history catches up. A newer message can reuse a sequence.
    func flush(topic: String, client: NtfyHTTPClient) {
        guard tasks[topic] == nil,
              viewModel.nextPendingRead(for: topic) != nil else { return }
        tasks[topic] = Task {
            defer {
                if !Task.isCancelled { tasks.removeValue(forKey: topic) }
            }
            var backoff = 2
            while !Task.isCancelled,
                  let message = viewModel.nextPendingRead(for: topic) {
                do {
                    try await client.markRead(topic: topic, sequence: message.sequence)
                    guard !Task.isCancelled else { return }
                    viewModel.finishReadSync(topic: topic, id: message.id)
                    failures.removeValue(forKey: topic)
                    backoff = 2
                } catch {
                    guard !Task.isCancelled else { return }
                    failures[topic] = NtfyError.describe(error)
                    guard NtfyManager.retryable(error) else { return }
                    await NtfyManager.waitBeforeRetry(backoff)
                    backoff = min(backoff * 2, 60)
                }
            }
        }
    }
}
