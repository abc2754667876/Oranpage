import Foundation
import PDFKit

actor DocumentSearch {
    static let shared = DocumentSearch()
    private let directory: URL
    private var scans: [UUID: Task<Void, Never>] = [:]

    init(directory: URL = URL.cachesDirectory.appendingPathComponent("Oranpage/Search")) {
        self.directory = directory
    }

    private func url(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".sqlite") }

    func remove(_ ids: Set<UUID>) {
        for id in ids {
            scans.removeValue(forKey: id)?.cancel()
            try? FileManager.default.removeItem(at: url(id))
        }
    }

    private func store(_ source: ReadingSource) throws -> PassageStore {
        let db: PassageStore
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            db = try PassageStore(url: url(source.id))
        } catch {
            remove([source.id])
            db = try PassageStore(url: nil)
        }
        if try db.matches(source.revision) { return db }
        scans.removeValue(forKey: source.id)?.cancel()
        try db.transaction {
            try db.reset(source.revision)
            if let document = source.document() {
                let outline = SectionHeading.outline(document)
                for i in 0..<document.pageCount {
                    try Task.checkCancellation()
                    try autoreleasepool {
                        guard let page = document.page(at: i) else { return }
                        let text = page.string ?? ""
                        try db.insert(page: i, label: page.label ?? "", text: text,
                                      pending: text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                      outline: outline[i] ?? [:])
                    }
                }
            } else {
                try db.insert(page: 0, label: "", text: source.content)
            }
        }
        return db
    }

    func prepare(_ source: ReadingSource) {
        _ = try? store(source)
    }

    private func recognize(_ index: Int, page: PassageStore.Page, in document: PDFDocument, db: PassageStore) throws {
        try autoreleasepool {
            guard let image = document.page(at: index)?.thumbnail(of: CGSize(width: 1500, height: 1900),
                                                                  for: .cropBox).bitmap else { return }
            let text = ReadingSource.recognize(image)
            try db.transaction { try db.insert(page: index, label: page.label, text: text) }
        }
    }

    private func scan(_ source: ReadingSource, db: PassageStore, pages: [Int: PassageStore.Page],
                      priority: [Int]) throws {
        let pending = pages.filter { $0.value.pending }.keys.sorted()
        guard !pending.isEmpty, let document = source.document() else { return }
        let urgent = Set(priority.filter { pages[$0]?.pending == true }.prefix(6))
        for i in urgent {
            try Task.checkCancellation()
            if let page = pages[i] { try recognize(i, page: page, in: document, db: db) }
        }
        guard scans[source.id] == nil, pending.contains(where: { !urgent.contains($0) }) else { return }
        // Yield between pages so a new question can jump ahead of background OCR.
        scans[source.id] = Task(priority: .background) {
            defer { if !Task.isCancelled { scans[source.id] = nil } }
            for i in pending where !urgent.contains(i) {
                await Task.yield()
                guard !Task.isCancelled, (try? db.matches(source.revision)) == true else { return }
                if let page = try? db.pages(i)[i], page.pending {
                    try? recognize(i, page: page, in: document, db: db)
                }
            }
        }
    }

    func mainContext(_ source: ReadingSource, question: String, focus: ReadingFocus = .init(),
                     hasQuote: Bool = false, quote: String? = nil) throws -> String {
        try excerpts(source, question: question, limit: hasQuote ? 1800 : 4200,
                     focus: focus, quote: quote, summaryLimit: hasQuote ? nil : 24_000)
    }

    func excerpts(_ source: ReadingSource, question: String, limit: Int, focus: ReadingFocus = .init(),
                  quote: String? = nil, summaryLimit: Int? = nil) throws -> String {
        let query = ReadingQuery(question)
        let db = try store(source)
        let pages = try db.pages()
        let current = source.kind == .pdf ? (focus.page ?? source.page) : 0
        var targets: [Int] = []
        if source.kind == .pdf {
            for number in query.pages {
                // Viewer page numbers take precedence. Also include a differing PDF page label.
                if pages[number - 1] != nil { targets.append(number - 1) }
                if let label = pages.first(where: { $0.value.label == String(number) })?.key,
                   label != number - 1 { targets.append(label) }
            }
        }
        try scan(source, db: db, pages: pages, priority: targets + [current, current - 1, current + 1])
        let updated = try pages.values.contains(where: { $0.pending }) ? db.pages() : pages
        if query.pages.isEmpty, query.references.isEmpty, query.sectionRequest {
            let headings = try db.headings()
            if let start = SectionHeading.requested(in: headings, question: question) {
                let section = SectionExcerpt(headings: headings, pages: updated, pdf: source.kind == .pdf)
                let extended = query.summary && quote == nil ? summaryLimit : nil
                if let text = try section.render(db, start: start, baseLimit: limit, summaryLimit: extended) {
                    return "《\(source.title)》\n" + text
                }
            }
        }
        let fraction = min(1, max(0, focus.offset ?? source.offset))
        let position = Int(fraction * Double(updated[current]?.size ?? 0))
        var here = try db.focus(page: current, position: position)
        let visible = quote ?? focus.text
        if !visible.isEmpty {
            let sample = ReadingQuery.normalize(String(visible.prefix(240)))
            let terms = Array(ReadingQuery.tokens(sample).prefix(64))
            let hits = try db.search(terms, column: "terms", near: here ?? 0, within: PassageStore.range(current))
            // A term may belong to the 64-character overlap in the previous passage.
            let anchor = String(sample.dropFirst(max(0, sample.count / 2 - 16)).prefix(32))
            let exact = try hits.first { try ReadingQuery.normalize(db.body($0)).contains(anchor) }
            here = exact ?? hits.first ?? here
        }
        var explicit: [Int] = []
        var matches: [Int] = []
        var scoped: [Int] = []
        let origin = here ?? PassageStore.key(current)
        var missingReference = false
        for ref in query.references.prefix(8) {
            let anchors = try db.search([ref], column: "anchors", near: origin)
            let mentions = try db.search([ref], column: "mentions", near: origin)
            let ids = anchors + mentions
            if ids.isEmpty { missingReference = true }
            if let key = ids.first(where: { targets.contains(PassageStore.page($0)) }) ?? ids.first {
                explicit.append(key)
                if ref.hasPrefix("sec"), anchors.contains(key) {
                    let section = try db.section(ref, from: key)
                    scoped += try db.search(query.terms, column: "terms", near: key, within: section)
                }
            }
            matches += ids
        }
        for page in targets {
            let hits = try db.search(query.terms, column: "terms", near: origin, within: PassageStore.range(page))
            if let id = try hits.first ?? db.focus(page: page) { explicit.append(id) }
            scoped += hits
        }
        if query.overview && explicit.isEmpty {
            matches += try db.search(["abstract","摘要","introduction","引言"], column: "terms", near: origin).prefix(1)
            matches += try db.search(["conclusion","conclusions","结论","总结"], column: "terms", near: origin).prefix(1)
        }
        matches = scoped + matches + (try db.search(query.terms, column: "terms", near: origin))
        var context = ContextBudget(limit: limit, pages: updated, pdf: source.kind == .pdf)
        if source.kind == .pdf && !query.pages.isEmpty && targets.isEmpty { context.note("未找到指定页码") }
        if targets.contains(where: { updated[$0]?.size == 0 }) { context.note("指定页中有未识别到正文的页面") }
        if missingReference { context.note("未定位到指定编号，请核对原文") }
        if updated.values.contains(where: { $0.pending }) { context.note("扫描页仍在识别，检索结果可能不完整") }
        try context.collect(db, explicit: explicit, current: here, matches: matches, overview: query.overview)
        return "《\(source.title)》\n" + context.render()
    }
}

