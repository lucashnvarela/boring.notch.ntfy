//
//  MarqueeTextView.swift
//  boringNotch
//
//  Created by Richard Kunkli on 08/08/2024.
//

import SwiftUI

struct MarqueeText: View {
    @Binding var text: String
    let font: Font
    let nsFont: NSFont.TextStyle
    let textColor: Color
    let backgroundColor: Color
    let minDuration: Double
    let frameWidth: CGFloat
    let scrollingEnabled: Bool
    @State private var textWidth: CGFloat = 0

    init(_ text: Binding<String>, font: Font = .body, nsFont: NSFont.TextStyle = .body, textColor: Color = .primary, backgroundColor: Color = .clear, minDuration: Double = 3.0, frameWidth: CGFloat = 200, scrollingEnabled: Bool = true) {
        _text = text
        self.font = font
        self.nsFont = nsFont
        self.textColor = textColor
        self.backgroundColor = backgroundColor
        self.minDuration = minDuration
        self.frameWidth = frameWidth
        self.scrollingEnabled = scrollingEnabled
    }

    private var label: some View {
        Text(text)
            .font(font)
            .foregroundColor(textColor)
            .fixedSize(horizontal: true, vertical: false)
    }

    var body: some View {
        GeometryReader { _ in
            Group {
                if scrollingEnabled && frameWidth > 0 && textWidth > frameWidth {
                    ScrollingLabel(label: label, width: textWidth, delay: minDuration)
                        .id(textWidth)
                        .id(text)
                } else {
                    label
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { textWidth = $0 }
            .background(backgroundColor)
            .frame(width: frameWidth, alignment: .leading)
            .clipped()
        }
        .frame(height: NSFont.preferredFont(forTextStyle: nsFont).pointSize * 1.3, alignment: .top)
    }
}

private struct ScrollingLabel<Label: View>: View {
    let label: Label
    let width: CGFloat
    let delay: Double
    private let gap: CGFloat = 20
    @State private var scrolling = false

    var body: some View {
        // The second copy must not contribute to the measured width.
        label
            .overlay(alignment: .leading) { label.offset(x: width + gap) }
            .offset(x: scrolling ? -(width + gap) : 0)
            .onAppear {
                let duration = Double(width + gap / 2) / 30
                withAnimation(.linear(duration: duration).delay(delay).repeatForever(autoreverses: false)) {
                    scrolling = true
                }
            }
    }
}
