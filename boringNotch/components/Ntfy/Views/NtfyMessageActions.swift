import AppKit
import Foundation
import SwiftUI

/// Renders publisher-provided actions. Requests run only after a user confirms them.
@MainActor
struct NtfyMessageBody: View {
    let message: NtfyMessage
    @Environment(\.openURL) private var openURL
    @State private var pendingRequest: NtfyPendingRequest?
    @State private var running = false
    @State private var result: String?
    @State private var actionTask: Task<Void, Never>?

    private var linkedBody: AttributedString {
        let text = NSMutableAttributedString(string: message.displayBody)
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for match in detector.matches(in: message.displayBody, range: NSRange(location: 0, length: text.length)) {
                guard let url = match.url, NtfyActionRequest.webURL(url.absoluteString) != nil else { continue }
                text.addAttribute(.link, value: url, range: match.range)
            }
        }
        return AttributedString(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(linkedBody)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if !message.displayTags.isEmpty {
                Text(verbatim: message.displayTags)
                    .font(.caption)
                    .foregroundStyle(Color.accentColor.opacity(0.85))
                    .textSelection(.enabled)
            }
            if let click = message.click, let url = NtfyActionRequest.webURL(click) {
                Button("Open link") { openURL(url) }
                    .help(url.absoluteString)
            }
            ForEach(Array(message.actions.enumerated()), id: \.offset) { _, action in
                Button {
                    perform(action)
                } label: {
                    Text(action.label)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(running || pendingRequest != nil || !supported(action))
                .help(action.action == "broadcast"
                      ? String(localized: "Android broadcast actions are unavailable on macOS.")
                      : action.url ?? action.label)
            }
            if let pendingRequest { requestConfirmation(pendingRequest) }
            if running { ProgressView().controlSize(.small) }
            if let result { Text(result).font(.caption).foregroundStyle(.secondary) }
        }
        .onDisappear {
            actionTask?.cancel()
            actionTask = nil
            running = false
        }
        .onChange(of: message.id) { _, _ in
            actionTask?.cancel()
            actionTask = nil
            pendingRequest = nil
            running = false
            result = nil
        }
    }

    private func supported(_ action: NtfyAction) -> Bool {
        switch action.action {
        case "view": return NtfyActionRequest.webURL(action.url) != nil
        case "copy": return action.value != nil
        case "http": return (try? NtfyActionRequest.make(action)) != nil
        default: return false
        }
    }

    private func perform(_ action: NtfyAction) {
        result = nil
        switch action.action {
        case "view":
            guard let url = NtfyActionRequest.webURL(action.url) else { return }
            openURL(url) { accepted in
                if accepted, action.clear == true {
                    Task { @MainActor in NtfyManager.shared.markRead(message) }
                }
            }
        case "copy":
            guard let value = action.value else { return }
            NSPasteboard.general.clearContents()
            if NSPasteboard.general.setString(value, forType: .string) {
                result = String(localized: "Copied")
                if action.clear == true { NtfyManager.shared.markRead(message) }
            }
        case "http":
            guard let request = try? NtfyActionRequest.make(action) else { return }
            pendingRequest = NtfyPendingRequest(action: action, request: request)
        default:
            break
        }
    }

    private func requestConfirmation(_ pending: NtfyPendingRequest) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Send request?").font(.headline)
            Text(pending.action.label).font(.subheadline)
            Group {
                Text(pending.request.httpMethod ?? "POST").font(.caption.bold())
                Text(pending.request.url?.absoluteString ?? "").textSelection(.enabled)
                if let headers = pending.request.allHTTPHeaderFields, !headers.isEmpty {
                    Text("Headers").font(.caption.bold())
                    ForEach(headers.keys.sorted(), id: \.self) { key in
                        Text("\(key): \(headers[key] ?? "")").textSelection(.enabled)
                    }
                }
                if let body = pending.action.body, !body.isEmpty {
                    Text("Request body").font(.caption.bold())
                    Text(body).textSelection(.enabled)
                }
            }
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Cancel", role: .cancel) { pendingRequest = nil }
                Spacer()
                Button("Send") {
                    pendingRequest = nil
                    send(pending)
                }
            }
        }
        .padding(8)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }

    private func send(_ pending: NtfyPendingRequest) {
        running = true
        actionTask = Task { @MainActor in
            do {
                try await NtfyActionRequest.send(pending.request)
                guard !Task.isCancelled else { return }
                result = String(localized: "Action completed")
                if pending.action.clear == true { NtfyManager.shared.markRead(message) }
            } catch {
                guard !Task.isCancelled else { return }
                // The response body and request details may contain publisher-provided secrets.
                result = String(localized: "The action failed. Check the destination and try again.")
            }
            running = false
            actionTask = nil
        }
    }
}

private struct NtfyPendingRequest {
    let action: NtfyAction
    let request: URLRequest
}

private enum NtfyActionRequest {
    static func webURL(_ raw: String?) -> URL? {
        guard let raw, let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return nil }
        return components.url
    }

    static func make(_ action: NtfyAction) throws -> URLRequest {
        guard let url = webURL(action.url), url.scheme?.lowercased() == "https" else {
            throw URLError(.badURL)
        }
        let method = (action.method ?? "POST").uppercased()
        guard ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"].contains(method) else {
            throw URLError(.unsupportedURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = action.body.map { Data($0.utf8) }
        request.httpShouldHandleCookies = false
        for (name, value) in action.headers ?? [:] {
            let tokenCharacters = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
            guard !name.isEmpty, name.unicodeScalars.allSatisfy({ tokenCharacters.contains($0) }),
                  !value.contains("\r"), !value.contains("\n"),
                  !["host", "content-length", "connection", "transfer-encoding", "proxy-authorization"].contains(name.lowercased()) else {
                throw URLError(.badURL)
            }
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    static func send(_ request: URLRequest) async throws {
        try Task.checkCancellation()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration, delegate: NtfyActionSessionDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            throw URLError(.badServerResponse)
        }
    }
}

private final class NtfyActionSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
