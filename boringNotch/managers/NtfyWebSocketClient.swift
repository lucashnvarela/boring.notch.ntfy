import Foundation

/// A single connection attempt. Its owner cancels the enclosing task to close the socket.
actor NtfyWebSocketClient {
    private let session: URLSession

    init(session: URLSession) {
        self.session = session
    }

    func run(
        request: URLRequest,
        onOpen: @Sendable () async throws -> Void,
        onMessage: @Sendable (Data) async -> Void
    ) async throws {
        let socket = session.webSocketTask(with: request)
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            socket.resume()
            defer { socket.cancel(with: .goingAway, reason: nil) }

            var opened = false
            while !Task.isCancelled {
                let data: Data
                let frame: URLSessionWebSocketTask.Message
                do {
                    frame = try await socket.receive()
                } catch {
                    if let response = socket.response as? HTTPURLResponse, response.statusCode >= 400 {
                        throw NtfyError.httpError(response.statusCode)
                    }
                    throw error
                }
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
                    try await onOpen()
                } else {
                    await onMessage(data)
                }
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }
}
