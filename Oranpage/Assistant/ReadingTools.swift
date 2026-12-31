import Foundation
import PDFKit
import NaturalLanguage

/// One compact schema for compatible chat-completions providers.
struct ReadingCall: Codable, Hashable {
    enum Operation: String, Codable, CaseIterable {
        case list_documents, search_documents, get_document_info, get_document_outline, get_related_documents
        case read_section, read_pages, read_blocks, read_neighbors, read_selection, read_counterpart
        case search_content, search_keyword, search_figures, search_tables, search_equations, search_algorithms
        case view_page, view_figure, view_table, view_image
        case finish, general_answer
    }
    let operation: Operation
    var document_id: UUID?
    var query: String?
    var section_id: Int?
    var include_subsections: Bool?
    var block_id: Int?
    var page: Int?
    var end_page: Int?
    var offset: Int?
    var max_tokens: Int?
    var missing: String?
    var facts: String?
    var requirements: [EvidenceRequirement]?
    var extra_tokens: Int?

    static var schema: [String: Any] {
        let number: [String: Any] = ["type": "integer", "minimum": 1]
        let string = ["type": "string"]
        let requirement: [String: Any] = ["type": "object", "required": ["name"], "properties": [
            "name": string, "document_id": string, "query": string,
            "evidence_ids": ["type": "array", "items": number] as [String: Any]
        ] as [String: Any]]
        let properties: [String: Any] = [
            "extra_tokens": number, "requirements": ["type": "array", "items": requirement] as [String: Any],
            "operation": ["type": "string", "enum": Operation.allCases.map(\.rawValue)],
            "document_id": string, "query": string, "section_id": number, "block_id": number,
            "include_subsections": ["type": "boolean"],
            "page": number, "end_page": number, "max_tokens": number,
            "offset": ["type": "integer", "minimum": 0], "missing": string, "facts": string
        ]
        return ["type": "function", "function": [
            "name": "read_literature",
            "description": "选择操作。文档用 UUID，章节和块用目录或证据的整数 ID，页从 1 开始。offset 分页。facts 仅记录有引用的事实，missing 记录待查信息。",
            "parameters": ["type": "object", "properties": properties, "required": ["operation"], "additionalProperties": false]
        ] as [String: Any]]
    }
}

struct PaperIndex {
    let source: ReadingSource
    let range: Range<Int>
    let pages: [Int: PassageStore.Page]
    let headings: [SectionHeading]
    let lengths: [(id: Int, tokens: Int)]
    let focus: Int
    let summary: String
    let keywords: [String]
    let language: String

    var tokens: Int { lengths.reduce(0) { $0 + $1.tokens } }
    var current: SectionHeading? { headings.last { $0.key <= focus } }
    var pending: Int { pages.values.filter(\.pending).count }
    var info: String {
        let location = source.kind == .pdf ? "，共 \(pages.count) 页，阅读页 \(PassageStore.page(focus)+1)" : ""
        return "\(source.title) (\(source.kind.rawValue), \(language))\(location)，当前章节 \(current?.title ?? "未知")，约 \(tokens) tokens，待识别 \(pending) 页。关键词 \(keywords.joined(separator: " "))\n导航摘要 \(summary)"
    }

    func section(_ key: Int) -> Range<Int>? {
        guard let index = headings.firstIndex(where: { $0.key == key }) else { return nil }
        return SectionHeading.range(in: headings, at: index).clamped(to: range)
    }

    func requested(_ query: ReadingQuery) -> Range<Int>? {
        if ["这一节","当前章节","本节","这节","本章","this section"].contains(where: query.text.contains) {
            return current.flatMap { section($0.key) }
        }
        if let i = SectionHeading.requested(in: headings, query: query) { return section(headings[i].key) }
        if query.references.count == 1, let ref = query.references.first, ref.hasPrefix("sec"),
           let heading = headings.first(where: { ReadingQuery.markers(ReadingQuery.normalize($0.title)).anchors.contains(ref) }) {
            return section(heading.key)
        }
        return nil
    }

    func outline(offset: Int = 0) -> String {
        headings.dropFirst(max(0, offset)).prefix(24).compactMap { h in
            guard let span = section(h.key) else { return nil }
            let blocks = lengths.filter { span.contains($0.id) }
            let last = blocks.last?.id ?? h.key
            let parent = headings.last { $0.key < h.key && $0.level < h.level }?.key
            let pages = source.kind == .pdf ? " p\(PassageStore.page(h.key)+1)–\(PassageStore.page(last)+1)" : ""
            return "\(h.key) parent=\(parent ?? 0) L\(h.level) \(h.title.prefix(72))\(pages) ~\(blocks.reduce(0) { $0 + $1.tokens })t"
        }.joined(separator: "\n")
    }

