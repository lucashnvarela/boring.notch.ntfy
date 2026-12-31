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
