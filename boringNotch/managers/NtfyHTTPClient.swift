//
//  NtfyHTTPClient.swift
//  boringNotch
//
//  Created by Lucas Varela on 26/04/2026.
//

import Foundation

final class NtfyHTTPClient {
    let session: URLSession
    let urlBuilder: NtfyURLBuilder
    private static let decoder = JSONDecoder()

    init(configuration: NtfyServerConfiguration) {
        self.urlBuilder = NtfyURLBuilder(configuration: configuration)

        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 10
        self.session = URLSession(configuration: config)
    }

    func fetchAccount() async throws -> NtfyAccount {
        let request = try urlBuilder.accountRequest()
        let (data, response) = try await session.data(for: request)
        try validateResponse(response)
        return try Self.decoder.decode(NtfyAccount.self, from: data)
    }

    enum ReadFailure: Error {
        case unsupported
        case retryAfter(TimeInterval)
    }

    private static func retryDelay(_ header: String) -> TimeInterval? {
        let value = header.trimmingCharacters(in: .whitespaces)
        if let seconds = Int(value), seconds >= 0 { return TimeInterval(seconds) }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return format.date(from: value)?.timeIntervalSinceNow
    }

    func markRead(topic: String, sequence: String) async throws {
        let request = try urlBuilder.readRequest(topic: topic, sequence: sequence)
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse {
            switch http.statusCode {
            case 404, 405, 501:
                throw ReadFailure.unsupported
            case 429, 503:
                if let value = http.value(forHTTPHeaderField: "Retry-After"),
                   let delay = Self.retryDelay(value) {
                    throw ReadFailure.retryAfter(delay)
                }
            default:
                break
            }
        }
        try validateResponse(response)
        let event = try Self.decoder.decode(NtfyMessage.self, from: data)
        guard event.event == .message_clear, event.topic == topic, event.sequenceKey == sequence else {
            throw NtfyError.invalidResponse
        }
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
