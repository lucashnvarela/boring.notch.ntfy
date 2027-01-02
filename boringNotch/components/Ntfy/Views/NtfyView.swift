//
//  NtfyView.swift
//  boringNotch
//
//  Created by Lucas Varela on 26/04/2026.
//

import AppKit
import Defaults
import SwiftUI

struct NtfyView: View {
    @ObservedObject private var tvm = NtfyStateViewModel.shared

    @State private var selectedTopic: String?
    @State private var selectedMessageID: String?

    private var selectedMessage: NtfyMessage? {
        guard let id = selectedMessageID else { return nil }
        return tvm.messages(from: selectedTopic).first { $0.id == id }
    }

    var body: some View {
        Group {
            if tvm.inboxTopics.isEmpty {
                VStack {
                    Group {
                        if tvm.topics.isEmpty {
                            Text("No topics yet")
                            Text("You may not have access to any topic")
                                .font(.caption)
                                .foregroundColor(Color(white: 0.65))
                        } else {
                            Text("No topic is currently connected")
                            Text("Check your server connection")
                                .font(.caption)
                                .foregroundColor(Color(white: 0.65))
                        }
                    }
                    .font(.subheadline)
                    .foregroundColor(.white)
                    if tvm.historyAccount != nil && tvm.hasStoredMessages {
                        NtfyClearHistoryButton(scope: .all)
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    NtfyTopicsSidebar(
                        selectedTopic: selectedTopic,
                        topics: tvm.inboxTopics,
                        unreadCountAll: tvm.unreadCountAll,
                        onSelect: { topic in
                            withAnimation(.smooth) {
                                selectedTopic = topic?.name
                                selectedMessageID = nil
                            }
                        }
                    )
                    .frame(width: 122)
                    NtfyMessagesList(
                        selectedMessageID: $selectedMessageID,
                        messages: tvm.messages(from: selectedTopic),
                        onSelect: { message in
                            withAnimation(.smooth) {
                                selectedMessageID = selectedMessageID == message.id ? nil : message.id
                            }
                            NtfyManager.shared.markRead(message)
                        }
                    )
                    if let message = selectedMessage {
                        NtfyMessageDetail(message: message)
                            .frame(width: 215)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .onChange(of: tvm.inboxTopics.map(\.name)) { _, topics in
                    withAnimation(.smooth) {
                        if let topic = selectedTopic, !topics.contains(topic) {
                            selectedTopic = nil
                        }
                        selectedMessageID = nil
                    }
                }
                .onChange(of: tvm.messages(from: selectedTopic).map(\.id)) { _, ids in
                    guard let id = selectedMessageID, !ids.contains(id) else { return }
                    withAnimation(.smooth) {
                        selectedMessageID = nil
                    }
                }
            }
        }
    }
}

struct NtfyTopicMenuIcon: View {
    let color: Color

    // macOS menus extract the image without applying SwiftUI rotation effects.
    private static func dots(_ ink: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 14, height: 14), flipped: false) { _ in
            ink.setFill()
            for y in [2, 7, 12] {
                NSBezierPath(ovalIn: NSRect(x: 5.5, y: CGFloat(y) - 1.5, width: 3, height: 3)).fill()
            }
            return true
        }
    }

    var body: some View {
        Image(nsImage: Self.dots(NSColor(color)))
            .frame(width: 22, height: 24)
            .contentShape(Rectangle())
    }
}

private struct NtfyTopicsSidebar: View {
    let selectedTopic: String?
    let topics: [NtfyTopic]
    let unreadCountAll: Int
    let onSelect: (NtfyTopic?) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                NtfyTopicRow(topic: nil, isSelected: selectedTopic == nil, unreadCount: unreadCountAll, onSelect: onSelect)
                ForEach(topics) { topic in
                    NtfyTopicRow(
                        topic: topic, isSelected: selectedTopic == topic.id,
                        unreadCount: topic.unreadCount, onSelect: onSelect
                    )
                }
            }
        }
        .scrollIndicators(.never)
    }
}

private struct NtfyTopicRow: View {
    let topic: NtfyTopic?
    let isSelected: Bool
    let unreadCount: Int
    let onSelect: (NtfyTopic?) -> Void
    @State private var isHovered = false

