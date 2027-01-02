import AppKit

/// Convert Foundation's Markdown intents to the subset of attributes used by the notch.
/// Never pass through attachments, remote image URLs or arbitrary link schemes.
@MainActor
enum NtfyMarkdown {
    static let codeBlock = NSAttributedString.Key("ntfy.codeBlock")
    static let inlineCode = NSAttributedString.Key("ntfy.inlineCode")
    static let blockPadding: CGFloat = 6

    static func render(_ body: AttributedString, prefix: String, singleLine: Bool) -> NSAttributedString {
        let font = NSFont.preferredFont(forTextStyle: singleLine ? .caption1 : .callout)
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
        let result = NSMutableAttributedString(string: prefix, attributes: base)
        var previousBlock: Int?
        var previousItem: Int?
        var hasContent = false

        for run in body.runs {
            let block = Block(run.presentationIntent)
            let inline = run.inlinePresentationIntent ?? []
            let code = block.isCode || inline.contains(.code)
            var text = String(body.characters[run.range])
            var attributes = base
            if inline.contains(.softBreak) || inline.contains(.lineBreak) {
                text = singleLine ? " " : "\n"
            } else if block.isRule {
                if singleLine { continue }
                text = "────────────────"
                attributes[.foregroundColor] = NSColor.separatorColor
            } else if run.imageURL != nil {
                // Foundation uses an object replacement character for empty alt text.
                text = text.replacingOccurrences(of: "\u{fffc}", with: "")
            } else if block.isCode {
                if text.hasSuffix("\n") { text.removeLast() }
            } else if let link = run.link {
                if let url = NtfyActionRequest.webURL(link.absoluteString), let host = url.host {
                    if !code && (text == url.absoluteString || "http://" + text == url.absoluteString) {
                        text = host
                    }
                    attributes[.link] = url
                    attributes[.toolTip] = url.absoluteString
                }
            } else if !code {
                text = NtfyEmoji.expand(text)
            }

            guard !text.isEmpty else { continue }
            if singleLine { text = text.replacingOccurrences(of: "\n", with: " ") }
            var paragraphStart = result.length
            if !hasContent || previousBlock != block.id {
                if hasContent || (!singleLine && block.isCode && !prefix.isEmpty) {
                    // Keep a leading notification emoji out of the copyable code block.
                    result.append(NSAttributedString(string: singleLine ? " " : "\n", attributes: base))
                }
                if !singleLine {
                    paragraphStart = result.length
                    var marker = block.quoted ? "│ " : ""
                    if block.item != previousItem { marker += block.marker }
                    result.append(NSAttributedString(string: marker, attributes: base))
                }
                previousItem = block.item
                previousBlock = block.id
                hasContent = true
            }
            if !singleLine {
                attributes[.font] = block.styledFont(font, inline: inline)
                if block.heading != nil { attributes[.foregroundColor] = NSColor.labelColor }
                if code { attributes[block.isCode ? codeBlock : inlineCode] = true }
            }
            result.append(NSAttributedString(string: text, attributes: attributes))
            if block.isCode && !singleLine {
                styleCodeBlock(in: result, from: paragraphStart)
            }
        }
        return result
    }

    // Keep literal line breaks for copying. Only the outside edges need vertical spacing.
    private static func styleCodeBlock(in result: NSMutableAttributedString, from start: Int) {
        let string = result.string as NSString
        var index = start
        while index < string.length {
            let range = string.paragraphRange(for: NSRange(location: index, length: 1))
            let style = NSMutableParagraphStyle()
            style.firstLineHeadIndent = 8
            style.headIndent = 8
            style.tailIndent = -8
            if index == start { style.paragraphSpacingBefore = blockPadding + 3 }
            if NSMaxRange(range) == string.length { style.paragraphSpacing = blockPadding + 3 }
            result.addAttribute(.paragraphStyle, value: style, range: range)
            index = NSMaxRange(range)
        }
    }

    private struct Block {
        let id: Int?
        var heading: Int?
        var item: Int?
        var marker = ""
        var quoted = false
        var isCode = false
        var isRule = false

        init(_ intent: PresentationIntent?) {
            id = intent?.components.first?.identity
            var ordered = false
            // Walk from the outer list to the innermost item.
            for component in (intent?.components ?? []).reversed() {
                switch component.kind {
                case .header(let level): heading = level
                case .blockQuote: quoted = true
                case .codeBlock: isCode = true
                case .thematicBreak: isRule = true
                case .orderedList: ordered = true
                case .unorderedList: ordered = false
                case .listItem(let ordinal):
                    item = component.identity
                    marker = ordered ? "\(ordinal). " : "• "
                default: break
                }
            }
        }

        func styledFont(_ base: NSFont, inline: InlinePresentationIntent) -> NSFont {
            if isCode || inline.contains(.code) {
                return .monospacedSystemFont(ofSize: base.pointSize - 1, weight: .regular)
            }
            var font = base
            if let heading {
                font = .systemFont(ofSize: base.pointSize + CGFloat(max(0, 3 - heading)), weight: .semibold)
            }
            if inline.contains(.stronglyEmphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
            if quoted || inline.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            return font
        }
    }
}
