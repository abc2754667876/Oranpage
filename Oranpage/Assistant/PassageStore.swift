import Foundation
import SQLite3
import NaturalLanguage
import Accelerate

/// One disposable local database per document. Only accessed on the DocumentSearch actor.
final class PassageStore {
    private let db: OpaquePointer
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private struct Failure: LocalizedError {
        var errorDescription: String? { "本地文献索引读写失败，请检查设备存储空间" }
    }

    init(url: URL?) throws {
        var connection: OpaquePointer?
        guard sqlite3_open(url?.path ?? ":memory:", &connection) == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            throw Failure()
        }
        db = connection
        sqlite3_busy_timeout(connection, 1500)
        try run("CREATE TABLE IF NOT EXISTS metadata (revision TEXT)")
        try run("CREATE TABLE IF NOT EXISTS headings (id INTEGER PRIMARY KEY, title TEXT, level INTEGER)")
        try run("CREATE TABLE IF NOT EXISTS pages (id INTEGER PRIMARY KEY, label TEXT, size INTEGER, pending INTEGER)")
        try run("CREATE TABLE IF NOT EXISTS vectors (id INTEGER PRIMARY KEY, model TEXT, value TEXT)")
        try run("CREATE TABLE IF NOT EXISTS artifacts (key TEXT PRIMARY KEY, value TEXT)")
        try run("CREATE VIRTUAL TABLE IF NOT EXISTS passages USING fts5(terms, anchors, mentions, body UNINDEXED)")
    }

    deinit { sqlite3_close(db) }

    private func run(_ sql: String, _ values: [String] = [], row: (OpaquePointer) -> Void = { _ in }) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw Failure() }
        defer { sqlite3_finalize(statement) }
        for (i, value) in values.enumerated() {
            guard sqlite3_bind_text(statement, Int32(i + 1), value, Int32(value.utf8.count), transient) == SQLITE_OK
            else { throw Failure() }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: row(statement)
            case SQLITE_DONE: return
            default: throw Failure()
            }
        }
    }

    func transaction(_ work: () throws -> Void) throws {
        try run("BEGIN")
        do {
            try work()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    func matches(_ revision: String) throws -> Bool {
        var found = false
        try run("SELECT 1 FROM metadata WHERE revision=?", [revision]) { _ in found = true }
        return found
    }

    func reset(_ revision: String) throws {
        try run("DELETE FROM metadata")
        try run("DELETE FROM pages")
        try run("DELETE FROM headings")
        try run("DELETE FROM passages")
        try run("DELETE FROM vectors")
        try run("DELETE FROM artifacts")
        try run("INSERT INTO metadata VALUES (?)", [revision])
    }

    struct Page {
        let label: String
        let size: Int
        let pending: Bool
    }

    func pages(_ index: Int? = nil) throws -> [Int: Page] {
        var pages: [Int: Page] = [:]
        let filter = index == nil ? "" : " WHERE id=?"
        try run("SELECT id,label,size,pending FROM pages" + filter, index.map { [String($0)] } ?? []) {
            pages[Int(sqlite3_column_int64($0, 0))] = Page(label: String(cString: sqlite3_column_text($0, 1)),
                size: Int(sqlite3_column_int64($0, 2)), pending: sqlite3_column_int($0, 3) != 0)
        }
        return pages
    }

    // Ordered identifiers allow OCR to fill gaps later without changing neighbours.
    static func key(_ page: Int, _ start: Int = 0) -> Int { (page << 32) + start + 1 }
    static func page(_ key: Int) -> Int { key >> 32 }

    func headings() throws -> [SectionHeading] {
        var result: [SectionHeading] = []
        try run("SELECT id,title,level FROM headings ORDER BY id") {
            result.append(SectionHeading(key: Int(sqlite3_column_int64($0, 0)),
                                         title: String(cString: sqlite3_column_text($0, 1)),
                                         level: Int(sqlite3_column_int($0, 2))))
        }
        return result
    }

    func passageIDs(in range: Range<Int>) throws -> [Int] {
        try keys("SELECT rowid FROM passages WHERE rowid >= ? AND rowid < ? ORDER BY rowid",
                 [String(range.lowerBound), String(range.upperBound)])
    }

    // Keep display math, fenced code and Markdown table rows together when they fit.
    private static let elementsPattern = try! NSRegularExpression(
        pattern: #"(?m)^\s*[\x60]{3}[^\n]*\n[\s\S]*?^[ \t]*[\x60]{3}[ \t]*$|\$\$[\s\S]+?\$\$|\\\[[\s\S]+?\\\]|(?:^[ \t]*\|[^\n]*\|[ \t]*(?:\n|$)){2,}"#)

    func insert(page: Int, label: String, text: String, pending: Bool = false, outline: [String: Int] = [:]) throws {
        try run("INSERT OR REPLACE INTO pages VALUES (?,?,?,?)", [String(page), label, String(text.count), pending ? "1" : "0"])
        var protected = Self.elementsPattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text) }[...]
        let headings = SectionHeading.detect(text, page: page, outline: outline, protected: protected)
        for heading in headings {
            try run("INSERT INTO headings VALUES (?,?,?)", [String(heading.key), heading.title, String(heading.level)])
        }
        var boundaries = headings[...]
        var rest = text[...], start = 0, overlap = ""
        while !rest.isEmpty {
            try Task.checkCancellation()
            let key = Self.key(page, start)
            if boundaries.first?.key == key {
                boundaries = boundaries.dropFirst()
                overlap = ""
            }
            let distance = boundaries.first.map { $0.key - key } ?? Int.max
            let target = rest.prefix(240).utf8.count <= 320 ? 1440 : 640
            var chunk = rest.prefix(min(target, distance))
            if chunk.endIndex != rest.endIndex && distance > target {
                let tail = chunk.dropFirst(target / 2)
                if let end = tail.range(of: "\n\n", options: .backwards)?.lowerBound
                    ?? tail.lastIndex(where: \.isNewline)
                    ?? tail.lastIndex(where: { "。！？.!?".contains($0) })
                    ?? tail.lastIndex(of: " ") {
                    chunk = chunk[...end]
                }
            }
            while let first = protected.first, first.upperBound <= chunk.endIndex { protected = protected.dropFirst() }
            if let first = protected.first, first.lowerBound < chunk.endIndex,
               first.lowerBound >= rest.startIndex {
                if rest[..<first.upperBound].utf8.count <= 2400 {
                    chunk = rest[..<first.upperBound]
                } else if first.lowerBound > rest.startIndex {
                    chunk = rest[..<first.lowerBound]
                }
            }
            let body = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                let clean = ReadingQuery.normalize(body)
                var markers = ReadingQuery.markers(clean)
                if clean.contains("![") { markers.anchors.append("figure") }
                if clean.contains("|-") || clean.contains("| :-") || clean.contains("| --") { markers.anchors.append("tblmd") }
                if clean.contains("$$") || clean.contains("\\[") { markers.anchors.append("eqmath") }
                if clean.contains("algorithm ") || clean.contains("算法 ") || clean.contains("伪代码") ||
                    clean.contains("pseudocode") || clean.contains("\\begin{algorithm") || clean.contains("\u{60}\u{60}\u{60}") {
                    markers.anchors.append("algorithm")
                }
                if clean.contains("\\begin{equation") || clean.contains("\\begin{align") || clean.contains(" = ") {
                    markers.anchors.append("eqmath")
                }
                // Overlap the searchable terms only. Neighbouring text is emitted once.
                let terms = ReadingQuery.tokens(overlap + clean).joined(separator: " ")
                try run("INSERT INTO passages(rowid,terms,anchors,mentions,body) VALUES (?,?,?,?,?)",
                        [String(Self.key(page, start)), terms, markers.anchors.joined(separator: " "),
                         markers.mentions.joined(separator: " "), body])
                overlap = ReadingQuery.normalize(String(chunk.suffix(64)))
            }
            rest = rest[chunk.endIndex...]
            start += chunk.count
        }
    }

    private func keys(_ sql: String, _ parameters: [String] = []) throws -> [Int] {
        var result: [Int] = []
        try run(sql, parameters) { result.append(Int(sqlite3_column_int64($0, 0))) }
        return result
    }

    func nearby(_ key: Int, before: Int, after: Int) throws -> [Int] {
        let left = try keys("SELECT rowid FROM passages WHERE rowid < ? ORDER BY rowid DESC LIMIT ?", [String(key), String(before)])
        let right = try keys("SELECT rowid FROM passages WHERE rowid > ? ORDER BY rowid LIMIT ?", [String(key), String(after)])
        var ids: [Int] = []
        for i in 0..<max(left.count, right.count) {
            if i < left.count { ids.append(left[i]) }
            if i < right.count { ids.append(right[i]) }
        }
        return ids
    }

    func adjacent(_ left: Int, _ right: Int) throws -> Bool {
        try keys("SELECT rowid FROM passages WHERE rowid > ? AND rowid < ? LIMIT 1",
                 [String(left), String(right)]).isEmpty
    }

    func focus(page: Int, position: Int = 0) throws -> Int? {
        let lo = Self.key(page), hi = Self.key(page + 1)
        return try keys("SELECT rowid FROM passages WHERE rowid BETWEEN ? AND ? ORDER BY rowid DESC LIMIT 1",
                        [String(lo), String(lo + position)]).first ??
            keys("SELECT rowid FROM passages WHERE rowid >= ? AND rowid < ? ORDER BY rowid LIMIT 1",
                 [String(lo), String(hi)]).first
    }

    func section(_ marker: String, from start: Int) throws -> Range<Int> {
        // Subsections (sec3x1, sec3x2, …) belong to sec3 until the next sibling.
        let sql = """
            SELECT rowid FROM passages WHERE passages MATCH 'anchors : sec*' AND rowid > ?
            AND anchors NOT LIKE ? ORDER BY rowid LIMIT 1
            """
        let end = try keys(sql, [String(start), "%" + marker + "x%"]).first ?? Int.max
        return start..<end
    }

    static func range(_ page: Int) -> Range<Int> { key(page)..<key(page + 1) }

    func search(_ words: [String], column: String, near: Int, within range: Range<Int>? = nil) throws -> [Int] {
        guard !words.isEmpty else { return [] }
        let filter = column + " : (" + words.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
            .joined(separator: " OR ") + ")"
        var sql = "SELECT rowid FROM passages WHERE passages MATCH ?"
        var args = [filter]
        if let range {
            sql += " AND rowid >= ? AND rowid < ?"
            args += [String(range.lowerBound), String(range.upperBound)]
        }
        sql += " ORDER BY rank, abs(rowid - ?) LIMIT 24"
        return try keys(sql, args + [String(near)])
    }

    func body(_ key: Int) throws -> String {
        var result = ""
        try run("SELECT body FROM passages WHERE rowid=?", [String(key)]) {
            result = String(cString: sqlite3_column_text($0, 0))
        }
        return result
    }
}

