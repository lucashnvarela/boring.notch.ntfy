import Foundation

@MainActor
final class NtfyReadSync: ObservableObject {
    @Published private(set) var failures: [String: String] = [:]
    private enum Pause { case denied, unsupported }
    private var paused: [String: Pause] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    private let viewModel: NtfyStateViewModel

    init(viewModel: NtfyStateViewModel) {
        self.viewModel = viewModel
    }

    func accountValidated() {
        for topic in Array(paused.keys) {
            failures.removeValue(forKey: topic)
        }
        paused.removeAll()
    }

    func resetSession() {
        for topic in Array(tasks.keys) { cancel(for: topic) }
        paused.removeAll()
        failures.removeAll()
    }

    func cancel(for topic: String) {
        tasks.removeValue(forKey: topic)?.cancel()
        if paused[topic] == nil { failures.removeValue(forKey: topic) }
    }

    // Drain in order only after history catches up. A newer message can reuse a sequence.
    func flush(topic: String, client: NtfyHTTPClient) {
        if let reason = paused[topic] {
            if reason == .unsupported { viewModel.finishReadSync(topic: topic, id: nil) }
            return
        }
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
                    switch error {
                    case NtfyHTTPClient.ReadFailure.unsupported:
                        paused[topic] = .unsupported
                        failures[topic] = String(localized: "Server does not support read sync. Reads are local only")
                        viewModel.finishReadSync(topic: topic, id: nil)
                        return
                    case NtfyError.unauthorized:
                        paused[topic] = .denied
                        failures[topic] = String(localized: "Check publish permissions and refresh topics")
                        return
                    case NtfyHTTPClient.ReadFailure.retryAfter(let delay):
                        failures[topic] = String(localized: "Waiting for the server to allow another request")
                        try? await Task.sleep(for: .seconds(max(1, min(delay, 86400))))
                        continue
                    case NtfyError.invalidURL, NtfyError.httpError(400), NtfyError.httpError(422):
                        // A rejected identifier must not block unrelated reads.
                        failures[topic] = NtfyError.describe(error)
                        viewModel.finishReadSync(topic: topic, id: message.id)
                        continue
                    default:
                        failures[topic] = NtfyError.describe(error)
                    }
                    guard NtfyRetryPolicy.retryable(error) else { return }
                    await NtfyRetryPolicy.waitBeforeRetry(backoff)
                    backoff = min(backoff * 2, 60)
                }
            }
        }
    }
}
