import Foundation

/// A single connection attempt. Its owner cancels the enclosing task to close the socket.
actor NtfyWebSocketClient {
    private let session: URLSession
    private var heartbeatFailure: URLError?

    private func deadline(_ socket: URLSessionWebSocketTask, seconds: Int) -> Task<Void, Never> {
        Task {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled else { return }
            heartbeatFailure = URLError(.timedOut)
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private func heartbeat(_ socket: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            let timeout = deadline(socket, seconds: 10)
            defer { timeout.cancel() }
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    socket.sendPing { error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume()
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                if heartbeatFailure == nil { heartbeatFailure = URLError(.networkConnectionLost) }
                socket.cancel(with: .goingAway, reason: nil)
                return
            }
        }
    }

    init(session: URLSession) {
        self.session = session
    }

    func run(
        request: URLRequest,
        onOpen: @Sendable () async -> Void,
        onMessage: @Sendable (Data) async -> Void
    ) async throws {
        let socket = session.webSocketTask(with: request)
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            socket.resume()
            var monitor = deadline(socket, seconds: 15)
            defer {
                monitor.cancel()
                socket.cancel(with: .goingAway, reason: nil)
            }

            var opened = false
            while !Task.isCancelled {
                let data: Data
                let frame: URLSessionWebSocketTask.Message
                do {
                    frame = try await socket.receive()
                } catch {
                    if let heartbeatFailure { throw heartbeatFailure }
                    if let response = socket.response as? HTTPURLResponse, response.statusCode >= 400 {
                        if response.statusCode == 401 || response.statusCode == 403 {
                            throw NtfyError.unauthorized
                        }
                        throw NtfyError.httpError(response.statusCode)
                    }
                    // Darwin can report a closed WebSocket as a POSIX error on receive.
                    let cause = error as NSError
                    if cause.domain == NSPOSIXErrorDomain, cause.code == Int(ENOTCONN) {
                        throw URLError(.networkConnectionLost, userInfo: [NSUnderlyingErrorKey: error])
                    }
                    throw error
                }
                if let heartbeatFailure { throw heartbeatFailure }
                switch frame {
                case .data(let bytes): data = bytes
                case .string(let text): data = Data(text.utf8)
                @unknown default: continue
                }
                try Task.checkCancellation()
                if !opened {
                    struct Envelope: Decodable { let event: String }
                    guard try JSONDecoder().decode(Envelope.self, from: data).event == "open" else {
                        throw NtfyError.invalidResponse
                    }
                    opened = true
                    monitor.cancel()
                    monitor = Task { await heartbeat(socket) }
                    await onOpen()
                } else {
                    await onMessage(data)
                }
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }
}
