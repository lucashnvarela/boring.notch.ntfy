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
        var height = layout.usedRect(for: container).height
        if text.length > 0, text.attribute(NtfyMarkdown.codeBlock, at: text.length - 1, effectiveRange: nil) != nil {
            height += NtfyMarkdown.blockPadding
        }
        return CGSize(width: width, height: ceil(height))
    }
}

private final class LinkTextView: NSTextView {
    // Paint behind TextKit's selection and glyphs without inserting padding into copied text.
    override func draw(_ dirtyRect: NSRect) {
        if let layout = layoutManager, let container = textContainer, let storage = textStorage,
           container.maximumNumberOfLines == 0 {
            drawCode(in: storage, layout: layout, container: container)
        }
        super.draw(dirtyRect)
    }

    private func drawCode(in storage: NSTextStorage, layout: NSLayoutManager, container: NSTextContainer) {
        let origin = textContainerOrigin
        let fullRange = NSRange(location: 0, length: storage.length)
        NSColor.quaternaryLabelColor.setFill()
        storage.enumerateAttribute(NtfyMarkdown.codeBlock, in: fullRange) { value, range, _ in
            guard value != nil else { return }
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let lines = layout.boundingRect(forGlyphRange: glyphs, in: container)
            let rect = NSRect(x: origin.x, y: origin.y + lines.minY, width: container.size.width, height: lines.height)
                .insetBy(dx: 0, dy: -NtfyMarkdown.blockPadding)
            NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        }

        let string = storage.string as NSString
        let visible = CharacterSet.whitespacesAndNewlines.inverted
        storage.enumerateAttribute(NtfyMarkdown.inlineCode, in: fullRange) { value, range, _ in
            guard value != nil else { return }
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            layout.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, line, _ in
                let characters = layout.characterRange(forGlyphRange: line, actualGlyphRange: nil)
                let span = NSIntersectionRange(characters, range)
                let first = string.rangeOfCharacter(from: visible, options: [], range: span)
                guard first.location != NSNotFound else { return }
                let last = string.rangeOfCharacter(from: visible, options: .backwards, range: span)
                let trimmed = layout.glyphRange(forCharacterRange: NSUnionRange(first, last), actualCharacterRange: nil)
                let rect = layout.boundingRect(forGlyphRange: trimmed, in: container)
                    .offsetBy(dx: origin.x, dy: origin.y)
                NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()
            }
        }
    }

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
