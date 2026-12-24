import Foundation

/// One block of a note. Inline styling (bold, links) stays as Markdown in `text`.
enum UIMarkdownBlock: Equatable {
    enum Marker: Equatable {
        case bullet
        case number(String)
        /// `line` is the source line, so ticking the box can edit the Markdown.
        case check(done: Bool, line: Int)
    }

    case heading(level: Int, text: String)
    case paragraph(String)
    case item(level: Int, marker: Marker, text: String)
    case quote(String)
    case code(String)
    case table([[String]])
    case rule
}

/// The part of Markdown that notes use. Anything it doesn't know stays visible as text.
enum UIMarkdown {
    static func parse(_ markdown: String) -> [UIMarkdownBlock] {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [UIMarkdownBlock] = []
        /// Indents of the list items we are inside, so 2-, 3- and 4-space nesting all work.
        var indents: [Int] = []
        var previousWasBlank = true
        var index = 0

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            defer { index += 1 }

            if trimmed.isEmpty {
                previousWasBlank = true
                continue
            }
            let afterBlank = previousWasBlank
            previousWasBlank = false

            if trimmed.hasPrefix("```") {
                var code: [String] = []
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[index])
                    index += 1
                }
                blocks.append(.code(code.joined(separator: "\n")))
                indents = []
            } else if let heading = heading(trimmed) {
                blocks.append(heading)
                indents = []
            } else if isRule(trimmed) {
                blocks.append(.rule)
                indents = []
            } else if let item = UIListLine(line) {
                while let last = indents.last, item.indent <= last { indents.removeLast() }
                let level = indents.count
                indents.append(item.indent)
                let marker: UIMarkdownBlock.Marker
                if let done = item.checked {
                    marker = .check(done: done, line: index)
                } else if let number = item.number {
                    marker = .number("\(number).")
                } else {
                    marker = .bullet
                }
                blocks.append(.item(level: level, marker: marker, text: item.text))
            } else if trimmed.hasPrefix(">") {
                let text = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                if !afterBlank, case .quote(let earlier)? = blocks.last {
                    blocks[blocks.count - 1] = .quote(earlier + "\n" + text)
                } else {
                    blocks.append(.quote(text))
                }
                indents = []
            } else if trimmed.hasPrefix("|"), trimmed.hasSuffix("|"), trimmed.count > 1 {
                let cells = tableCells(trimmed)
                if !afterBlank, case .table(let rows)? = blocks.last {
                    if !isTableDivider(cells) { blocks[blocks.count - 1] = .table(rows + [cells]) }
                } else {
                    blocks.append(.table([cells]))
                }
                indents = []
            } else if case .item(let level, let marker, let text)? = blocks.last,
                      !afterBlank || line.first?.isWhitespace == true {
                // Wrapped text belongs to the list item above it.
                blocks[blocks.count - 1] = .item(level: level, marker: marker, text: text + "\n" + trimmed)
            } else if !afterBlank, case .paragraph(let earlier)? = blocks.last {
                // People typing notes expect their line breaks to stay.
                blocks[blocks.count - 1] = .paragraph(earlier + "\n" + trimmed)
            } else {
                blocks.append(.paragraph(trimmed))
                indents = []
            }
        }
        return blocks
    }

    /// Ticks or unticks the checkbox on a source line.
    static func togglingCheckbox(in markdown: String, line: Int) -> String {
        var lines = markdown.components(separatedBy: "\n")
        guard lines.indices.contains(line), let done = UIListLine(lines[line])?.checked,
              let box = lines[line].range(of: #"\[[ xX]\]"#, options: .regularExpression) else { return markdown }
        lines[line].replaceSubrange(box, with: done ? "[ ]" : "[x]")
        return lines.joined(separator: "\n")
    }

    static func heading(_ trimmed: String) -> UIMarkdownBlock? {
        let level = trimmed.prefix { $0 == "#" }.count
        guard (1...6).contains(level), trimmed.dropFirst(level).first == " " else { return nil }
        let text = trimmed.dropFirst(level).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : .heading(level: level, text: text)
    }

    private static func isRule(_ trimmed: String) -> Bool {
        let marks = trimmed.filter { $0 != " " }
        guard marks.count >= 3, let first = marks.first, "-*_".contains(first) else { return false }
        return marks.allSatisfy { $0 == first }
    }

    private static func tableCells(_ trimmed: String) -> [String] {
        trimmed.dropFirst().dropLast().components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func isTableDivider(_ cells: [String]) -> Bool {
        cells.allSatisfy { !$0.isEmpty && $0.allSatisfy { "-: ".contains($0) } }
    }
}

/// A line that starts a list item: "- text", "2. text", "- [ ] text".
struct UIListLine: Equatable {
    /// In columns; a tab counts as four.
    let indent: Int
    let number: Int?
    let checked: Bool?
    let text: String
    /// Everything before the text, exactly as written.
    let prefix: String

    init?(_ line: String) {
        let whitespace = line.prefix { $0 == " " || $0 == "\t" }
        var rest = line.dropFirst(whitespace.count)
        if let mark = rest.first, "-*+•".contains(mark), rest.dropFirst().first == " " {
            number = nil
            rest = rest.dropFirst(2)
        } else {
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            let tail = rest.dropFirst(digits.count)
            guard (1...3).contains(digits.count), let value = Int(digits),
                  let dot = tail.first, dot == "." || dot == ")", tail.dropFirst().first == " " else { return nil }
            number = value
            rest = tail.dropFirst(2)
        }
        let box = rest.prefix(3).lowercased()
        if box == "[ ]" || box == "[x]", rest.count == 3 || rest.dropFirst(3).first == " " {
            checked = box == "[x]"
            rest = rest.dropFirst(min(4, rest.count))
        } else {
            checked = nil
        }
        indent = whitespace.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        text = rest.trimmingCharacters(in: .whitespaces)
        prefix = String(line.dropLast(rest.count))
    }

    /// What the next line should start with when Return is pressed at the end of this one.
    var continuation: String {
        let whitespace = String(prefix.prefix { $0 == " " || $0 == "\t" })
        let mark = number.map { "\($0 + 1). " } ?? String(prefix.dropFirst(whitespace.count).prefix(1)) + " "
        return whitespace + mark + (checked == nil ? "" : "[ ] ")
    }
}
