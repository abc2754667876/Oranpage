import Foundation
import PDFKit
import Vision

actor DocumentSearch {
    static let shared = DocumentSearch()
    private let directory: URL
    private let recognitionLevel: VNRequestTextRecognitionLevel
    private var remainingPages: [UUID: Int] = [:]
    private var scans: [UUID: Task<Void, Never>] = [:]

    init(directory: URL = URL.cachesDirectory.appendingPathComponent("Oranpage/Search"),
         recognitionLevel: VNRequestTextRecognitionLevel = .accurate) {
        self.recognitionLevel = recognitionLevel
        self.directory = directory
    }

    private func url(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".sqlite") }

    func remove(_ ids: Set<UUID>) {
        for id in ids {
            scans.removeValue(forKey: id)?.cancel()
            remainingPages[id] = nil
            try? FileManager.default.removeItem(at: url(id))
        }
    }

    func store(_ source: ReadingSource) throws -> PassageStore {
        let db: PassageStore
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            db = try PassageStore(url: url(source.id))
        } catch {
            remove([source.id])
            db = try PassageStore(url: nil)
        }
        let version = source.indexVersion
        if try db.matches(version) { return db }
        scans.removeValue(forKey: source.id)?.cancel()
        remainingPages[source.id] = nil
        try db.transaction {
            try db.reset(version)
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
        guard let db = try? store(source), let pages = try? db.pages() else { return }
        try? scan(source, db: db, pages: pages, priority: [])
    }

    func pendingPages(_ id: UUID) -> Int {
        remainingPages[id] ?? 0
    }

    func recognize(_ index: Int, page: PassageStore.Page, in document: PDFDocument,
                   outline: [String: Int], db: PassageStore) throws {
        try autoreleasepool {
            guard let image = document.page(at: index)?.thumbnail(of: CGSize(width: 1500, height: 1900),
                                                                  for: .cropBox).bitmap else { return }
            let text = ReadingSource.recognize(image, level: recognitionLevel)
            try db.transaction { try db.insert(page: index, label: page.label, text: text, outline: outline) }
        }
    }

    func scan(_ source: ReadingSource, db: PassageStore, pages: [Int: PassageStore.Page],
              priority: [Int]) throws {
        let pending = pages.filter { $0.value.pending }.keys.sorted()
        let urgent = Set(priority.filter { pages[$0]?.pending == true }.prefix(6))
        guard !pending.isEmpty, !urgent.isEmpty || scans[source.id] == nil,
              let document = source.document() else { return }
        let outline = SectionHeading.outline(document)
        for i in urgent {
            try Task.checkCancellation()
            if let page = pages[i] { try recognize(i, page: page, in: document, outline: outline[i] ?? [:], db: db) }
        }
        remainingPages[source.id] = pending.count > urgent.count ? pending.count - urgent.count : nil
        guard scans[source.id] == nil, pending.count > urgent.count else { return }
        let version = source.indexVersion
        // Yield between pages so a new question can jump ahead of background OCR.
        scans[source.id] = Task(priority: .background) {
            defer {
                if !Task.isCancelled {
                    scans[source.id] = nil
                    remainingPages[source.id] = nil
                }
            }
            for i in pending where !urgent.contains(i) {
                await Task.yield()
                guard !Task.isCancelled, (try? db.matches(version)) == true else { return }
                if let page = try? db.pages(i)[i], page.pending {
                    try? recognize(i, page: page, in: document, outline: outline[i] ?? [:], db: db)
                    remainingPages[source.id]? -= 1
                }
            }
        }
    }

    func mainContext(_ source: ReadingSource, question: String, focus: ReadingFocus = .init(),
                     hasQuote: Bool = false, quote: String? = nil, history: [Message] = [],
                     available: Int = 16_000) throws -> String {
        let initial = ReadingQuery(question)
        let query = hasQuote ? initial : initial.resolving(history, in: source)
        let plan = ContextPlan(query: query, hasQuote: hasQuote,
                               available: available - TextBudget.tokens("《\(source.title)》\n"))
        guard plan.tokens >= 128 else { return "文献上下文预算不足，未附正文" }
        return try retrieve(source, query: query, limit: plan.limit, tokens: plan.tokens,
                            focus: focus, quote: quote, sectionLimit: plan.sectionLimit).text
    }

    func excerpts(_ source: ReadingSource, question: String, limit: Int, focus: ReadingFocus = .init(),
                  quote: String? = nil, sectionLimit: Int? = nil) throws -> String {
        try retrieve(source, query: ReadingQuery(question), limit: limit, tokens: nil,
                     focus: focus, quote: quote, sectionLimit: sectionLimit).text
    }

    struct Retrieval {
        var text: String
        var blocks: [Int: String] = [:]
        var notes: [String] = []
    }

    func retrieve(_ source: ReadingSource, query: ReadingQuery, limit: Int, tokens: Int?,
                          focus: ReadingFocus, quote: String?, sectionLimit: Int?, structured: Bool = false) throws -> Retrieval {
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
        let headings = try db.headings()
        let named = SectionHeading.matching(in: headings, query: query)
        let numbered = query.sectionRequest && query.references.count == 1 && query.references[0].hasPrefix("sec")
            ? headings.firstIndex { ReadingQuery.markers(ReadingQuery.normalize($0.title)).anchors.contains(query.references[0]) }
            : nil
        let sectionIndex = query.references.isEmpty && named.count == 1 ? named.first : numbered
        if !structured, query.pages.isEmpty, query.sectionRequest, let sectionIndex, !query.local, !query.comparison {
            let section = SectionExcerpt(headings: headings, pages: updated, pdf: source.kind == .pdf)
            let extended = query.fullSection && quote == nil ? sectionLimit : nil
            let base = min(limit, quote != nil ? 1800 : 24_000)
            if let text = try section.render(db, start: sectionIndex, baseLimit: base, sectionLimit: extended, tokens: tokens) {
                return Retrieval(text: "《\(source.title)》\n" + text)
            }
        }
        let fraction = min(1, max(0, focus.offset ?? source.offset))
        let position = Int(fraction * Double(updated[current]?.size ?? 0))
        var here = try db.focus(page: current, position: position)
        let local = (query.local || quote != nil) && targets.isEmpty && query.references.isEmpty
        let visible = local ? (quote ?? focus.text) : ""
        if !visible.isEmpty {
            let sample = ReadingQuery.normalize(String(visible.prefix(240)))
            let terms = Array(ReadingQuery.tokens(sample).prefix(64))
            let hits = try db.search(terms, column: "terms", near: here ?? 0, within: PassageStore.range(current))
            // A term may belong to the 64-character overlap in the previous passage.
            let anchor = String(sample.dropFirst(max(0, sample.count / 2 - 16)).prefix(32))
            let exact = try hits.first { try ReadingQuery.normalize(db.body($0)).contains(anchor) }
            here = exact ?? hits.first ?? here
        }
        let origin = here ?? PassageStore.key(current)
        var context = ContextBudget(limit: limit, tokens: tokens, pages: updated, pdf: source.kind == .pdf)
        if source.kind == .pdf && !query.pages.isEmpty && targets.isEmpty { context.note("未找到指定页码") }
        if targets.contains(where: { updated[$0]?.size == 0 }) { context.note("指定页中有未识别到正文的页面") }
        let pending = updated.values.filter(\.pending).count
        if pending > 0 { context.note("扫描页仍在识别，尚有 \(pending) 页待处理，检索结果可能不完整") }

        // Each explicitly requested location gets a turn before expanding any one hit.
        var required: [Int] = []
        var hits: [Int] = []
        var scopes: [Range<Int>] = []
        for page in targets {
            let range = PassageStore.range(page)
            let matches = try db.search(query.terms, column: "terms", near: origin, within: range)
            if let id = try matches.first ?? db.focus(page: page) { required.append(id) }
            hits += matches
            scopes.append(range)
        }
        for ref in query.references.prefix(8) {
            let anchors = try db.search([ref], column: "anchors", near: origin)
            let mentions = try db.search([ref], column: "mentions", near: origin)
            let ids = anchors + mentions
            guard let key = ids.first(where: { targets.contains(PassageStore.page($0)) }) ?? ids.first else {
                context.note("未定位到指定编号，请核对原文")
                continue
            }
            required.append(key)
            if ref.hasPrefix("sec"), anchors.contains(key) {
                let range: Range<Int>
                if let index = headings.firstIndex(where: { $0.key == key }) {
                    range = SectionHeading.range(in: headings, at: index)
                } else { range = try db.section(ref, from: key) }
                scopes.append(range)
                let matches = try db.search(query.terms, column: "terms", near: key, within: range)
                if let best = matches.first(where: { $0 != key }) { hits.append(best) }
            } else {
                hits += ids.prefix(6)
            }
        }
        if !local && query.restrictToTitle && query.pages.isEmpty && query.references.isEmpty {
            for index in named.prefix(8) {
                let range = SectionHeading.range(in: headings, at: index)
                required.append(range.lowerBound)
                scopes.append(range)
                let scoped = try db.search(query.terms, column: "terms", near: range.lowerBound, within: range)
                hits += scoped.filter { $0 != range.lowerBound }.prefix(2)
            }
        }
        let overview = query.overview && !local && required.isEmpty
        let multiSection = query.pages.isEmpty && scopes.count > 1
        if multiSection {
            // Comparisons need coverage beyond each opening paragraph, even
            // when the question only names the chapters and has no topic words.
            let samples = try scopes.map { Self.sample(try db.passageIDs(in: $0), count: 4) }
            for depth in 1...3 {
                for sample in samples where sample.count > depth {
                    hits.append(sample[sample.count - depth])
                }
            }
        }
        if !local && scopes.isEmpty {
            let ranked = try structured ? db.hybrid(query, near: origin)
                : db.search(query.terms, column: "terms", near: origin)
            if overview {
                let level = headings.map(\.level).min()
                let roots = headings.filter { $0.level == level }.map(\.key)
                let ids = try roots.count >= 3 ? roots : db.passageIDs(in: 0..<Int.max)
                hits += Self.sample(ids, count: 12)
            }
            // Keep high-ranking evidence from separate parts of the paper ahead
            // of repeated matches in the same page or long text paragraph.
            var regions = Set<Int>()
            var repeats: [Int] = []
            for id in ranked {
                let region = source.kind == .pdf ? PassageStore.page(id) : id / 2400
                if regions.insert(region).inserted { hits.append(id) }
                else { repeats.append(id) }
            }
            hits += repeats
            if !query.restrictToTitle { hits += named.prefix(4).map { headings[$0].key } }
        }
        if !structured && !local && !headings.isEmpty && limit >= 6000 && (scopes.isEmpty || scopes.count > 1) {
            context.outline(headings)
        }
        if !local && required.isEmpty && hits.isEmpty && !query.terms.isEmpty {
            context.note("未检索到匹配片段，仅提供阅读位置附近内容")
        }
        try context.collect(db, explicit: required, current: here, matches: hits,
                            scopes: scopes, headings: headings, local: local, broad: overview || multiSection)
        if structured { return Retrieval(text: "", blocks: context.selected, notes: context.notes) }
        return Retrieval(text: "《\(source.title)》\n" + (try context.render(db)))
    }

    static func sample(_ ids: [Int], count: Int) -> [Int] {
        guard ids.count > count else { return ids }
        return (0..<count).map { ids[$0 * (ids.count - 1) / max(1, count - 1)] }
    }
}

