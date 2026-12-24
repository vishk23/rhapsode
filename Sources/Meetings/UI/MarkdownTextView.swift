import AppKit
import SwiftUI

/// Turns notes into styled text. One attributed string rather than a stack of labels,
/// so you can select and copy across paragraphs.
@MainActor
enum MarkdownRenderer {
    static let bodySize: CGFloat = 14
    private static let checkScheme = "rhapsode-check"
    /// Text that stands in for a drawn checkbox when copied.
    private static let copyText = NSAttributedString.Key("rhapsodeCopyText")

    static func render(_ markdown: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var previous: UIMarkdownBlock?
        for block in UIMarkdown.parse(markdown) {
            if result.length > 0 { result.append(NSAttributedString(string: "\n", attributes: lastAttributes(result))) }
            result.append(render(block, after: previous))
            previous = block
        }
        return result
    }

    /// Without colours, which would paste as white text when copied in dark mode,
    /// and with typed boxes in place of drawn ones.
    static func portable(_ text: NSAttributedString) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: text)
        let all = NSRange(location: 0, length: result.length)
        result.removeAttribute(.foregroundColor, range: all)
        result.enumerateAttribute(copyText, in: all, options: .reverse) { value, range, _ in
            guard let value = value as? String else { return }
            var attributes = result.attributes(at: range.location, effectiveRange: nil)
            for key in [.attachment, .link, copyText] as [NSAttributedString.Key] { attributes[key] = nil }
            result.replaceCharacters(in: range, with: NSAttributedString(string: value, attributes: attributes))
        }
        return result
    }

    static func write(_ rich: NSAttributedString, plain: String? = nil, to pasteboard: NSPasteboard) {
        let clean = portable(rich)
        pasteboard.clearContents()
        pasteboard.setString(plain ?? clean.string.replacingOccurrences(of: "\u{2028}", with: "\n"), forType: .string)
        if let rtf = clean.rtf(from: NSRange(location: 0, length: clean.length)) {
            pasteboard.setData(rtf, forType: .rtf)
        }
    }

    static func checkboxLine(_ link: Any) -> Int? {
        guard let url = link as? URL, url.scheme == checkScheme else { return nil }
        return Int(url.absoluteString.dropFirst(checkScheme.count + 1))
    }

    private static func lastAttributes(_ text: NSAttributedString) -> [NSAttributedString.Key: Any] {
        var attributes = text.attributes(at: text.length - 1, effectiveRange: nil)
        for key in [.attachment, .link, copyText] as [NSAttributedString.Key] { attributes[key] = nil }
        return attributes
    }

    private static func render(_ block: UIMarkdownBlock, after previous: UIMarkdownBlock?) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        if case .item? = previous { style.paragraphSpacingBefore = 8 }
        switch block {
        case .heading(let level, let text):
            let size: CGFloat = [20, 17, 15][min(level, 3) - 1]
            style.paragraphSpacingBefore = previous == nil ? 0 : (level < 3 ? 20 : 14)
            style.paragraphSpacing = 6
            return inline(text, font: .systemFont(ofSize: size, weight: .semibold), color: .labelColor, style: style)

        case .paragraph(let text):
            style.paragraphSpacing = 8
            return inline(text, font: .systemFont(ofSize: bodySize), color: .labelColor, style: style)

        case .item(let level, let marker, let text):
            let start = 4 + CGFloat(level) * 22
            var width: CGFloat = 18
            if case .check = marker { width = 24 }
            if case .number(let number) = marker { width = number.count > 2 ? 30 : 22 }
            if case .item? = previous { style.paragraphSpacingBefore = 0 }
            style.firstLineHeadIndent = start
            style.headIndent = start + width
            style.tabStops = [NSTextTab(textAlignment: .left, location: start + width)]
            style.paragraphSpacing = 5
            let line = NSMutableAttributedString()
            var isDone = false
            switch marker {
            case .bullet:
                line.append(NSAttributedString(string: level == 0 ? "•" : "◦", attributes: [
                    .font: NSFont.systemFont(ofSize: bodySize), .foregroundColor: NSColor.secondaryLabelColor,
                ]))
            case .number(let number):
                line.append(NSAttributedString(string: number, attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: bodySize, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]))
            case .check(let done, let sourceLine):
                isDone = done
                line.append(checkbox(done: done, line: sourceLine))
            }
            line.append(NSAttributedString(string: "\t", attributes: [.font: NSFont.systemFont(ofSize: bodySize)]))
            line.append(inline(text, font: .systemFont(ofSize: bodySize),
                               color: isDone ? .secondaryLabelColor : .labelColor, style: style))
            line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
            return line

        case .quote(let text):
            let table = NSTextTable()
            table.numberOfColumns = 1
            let bar = NSTextTableBlock(table: table, startingRow: 0, rowSpan: 1, startingColumn: 0, columnSpan: 1)
            bar.setBorderColor(.tertiaryLabelColor)
            bar.setWidth(3, type: .absoluteValueType, for: .border, edge: .minX)
            bar.setWidth(12, type: .absoluteValueType, for: .padding, edge: .minX)
            for edge in [NSRectEdge.minY, .maxY] { bar.setWidth(8, type: .absoluteValueType, for: .margin, edge: edge) }
            style.textBlocks = [bar]
            return inline(text, font: .systemFont(ofSize: bodySize), color: .secondaryLabelColor, style: style)

        case .code(let text):
            style.firstLineHeadIndent = 12
            style.headIndent = 12
            style.paragraphSpacing = 8
            return NSAttributedString(string: text.replacingOccurrences(of: "\n", with: "\u{2028}"), attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
            ])

        case .rule:
            let table = NSTextTable()
            table.numberOfColumns = 1
            let line = NSTextTableBlock(table: table, startingRow: 0, rowSpan: 1, startingColumn: 0, columnSpan: 1)
            line.setBorderColor(.separatorColor)
            line.setWidth(1, type: .absoluteValueType, for: .border, edge: .minY)
            line.setWidth(10, type: .absoluteValueType, for: .margin, edge: .minY)
            style.textBlocks = [line]
            style.maximumLineHeight = 6
            return NSAttributedString(string: "\u{00A0}", attributes: [
                .font: NSFont.systemFont(ofSize: 4), .paragraphStyle: style,
            ])

        case .table(let rows):
            return table(rows)
        }
    }

    private static func table(_ rows: [[String]]) -> NSAttributedString {
        let table = NSTextTable()
        table.numberOfColumns = rows.map(\.count).max() ?? 1
        table.collapsesBorders = true
        let result = NSMutableAttributedString()
        for (row, cells) in rows.enumerated() {
            for column in 0..<table.numberOfColumns {
                let cell = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1,
                                            startingColumn: column, columnSpan: 1)
                cell.setBorderColor(.separatorColor)
                cell.setWidth(1, type: .absoluteValueType, for: .border, edge: .maxY)
                cell.setWidth(6, type: .absoluteValueType, for: .padding)
                let style = NSMutableParagraphStyle()
                style.textBlocks = [cell]
                let text = column < cells.count ? cells[column] : ""
                let content = NSMutableAttributedString(attributedString: inline(
                    text, font: .systemFont(ofSize: 13, weight: row == 0 ? .semibold : .regular),
                    color: .labelColor, style: style
                ))
                // Each cell must end its own paragraph; the caller adds the last one.
                if row < rows.count - 1 || column < table.numberOfColumns - 1 {
                    content.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: style]))
                }
                result.append(content)
            }
        }
        return result
    }

    private static func checkbox(done: Bool, line: Int) -> NSAttributedString {
        let attachment = NSTextAttachment()
        let color = done ? NSColor.controlAccentColor : NSColor.secondaryLabelColor
        attachment.image = NSImage(systemSymbolName: done ? "checkmark.circle.fill" : "circle",
                                   accessibilityDescription: done ? "Done" : "To do")?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular)
                .applying(done ? .init(paletteColors: [.white, color]) : .init(paletteColors: [color])))
        attachment.bounds = CGRect(x: 0, y: -3, width: 16, height: 16)
        let text = NSMutableAttributedString(attachment: attachment)
        text.addAttributes([
            .link: URL(string: "\(checkScheme):\(line)") as Any,
            copyText: done ? "☑" : "☐",
            .font: NSFont.systemFont(ofSize: bodySize),
        ], range: NSRange(location: 0, length: text.length))
        return text
    }

    private static func inline(
        _ text: String, font: NSFont, color: NSColor, style: NSParagraphStyle
    ) -> NSAttributedString {
        // A line separator keeps wrapped lines in the same paragraph, with its indent.
        let source = text.replacingOccurrences(of: "\n", with: "\u{2028}")
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let parsed = (try? AttributedString(markdown: source, options: options)) ?? AttributedString(source)
        let result = NSMutableAttributedString()
        for run in parsed.runs {
            var runFont = font
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color, .paragraphStyle: style]
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.stronglyEmphasized) { runFont = .systemFont(ofSize: font.pointSize, weight: .semibold) }
            if intent.contains(.emphasized) { runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .italicFontMask) }
            if intent.contains(.code) {
                runFont = .monospacedSystemFont(ofSize: font.pointSize - 1.5, weight: .regular)
                attributes[.backgroundColor] = NSColor.quaternaryLabelColor
            }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link, ["http", "https", "mailto"].contains(link.scheme?.lowercased() ?? "") {
                attributes[.link] = link
                attributes[.foregroundColor] = NSColor.linkColor
            }
            attributes[.font] = runFont
            result.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        return result
    }
}

