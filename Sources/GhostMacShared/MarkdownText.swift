import Foundation
import SwiftUI

public struct MarkdownText: View {
    public let content: String
    public let font: Font

    public init(_ content: String, font: Font = .subheadline) {
        self.content = content
        self.font = font
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                renderLine(line)
            }
        }
    }

    private var lines: [String] {
        content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
    }

    @ViewBuilder
    private func renderLine(_ rawLine: String) -> some View {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            Spacer().frame(height: 2)
        } else if trimmed.hasPrefix("### ") {
            inlineText(String(trimmed.dropFirst(4)))
                .font(font.weight(.semibold))
        } else if trimmed.hasPrefix("## ") {
            inlineText(String(trimmed.dropFirst(3)))
                .font(font.weight(.bold))
        } else if trimmed.hasPrefix("# ") {
            inlineText(String(trimmed.dropFirst(2)))
                .font(.headline)
        } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
            HStack(alignment: .top, spacing: 6) {
                Text("•")
                    .font(font.weight(.semibold))
                inlineText(String(trimmed.dropFirst(2)))
                    .font(font)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            inlineText(rawLine)
                .font(font)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func inlineText(_ text: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attributed)
        }
        return Text(text)
    }
}
