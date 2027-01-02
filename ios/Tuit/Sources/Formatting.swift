import Foundation
import SwiftUI
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

enum Household {
    /// Calendar dates from the server are days in the household's zone, not the phone's. Set
    /// from /api/me; Sydney until then (the server's default).
    static var zone = TimeZone(identifier: "Australia/Sydney")!
}

enum Fmt {
    nonisolated static func date(_ s: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: s) { return d }
        return ISO8601DateFormatter().date(from: s)
    }

    nonisolated static func shortTime(_ s: String) -> String {
        guard let d = date(s) else { return s }
        return d.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    static func ago(_ s: String) -> String {
        guard let d = date(s) else { return s }
        let r = RelativeDateTimeFormatter()
        r.unitsStyle = .full
        return r.localizedString(for: d, relativeTo: .now)
    }

    static func when(_ s: String) -> String {
        guard let d = date(s) else { return s }
        return d.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
    }

    static func moment(_ m: Moment) -> String {
        switch m {
        case .at(let a): return when(a)
        case .date(let d):
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd"
            f.timeZone = Household.zone
            guard let day = f.date(from: d) else { return d }
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = Household.zone
            if cal.isDateInToday(day) { return "today" }
            if cal.isDateInTomorrow(day) { return "tomorrow" }
            if cal.isDateInYesterday(day) { return "yesterday" }
            let out = DateFormatter()
            out.timeZone = Household.zone
            out.setLocalizedDateFormatFromTemplate(cal.isDate(day, equalTo: .now, toGranularity: .year) ? "EEE d MMM" : "d MMM yyyy")
            return out.string(from: day)
        }
    }

    /// The text form of a moment for an edit field; the server parses it back.
    static func input(_ m: Moment?) -> String {
        switch m {
        case .none: ""
        case .date(let d): d
        case .at(let a):
            date(a).map {
                let f = DateFormatter()
                f.timeZone = Household.zone
                f.dateFormat = "yyyy-MM-dd HH:mm"
                return f.string(from: $0)
            } ?? a
        }
    }

    /// A day as the API's date string, in the household's zone.
    static func day(_ d: Date) -> String {
        let f = DateFormatter()
        f.timeZone = Household.zone
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    /// Inline Markdown parser (preserves single newlines as line breaks, matching the web view).
    static func inlineMarkdown(_ s: String) -> AttributedString {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: s, options: opts)) ?? AttributedString(s)
    }

    /// Brief and notes are GitHub-flavoured Markdown. Kept for callers that need a single
    /// AttributedString; prefer `MarkdownView` for block rendering.
    static func markdown(_ s: String) -> AttributedString {
        let cleaned = s
            .replacingOccurrences(of: "<details>", with: "")
            .replacingOccurrences(of: "</details>", with: "")
            .replacingOccurrences(of: "<summary>", with: "**")
            .replacingOccurrences(of: "</summary>", with: "**")
            // Inline parsing leaves list markers as typed; show them as bullets.
            .replacingOccurrences(of: #"(?m)^(\s*)[-*] "#, with: "$1• ", options: .regularExpression)
        return inlineMarkdown(cleaned)
    }
}

enum MarkdownListMarker: Equatable, Sendable {
    case bullet
    case ordered(String)
    case task(done: Bool)
}

struct MarkdownListItem: Equatable, Sendable {
    let indent: Int
    let marker: MarkdownListMarker
    let text: String
}

enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case list([MarkdownListItem])
    case codeBlock(String)
    case blockquote(String)
    case table(headers: [String], rows: [[String]])
    case details(summary: String, body: [MarkdownBlock])
    case divider
}

enum MarkdownParser {
    static func parse(_ input: String) -> [MarkdownBlock] {
        let normalized = input.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return parseLines(lines)
    }

