import Foundation

enum NtfyError: Error, LocalizedError, Sendable {
    case invalidURL
    case invalidResponse
    case httpError(Int)
    case unauthorized

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return String(localized: "Invalid server URL")
        case .invalidResponse:
            return String(localized: "Invalid server response")
        case .httpError(let code):
            return String(localized: "Server error (HTTP \(String(code)))")
        case .unauthorized:
            return String(localized: "Access denied. Check your credentials and permissions.")
        }
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case let transport as URLError:
            return String(localized: "Network error: \(transport.localizedDescription)")
        case is DecodingError:
            return NtfyError.invalidResponse.localizedDescription
        default:
            return error.localizedDescription
        }
    }
}

enum NtfyRetryPolicy {
    static func waitBeforeRetry(_ ceiling: Int) async {
        // Spread reconnects across the upper half of the backoff window.
        let milliseconds = Int.random(in: (ceiling * 500)...(ceiling * 1000))
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }

    static func retryable(_ error: Error) -> Bool {
        if case NtfyError.httpError(let code) = error { return code == 429 || code >= 500 }
        guard let transport = error as? URLError else { return false }
        switch transport.code {
        case .badURL, .unsupportedURL, .userAuthenticationRequired, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot, .secureConnectionFailed:
            return false
        default:
            return true
        }
    }
}