private struct ContextBudget {
    let limit: Int
    let pages: [Int: PassageStore.Page]
    let pdf: Bool
    var remaining: Int
    var notes: [String] = []
    var selected: [Int: String] = [:]
    var focusID: Int?
    var requested = Set<Int>()
    var seen = Set<String>()

    init(limit: Int, pages: [Int: PassageStore.Page], pdf: Bool) {
        self.limit = limit
        self.pages = pages
        self.pdf = pdf
        remaining = limit
    }

    mutating func note(_ text: String) {
        notes.append(text)
        remaining -= text.count + 1
    }

    func label(_ key: Int) -> String {
        let role = requested.contains(key) ? "【指定位置】" : (key == focusID ? "【阅读位置】" : "")
        guard pdf else { return role }
        let page = PassageStore.page(key)
        let printed = pages[page]?.label ?? ""
        let suffix = printed.isEmpty || printed == String(page + 1) ? "" : "（标签 \(printed.prefix(24))）"
        return role + "第 \(page + 1) 页\(suffix)\n"
    }

    mutating func collect(_ db: PassageStore, explicit: [Int], current: Int?, matches: [Int], overview: Bool) throws {
        func neighbours(_ keys: [Int], radius: Int) throws -> [Int] {
            try keys.flatMap { try db.nearby($0, before: radius, after: radius) }
        }
        focusID = current
        requested = Set(explicit)
        let focus = current.map { [$0] } ?? []
        let primary = explicit.isEmpty ? (overview && !matches.isEmpty ? Array(matches.prefix(2)) : focus) : explicit
        // Split the available space across distinct targets so the end of a range
        // is represented even when the first pages alone would fill the budget.
        var distinct = Set<Int>()
        let required = primary.filter { distinct.insert($0).inserted }
        for (index, key) in required.enumerated() {
            try add([key], from: db, allowance: remaining / (required.count - index))
        }
        // Reserve room for independent hits before spending the rest on neighbours.
        if explicit.isEmpty && !overview && limit >= 3600 {
            try add(neighbours(focus, radius: 1), from: db)
        }
        let independent = matches.filter { !primary.contains($0) }
        try add(Array(independent.prefix(explicit.isEmpty ? 3 : 1)), from: db)
        try add(neighbours(Array(primary.prefix(3)), radius: 2), from: db)
        try add(matches, from: db)
        try add(focus, from: db)
        try add(neighbours(Array((primary + matches + focus).prefix(3)), radius: 6), from: db)
    }

    mutating func add(_ keys: [Int], from db: PassageStore, allowance: Int = .max) throws {
        for key in keys where selected[key] == nil {
            try Task.checkCancellation()
            let room = min(allowance, remaining) - label(key).count - 1
            guard room >= 64 else { return }
            let text = try db.body(key)
            guard !text.isEmpty, seen.insert(text).inserted else { continue }
            let value = String(text.prefix(room))
            selected[key] = value
            remaining -= value.count + label(key).count + 1
        }
    }

    func render() -> String {
        let parts = notes + selected.keys.sorted().map { label($0) + (selected[$0] ?? "") }
        return String((parts.isEmpty ? "未识别到正文" : parts.joined(separator: "\n")).prefix(limit))
    }
}
