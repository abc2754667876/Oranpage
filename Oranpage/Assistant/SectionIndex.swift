import Foundation
import PDFKit

/// A heading is tied to a line in the extracted text, never to a prose citation.
struct SectionHeading {
    let key: Int
    let title: String
    let level: Int

    static func outline(_ document: PDFDocument) -> [Int: [String: Int]] {
        var titles: [Int: [String: Int]] = [:]
        func visit(_ node: PDFOutline, depth: Int) {
            guard depth <= 16 else { return }
            for index in 0..<node.numberOfChildren {
                guard let child = node.child(at: index) else { continue }
                if let label = child.label?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !label.isEmpty, label.count <= 160, let page = child.destination?.page {
                    titles[document.index(for: page), default: [:]][ReadingQuery.normalize(label)] = depth
                }
                visit(child, depth: depth + 1)
            }
        }
        if let root = document.outlineRoot { visit(root, depth: 1) }
        return titles
    }

    private static let names = [
        ["abstract", "摘要"], ["introduction", "引言", "绪论"], ["background", "背景"],
        ["related work", "相关工作"], ["results", "研究结果", "实验结果", "结果"],
        ["methods", "method", "methodology", "materials and methods", "materials & methods",
         "experimental methods", "研究方法", "材料与方法", "实验方法", "方法"],
        ["experiments", "实验"], ["discussion", "讨论"], ["limitations", "局限性"],
        ["conclusion", "conclusions", "结论"], ["data availability", "数据可用性"],
        ["code availability", "代码可用性"], ["references", "bibliography", "参考文献"],
        ["acknowledgements", "acknowledgments", "致谢"], ["appendix", "附录"],
        ["supplementary information", "补充材料"], ["ethics declarations"], ["author contributions", "作者贡献"]
    ]
    private static let known = Set(names.flatMap { $0 })
    private static let numbering = try! NSRegularExpression(
        pattern: #"^(?:\d+(?:\.\d+)*[.)、]?\s+|第[一二三四五六七八九十百零\d]+[章节]\s*)"#)

    // Restrict unbookmarked numbered headings to short title-like lines.
    private static func numberedLevel(_ line: String) -> Int? {
        guard line.count <= 100, let last = line.last, !"。！？!?；;.".contains(last),
              let match = numbering.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range, in: line) else { return nil }
        let prefix = line[range]
        if prefix.hasPrefix("第") { return prefix.contains("节") ? 2 : 1 }
        guard range.upperBound < line.endIndex, prefix.prefix(while: \.isNumber).count <= 2,
              line[range.upperBound].isLetter, !line.contains("...."), !line.contains("……") else { return nil }
        return prefix.split(separator: ".").filter { $0.contains(where: \.isNumber) }.count
    }

    private static func name(_ title: String) -> String {
        let clean = ReadingQuery.normalize(title)
        return numbering.stringByReplacingMatches(in: clean, range: NSRange(clean.startIndex..., in: clean),
                                                  withTemplate: "")
    }

    static func detect(_ text: String, page: Int, outline: [String: Int],
                       protected: ArraySlice<Range<String.Index>> = []) -> [SectionHeading] {
        var spans = protected
        var headings: [SectionHeading] = []
        var offset = 0
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            defer { offset += raw.count + 1 }
            guard !raw.isEmpty, raw.count <= 180 else { continue }
            while let span = spans.first, span.upperBound <= raw.startIndex { spans = spans.dropFirst() }
            if spans.first?.contains(raw.startIndex) == true { continue }
            let line = raw.trimmingCharacters(in: .whitespaces)
            let hashes = line.prefix(while: { $0 == "#" }).count
            let title = line.dropFirst(hashes).trimmingCharacters(in: .whitespaces)
            guard !title.isEmpty else { continue }
            let normalized = ReadingQuery.normalize(title)
            let depth: Int
            if hashes > 0 && hashes <= 6 { depth = hashes }
            else if let level = outline[normalized] { depth = level }
            else if let level = numberedLevel(normalized) { depth = level }
            else if known.contains(name(title)) { depth = 1 }
            else if let inline = outline.first(where: { normalized.hasPrefix($0.key + ". ") }) {
                // Some journals set the subheading and its first sentence on one line.
                headings.append(.init(key: PassageStore.key(page, offset),
                                      title: String(title.prefix(inline.key.count)), level: inline.value))
                continue
            } else { continue }
            headings.append(.init(key: PassageStore.key(page, offset), title: title, level: depth))
        }
        return headings
    }

    static func matching(in headings: [SectionHeading], query: ReadingQuery) -> [Int] {
        let text = query.text
        var candidates: [(index: Int, alias: String)] = []
        for (index, heading) in headings.enumerated() {
            let title = name(heading.title)
            guard title.count >= 2 else { continue }
            let aliases = names.first { $0.contains(title) } ?? [title]
            for alias in aliases where text.contains(alias) {
                if alias.first?.isASCII == true {
                    let pattern = "(?<![a-z])" + NSRegularExpression.escapedPattern(for: alias) + "(?![a-z])"
                    guard text.range(of: pattern, options: .regularExpression) != nil else { continue }
                } else if alias.count == 2 && !query.requestsShortTitle(alias) {
                    continue
                }
                candidates.append((index, alias))
                break
            }
        }
        // Prefer a full title over shorter aliases contained in it.
        return candidates.filter { item in
            !candidates.contains { $0.alias.count > item.alias.count && $0.alias.contains(item.alias) }
        }.map(\.index)
    }

    static func requested(in headings: [SectionHeading], query: ReadingQuery) -> Int? {
        let indices = matching(in: headings, query: query)
        return indices.count == 1 ? indices[0] : nil
    }

    static func range(in headings: [SectionHeading], at index: Int) -> Range<Int> {
        let start = headings[index]
        let end = headings.dropFirst(index + 1).first { $0.level <= start.level }
        return start.key..<(end?.key ?? Int.max)
    }
}

