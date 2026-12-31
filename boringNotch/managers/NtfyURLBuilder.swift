import Foundation

struct NtfyURLBuilder: Sendable {
    let configuration: NtfyServerConfiguration

    func accountRequest() throws -> URLRequest {
        try request(path: "/v1/account")
    }

    func syncMessagesRequest(topic: String, since: String) throws -> URLRequest {
        try request(path: "/\(topic)/json", query: [
            URLQueryItem(name: "poll", value: "1"),
            URLQueryItem(name: "since", value: since)
        ])
    }

    func readRequest(topic: String, sequence: String) throws -> URLRequest {
        // Both components come from server data. Never allow a different route.
        for value in [topic, sequence] {
            guard !value.isEmpty, value != ".", value != "..",
                  !value.contains(where: { "/\\%".contains($0) || $0.isNewline }) else {
                throw NtfyError.invalidURL
            }
        }
        var result = try request(path: "/\(topic)/\(sequence)/read")
        result.httpMethod = "PUT"
        return result
    }

    func webSocketRequest(topic: String) throws -> URLRequest {
        try request(path: "/\(topic)/ws", webSocket: true)
    }

    private func request(
        path: String, query: [URLQueryItem]? = nil, webSocket: Bool = false
    ) throws -> URLRequest {
        guard var components = URLComponents(string: configuration.origin) else {
            throw NtfyError.invalidURL
        }
        if webSocket { components.scheme = components.scheme == "https" ? "wss" : "ws" }
        components.path = path
        components.queryItems = query
        guard let url = components.url else { throw NtfyError.invalidURL }

        var request = URLRequest(url: url)
        switch configuration.auth {
        case .none:
            break
        case let .basic(username, password):
            let encoded = Data("\(username):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
        case let .token(token):
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }
}