extension PassageStore {
    func artifact(_ key: String) throws -> String? {
        var value: String?
        try run("SELECT value FROM artifacts WHERE key=?", [key]) {
            value = String(cString: sqlite3_column_text($0, 0))
        }
        return value
    }

    func save(_ value: String, key: String) throws {
        try run("INSERT OR REPLACE INTO artifacts VALUES(?,?)", [key, value])
    }

    func lengths(in range: Range<Int>) throws -> [(id: Int, tokens: Int)] {
        var result: [(Int, Int)] = []
        try run("SELECT rowid,length(CAST(body AS BLOB)) FROM passages WHERE rowid>=? AND rowid<? ORDER BY rowid",
                [String(range.lowerBound), String(range.upperBound)]) {
            result.append((Int(sqlite3_column_int64($0, 0)), (Int(sqlite3_column_int64($0, 1)) + 2) / 3))
        }
        return result
    }

    func elements(_ prefix: String, within range: Range<Int>) throws -> [Int] {
        try keys("SELECT rowid FROM passages WHERE passages MATCH ? AND rowid>=? AND rowid<? ORDER BY rowid LIMIT 48",
                 ["anchors : \(prefix)*", String(range.lowerBound), String(range.upperBound)])
    }

    // Rank fusion keeps exact matches competitive even for short technical terms.
    func hybrid(_ query: ReadingQuery, near origin: Int, within range: Range<Int> = 0..<Int.max) throws -> [Int] {
        let lexical = try search(query.terms, column: "terms", near: origin, within: range)
        guard !query.terms.isEmpty else { return lexical }
        let semantic = try vectorSearch(query.text, within: range)
        var scores: [Int: Double] = [:]
        for (rank, id) in lexical.enumerated() { scores[id] = 1.3 / Double(rank + 8) }
        for (rank, id) in semantic.enumerated() { scores[id, default: 0] += 1 / Double(rank + 8) }
        return scores.keys.sorted {
            scores[$0]! == scores[$1]! ? $0 < $1 : scores[$0]! > scores[$1]!
        }
    }

