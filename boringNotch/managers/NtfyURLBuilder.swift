//
//  NtfyURLBuilder.swift
//  boringNotch
//
//  Created by Lucas Varela on 26/04/2026.
//

import Foundation

struct NtfyURLBuilder: Sendable {
    let baseURL: String
    let auth: NtfyAuthConfig

    func accountRequest() throws -> URLRequest {
        guard var components = URLComponents(string: baseURL) else {
            throw NtfyError.invalidURL
        }
        if components.scheme != "http" { components.scheme = "https" }
        components.path = "/v1/account"

        guard let url = components.url else { throw NtfyError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyAuth(to: &request)
        return request
    }

    func syncMessagesRequest(topic: String, since: String) throws -> URLRequest {
        guard var components = URLComponents(string: baseURL) else {
            throw NtfyError.invalidURL
        }
        if components.scheme != "http" { components.scheme = "https" }
        components.path = "/\(topic)/json"
        components.queryItems = [
            URLQueryItem(name: "poll", value: "1"),
            URLQueryItem(name: "since", value: since),
        ]

        guard let url = components.url else { throw NtfyError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyAuth(to: &request)
        return request
    }

    func webSocketRequest(topic: String) throws -> URLRequest {
        guard var components = URLComponents(string: baseURL) else {
            throw NtfyError.invalidURL
        }
        switch components.scheme {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        case "ws", "wss": break
        default: components.scheme = "wss"
        }
        components.path = "/\(topic)/ws"

        guard let url = components.url else { throw NtfyError.invalidURL }
        var request = URLRequest(url: url)
        applyAuth(to: &request)
        return request
    }

    private func applyAuth(to request: inout URLRequest) {
        if case .none = auth { return }
        authHeaders().forEach { request.setValue($1, forHTTPHeaderField: $0) }
    }

    private func authHeaders() -> [String: String] {
        switch auth {
        case .none:
            return [:]
        case let .basic(username, password):
            let b64 = Data("\(username):\(password)".utf8).base64EncodedString()
            return ["Authorization": "Basic \(b64)"]
        case let .token(token):
            return ["Authorization": "Bearer \(token)"]
        }
    }
}
