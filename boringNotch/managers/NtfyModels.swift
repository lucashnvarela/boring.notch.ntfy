//
//  NtfyModels.swift
//  boringNotch
//
//  Created by Lucas Varela on 26/04/2026.
//

import Foundation

enum NtfyConnectionState: Equatable {
    case disabled
    case disconnected
    case connecting
    case connected
    case failed(String)
}

struct NtfyAccount: Decodable, Sendable {
    let username: String
    let role: String
    let subscriptions: [NtfyTopic]?
}