    private static func parseLines(_ lines: [String]) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                i += 1
                continue
            }

            if isDetailsOpen(trimmed) {
                let (block, next) = parseDetails(lines, from: i)
                blocks.append(block)
                i = next
                continue
            }

            if let fence = fencePrefix(trimmed) {
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    let candidate = lines[i].trimmingCharacters(in: .whitespaces)
                    if candidate.hasPrefix(fence), candidate.allSatisfy({ $0 == fence.first }) {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                blocks.append(.codeBlock(codeLines.joined(separator: "\n")))
                continue
            }

            if isDivider(trimmed) {
                blocks.append(.divider)
                i += 1
                continue
            }

            if let (level, text) = parseHeading(trimmed) {
                blocks.append(.heading(level: level, text: text))
                i += 1
                continue
            }

            if isBlockquote(line) {
                var quoteLines: [String] = []
                while i < lines.count, let content = stripBlockquote(lines[i]) {
                    quoteLines.append(content)
                    i += 1
                }
                blocks.append(.blockquote(quoteLines.joined(separator: "\n")))
                continue
            }

            if i + 1 < lines.count, isTableHeader(line, separator: lines[i + 1]) {
                let headers = splitTableRow(line)
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rowLine = lines[i]
                    let rowTrimmed = rowLine.trimmingCharacters(in: .whitespaces)
                    if rowTrimmed.isEmpty || !rowTrimmed.contains("|") { break }
                    rows.append(splitTableRow(rowLine))
                    i += 1
                }
                blocks.append(.table(headers: headers, rows: rows))
                continue
            }

            if parseListItem(line) != nil {
                var items: [MarkdownListItem] = []
                while i < lines.count {
                    if let item = parseListItem(lines[i]) {
                        items.append(item)
                        i += 1
                    } else if !items.isEmpty,
                              lines[i].hasPrefix("  ") || lines[i].hasPrefix("\t"),
                              !lines[i].trimmingCharacters(in: .whitespaces).isEmpty,
                              !isBlockBoundary(lines, at: i) {
                        let prev = items.removeLast()
                        let cont = lines[i].trimmingCharacters(in: .whitespaces)
                        items.append(MarkdownListItem(indent: prev.indent, marker: prev.marker, text: prev.text + "\n" + cont))
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.list(items))
                continue
            }

            var paraLines: [String] = []
            while i < lines.count {
                let cur = lines[i]
                if cur.trimmingCharacters(in: .whitespaces).isEmpty { break }
                if !paraLines.isEmpty && isBlockBoundary(lines, at: i) { break }
                paraLines.append(cur)
                i += 1
            }
            if !paraLines.isEmpty {
                blocks.append(.paragraph(paraLines.joined(separator: "\n")))
            }
        }
        return blocks
    }

    private static func isBlockBoundary(_ lines: [String], at i: Int) -> Bool {
        let line = lines[i]
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if isDetailsOpen(trimmed) || fencePrefix(trimmed) != nil || isDivider(trimmed) { return true }
        if parseHeading(trimmed) != nil || isBlockquote(line) || parseListItem(line) != nil { return true }
        if i + 1 < lines.count && isTableHeader(line, separator: lines[i + 1]) { return true }
        return false
    }

    private static func isDetailsOpen(_ trimmed: String) -> Bool {
        let lower = trimmed.lowercased()
        return lower == "<details>" || lower.hasPrefix("<details ")
    }

    private static func parseDetails(_ lines: [String], from start: Int) -> (MarkdownBlock, Int) {
        var i = start + 1
        var inner: [String] = []
        var depth = 1
        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            let lower = trimmed.lowercased()
            if isDetailsOpen(trimmed) {
                depth += 1
                inner.append(lines[i])
            } else if lower == "</details>" {
                depth -= 1
                if depth == 0 {
                    i += 1
                    break
                }
                inner.append(lines[i])
            } else {
                inner.append(lines[i])
            }
            i += 1
        }
        let rawInner = inner.joined(separator: "\n")
        var summary = "Details"
        var bodyText = rawInner
        if let range = rawInner.range(of: #"(?is)<summary>(.*?)</summary>"#, options: .regularExpression) {
            let matched = String(rawInner[range])
            let stripped = matched
                .replacingOccurrences(of: #"(?i)^<summary>"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"(?i)</summary>$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty { summary = stripped }
            bodyText = rawInner.replacingCharacters(in: range, with: "")
        }
        return (.details(summary: summary, body: parse(bodyText)), i)
    }

    private static func fencePrefix(_ trimmed: String) -> String? {
        for ch in ["`", "~"] {
            let prefix = String(repeating: ch, count: 3)
            if trimmed.hasPrefix(prefix) {
                let count = trimmed.prefix(while: { String($0) == ch }).count
                return String(repeating: ch, count: count)
            }
        }
        return nil
    }

    private static func isDivider(_ trimmed: String) -> Bool {
        let compact = trimmed.filter { !$0.isWhitespace }
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func parseHeading(_ trimmed: String) -> (Int, String)? {
        let hashes = trimmed.prefix(while: { $0 == "#" })
        guard (1...6).contains(hashes.count) else { return nil }
        let rest = trimmed.dropFirst(hashes.count)
        guard rest.first == " " else { return nil }
        let text = rest.dropFirst().trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (hashes.count, text)
    }

    private static func isBlockquote(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).hasPrefix(">")
    }

    private static func stripBlockquote(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix(">") else { return nil }
        let after = trimmed.dropFirst()
        return after.first == " " ? String(after.dropFirst()) : String(after)
    }

    private static func parseListItem(_ line: String) -> MarkdownListItem? {
        let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" })
        let spaceCount = leadingSpaces.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) }
        let indent = min(spaceCount / 2, 4)
        let rest = String(line.dropFirst(leadingSpaces.count))

        if rest.count >= 6,
           let first = rest.first, "-*+".contains(first),
           rest.dropFirst().hasPrefix(" [") {
            let afterBracket = rest.dropFirst(3)
            if let state = afterBracket.first, " xX".contains(state),
               afterBracket.dropFirst().hasPrefix("] ") {
                let text = String(afterBracket.dropFirst(3))
                return MarkdownListItem(indent: indent, marker: .task(done: state != " "), text: text)
            }
        }

        if rest.count >= 2, let first = rest.first, "-*+".contains(first), rest.dropFirst().first == " " {
            return MarkdownListItem(indent: indent, marker: .bullet, text: String(rest.dropFirst(2)))
        }

        let digits = rest.prefix(while: \.isNumber)
        if !digits.isEmpty {
            let afterDigits = rest.dropFirst(digits.count)
            if afterDigits.hasPrefix(". ") {
                return MarkdownListItem(
                    indent: indent,
                    marker: .ordered("\(digits)."),
                    text: String(afterDigits.dropFirst(2))
                )
            }
        }
        return nil
    }

    private static func isTableHeader(_ line: String, separator: String) -> Bool {
        guard line.contains("|") else { return false }
        let trimmed = separator.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-") else { return false }
        let cells = splitTableRow(trimmed)
        guard !cells.isEmpty else { return false }
        return cells.allSatisfy { cell in
            let s = cell.trimmingCharacters(in: .whitespaces)
            guard s.count >= 3 else { return false }
            let core = s.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return core.count >= 3 && core.allSatisfy { $0 == "-" }
        }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        let chars = Array(line.trimmingCharacters(in: .whitespaces))
        var cells: [String] = []
        var current = ""
        var i = 0
        var codeFenceLen: Int?

        if chars.first == "|" { i = 1 }

        while i < chars.count {
            let ch = chars[i]
            if ch == "\\" && i + 1 < chars.count && chars[i + 1] == "|" {
                current.append("|")
                i += 2
                continue
            }
            if ch == "`" {
                var run = 0
                while i + run < chars.count && chars[i + run] == "`" {
                    run += 1
                }
                if let open = codeFenceLen {
                    if run == open { codeFenceLen = nil }
                } else if hasClosingBackticks(chars, from: i + run, count: run) {
                    codeFenceLen = run
                }
                current.append(contentsOf: repeatElement("`", count: run))
                i += run
                continue
            }
            if ch == "|" && codeFenceLen == nil {
                if i == chars.count - 1 {
                    i += 1
                    break
                }
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                i += 1
                continue
            }
            current.append(ch)
            i += 1
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func hasClosingBackticks(_ chars: [Character], from start: Int, count: Int) -> Bool {
        var j = start
        while j < chars.count {
            if chars[j] == "`" {
                var run = 0
                while j + run < chars.count && chars[j + run] == "`" { run += 1 }
                if run == count { return true }
                j += run
            } else {
                j += 1
            }
        }
        return false
    }
}

enum MarkdownTextStyle: Equatable, Sendable {
    case body
    case callout
}

/// Groups consecutive prose blocks so iOS renders them inside one selectable `UITextView`,
/// allowing drag-handle selection across paragraphs, headings, lists, blockquotes and code blocks,
/// while keeping interactive `<details>` disclosures and horizontally scrolling tables intact.
enum MarkdownSegment: Equatable, Sendable {
    case prose([MarkdownBlock])
    case table(headers: [String], rows: [[String]])
    case details(summary: String, body: [MarkdownBlock])

    static func group(_ blocks: [MarkdownBlock]) -> [MarkdownSegment] {
        var segments: [MarkdownSegment] = []
        var prose: [MarkdownBlock] = []
        func flush() {
            if !prose.isEmpty {
                segments.append(.prose(prose))
                prose = []
            }
        }
        for block in blocks {
            switch block {
            case .table(let headers, let rows):
                flush()
                segments.append(.table(headers: headers, rows: rows))
            case .details(let summary, let body):
                flush()
                segments.append(.details(summary: summary, body: body))
            default:
                prose.append(block)
            }
        }
        flush()
        return segments
    }
}

#if canImport(UIKit) && !os(watchOS)
enum MarkdownAttributedBuilder {
    static func build(blocks: [MarkdownBlock], style: MarkdownTextStyle = .body) -> NSAttributedString {
        let baseFont = preferredFont(for: style)
        let out = NSMutableAttributedString()
        for (index, block) in blocks.enumerated() {
            let isFirst = index == 0
            let isLast = index == blocks.count - 1
            if !isFirst {
                out.append(NSAttributedString(string: "\n"))
            }
            append(block, to: out, baseFont: baseFont, isFirst: isFirst, isLast: isLast)
        }
        return out
    }

    static func plain(_ text: String, style: MarkdownTextStyle = .body, weight: UIFont.Weight? = nil) -> NSAttributedString {
        var font = preferredFont(for: style)
        if let weight, weight == .semibold || weight == .bold {
            font = fontWithTraits(font, traits: .traitBold)
        }
        return NSAttributedString(
            string: text,
            attributes: [.font: font, .foregroundColor: UIColor.label]
        )
    }

    private static func preferredFont(for style: MarkdownTextStyle) -> UIFont {
        switch style {
        case .body: UIFont.preferredFont(forTextStyle: .body)
        case .callout: UIFont.preferredFont(forTextStyle: .callout)
        }
    }

    private static func fontWithTraits(_ base: UIFont, traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
        let combined = base.fontDescriptor.symbolicTraits.union(traits)
        guard let desc = base.fontDescriptor.withSymbolicTraits(combined) else { return base }
        return UIFont(descriptor: desc, size: base.pointSize)
    }

    private static func inlineAttributed(
        _ markdown: String,
        baseFont: UIFont,
        color: UIColor
    ) -> NSMutableAttributedString {
        let parsed = Fmt.inlineMarkdown(markdown)
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            let slice = String(parsed[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            var runFont = baseFont
            var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: color]
            if intent.contains(.code) {
                let codeSize = max(baseFont.pointSize * 0.9, 12)
                runFont = UIFont.monospacedSystemFont(ofSize: codeSize, weight: .regular)
                attrs[.backgroundColor] = UIColor.secondarySystemFill
            } else {
                var traits: UIFontDescriptor.SymbolicTraits = []
                if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
                if intent.contains(.emphasized) { traits.insert(.traitItalic) }
                if !traits.isEmpty { runFont = fontWithTraits(baseFont, traits: traits) }
            }
            attrs[.font] = runFont
            if intent.contains(.strikethrough) {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link = run.link {
                attrs[.link] = link
            }
            out.append(NSAttributedString(string: slice, attributes: attrs))
        }
        return out
    }

    private static func append(
        _ block: MarkdownBlock,
        to out: NSMutableAttributedString,
        baseFont: UIFont,
        isFirst: Bool,
        isLast: Bool
    ) {
        switch block {
        case .heading(let level, let text):
            let headingFont = level <= 2
                ? UIFont.preferredFont(forTextStyle: .headline)
                : fontWithTraits(UIFont.preferredFont(forTextStyle: .subheadline), traits: .traitBold)
            let attr = inlineAttributed(text, baseFont: headingFont, color: .label)
            let p = NSMutableParagraphStyle()
            p.paragraphSpacingBefore = isFirst ? 0 : 4
            p.paragraphSpacing = isLast ? 0 : 6
            attr.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: attr.length))
            out.append(attr)

        case .paragraph(let text):
            let attr = inlineAttributed(text, baseFont: baseFont, color: .label)
            let p = NSMutableParagraphStyle()
            p.paragraphSpacing = isLast ? 0 : 10
            attr.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: attr.length))
            out.append(attr)

        case .list(let items):
            for (itemIndex, item) in items.enumerated() {
                if itemIndex > 0 { out.append(NSAttributedString(string: "\n")) }
                let isLastItem = itemIndex == items.count - 1
                let indentPts = CGFloat(item.indent) * 14
                let marker: String
                let markerColor: UIColor
                switch item.marker {
                case .bullet:
                    marker = "•\t"
                    markerColor = .secondaryLabel
                case .ordered(let label):
                    marker = "\(label)\t"
                    markerColor = .secondaryLabel
                case .task(let done):
                    marker = done ? "☑\t" : "☐\t"
                    markerColor = done ? .tintColor : .secondaryLabel
                }
                let textIndent = indentPts + 20
                let lines = item.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                for (lineIndex, lineText) in lines.enumerated() {
                    if lineIndex > 0 { out.append(NSAttributedString(string: "\n")) }
                    let lineAttr = NSMutableAttributedString()
                    if lineIndex == 0 {
                        lineAttr.append(NSAttributedString(
                            string: marker,
                            attributes: [.font: baseFont, .foregroundColor: markerColor]
                        ))
                    }
                    lineAttr.append(inlineAttributed(lineText, baseFont: baseFont, color: .label))
                    let p = NSMutableParagraphStyle()
                    p.firstLineHeadIndent = lineIndex == 0 ? indentPts : textIndent
                    p.headIndent = textIndent
                    p.tabStops = [NSTextTab(textAlignment: .left, location: textIndent)]
                    if lineIndex == lines.count - 1 {
                        p.paragraphSpacing = isLastItem ? (isLast ? 0 : 10) : 5
                    }
                    lineAttr.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: lineAttr.length))
                    out.append(lineAttr)
                }
            }

        case .codeBlock(let code):
            let codeFont = UIFont.monospacedSystemFont(
                ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize,
                weight: .regular
            )
            let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            for (lineIndex, lineText) in lines.enumerated() {
                if lineIndex > 0 { out.append(NSAttributedString(string: "\n")) }
                let p = NSMutableParagraphStyle()
                p.firstLineHeadIndent = 10
                p.headIndent = 10
                if lineIndex == lines.count - 1 {
                    p.paragraphSpacing = isLast ? 0 : 10
                }
                out.append(NSAttributedString(
                    string: lineText,
                    attributes: [
                        .font: codeFont,
                        .foregroundColor: UIColor.label,
                        .backgroundColor: UIColor.secondarySystemFill,
                        .paragraphStyle: p,
                    ]
                ))
            }

        case .blockquote(let text):
            let attr = inlineAttributed(text, baseFont: baseFont, color: .secondaryLabel)
            let p = NSMutableParagraphStyle()
            p.firstLineHeadIndent = 12
            p.headIndent = 12
            p.paragraphSpacing = isLast ? 0 : 10
            attr.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: attr.length))
            out.append(attr)

        case .divider:
            let p = NSMutableParagraphStyle()
            p.paragraphSpacing = isLast ? 0 : 10
            out.append(NSAttributedString(
                string: "———",
                attributes: [
                    .font: baseFont,
                    .foregroundColor: UIColor.separator,
                    .paragraphStyle: p,
                ]
            ))

        case .table, .details:
            break
        }
    }
}