    var body: some View {
        let label = topic?.displayName ?? topic?.name ?? String(localized: "All")
        let labelColor: Color = isSelected ? .white : .secondary
        let showActions = isSelected || isHovered
        return HStack(spacing: 2) {
            Button {
                onSelect(topic)
            } label: {
                HStack(spacing: 4) {
                    Text(label)
                        .font(.callout)
                        .foregroundStyle(labelColor)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    if unreadCount > 0 {
                        Text("\(unreadCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
                .padding(.leading, 7)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Menu {
                Button {
                    NtfyManager.shared.markAllRead(in: topic?.id)
                } label: {
                    Label("Mark all as read", systemImage: "checkmark.circle")
                }
                .disabled(unreadCount == 0)
                NtfyClearHistoryButton(scope: topic.map { .topic($0.id) } ?? .all)
            } label: {
                NtfyTopicMenuIcon(color: labelColor)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .opacity(showActions ? 1 : 0)
            .animation(.easeInOut(duration: 0.18), value: showActions)
            .allowsHitTesting(showActions)
            .help("Actions for \(label)")
        }
        .padding(.trailing, 3)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? Color(nsColor: .secondarySystemFill) : .clear)
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .animation(.smooth, value: unreadCount)
    }
}

private struct NtfyMessagesList: View {
    @Environment(\.calendar) private var calendar
    @State private var referenceDate = Date.now
    @Binding var selectedMessageID: String?
    let messages: [NtfyMessage]
    let onSelect: (NtfyMessage) -> Void

    var body: some View {
        Group {
            if messages.isEmpty {
                VStack {
                    Text("No messages yet")
                        .font(.subheadline)
                        .foregroundColor(.white)
                    Text("Waiting for incoming messages")
                        .font(.caption)
                        .foregroundColor(Color(white: 0.65))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                let groups = Dictionary(grouping: messages) { calendar.startOfDay(for: $0.time) }
                let today = calendar.startOfDay(for: referenceDate)
                GeometryReader { viewport in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(groups.keys.sorted(by: >), id: \.self) { day in
                                if groups.count > 1 || day != today {
                                    daySeparator(day, today: today)
                                }
                                ForEach(groups[day, default: []]) { message in
                                    NtfyMessageItem(
                                        message: message,
                                        isSelected: selectedMessageID == message.id
                                    )
                                    .onTapGesture {
                                        onSelect(message)
                                    }
                                    .transition(.move(edge: .top).combined(with: .opacity))
                                }
                            }
                        }
                        .animation(.smooth, value: messages.count)
                        .frame(maxWidth: .infinity, minHeight: viewport.size.height, alignment: .top)
                        .background {
                            if selectedMessageID != nil {
                                Color.clear
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        withAnimation(.smooth) {
                                            selectedMessageID = nil
                                        }
                                    }
                            }
                        }
                    }
                    .scrollIndicators(.never)
                }
            }
        }
        .onAppear { referenceDate = .now }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            referenceDate = .now
        }
    }

    private func daySeparator(_ day: Date, today: Date) -> some View {
        HStack(spacing: 8) {
            Rectangle().fill(.quaternary).frame(height: 1)
            if day == today {
                Text("Today")
            } else if day == calendar.date(byAdding: .day, value: -1, to: today) {
                Text("Yesterday")
            } else {
                Text(day, format: .dateTime.day().month().year())
            }
            Rectangle().fill(.quaternary).frame(height: 1)
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }
}

private struct NtfyMessageItem: View {
    let message: NtfyMessage
    let isSelected: Bool

    var body: some View {
        let isDimmed = message.isRead && !isSelected
        HStack(spacing: 4) {
            Rectangle()
                .fill(message.priority.color)
                .frame(width: 3)
                .cornerRadius(1.5)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(message.displayTitle ?? message.topic)
                        .font(.callout)
                        .fontWeight(message.isRead ? .regular : .medium)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text(message.time, style: .time)
                        .font(.caption)
                        .fixedSize()
                }
                .foregroundStyle(.white)
                NtfyBodyText(content: message.displayBody, singleLine: true)
                    .equatable()
            }
        }
        .opacity(isDimmed ? 0.65 : 1)
        .animation(.easeInOut(duration: 0.18), value: isDimmed)
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Color(nsColor: .secondarySystemFill) : .clear)
        )
        .contentShape(Rectangle())
    }
}

private struct NtfyMessageDetail: View {
    let message: NtfyMessage

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE d MMM HH:mm"
        return f
    }()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                header
                NtfyMessageBody(message: message)
                    .id(message.id)
            }
        }
        .scrollIndicators(.never)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(message.topic)
                    .fontWeight(.medium)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(message.priority.label.capitalized)
                    .fontWeight(.semibold)
                    .foregroundStyle(message.priority.color)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(message.priority.color.opacity(0.16), in: Capsule())
                    .fixedSize()
            }
            .font(.caption)
            if let title = message.displayTitle {
                Text(title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.white)
            }
            Text(Self.dateFormatter.string(from: message.time))
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }
}

struct NtfyClearHistoryButton: View {
    enum Scope {
        case topic(String)
        case all
    }

    let scope: Scope
    @ObservedObject private var model = NtfyStateViewModel.shared

    private var hasMessages: Bool {
        switch scope {
        case .topic(let id): return !model.messages(from: id).isEmpty
        case .all: return model.hasStoredMessages
        }
    }

    var body: some View {
        Button(role: .destructive, action: confirm) {
            switch scope {
            case .topic: Label("Clear topic history", systemImage: "trash")
            case .all: Label("Clear all history", systemImage: "trash")
            }
        }
        .disabled(model.historyAccount == nil || !hasMessages)
    }

    private func confirm() {
        guard let account = model.historyAccount else { return }
        let interaction = SharingStateManager.shared
        interaction.beginInteraction()
        defer { interaction.endInteraction() }

        let alert = NSAlert()
        alert.alertStyle = .warning
        switch scope {
        case .topic(let topic):
            alert.messageText = String(localized: "Clear history for “\(topic)”?")
            alert.informativeText = String(localized: "This permanently removes messages for this topic from this Mac. Messages on the server and other devices are unaffected.")
        case .all:
            alert.messageText = String(localized: "Clear all history for this account?")
            alert.informativeText = String(localized: "This permanently removes messages for every topic in this account from this Mac, including disabled topics. Messages on the server and other devices are unaffected.")
        }
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Clear history")).hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        switch scope {
        case .topic(let topic): NtfyManager.shared.clearHistory(for: topic, account: account)
        case .all: NtfyManager.shared.clearAllHistory(account: account)
        }
    }
}
