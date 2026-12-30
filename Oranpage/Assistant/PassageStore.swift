import Foundation
import SQLite3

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
        try run("CREATE TABLE IF NOT EXISTS metadata (revision TEXT)")
        try run("CREATE TABLE IF NOT EXISTS headings (id INTEGER PRIMARY KEY, title TEXT, level INTEGER)")
        try run("CREATE TABLE IF NOT EXISTS pages (id INTEGER PRIMARY KEY, label TEXT, size INTEGER, pending INTEGER)")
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

    func insert(page: Int, label: String, text: String, pending: Bool = false, outline: [String: Int] = [:]) throws {
        try run("INSERT OR REPLACE INTO pages VALUES (?,?,?,?)", [String(page), label, String(text.count), pending ? "1" : "0"])
        let headings = SectionHeading.detect(text, page: page, outline: outline)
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
            var chunk = rest.prefix(min(640, distance))
            if chunk.endIndex != rest.endIndex && distance > 640 {
                let tail = chunk.dropFirst(320)
                if let end = tail.range(of: "\n\n", options: .backwards)?.lowerBound
                    ?? tail.lastIndex(where: \.isNewline)
                    ?? tail.lastIndex(where: { "。！？.!?".contains($0) })
                    ?? tail.lastIndex(of: " ") {
                    chunk = chunk[...end]
                }
            }
            let body = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                let clean = ReadingQuery.normalize(body)
                let markers = ReadingQuery.markers(clean)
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