/// Non-scrolling, auto-sizing `UITextView` that gives native iOS text selection (drag handles,
/// partial/multi-paragraph copy, Select All, and link opening through SwiftUI's `openURL`).
private struct SelectableAttributedTextView: UIViewRepresentable {
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let attributedText: NSAttributedString

    func makeCoordinator() -> Coordinator {
        Coordinator(openURL: openURL)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.dataDetectorTypes = [.link]
        tv.linkTextAttributes = [.foregroundColor: UIColor.tintColor]
        tv.adjustsFontForContentSizeCategory = true
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.setContentHuggingPriority(.required, for: .vertical)
        tv.delegate = context.coordinator
        tv.attributedText = attributedText
        context.coordinator.lastText = attributedText
        context.coordinator.lastTypeSize = dynamicTypeSize
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.openURL = openURL
        if context.coordinator.lastText != attributedText || context.coordinator.lastTypeSize != dynamicTypeSize {
            uiView.attributedText = attributedText
            context.coordinator.lastText = attributedText
            context.coordinator.lastTypeSize = dynamicTypeSize
            uiView.invalidateIntrinsicContentSize()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? uiView.bounds.width
        guard width.isFinite, width > 0 else { return nil }
        let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(fitting.height))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var openURL: OpenURLAction
        var lastText: NSAttributedString?
        var lastTypeSize: DynamicTypeSize?

        init(openURL: OpenURLAction) {
            self.openURL = openURL
        }

        func textView(
            _ textView: UITextView,
            primaryActionFor textItem: UITextItem,
            defaultAction: UIAction
        ) -> UIAction? {
            if case .link(let url) = textItem.content {
                return Self.makeOpenURLAction(url: url, openURL: openURL)
            }
            return defaultAction
        }

        // Constructed from a nonisolated context so UIKit's ObjC action block never carries a
        // dynamic MainActor executor check, while still routing the link through SwiftUI's openURL.
        nonisolated private static func makeOpenURLAction(
            url: URL,
            openURL: OpenURLAction
        ) -> UIAction {
            UIAction { _ in
                Task { @MainActor in
                    openURL(url)
                }
            }
        }
    }
}