    func evidence(_ id: Int, _ text: String, image: Data? = nil, selection: Bool = false, anchor: String? = nil) -> Evidence {
        Evidence(source: source, block: id, section: headings.last { $0.key <= id }?.title,
                 text: text, image: image, selection: selection, anchor: anchor)
    }
}

struct ToolResult {
    var note: String = ""
    var evidence: [Evidence] = []
}

extension DocumentSearch {
    func index(_ source: ReadingSource, focus: ReadingFocus, restricted: Bool,
               priority: [Int] = [], complete: Bool = false) throws -> PaperIndex {
        let source = source.versioned()
        let db = try store(source)
        var pages = try db.pages()
        let page = source.kind == .pdf ? (focus.page ?? source.page) : 0
        if complete || restricted {
            let pending = pages.filter { $0.value.pending }.keys.sorted()
            if !pending.isEmpty {
                guard let document = source.document() else { throw AssistantError("无法打开扫描件") }
                let outline = SectionHeading.outline(document)
                for id in pending {
                    try Task.checkCancellation()
                    if let sheet = pages[id] {
                        try recognize(id, page: sheet, in: document, outline: outline[id] ?? [:], db: db)
                    }
                }
            }
        } else {
            try scan(source, db: db, pages: pages, priority: priority + [page, page - 1, page + 1])
        }
        pages = try db.pages()
        let headings = try db.headings()
        let fraction = min(1, max(0, focus.offset ?? source.offset))
        var here = try db.focus(page: page, position: Int(fraction * Double(pages[page]?.size ?? 0))) ?? PassageStore.key(page)
        if !focus.text.isEmpty {
            let sample = ReadingQuery.normalize(String(focus.text.prefix(200)))
            let hits = try db.search(Array(ReadingQuery.tokens(sample).prefix(64)), column: "terms",
                                     near: here, within: PassageStore.range(page))
            let anchor = String(sample.dropFirst(max(0, sample.count / 2 - 16)).prefix(32))
            if let id = try hits.first(where: { try ReadingQuery.normalize(db.body($0)).contains(anchor) }) { here = id }
        }
        var range = 0..<Int.max
        if restricted {
            guard let idx = headings.lastIndex(where: { $0.key <= here }),
                  !pages.values.contains(where: \.pending) else {
                throw AssistantError("无法确定当前章节，请移动到有标题的正文或调整阅读范围")
            }
            range = SectionHeading.range(in: headings, at: idx)
        }
        let lengths = try db.lengths(in: range)
        let visible = headings.filter { range.contains($0.key) }
        let intro = try db.digest(in: range, headings: visible, complete: !pages.values.contains(where: \.pending))
        let words = ReadingQuery(visible.prefix(16).map(\.title).joined(separator: " ") + " " + intro).terms
        return PaperIndex(source: source, range: range, pages: pages, headings: visible, lengths: lengths, focus: here,
                          summary: intro, keywords: Array(words.prefix(10)),
                          language: NLLanguageRecognizer.dominantLanguage(for: intro)?.rawValue ?? "und")
    }

    func relevance(_ index: PaperIndex, query: ReadingQuery) throws -> Int {
        let info = ReadingQuery.normalize(index.info)
        let title = ReadingQuery.normalize(index.source.title)
        let matches = try store(index.source).search(query.terms, column: "terms", near: index.focus, within: index.range)
        let metadata = query.terms.filter { info.contains($0) }.count
        return (query.text.contains(title) ? 100 : 0) + metadata * 4 + min(matches.count, 8)
    }

    func seed(_ index: PaperIndex, query: ReadingQuery, focus: ReadingFocus, tokens: Int) throws -> ToolResult {
        if index.range != 0..<Int.max {
            return try read(.init(operation: .search_content, query: query.text), index: index, vision: false)
        }
        let result = try retrieve(index.source, query: query, limit: tokens * 3, tokens: tokens, focus: focus,
                                  quote: nil, sectionLimit: nil, structured: true)
        let items = result.blocks.sorted { $0.key < $1.key }.map { index.evidence($0.key, $0.value) }
        return ToolResult(note: result.notes.joined(separator: "\n"), evidence: items)
    }

