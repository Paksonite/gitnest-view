import SwiftUI

/// Markdown the way forges write it in comments, descriptions and release
/// notes: headings, lists, quotes, code blocks, tables, rules and
/// `<details>`, with the bits of HTML bots use (comments, `<span>` colours,
/// `<sub>`, `<br>`, `<b>`, `<code>`, links) read rather than shown as tags.
enum Markdown {
    indirect enum Block: Equatable {
        case heading(Int, String)
        case paragraph(String, small: Bool)
        case item(String, marker: String, depth: Int)
        case quote(String)
        case code(String)
        case table([String], [[String]])
        case rule
        case details(String, [Block])
    }

    static func blocks(_ text: String) -> [Block] {
        var lines = stripComments(text).replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")[...]
        return parse(&lines, until: nil)
    }

    /// Reads blocks until a line closing `<details>` (when inside one).
    private static func parse(_ lines: inout ArraySlice<String>, until closing: String?) -> [Block] {
        var out: [Block] = []
        var paragraph: [String] = []
        func flush() {
            guard !paragraph.isEmpty else { return }
            let text = paragraph.joined(separator: "\n")
            let small = text.hasPrefix("<sub>") && text.hasSuffix("</sub>")
            out.append(.paragraph(small ? String(text.dropFirst(5).dropLast(6)) : text, small: small))
            paragraph = []
        }
        while let raw = lines.first {
            lines = lines.dropFirst()
            let line = raw.trimmingCharacters(in: .whitespaces)
            if let closing, line.lowercased().hasPrefix(closing) { break }
            if line.isEmpty { flush(); continue }
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                flush()
                let fence = String(line.prefix(3))
                var code: [String] = []
                while let next = lines.first {
                    lines = lines.dropFirst()
                    if next.trimmingCharacters(in: .whitespaces).hasPrefix(fence) { break }
                    code.append(next)
                }
                out.append(.code(code.joined(separator: "\n")))
                continue
            }
            if line.lowercased().hasPrefix("<details") {
                flush()
                var rest = String(line.drop { $0 != ">" }.dropFirst())
                var summary = "Details"
                if rest.isEmpty, let next = lines.first, next.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("<summary") {
                    rest = next.trimmingCharacters(in: .whitespaces)
                    lines = lines.dropFirst()
                }
                if let open = rest.range(of: "<summary>", options: .caseInsensitive),
                   let close = rest.range(of: "</summary>", options: .caseInsensitive), open.upperBound <= close.lowerBound {
                    summary = String(rest[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespaces)
                    rest = String(rest[close.upperBound...])
                }
                var inner = rest.trimmingCharacters(in: .whitespaces).isEmpty ? lines : [rest] + lines
                let body = parse(&inner, until: "</details")
                lines = inner
                out.append(.details(summary, body))
                continue
            }
            if let level = heading(line) {
                flush()
                out.append(.heading(level, line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)))
                continue
            }
            if isRule(line) { flush(); out.append(.rule); continue }
            if line.hasPrefix("|"), let next = lines.first, isDivider(next) {
                flush()
                lines = lines.dropFirst()
                let header = cells(line)
                var rows: [[String]] = []
                while let row = lines.first, row.trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    lines = lines.dropFirst()
                    rows.append(cells(row))
                }
                out.append(.table(header, rows))
                continue
            }
            if line.hasPrefix(">") {
                flush()
                var quoted = [String(line.dropFirst()).trimmingCharacters(in: .whitespaces)]
                while let next = lines.first?.trimmingCharacters(in: .whitespaces), next.hasPrefix(">") {
                    lines = lines.dropFirst()
                    quoted.append(String(next.dropFirst()).trimmingCharacters(in: .whitespaces))
                }
                out.append(.quote(quoted.joined(separator: "\n")))
                continue
            }
            if let (marker, text) = item(line) {
                flush()
                let indent = raw.prefix { $0 == " " || $0 == "\t" }.count
                out.append(.item(text, marker: marker, depth: min(indent / 2, 4)))
                continue
            }
            paragraph.append(line)
        }
        flush()
        return out
    }

    static func stripComments(_ text: String) -> String {
        var text = text
        while let open = text.range(of: "<!--") {
            let close = text.range(of: "-->", range: open.upperBound..<text.endIndex)?.upperBound ?? text.endIndex
            text.removeSubrange(open.lowerBound..<close)
        }
        return text
    }

    private static func heading(_ line: String) -> Int? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
        return hashes
    }

    private static func isRule(_ line: String) -> Bool {
        let bare = line.filter { $0 != " " }
        return bare.count >= 3 && (Set(bare) == ["-"] || Set(bare) == ["*"] || Set(bare) == ["_"])
    }

    private static func isDivider(_ line: String) -> Bool {
        let bare = line.trimmingCharacters(in: .whitespaces)
        return bare.hasPrefix("|") && bare.contains("-") && bare.allSatisfy { "|-: ".contains($0) }
    }

    static func cells(_ line: String) -> [String] {
        var bare = line.trimmingCharacters(in: .whitespaces)
        if bare.hasPrefix("|") { bare.removeFirst() }
        if bare.hasSuffix("|") && !bare.hasSuffix("\\|") { bare.removeLast() }
        var cells: [String] = [], cell = "", escaped = false
        for c in bare {
            if escaped { cell.append(c == "|" ? "|" : "\\\(c)"); escaped = false; continue }
            if c == "\\" { escaped = true; continue }
            if c == "|" { cells.append(cell.trimmingCharacters(in: .whitespaces)); cell = ""; continue }
            cell.append(c)
        }
        cells.append(cell.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func item(_ line: String) -> (String, String)? {
        for bullet in ["- ", "* ", "+ "] where line.hasPrefix(bullet) {
            let text = String(line.dropFirst(2))
            if text.hasPrefix("[ ] ") { return ("☐", String(text.dropFirst(4))) }
            if text.lowercased().hasPrefix("[x] ") { return ("☑", String(text.dropFirst(4))) }
            return ("•", text)
        }
        let digits = line.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count <= 3 {
            let rest = line.dropFirst(digits.count)
            if rest.hasPrefix(". ") || rest.hasPrefix(") ") { return ("\(digits).", String(rest.dropFirst(2))) }
        }
        return nil
    }

    // MARK: Inline

    /// Inline HTML turned into Markdown the parser reads; a `<span>` colour
    /// becomes a `^[text](tint: "#rrggbb")` attribute.
    static func inlineSource(_ text: String) -> String {
        var s = text
        let swaps: [(String, String)] = [
            (#"<br\s*/?>"#, "\n"),
            (#"</?(b|strong)>"#, "**"),
            (#"</?(i|em)>"#, "*"),
            (#"</?code>"#, "`"),
            (#"</?(s|del|strike)>"#, "~~"),
            (#"<a\s+[^>]*href="([^"]*)"[^>]*>(.*?)</a>"#, "[$2]($1)"),
            // Emphasis inside an attribute is not read, so it goes outside.
            (#"<span\s+[^>]*style="[^"]*color:\s*(#[0-9a-fA-F]{3,8})[^"]*"[^>]*>(\*{1,3}|`?)(.*?)\2</span>"#, "$2^[$3](tint: \"$1\")$2"),
        ]
        for (pattern, template) in swaps {
            s = s.replacingOccurrences(of: pattern, with: template, options: [.regularExpression, .caseInsensitive])
        }
        s = s.replacingOccurrences(of: #"</?[a-zA-Z][a-zA-Z0-9]*(\s[^<>]*)?/?>"#, with: "", options: .regularExpression)
        for (entity, char) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
            s = s.replacingOccurrences(of: entity, with: char)
        }
        return s
    }

    static func inline(_ text: String) -> AttributedString {
        let source = inlineSource(text)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var out = try? AttributedString(markdown: source, including: \.gitNest, options: options) else {
            return AttributedString(source)
        }
        for run in out.runs {
            if let hex = run.tint, let color = Color(hex: hex) { out[run.range].foregroundColor = color }
            if run.inlinePresentationIntent?.contains(.code) == true {
                out[run.range].font = .system(size: 11.5, design: .monospaced)
                out[run.range].backgroundColor = Theme.inset
            }
        }
        return out
    }
}

enum TintAttribute: CodableAttributedStringKey, MarkdownDecodableAttributedStringKey {
    typealias Value = String
    static let name = "tint"
}

extension AttributeScopes {
    struct GitNestAttributes: AttributeScope {
        let tint: TintAttribute
        let foundation: FoundationAttributes
        let swiftUI: SwiftUIAttributes
    }

    var gitNest: GitNestAttributes.Type { GitNestAttributes.self }
}

extension AttributeDynamicLookup {
    subscript<T: AttributedStringKey>(dynamicMember keyPath: KeyPath<AttributeScopes.GitNestAttributes, T>) -> T {
        self[T.self]
    }
}

private extension Color {
    init?(hex: String) {
        var digits = String(hex.dropFirst())
        if digits.count == 3 { digits = digits.map { "\($0)\($0)" }.joined() }
        guard digits.count >= 6, let value = UInt32(digits.prefix(6), radix: 16) else { return nil }
        self.init(red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}

/// Draws Markdown text as blocks.
struct MarkdownView: View {
    let blocks: [Markdown.Block]
    var size: CGFloat = 12.5

    init(_ text: String, size: CGFloat = 12.5) {
        self.blocks = Markdown.blocks(text)
        self.size = size
    }

    init(blocks: [Markdown.Block], size: CGFloat) {
        self.blocks = blocks
        self.size = size
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in view(block) }
        }
        .font(.system(size: size))
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func view(_ block: Markdown.Block) -> some View {
        switch block {
        case let .heading(level, text):
            Text(Markdown.inline(text))
                .font(.system(size: size + max(0, 4 - CGFloat(level)) * 1.5, weight: .semibold))
                .padding(.top, 3)
                .fixedSize(horizontal: false, vertical: true)
        case let .paragraph(text, small):
            Text(Markdown.inline(text))
                .font(.system(size: small ? size - 1.5 : size))
                .foregroundStyle(small ? Theme.secondary : Theme.text)
                .fixedSize(horizontal: false, vertical: true)
        case let .item(text, marker, depth):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker).foregroundStyle(Theme.tertiary).monospacedDigit()
                Text(Markdown.inline(text)).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(depth) * 14)
        case let .quote(text):
            Text(Markdown.inline(text))
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 9)
                .overlay(alignment: .leading) { Rectangle().fill(Theme.border).frame(width: 3) }
        case let .code(text):
            ScrollView(.horizontal) {
                Text(text)
                    .font(.system(size: size - 1.5, design: .monospaced))
                    .fixedSize()
                    .padding(8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.inset, in: RoundedRectangle(cornerRadius: 5))
        case let .table(header, rows):
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                    GridRow {
                        ForEach(Array(header.enumerated()), id: \.offset) { _, cell in
                            Text(Markdown.inline(cell)).fontWeight(.semibold)
                        }
                    }
                    Divider()
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(Markdown.inline(cell)).frame(maxWidth: 520, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .padding(8)
            }
            .background(Theme.inset, in: RoundedRectangle(cornerRadius: 5))
        case .rule:
            HLine()
        case let .details(summary, inner):
            DisclosureGroup {
                MarkdownView(blocks: inner, size: size).padding(.top, 4)
            } label: {
                Text(Markdown.inline(summary)).fontWeight(.medium)
            }
        }
    }
}