struct SectionExcerpt {
    let headings: [SectionHeading]
    let pages: [Int: PassageStore.Page]
    let pdf: Bool

    func render(_ db: PassageStore, start: Int, baseLimit: Int, sectionLimit: Int?, tokens: Int? = nil) throws -> String? {
        let heading = headings[start]
        let end = headings.dropFirst(start + 1).first { $0.level <= heading.level }
        let range = heading.key..<(end?.key ?? Int.max)
        let ids = try db.passageIDs(in: range)
        guard let last = ids.last else { return nil }
        let firstPage = PassageStore.page(heading.key), lastPage = PassageStore.page(last)
        let scanEnd = end.map { PassageStore.page($0.key) } ?? pages.keys.max() ?? lastPage
        let incomplete = (firstPage...scanEnd).contains {
            pages[$0]?.pending == true
        }
        // Keep the normal budget when the end is uncertain or OCR is pending.
        let limit = end != nil && !incomplete ? sectionLimit ?? baseLimit : baseLimit
        var header = "【章节】\(heading.title)"
        if pdf {
            let span = firstPage == lastPage ? String(firstPage + 1) : "\(firstPage + 1)–\(lastPage + 1)"
            header += "（PDF 第 \(span) 页）"
        }
        if incomplete { header += "（扫描页仍在识别）" }
        if end == nil { header += "（未找到下一同级标题，末页为检索范围）" }

        func label(_ page: Int) -> String {
            guard pdf else { return "" }
            let printed = pages[page]?.label ?? ""
            let tag = printed.isEmpty || printed == String(page + 1) ? "" : "（标签 \(printed.prefix(24))）"
            return "第 \(page + 1) 页\(tag)\n"
        }

        var remaining = TextBudget(limit, tokens: tokens)
        remaining.consume(header)
        var result = header
        var previous: Int?
        for id in ids {
            try Task.checkCancellation()
            let page = PassageStore.page(id)
            let line = "\n" + (page == previous ? "" : label(page)) + (try db.body(id))
            guard remaining.fits(line) else { break }
            remaining.consume(line)
            result += line
            if id == last { return result }
            previous = page
        }

        // Over budget: cover headings across the section, including the last page.
        let starts = Set(headings[start...].prefix { range.contains($0.key) }.map(\.key))
        var anchors: [Int] = []
        var pageSeen = Set<Int>()
        for id in ids {
            let first = pageSeen.insert(PassageStore.page(id)).inserted
            if first || starts.contains(id) { anchors.append(id) }
        }
        if anchors.last != last { anchors.append(last) }
        result = header + "【分段节选】"
        remaining = TextBudget(limit, tokens: tokens)
        guard remaining.fits(result) else { return remaining.excerpt(result) }
        remaining.consume(result)
        let slots = min(ids.count, max(2, min(remaining.characters, remaining.units / 2) / 210))
        var chosen = Set(anchors.count <= slots ? anchors : [])
        let pool = anchors.count > slots ? anchors : ids.filter { !chosen.contains($0) }
        let count = slots - chosen.count
        for i in 0..<count {
            chosen.insert(pool[i * (pool.count - 1) / max(1, count - 1)])
        }
        for (i, id) in chosen.sorted().enumerated() {
            try Task.checkCancellation()
            let prefix = "\n" + label(PassageStore.page(id))
            var room = remaining.share(chosen.count - i)
            room.consume(prefix)
            let body = room.excerpt(try db.body(id))
            guard !body.isEmpty else { continue }
            remaining.consume(prefix + body)
            result += prefix + body
        }
        return String(result.prefix(limit))
    }
}