private struct ContextBudget {
    let pages: [Int: PassageStore.Page]
    let pdf: Bool
    var remaining: TextBudget
    var notes: [String] = []
    var selected: [Int: String] = [:]
    var focusID: Int?
    var requested = Set<Int>()

    init(limit: Int, tokens: Int?, pages: [Int: PassageStore.Page], pdf: Bool) {
        self.pages = pages
        self.pdf = pdf
        remaining = TextBudget(limit, tokens: tokens)
    }

    mutating func note(_ text: String) {
        guard remaining.fits(text + "\n") else { return }
        notes.append(text)
        remaining.consume(text + "\n")
    }

    mutating func outline(_ headings: [SectionHeading]) {
        let slots = min(20, min(remaining.units / 900, remaining.characters / 400))
        guard slots >= 2 else { return }
        var lines = ["【目录节选】"]
        for i in DocumentSearch.sample(Array(headings.indices), count: slots) {
            let heading = headings[i]
            let page = pdf ? "（第 \(PassageStore.page(heading.key) + 1) 页）" : ""
            lines.append(String(repeating: "  ", count: min(3, heading.level - 1)) + heading.title.prefix(50) + page)
        }
        note(lines.joined(separator: "\n"))
    }

    func label(_ key: Int) -> String {
        let role = requested.contains(key) ? "【指定位置】" : (key == focusID ? "【阅读位置】" : "")
        guard pdf else { return role }
        let page = PassageStore.page(key)
        let printed = pages[page]?.label ?? ""
        let suffix = printed.isEmpty || printed == String(page + 1) ? "" : "（标签 \(printed.prefix(24))）"
        return role + "第 \(page + 1) 页\(suffix)\n"
    }