/// Rendered notes, as tall as their content.
struct MarkdownText: NSViewRepresentable {
    let markdown: String
    var onToggleCheckbox: ((Int) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ReadOnlyTextView {
        let view = ReadOnlyTextView.make()
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: ReadOnlyTextView, context: Context) {
        context.coordinator.onToggleCheckbox = onToggleCheckbox
        // Setting the text drops the selection, so only when it really changed.
        guard context.coordinator.shown != markdown else { return }
        context.coordinator.shown = markdown
        view.show(MarkdownRenderer.render(markdown))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ReadOnlyTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        return CGSize(width: width, height: nsView.height(forWidth: width))
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var shown: String?
        var onToggleCheckbox: ((Int) -> Void)?

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let line = MarkdownRenderer.checkboxLine(link) else { return false }
            onToggleCheckbox?(line)
            return true
        }
    }
}

final class ReadOnlyTextView: NSTextView {
    /// A text view doesn't own storage that was built by hand.
    private var storage: NSTextStorage?

    static func make() -> ReadOnlyTextView {
        let (container, storage) = makeTextSystem()
        let view = ReadOnlyTextView(frame: .zero, textContainer: container)
        view.storage = storage
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        container.lineFragmentPadding = 0
        view.isVerticallyResizable = false
        container.widthTracksTextView = false
        view.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        view.setAccessibilityLabel("Notes")
        return view
    }

