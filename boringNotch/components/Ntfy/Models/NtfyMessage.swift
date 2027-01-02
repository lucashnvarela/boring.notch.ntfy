//
//  NtfyMessage.swift
//  boringNotch
//
//  Created by Lucas Varela on 26/04/2026.
//

import Foundation
import SwiftUI

enum NtfyMessagePriority: Int, CaseIterable, Identifiable, Codable {
    case small = 1
    case low = 2
    case medium = 3
    case high = 4
    case urgent = 5

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .small: return "small"
        case .low: return "low"
        case .medium: return "medium"
        case .high: return "high"
        case .urgent: return "urgent"
        }
    }

    var color: Color {
        switch self {
        case .small, .low:
            return .gray
        case .medium:
            return .blue
        case .high:
            return .orange
        case .urgent:
            return .red
        }
    }
}

enum NtfyMessageEvent: String, Codable {
    case message
    case message_delete
    case message_clear
    case poll_request
    case keepalive
    case open
}

struct NtfyAction: Codable, Equatable, Sendable {
    let action: String
    let label: String
    let url: String?
    let method: String?
    let headers: [String: String]?
    let body: String?
    let value: String?
    let clear: Bool?
}

enum NtfyBody: Equatable, Sendable {
    case plain(String)
    case markdown(AttributedString, prefix: String)

    init(_ text: String, contentType: String?, prefix: String) {
        let mediaType = contentType?.prefix { $0 != ";" }.trimmingCharacters(in: .whitespacesAndNewlines)
        if mediaType?.lowercased() == "text/markdown",
           let parsed = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .full)) {
            // Keep the tag prefix outside the parser so it cannot break headings or lists.
            self = .markdown(parsed, prefix: prefix)
        } else {
            self = .plain(prefix + NtfyEmoji.expand(text))
        }
    }
}

struct NtfyMessage: Identifiable, Codable, Equatable {
    let id: String
    let sequenceID: String?
    let topic: String
    // Archive the publisher's text so restoring history never adds a second prefix.
    private let title: String?
    private let body: String
    private let contentType: String?
    let tags: [String]?
    let displayTitle: String?
    let displayBody: NtfyBody
    let displayTags: String
    let time: Date
    let priority: NtfyMessagePriority
    let event: NtfyMessageEvent
    let click: String?
    let actions: [NtfyAction]
    var isRead: Bool

    var sequenceKey: String { sequenceID ?? id }

    enum CodingKeys: String, CodingKey {
        case id, topic, title, tags, time, priority, event, click, actions
        case sequenceID = "sequence_id"
        case body = "message"
        case contentType = "content_type"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        sequenceID = try c.decodeIfPresent(String.self, forKey: .sequenceID)
        topic = try c.decode(String.self, forKey: .topic)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        contentType = try? c.decode(String.self, forKey: .contentType)
        tags = try? c.decode([String].self, forKey: .tags)
        let (prefix, hashtags) = NtfyEmoji.formatTags(tags)
        displayTags = hashtags
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            displayTitle = prefix + NtfyEmoji.expand(title)
        } else {
            displayTitle = nil
        }
        displayBody = NtfyBody(body, contentType: contentType, prefix: displayTitle == nil ? prefix : "")
        time = Date(timeIntervalSince1970: try c.decode(TimeInterval.self, forKey: .time))
        priority = try c.decodeIfPresent(NtfyMessagePriority.self, forKey: .priority) ?? .medium
        event = try c.decode(NtfyMessageEvent.self, forKey: .event)
        click = try? c.decode(String.self, forKey: .click)
        // Skip malformed buttons without dropping the notification or its siblings.
        var buttons: [NtfyAction] = []
        if var items = try? c.nestedUnkeyedContainer(forKey: .actions) {
            while !items.isAtEnd, buttons.count < 3 {
                guard let item = try? items.superDecoder() else { break }
                if let button = try? NtfyAction(from: item) { buttons.append(button) }
            }
        }
        actions = buttons
        isRead = false
    }
}

enum NtfyEmoji {
    // GitHub gemoji aliases from ntfy's scripts/emoji.json, bundled for offline use.
    private static let aliases: [String: String] = {
        guard let url = Bundle.main.url(forResource: "NtfyEmoji", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return map
    }()

    private static let emojiValues = Set(aliases.values)

    static func formatTags(_ tags: [String]?) -> (prefix: String, hashtags: String) {
        var emojis: [String] = []
        var hashtags: [String] = []
        for rawTag in tags ?? [] {
            let tag = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty else { continue }
            if let emoji = emoji(for: tag) {
                emojis.append(emoji)
            } else {
                hashtags.append(tag.hasPrefix("#") ? tag : "#" + tag)
            }
        }
        let prefix = emojis.isEmpty ? "" : emojis.joined(separator: " ") + " "
        return (prefix, hashtags.joined(separator: " "))
    }

    private static func emoji(for tag: String) -> String? {
        if let emoji = aliases[tag] { return emoji }
        if tag.hasPrefix(":"), tag.hasSuffix(":") {
            return aliases[String(tag.dropFirst().dropLast())]
        }
        if emojiValues.contains(tag) { return tag }
        // Native emoji variants such as skin tones may have no shortcode.
        if tag.count == 1, tag.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation || $0.value == 0xFE0F }) {
            return tag
        }
        return nil
    }

    private static let links = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func expand(_ text: String) -> String {
        guard text.contains(":") else { return text }
        let codes = text.matches(of: #/:([a-z0-9_+-]+):/#)
        guard !codes.isEmpty else { return text }
        // A shortcode can be part of a URL path or query. Keep link targets intact.
        let urls = links?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
        let result = NSMutableString(string: text)
        for code in codes.reversed() {
            guard let emoji = aliases[String(code.1)] else { continue }
            let range = NSRange(code.range, in: text)
            guard !urls.contains(where: { NSIntersectionRange($0.range, range).length > 0 }) else { continue }
            result.replaceCharacters(in: range, with: emoji)
        }
        return result as String
    }
}