    mutating func collect(_ db: PassageStore, explicit: [Int], current: Int?, matches: [Int],
                          scopes: [Range<Int>], headings: [SectionHeading], local: Bool, broad: Bool) throws {
        var seen = Set<Int>()
        let targets = explicit.filter { seen.insert($0).inserted }
        requested = Set(targets)
        let ranked = matches.filter { seen.insert($0).inserted }
        var seeds = targets
        if seeds.isEmpty && ranked.isEmpty, let current {
            focusID = current
            seeds.append(current)
        }
        // Reserve space for distinct hits. Expand in rings so distant evidence
        // isn't displaced by the neighbours of the first match.
        for (i, id) in seeds.enumerated() {
            try add(id, from: db, share: seeds.count - i)
        }
        let top = ranked.prefix(broad ? 12 : (targets.isEmpty ? 5 : 4))
        for (index, id) in top.enumerated() {
            try add(id, from: db, share: broad ? top.count - index : 1)
        }
        seeds += top
        let radius = local ? 5 : (ranked.isEmpty && targets.isEmpty ? 2 : 12)
        var windows: [[Int]] = []
        for id in seeds {
            guard remaining.characters >= 64, remaining.units >= 64 else { break }
            var neighbours = try db.nearby(id, before: radius, after: radius)
            if let range = scopes.first(where: { $0.contains(id) }) {
                neighbours = neighbours.filter(range.contains)
            } else if !local, let index = headings.lastIndex(where: { $0.key <= id }) {
                let section = SectionHeading.range(in: headings, at: index)
                neighbours = neighbours.filter(section.contains)
            }
            windows.append(neighbours)
        }
        for step in 0..<(windows.map(\.count).max() ?? 0) {
            for window in windows where step < window.count {
                if remaining.characters < 64 || remaining.units < 64 { return }
                try add(window[step], from: db)
            }
        }
        for id in ranked.dropFirst(top.count) { try add(id, from: db) }
    }

    mutating func add(_ id: Int, from db: PassageStore, share: Int = 1) throws {
        try Task.checkCancellation()
        guard selected[id] == nil else { return }
        let prefix = label(id)
        var room = remaining.share(share)
        room.consume(prefix + "\n")
        guard room.characters >= 32, room.units >= 32 else { return }
        let value = room.excerpt(try db.body(id))
        guard !value.isEmpty else { return }
        selected[id] = value
        remaining.consume(prefix + value + "\n")
    }

    func render(_ db: PassageStore) throws -> String {
        var parts = notes
        var previous: Int?
        for id in selected.keys.sorted() {
            var prefix = label(id)
            if let previous, PassageStore.page(previous) == PassageStore.page(id),
               !requested.contains(id), id != focusID, try db.adjacent(previous, id) {
                prefix = ""
            }
            parts.append(prefix + (selected[id] ?? ""))
            previous = id
        }
        return parts.isEmpty ? "未识别到正文" : parts.joined(separator: "\n")
    }
}