    private func vectorSearch(_ text: String, within range: Range<Int>) throws -> [Int] {
        let language = NLLanguageRecognizer.dominantLanguage(for: text) ?? .english
        guard let embedding = NLEmbedding.sentenceEmbedding(for: language),
              let query = embedding.vector(for: String(text.prefix(400))) else { return [] }
        let model = "\(language.rawValue)-\(embedding.revision)-\(query.count)"
        func normalized(_ values: [Double]) -> [Float] {
            let norm = max(1e-10, sqrt(values.reduce(0) { $0 + $1 * $1 }))
            return values.map { Float($0 / norm) }
        }
        let unit = normalized(query)
        var results: [(Int, Float)] = []
        var cached = Set<Int>()
        func score(_ id: Int, _ vector: [Float]) {
            guard unit.count == vector.count else { return }
            cached.insert(id)
            let similarity = vDSP.dot(unit, vector)
            if similarity > 0.35 { results.append((id, similarity)) }
        }
        try run("SELECT id,value FROM vectors WHERE model=? AND id>=? AND id<?", [model, String(range.lowerBound), String(range.upperBound)]) {
            guard let data = Data(base64Encoded: String(cString: sqlite3_column_text($0, 1))),
                  data.count == unit.count * MemoryLayout<Float>.size else { return }
            let vector = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            score(Int(sqlite3_column_int64($0, 0)), vector)
        }
        let missing = try passageIDs(in: range).filter { !cached.contains($0) }
        // Build lazily in bounded batches. A missing language asset leaves BM25 intact.
        try transaction {
            for id in DocumentSearch.sample(missing, count: 128) {
                try Task.checkCancellation()
                let body = try body(id)
                guard let raw = embedding.vector(for: String(body.prefix(500))) else { continue }
                let vector = normalized(raw)
                let value = vector.withUnsafeBytes { Data($0).base64EncodedString() }
                try run("INSERT OR REPLACE INTO vectors VALUES(?,?,?)", [String(id), model, value])
                score(id, vector)
            }
        }
        return results.sorted { $0.1 > $1.1 }.prefix(16).map(\.0)
    }
}
