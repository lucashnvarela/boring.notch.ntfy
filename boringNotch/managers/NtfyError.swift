//
//  NtfyError.swift
//  boringNotch
//
//  Created by Lucas Varela on 26/04/2026.
//

import Foundation

enum NtfyError: Error, LocalizedError, Sendable {
    case invalidURL
    case invalidResponse
    case httpError(Int)
    case unauthorized
    case networkUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid URL"
        case .invalidResponse:
            return "Invalid response"
        case .httpError(let code):
            return "HTTP error: \(code)"
        case .unauthorized:
            return "Authentication required"
        case .networkUnavailable:
            return "Could not connect to the server."
        }
    }
}