    func read(_ call: ReadingCall, index: PaperIndex, vision: Bool) throws -> ToolResult {
        let db = try store(index.source)
        let text = String((call.query ?? "").prefix(400))
        let query = ReadingQuery(text)
        let range = index.range
        let block = call.block_id ?? index.focus
        let offset = max(0, min(1_000_000, call.offset ?? 0))
        var ids: [Int] = []
        switch call.operation {
        case .get_document_info:
            guard let section = call.section_id else { return ToolResult(note: index.info) }
            guard let span = index.section(section) else { return ToolResult(note: "未定位到该章节") }
            let preview = try db.digest(in: span, headings: index.headings, complete: index.pending == 0)
            return ToolResult(note: "章节导航摘要（引用需读取原文）" + preview)
        case .get_document_outline: return ToolResult(note: index.outline(offset: offset))
        case .read_section:
            guard let span = call.section_id.flatMap(index.section) ?? index.requested(query) else {
                return ToolResult(note: "未定位到章节，请核对目录 ID")
            }
            if call.include_subsections == false, let next = index.headings.first(where: { $0.key > span.lowerBound }) {
                ids = try db.passageIDs(in: span.lowerBound..<min(next.key, span.upperBound))
            } else { ids = try db.passageIDs(in: span) }
        case .read_pages:
            guard index.source.kind == .pdf, let first = call.page, first > 0, first <= index.pages.count else {
                return ToolResult(note: "未找到该页")
            }
            let last = min(index.pages.count, max(first, call.end_page ?? first))
            let span = PassageStore.key(first - 1)..<PassageStore.key(last)
            ids = try db.passageIDs(in: span.clamped(to: range))
        case .read_blocks, .read_neighbors:
            guard range.contains(block), index.lengths.contains(where: { $0.id == block }) else {
                return ToolResult(note: "无效文本块")
            }
            if call.operation == .read_blocks {
                ids = try db.passageIDs(in: block..<range.upperBound)
            } else {
                ids = try ([block] + db.nearby(block, before: 2, after: 2)).filter(range.contains).sorted()
            }
        case .search_content:
            ids = try db.hybrid(query, near: index.focus, within: range)
            if ids.isEmpty && range != 0..<Int.max { ids = [index.focus] }
        case .search_keyword:
            guard !text.isEmpty else { return ToolResult(note: "请提供关键词") }
            for id in try db.passageIDs(in: range) {
                try Task.checkCancellation()
                if try db.body(id).localizedCaseInsensitiveContains(text) { ids.append(id) }
                if ids.count >= offset + 24 { break }
            }
        case .search_figures, .search_tables, .search_equations, .search_algorithms:
            let prefix = call.operation == .search_figures ? "fig" : call.operation == .search_tables ? "tbl"
                : call.operation == .search_equations ? "eq" : "algorithm"
            if let ref = query.references.first(where: { $0.hasPrefix(prefix) }) {
                ids = try db.search([ref], column: "anchors", near: index.focus, within: range)
            } else { ids = try db.elements(prefix, within: range) }
        case .view_page, .view_figure, .view_table, .view_image:
            guard vision, range == 0..<Int.max else { return ToolResult(note: "当前范围或模型不支持整页图像，请使用文字工具") }
            let source = index.source
            let number = call.page ?? (PassageStore.page(block) + 1)
            guard number > 0, number <= index.pages.count else { return ToolResult(note: "图像页码无效") }
            let jpeg: Data?
            if source.kind == .image { jpeg = source.preview() }
            else if source.kind == .pdf, let document = source.document() {
                // PDFPage holds its document weakly. Retain it through thumbnail rendering.
                jpeg = withExtendedLifetime(document) {
                    guard let sheet = document.page(at: number - 1),
                          let bitmap = sheet.thumbnail(of: CGSize(width: 1400, height: 1800), for: .cropBox).bitmap else { return nil }
                    return ReadingSource.jpeg(bitmap)
                }
            } else { jpeg = nil }
            guard let jpeg else { return ToolResult(note: "没有可用的页面图像") }
            return ToolResult(evidence: [index.evidence(PassageStore.key(number - 1), "附图（整页）", image: jpeg)])
        default: return ToolResult(note: "操作不适用于此文档")
        }
        let chosen = ids.dropFirst(offset).prefix(24)
        let evidence = try chosen.map { index.evidence($0, try db.body($0)) }
        let note = evidence.isEmpty ? "未找到匹配的原文" : (offset + evidence.count < ids.count ? "仍有后续文本块" : "")
        return ToolResult(note: note, evidence: evidence)
    }

    func blocks(_ index: PaperIndex, ids: [Int]) throws -> [Evidence] {
        let db = try store(index.source)
        return try ids.filter(index.range.contains).map { index.evidence($0, try db.body($0)) }
    }

    func cached(_ key: String, source: ReadingSource) throws -> String? { try store(source).artifact(key) }
    func cache(_ text: String, key: String, source: ReadingSource) throws { try store(source).save(text, key: key) }
}