    /// Heights already measured for this text, by width.
    private var heights: [CGFloat: CGFloat] = [:]

    func show(_ text: NSAttributedString) {
        textStorage?.setAttributedString(text)
        heights = [:]
    }

    /// SwiftUI asks about widths it doesn't end up using, so this measures a copy.
    /// Doing it in the visible text left it wrapped for the wrong width.
    func height(forWidth width: CGFloat) -> CGFloat {
        if let known = heights[width] { return known }
        let (container, storage) = makeTextSystem()
        container.lineFragmentPadding = 0
        container.size = CGSize(width: width, height: .greatestFiniteMagnitude)
        storage.setAttributedString(attributedString())
        guard let layout = storage.layoutManagers.first else { return 0 }
        layout.ensureLayout(for: container)
        let height = ceil(layout.usedRect(for: container).maxY)
        heights[width] = height
        return height
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        textContainer?.size = CGSize(width: size.width, height: .greatestFiniteMagnitude)
    }

    override func copy(_ sender: Any?) {
        guard selectedRange().length > 0 else { return }
        MarkdownRenderer.write(attributedString().attributedSubstring(from: selectedRange()), to: .general)
    }
}

/// The older text system: it measures exactly, and draws tables.
private func makeTextSystem() -> (NSTextContainer, NSTextStorage) {
    let storage = NSTextStorage()
    let layout = NSLayoutManager()
    let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
    container.widthTracksTextView = true
    layout.addTextContainer(container)
    storage.addLayoutManager(layout)
    return (container, storage)
}

// MARK: - Editor

