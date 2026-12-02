import AppKit

/// A piece of an assistant message. Prose flows as text; code and tables get
/// their own boxes.
enum MDSegment: Equatable {
    case prose(String)
    case code(lang: String, text: String)
    case table([[String]])
}

/// Just enough Markdown for what Claude writes: headings, lists, quotes,
/// fenced code, tables, and inline bold, italic, code and links.
enum ChatMarkdown {

    static func segments(_ text: String) -> [MDSegment] {
        var out: [MDSegment] = []
        var prose: [String] = []
        var code: [String]?
        var lang = ""
        var fence = "```"
        let lines = text.components(separatedBy: "\n")

        func flushProse() {
            // blank lines at the edges of a block are spacing the layout adds itself
            while prose.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { prose.removeFirst() }
            while prose.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { prose.removeLast() }
            if !prose.isEmpty { out.append(.prose(prose.joined(separator: "\n"))) }
            prose = []
        }

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if code != nil {
                if trimmed.hasPrefix(fence) && trimmed.allSatisfy({ $0 == fence.first }) {
                    out.append(.code(lang: lang, text: code!.joined(separator: "\n")))
                    code = nil
                } else {
                    code!.append(line)
                }
                i += 1
                continue
            }

            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushProse()
                let mark = trimmed.first!
                fence = String(trimmed.prefix { $0 == mark })
                lang = trimmed.dropFirst(fence.count).trimmingCharacters(in: .whitespaces)
                code = []
                i += 1
                continue
            }

            if isTableRow(trimmed), i + 1 < lines.count, isTableRule(lines[i + 1]) {
                flushProse()
                var rows = [cells(trimmed)]
                i += 2
                while i < lines.count, isTableRow(lines[i].trimmingCharacters(in: .whitespaces)) {
                    rows.append(cells(lines[i]))
                    i += 1
                }
                out.append(.table(rows))
                continue
            }