/// Plain selectable text with full iOS drag-handle selection (partial copy, Select All, links).
struct SelectablePlainText: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let text: String
    var style: MarkdownTextStyle = .body
    var weight: UIFont.Weight? = nil

    var body: some View {
        let _ = dynamicTypeSize
        SelectableAttributedTextView(
            attributedText: MarkdownAttributedBuilder.plain(text, style: style, weight: weight)
        )
    }
}
#endif

/// Renders GitHub-flavoured Markdown blocks (headings, paragraphs, lists, checklists, code blocks,
/// blockquotes, tables, dividers and collapsible `<details>` sections) cleanly for mobile reading.
struct MarkdownView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private let blocks: [MarkdownBlock]
    private let style: MarkdownTextStyle

    init(_ text: String, style: MarkdownTextStyle = .body) {
        self.blocks = MarkdownParser.parse(text)
        self.style = style
    }

    init(blocks: [MarkdownBlock], style: MarkdownTextStyle = .body) {
        self.blocks = blocks
        self.style = style
    }

    var body: some View {
        #if canImport(UIKit) && !os(watchOS)
        let _ = dynamicTypeSize
        let segments = MarkdownSegment.group(blocks)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                segmentView(segment)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #else
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #endif
    }

    #if canImport(UIKit) && !os(watchOS)
    @ViewBuilder
    private func segmentView(_ segment: MarkdownSegment) -> some View {
        switch segment {
        case .prose(let proseBlocks):
            SelectableAttributedTextView(
                attributedText: MarkdownAttributedBuilder.build(blocks: proseBlocks, style: style)
            )
        case .table(let headers, let rows):
            tableView(headers: headers, rows: rows)
                .textSelection(.enabled)
        case .details(let summary, let inner):
            DisclosureGroup {
                MarkdownView(blocks: inner, style: style)
                    .padding(.top, 4)
            } label: {
                Text(Fmt.inlineMarkdown(summary))
                    .fontWeight(.medium)
            }
        }
    }
    #endif

    @ViewBuilder
    private func tableView(headers: [String], rows: [[String]]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
                        Text(Fmt.inlineMarkdown(header))
                            .font(.footnote.weight(.semibold))
                    }
                }
                Divider()
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(Fmt.inlineMarkdown(cell))
                                .font(.footnote)
                        }
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(Fmt.inlineMarkdown(text))
                .font(level <= 2 ? .headline : .subheadline.weight(.semibold))
        case .paragraph(let text):
            Text(Fmt.inlineMarkdown(text))
        case .list(let items):
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        markerView(item.marker)
                        Text(Fmt.inlineMarkdown(item.text))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, CGFloat(item.indent) * 14)
                }
            }
        case .codeBlock(let code):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.footnote.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(10)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        case .blockquote(let text):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.secondary.opacity(0.4))
                    .frame(width: 3)
                Text(Fmt.inlineMarkdown(text))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .table(let headers, let rows):
            tableView(headers: headers, rows: rows)
        case .details(let summary, let inner):
            VStack(alignment: .leading, spacing: 4) {
                Text(Fmt.inlineMarkdown(summary))
                    .fontWeight(.medium)
                MarkdownView(blocks: inner, style: style)
            }
        case .divider:
            Divider()
        }
    }

    @ViewBuilder
    private func markerView(_ marker: MarkdownListMarker) -> some View {
        switch marker {
        case .bullet:
            Text("•").foregroundStyle(.secondary)
        case .ordered(let label):
            Text(label).foregroundStyle(.secondary).monospacedDigit()
        case .task(let done):
            Image(systemName: done ? "checkmark.square.fill" : "square")
                .foregroundStyle(done ? Color.accentColor : Color.secondary)
                .font(.footnote)
        }
    }
}

extension View {
    /// A red banner for the last error, dismissed by tapping.
    func errorBanner(_ message: Binding<String?>) -> some View {
        safeAreaInset(edge: .top) {
            if let text = message.wrappedValue {
                Text(text)
                    .font(.callout)
                    .foregroundStyle(.white)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.red.gradient, in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal)
                    .onTapGesture { message.wrappedValue = nil }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.default, value: message.wrappedValue)
    }
}