/// A plain-text notes editor with light Markdown styling. It loads its text once and
/// then owns it: nothing published elsewhere is ever pushed back in, so typing can't be
/// overwritten and the cursor can't jump. Use `.id` to show another document.
struct MarkdownEditor: NSViewRepresentable {
    let initialText: String
    let placeholder: String
    let onChange: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onChange: onChange) }

    func makeNSView(context: Context) -> NSScrollView {
        let (container, storage) = makeTextSystem()
        let view = NotesTextView(frame: .zero, textContainer: container)
        container.lineFragmentPadding = 0
        view.storage = storage
        view.placeholder = placeholder
        view.isRichText = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isContinuousSpellCheckingEnabled = true
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        view.typingAttributes = Coordinator.base
        view.setAccessibilityLabel(placeholder)
        storage.delegate = context.coordinator
        view.string = initialText
        view.setSelectedRange(NSRange(location: (initialText as NSString).length, length: 0))
        view.delegate = context.coordinator

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.onChange = onChange
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate, @preconcurrency NSTextStorageDelegate {
        static let base: [NSAttributedString.Key: Any] = {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 4
            return [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.labelColor, .paragraphStyle: style]
        }()

        var onChange: (String) -> Void

        init(onChange: @escaping (String) -> Void) { self.onChange = onChange }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            view.typingAttributes = Self.base
            onChange(view.string)
        }

        func textStorage(_ storage: NSTextStorage, didProcessEditing edits: NSTextStorageEditActions,
                         range: NSRange, changeInLength delta: Int) {
            guard edits.contains(.editedCharacters) else { return }
            let text = storage.string as NSString
            text.enumerateSubstrings(in: text.paragraphRange(for: range), options: .byParagraphs) { line, range, full, _ in
                storage.setAttributes(Self.base, range: full)
                guard let line else { return }
                let indent = line.prefix { $0 == " " || $0 == "\t" }.utf16.count
                if case .heading(let level, _)? = UIMarkdown.heading(line.trimmingCharacters(in: .whitespaces)) {
                    storage.addAttribute(.font, value: NSFont.systemFont(ofSize: level == 1 ? 19 : 16, weight: .semibold),
                                         range: range)
                    storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor,
                                         range: NSRange(location: range.location + indent, length: level))
                } else if let item = UIListLine(line) {
                    let prefix = item.prefix as NSString
                    let style = NSMutableParagraphStyle()
                    style.lineSpacing = 4
                    style.headIndent = prefix.size(withAttributes: Self.base).width
                    storage.addAttribute(.paragraphStyle, value: style, range: full)
                    storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor,
                                         range: NSRange(location: range.location, length: prefix.length))
                }
            }
        }

        func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
            let selection = view.selectedRange()
            let text = view.string as NSString
            let lineRange = text.lineRange(for: NSRange(location: selection.location, length: 0))
            let line = text.substring(with: lineRange).trimmingCharacters(in: .newlines)
            guard selection.length == 0, let item = UIListLine(line) else { return false }

            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                let prefixLength = (item.prefix as NSString).length
                guard selection.location >= lineRange.location + prefixLength else { return false }
                if item.text.isEmpty {
                    // Return on an empty bullet ends the list.
                    view.insertText("", replacementRange: NSRange(location: lineRange.location,
                                                                  length: (line as NSString).length))
                } else {
                    view.insertText("\n" + item.continuation, replacementRange: selection)
                }
                return true
            case #selector(NSResponder.insertTab(_:)):
                view.insertText("  ", replacementRange: NSRange(location: lineRange.location, length: 0))
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                let spaces = min(2, line.prefix { $0 == " " }.count)
                let remove = line.hasPrefix("\t") ? 1 : spaces
                if remove > 0 {
                    view.insertText("", replacementRange: NSRange(location: lineRange.location, length: remove))
                }
                return true
            default:
                return false
            }
        }
    }
}

final class NotesTextView: NSTextView {
    /// A text view doesn't own storage that was built by hand.
    fileprivate var storage: NSTextStorage?
    var placeholder = ""
    private let readableWidth: CGFloat = 680

    /// Keeps lines a comfortable length in a wide window.
    override func setFrameSize(_ size: NSSize) {
        let side = max(24, (size.width - readableWidth) / 2)
        if textContainerInset.width != side { textContainerInset = NSSize(width: side, height: 12) }
        super.setFrameSize(size)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Ready to type straight away; next turn, once SwiftUI has settled its own focus.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty else { return }
        let origin = textContainerOrigin
        (placeholder as NSString).draw(
            at: NSPoint(x: origin.x, y: origin.y),
            withAttributes: [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.placeholderTextColor]
        )
    }

    override func didChangeText() {
        super.didChangeText()
        // The placeholder may cover more than the typed character redraws.
        if (string as NSString).length <= 1 { needsDisplay = true }
    }
}