            prose.append(line)
            i += 1
        }
        flushProse()
        // a fence still open means the block is still streaming in
        if let code { out.append(.code(lang: lang, text: code.joined(separator: "\n"))) }
        return out
    }

    private static func isTableRow(_ s: String) -> Bool {
        s.hasPrefix("|") && s.dropFirst().contains("|")
    }

    private static func isTableRule(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        return t.contains("-") && t.contains("|")
            && t.allSatisfy { "|-: ".contains($0) }
    }

    private static func cells(_ row: String) -> [String] {
        var t = row.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|") { t.removeLast() }
        return t.components(separatedBy: "|").map {
            stripInline($0.trimmingCharacters(in: .whitespaces))
        }
    }

    /// Table cells are shown in a fixed-width grid, so their inline marks go.
    private static func stripInline(_ s: String) -> String {
        (try? NSAttributedString(
            markdown: s,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))?.string ?? s
    }

    /// A table as aligned fixed-width text.
    static func tableText(_ rows: [[String]]) -> String {
        let columns = rows.map(\.count).max() ?? 0
        var widths = [Int](repeating: 0, count: columns)
        for row in rows {
            for (c, cell) in row.enumerated() { widths[c] = max(widths[c], cell.count) }
        }
        func render(_ row: [String]) -> String {
            (0..<columns).map { c in
                let cell = c < row.count ? row[c] : ""
                return cell + String(repeating: " ", count: widths[c] - cell.count)
            }.joined(separator: "   ").trimmingCharacters(in: .whitespaces)
        }
        var lines = rows.map(render)
        if lines.count > 1 {
            lines.insert(widths.map { String(repeating: "─", count: $0) }
                .joined(separator: "   "), at: 1)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - prose

    static let bodySize: CGFloat = 13.5

    static func prose(_ text: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let base = NSFont.systemFont(ofSize: bodySize)
        var first = true

        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let indent = CGFloat(raw.prefix { $0 == " " || $0 == "\t" }.count) * 4
            if !first { out.append(NSAttributedString(string: "\n")) }
            first = false

            let style = NSMutableParagraphStyle()
            style.lineSpacing = 2.5
            style.paragraphSpacing = 3
            let piece: NSAttributedString

            if line.isEmpty {
                // an empty paragraph, shrunk, is the gap between paragraphs
                out.append(NSAttributedString(string: " ", attributes: [
                    .font: NSFont.systemFont(ofSize: 5), .paragraphStyle: style]))
                continue
            } else if let h = heading(line) {
                let size: CGFloat = [19, 16.5, 15, 14, 13.5, 13.5][h.level - 1]
                style.paragraphSpacingBefore = out.length == 0 ? 0 : 6
                style.paragraphSpacing = 4
                piece = inline(h.text, font: .systemFont(ofSize: size, weight: .semibold),
                               color: Text.primary)
            } else if line.count >= 3, line.allSatisfy({ "-*_ ".contains($0) }),
                      line.filter({ $0 != " " }).count >= 3 {
                piece = NSAttributedString(string: String(repeating: "─", count: 24),
                                           attributes: [.font: base,
                                                        .foregroundColor: Ink.border])
            } else if let item = listItem(line) {
                let marker = item.marker + "\u{00A0}"
                let markerWidth = (marker as NSString)
                    .size(withAttributes: [.font: base]).width + 3
                style.firstLineHeadIndent = indent
                style.headIndent = indent + markerWidth
                style.tabStops = [NSTextTab(textAlignment: .left, location: indent + markerWidth)]
                let m = NSMutableAttributedString(string: item.marker + "\t", attributes: [
                    .font: base, .foregroundColor: Text.muted])
                m.append(inline(item.text, font: base, color: Text.primary))
                piece = m
            } else if line.hasPrefix(">") {
                let body = line.dropFirst().trimmingCharacters(in: .whitespaces)
                style.firstLineHeadIndent = 12
                style.headIndent = 12
                piece = inline(body, font: base, color: Text.secondary)
            } else {
                style.firstLineHeadIndent = indent
                style.headIndent = indent
                piece = inline(line, font: base, color: Text.primary)
            }

            let m = NSMutableAttributedString(attributedString: piece)
            m.addAttribute(.paragraphStyle, value: style,
                           range: NSRange(location: 0, length: m.length))
            out.append(m)
        }
        return out
    }

    private static func heading(_ line: String) -> (level: Int, text: String)? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
        return (hashes, line.dropFirst(hashes).trimmingCharacters(in: .whitespaces))
    }

    private static func listItem(_ line: String) -> (marker: String, text: String)? {
        if let c = line.first, "-*+".contains(c), line.dropFirst().first == " " {
            var text = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
            // task list boxes
            if text.hasPrefix("[ ] ") { text = "☐ " + text.dropFirst(4) }
            else if text.lowercased().hasPrefix("[x] ") { text = "☑ " + text.dropFirst(4) }
            return ("•", text)
        }
        let digits = line.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count <= 3 {
            let rest = line.dropFirst(digits.count)
            if let dot = rest.first, dot == "." || dot == ")", rest.dropFirst().first == " " {
                return ("\(digits).", rest.dropFirst(2).trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }

    /// Bold, italic, inline code, strikethrough and links within one line.
    static func inline(_ s: String, font: NSFont, color: NSColor) -> NSAttributedString {
        guard s.contains(where: { "*_`[~<\\".contains($0) }),
              let parsed = try? NSAttributedString(
                markdown: s,
                options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else {
            return NSAttributedString(string: s, attributes: [.font: font,
                                                              .foregroundColor: color])
        }
        let out = NSMutableAttributedString(string: parsed.string, attributes: [
            .font: font, .foregroundColor: color])
        parsed.enumerateAttributes(in: NSRange(location: 0, length: parsed.length)) { attrs, range, _ in
            let intent = (attrs[.inlinePresentationIntent] as? NSNumber)?.uintValue ?? 0
            var traits: NSFontDescriptor.SymbolicTraits = []
            if intent & 1 != 0 { traits.insert(.italic) }
            if intent & 2 != 0 { traits.insert(.bold) }
            if intent & 4 != 0 {
                out.addAttributes([
                    .font: NSFont.monospacedSystemFont(ofSize: font.pointSize - 1,
                                                       weight: .regular),
                    .foregroundColor: Ink.terminal,
                ], range: range)
            } else if !traits.isEmpty {
                let d = font.fontDescriptor.withSymbolicTraits(
                    font.fontDescriptor.symbolicTraits.union(traits))
                out.addAttribute(.font, value: NSFont(descriptor: d, size: font.pointSize) ?? font,
                                 range: range)
            }
            if intent & 32 != 0 {
                out.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue,
                                 range: range)
            }
            if let link = attrs[.link] {
                out.addAttributes([.link: link, .foregroundColor: Ink.info], range: range)
            }
        }
        return out
    }

    static func mono(_ s: String, size: CGFloat = 12, color: NSColor = Text.primary)
        -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2
        return NSAttributedString(string: s, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular),
            .foregroundColor: color, .paragraphStyle: style])
    }
}
