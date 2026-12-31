//
//  NtfyHTTPClient.swift
//  boringNotch
//
//  Created by Lucas Varela on 26/04/2026.
//

import Foundation

final class NtfyHTTPClient {
    private let session: URLSession
    let urlBuilder: NtfyURLBuilder
    private static let decoder = JSONDecoder()

    init(baseURL: String, auth: NtfyAuthConfig, session: URLSession? = nil) {
        self.urlBuilder = NtfyURLBuilder(baseURL: baseURL, auth: auth)

        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.urlCredentialStorage = nil
            config.httpCookieStorage = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.urlCache = nil
            config.timeoutIntervalForRequest = 5
            config.timeoutIntervalForResource = 10
            self.session = URLSession(configuration: config)
        }
    }

    var sharedSession: URLSession { session }

    func fetchAccount() async throws -> NtfyAccount {
        let request = try urlBuilder.accountRequest()
        let (data, response) = try await session.data(for: request)
        try validateResponse(response)
        return try Self.decoder.decode(NtfyAccount.self, from: data)
    }

    func streamMessages(topic: String, since: String) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let request = try urlBuilder.syncMessagesRequest(topic: topic, since: since)
                    let (bytes, response) = try await session.bytes(for: request)
                    try validateResponse(response)

                    for try await line in bytes.lines {
                        guard !line.isEmpty else { continue }
                        continuation.yield(Data(line.utf8))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private func validateResponse(_ response: URLResponse) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw NtfyError.invalidResponse
        }

        switch httpResponse.statusCode {
        case 200..<300:
            break
        case 401, 403:
            throw NtfyError.unauthorized
        default:
            throw NtfyError.httpError(httpResponse.statusCode)
        }
    }
}
