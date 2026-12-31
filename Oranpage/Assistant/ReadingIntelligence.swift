import Foundation

extension PassageStore {
    /// Extractive navigation only. Score sentences across the span, choosing distinct blocks.
    /// Never cache an unfinished OCR snapshot.
    func digest(in range: Range<Int>, headings: [SectionHeading], complete: Bool) throws -> String {
        let key = "navigation-3/\(range.lowerBound)/\(range.upperBound)"
        if complete, let value = try artifact(key) { return value }
        let ids = try passageIDs(in: range)
        let titles = headings.filter { range.contains($0.key) }
        let important = titles.filter { h in
            let text = ReadingQuery.normalize(h.title)
            return ["abstract","摘要","结果","result","method","方法","conclusion","结论","limit","局限"].contains(where: text.contains)
        }
        let priority = Set(important.map(\.key))
        let candidates = Set(DocumentSearch.sample(ids, count: 24) + DocumentSearch.sample(priority.sorted(), count: 12))
        var sentences: [(id: Int, value: String, terms: Set<String>)] = []
        var frequency: [String: Int] = [:]
        var unique = Set<String>()
        for id in candidates.sorted() {
            try Task.checkCancellation()
            let body = try body(id)
            let lines = body.components(separatedBy: .newlines).filter { !$0.hasPrefix("#") }.joined(separator: " ")
            lines.enumerateSubstrings(in: lines.startIndex..., options: .bySentences) { part, _, _, _ in
                guard let part else { return }
                let text = String(part.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
                guard text.count >= 5, unique.insert(text).inserted else { return }
                let terms = Set(ReadingQuery.tokens(ReadingQuery.normalize(text)).filter { $0.count > 1 })
                for term in terms { frequency[term, default: 0] += 1 }
                sentences.append((id, text, terms))
            }
        }
        let scores = sentences.map { sentence -> Double in
            let weight = sentence.terms.reduce(0) { $0 + min(6, frequency[$1, default: 0]) }
            let quantitative = sentence.value.contains("%") || sentence.value.contains("±")
            let density = Double(weight) / Double(max(1, sentence.terms.count))
            return density + (priority.contains(sentence.id) ? 3 : 0) + (quantitative ? 2 : 0)
        }
        let order = sentences.indices.sorted { scores[$0] == scores[$1] ? $0 < $1 : scores[$0] > scores[$1] }
        var selected: [Int] = []
        var used = Set<Int>()
        for i in order where used.insert(sentences[i].id).inserted {
            selected.append(i)
            if selected.count == 4 { break }
        }
        for i in order where selected.count < 4 && !selected.contains(i) { selected.append(i) }
        var summary = selected.sorted().map { String(sentences[$0].value.prefix(120)) }.joined(separator: " … ")
        if summary.isEmpty, let first = ids.first { summary = String(try body(first).prefix(140)) }
        if complete { try save(summary, key: key) }
        return summary
    }
}

/// A planner may propose references but cannot declare a nonexistent source verified.
struct EvidenceRequirement: Codable, Hashable {
    let name: String
    var document_id: UUID?
    var evidence_ids: [Int]?
    var query: String?

    func verified(in records: [Citation]) -> Bool {
        guard let evidence_ids, !evidence_ids.isEmpty else { return false }
        return evidence_ids.allSatisfy { number in
            records.contains { $0.id == number && (document_id == nil || $0.documentID == document_id) }
        }
    }
}

struct EvidenceCheck {
    private(set) var missing: [EvidenceRequirement] = []
    private(set) var confirmed: [String] = []

    mutating func update(_ items: [EvidenceRequirement], records: [Citation]) {
        missing.removeAll()
        confirmed.removeAll()
        for item in items.prefix(10) {
            if item.verified(in: records) { confirmed.append(String(item.name.prefix(64))) }
            else { missing.append(item) }
        }
    }

    var status: String {
        "已核实 " + confirmed.joined(separator: "、") + "；缺少 " + missing.map { String($0.name.prefix(64)) }.joined(separator: "、")
    }
}

extension TranslationMap {
    /// Segment offsets are UTF-16 in Markdown, while source block IDs use Swift character offsets.
    func segment(at offset: Int) -> Segment? {
        segments.last { $0.start <= offset }
    }

    func translated(_ source: ReadingSource, original: ReadingSource, block: Int) -> Evidence? {
        guard self.original == original.id, revision == original.revision, source.kind == .markdown,
              let segment = segments.first(where: { $0.block == block }),
              segment.start >= 0, segment.length > 0, segment.start <= source.content.utf16.count,
              segment.length <= source.content.utf16.count - segment.start,
              let span = Range(NSRange(location: segment.start, length: segment.length), in: source.content) else { return nil }
        let key = PassageStore.key(0, source.content.distance(from: source.content.startIndex, to: span.lowerBound))
        return Evidence(source: source, block: key, section: segment.section, text: String(source.content[span]))
    }
}

extension DocumentSearch {
    func counterpart(from paper: PaperIndex, block: Int, to other: PaperIndex, sample: String = "") throws -> Evidence? {
        guard paper.range == 0..<Int.max, other.range == 0..<Int.max,
              paper.lengths.contains(where: { $0.id == block }) else { return nil }
        if let map = other.source.translationMap, map.original == paper.source.id {
            return map.translated(other.source, original: paper.source, block: block)
        }
        guard let map = paper.source.translationMap, map.original == other.source.id,
              map.revision == other.source.revision else { return nil }
        let body = try store(paper.source).body(block)
        let text = paper.source.content
        let start = text.index(text.startIndex, offsetBy: min(text.count, max(0, block - 1)))
        let hint = String(sample.prefix(96))
        let exact = hint.isEmpty ? nil : text.range(of: hint, range: start..<text.endIndex)?.lowerBound
        let location = exact ?? text.range(of: String(body.prefix(48)), range: start..<text.endIndex)?.lowerBound ?? start
        let offset = text[..<location].utf16.count
        guard let segment = map.segment(at: offset) else { return nil }
        return try blocks(other, ids: [segment.block]).first
    }
}

extension ReadingSource {
    var translationMap: TranslationMap? {
        guard kind == .markdown, let payload else { return nil }
        return try? JSONDecoder().decode(TranslationMap.self, from: payload)
    }
}

extension ReadingQuery {
    var element: ReadingCall.Operation? {
        if references.contains(where: { $0.hasPrefix("algorithm") }) ||
            ["伪代码","pseudocode","pseudo-code"].contains(where: text.contains) { return .search_algorithms }
        if references.contains(where: { $0.hasPrefix("eq") }) ||
            ["公式","方程","equation","formula"].contains(where: text.contains) { return .search_equations }
        if references.contains(where: { $0.hasPrefix("tbl") }) || text.contains("表格") { return .search_tables }
        if visual || text.contains("架构图") || text.contains("流程图") { return .search_figures }
        return nil
    }

    var elementInstructions: String? {
        switch element {
        case .search_equations: return "保留公式编号与原式，逐个核对符号、单位、取值范围和前后定义。标明推导所需条件，缺失步骤不冒充原文。"
        case .search_algorithms: return "逐步核对伪代码的输入、状态、循环不变量、更新顺序、终止条件和输出。复杂度估计应列出假设。"
        case .search_tables: return "先核对表题、行列标题、单位与脚注，再按单元格报告数字。不可辨认的值标明未知。"
        case .search_figures: return "核对图注、坐标轴、线型、图例或流程箭头，区分可见信息和推测。未得到图像时仅依据图注和周边文字。"
        default: return nil
        }
    }
}
