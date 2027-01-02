import AppKit
import SwiftUI

struct NtfyBodyText: View, Equatable {
    let content: NtfyBody
    let singleLine: Bool

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    var body: some View {
        switch content {
        case .plain(let body):
            let text = singleLine ? body.trimmingCharacters(in: .newlines) : body
            if let linkedText = linkedText(text) {
                LinkedText(text: linkedText, singleLine: singleLine)
            } else {
                Text(verbatim: text)
                    .font(singleLine ? .caption : .callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(singleLine ? 1 : nil)
            }
        case .markdown(let body, let prefix):
            LinkedText(text: NtfyMarkdown.render(body, prefix: prefix, singleLine: singleLine),
                       singleLine: singleLine)
        }
    }

    // Replace from the end so detector ranges still refer to the original UTF-16 offsets.
    private func linkedText(_ text: String) -> NSAttributedString? {
        guard let detector = Self.detector else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        let matches = detector.matches(in: text, range: range)
        guard !matches.isEmpty else { return nil }
        let result = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.preferredFont(forTextStyle: singleLine ? .caption1 : .callout),
            .foregroundColor: NSColor.secondaryLabelColor
        ])
        var hasLinks = false
        for match in matches.reversed() {
            guard let url = NtfyActionRequest.webURL(match.url?.absoluteString),
                  let host = url.host, !host.isEmpty else { continue }
            result.replaceCharacters(in: match.range, with: host)
            result.addAttributes([.link: url, .toolTip: url.absoluteString],
                                 range: NSRange(location: match.range.location, length: host.utf16.count))
            hasLinks = true
        }
        return hasLinks ? result : nil
    }
}

// NSTextView supports a different hover tooltip for each inline link.
private struct LinkedText: NSViewRepresentable {
    let text: NSAttributedString
    let singleLine: Bool

    func makeNSView(context: Context) -> LinkTextView {
        let view = LinkTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isVerticallyResizable = false
        view.textContainerInset = .zero
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.lineFragmentPadding = 0
        view.linkTextAttributes = [.foregroundColor: NSColor.controlAccentColor]
        return view
    }

    func updateNSView(_ view: LinkTextView, context: Context) {
        view.textContainer?.maximumNumberOfLines = singleLine ? 1 : 0
        view.textContainer?.lineBreakMode = singleLine ? .byTruncatingTail : .byWordWrapping
        if !view.attributedString().isEqual(to: text) {
            view.textStorage?.setAttributedString(text)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: LinkTextView, context: Context) -> CGSize? {
        guard let layout = view.layoutManager, let container = view.textContainer else { return nil }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? ceil(text.size().width)
        container.size = CGSize(width: max(1, width), height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: ceil(layout.usedRect(for: container).height))
    }
}

private final class LinkTextView: NSTextView {
    // In the list, leave clicks outside links to the message row.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        guard let container = textContainer,
              container.maximumNumberOfLines == 1, let layout = layoutManager else {
            return hit
        }
        let local = convert(point, from: superview)
        let glyph = layout.glyphIndex(for: local, in: container)
        guard glyph < layout.numberOfGlyphs,
              layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(local),
              textStorage?.attribute(.link, at: layout.characterIndexForGlyph(at: glyph), effectiveRange: nil) != nil
        else { return nil }
        return hit
    }
}
