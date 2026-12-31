import Foundation
import CoreData

enum ReadingScope: String, CaseIterable, Codable {
    case automatic = "自动"
    case document = "当前文档"
    case section = "当前章节"
    case project = "整个项目"
    case selected = "指定文档"
    case general = "通用问答"
}

struct TranslationMap: Codable {
    struct Segment: Codable {
        let block: Int
        let page: Int
        let section: String?
        let start: Int
        let length: Int
    }
    let original: UUID
    let revision: String
    let segments: [Segment]
}

struct DocumentCard {
    let id: UUID
    let name: String
    let kind: Kind
    let modified: Date
    var original: UUID?

    init(_ entry: Entry) {
        id = entry.uid
        name = entry.title
        kind = entry.kind
        modified = entry.modified
        original = entry.kind == .markdown ? entry.payload.flatMap {
            (try? JSONDecoder().decode(TranslationMap.self, from: $0))?.original
        } : nil
    }

    var label: String { "\(id) | \(name.prefix(120)) | \(kind.rawValue)" }
}

/// Freeze the allowlist before any model request. Resolve binary payloads only for opened documents.
struct AgentWorkspace {
    let name: String
    let research: ResearchTask?
    let direction: String
    let scope: ReadingScope
    let cards: [DocumentCard]
    private let relations: [UUID: [UUID: String]]
    let active: UUID?
    let targets: [UUID]
    let selection: Reference?
    let focus: ReadingFocus
    let load: @MainActor (UUID) throws -> ReadingSource

    @MainActor
    init(project: Entry, library: Library, current: Entry?, scope: ReadingScope, selected: Set<UUID>,
         question: String, selection: Reference?, focus: ReadingFocus) throws {
        let query = ReadingQuery(question)
        let scope: ReadingScope = scope == .automatic && selection == nil && query.explicitGeneral
            ? .general : scope
        self.scope = scope
        name = scope == .general ? "" : project.title
        let task = scope == .general || selection != nil ? nil : ResearchTask.detect(query)
        research = task
        direction = task == nil ? "" : String(project.content.prefix(600))
        let projectID = project.uid
        let generation = library.generation
        let entries = scope == .general ? [] : library.items.filter {
            $0.kind.isDocument && $0.project == projectID && library.visible($0)
        }
        let currentID = current?.uid
        var links: [UUID: [UUID: String]] = [:]
        var originals: [UUID: UUID] = [:]
        var auxiliary = Set<UUID>()
        if scope != .general {
            for link in library.items where link.project == projectID && link.kind == .relation && library.visible(link) {
                guard let from = link.parent, let to = UUID(uuidString: link.content) else { continue }
                links[from, default: [:]][to] = link.title
                links[to, default: [:]][from] = "所属原文（\(link.title)）"
                if link.title == DocumentRelation.translation.rawValue { originals[to] = from }
                if [DocumentRelation.note, .supplement, .result].contains(where: { $0.rawValue == link.title }) {
                    auxiliary.insert(to)
                }
            }
        }
        relations = links
        let allowed = entries.compactMap { entry -> DocumentCard? in
            if (scope == .document || scope == .section) && entry.uid != currentID { return nil }
            if scope == .selected && !selected.contains(entry.uid) { return nil }
            var card = DocumentCard(entry)
            card.original = card.original ?? originals[entry.uid]
            return card
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let mentions = try Self.mentions(question, in: allowed)
        let explicit = Set(mentions)
        let ids = Set(allowed.map(\.id))
        if [.section, .document, .selected].contains(scope), ids.isEmpty {
            throw AssistantError(scope == .selected ? "请先选择文献" : "请先打开一份文献")
        }
        var named = mentions
        if named.isEmpty, query.comparison || task != nil {
            let byTitle = allowed.filter {
                $0.name.count >= 2 && question.localizedCaseInsensitiveContains($0.name)
            }.map(\.id)
            if byTitle.count > 1 || (task == nil && query.comparison) { named = byTitle }
        }
        if let currentID, ids.contains(currentID), !named.contains(currentID),
           query.comparison && ((named.count == 1 && explicit.isEmpty) || question.contains("这篇") || question.contains("当前")) {
            named.insert(currentID, at: 0)
        }
        if scope == .general {
            self.selection = nil
        } else if let selection {
            guard let id = selection.documentID, ids.contains(id), named.isEmpty || named.contains(id) else {
                throw AssistantError("选段不在指定文献内，请移除选段或调整范围")
            }
            self.selection = selection
        } else { self.selection = nil }
        if let task {
            let specified = !named.isEmpty || scope == .selected || scope == .document || scope == .section
            let candidates = allowed.filter { card in
                if !named.isEmpty { return named.contains(card.id) }
                if !specified && (auxiliary.contains(card.id) || card.kind == .image) { return false }
                if !specified && (query.text.contains("这篇") || query.text.contains("当前文档") ||
                    (query.originalOnly && !query.text.contains("这些"))) { return card.id == currentID }
                return true
            }
            let chosen = Set(candidates.map(\.id))
            let studies = candidates.filter { $0.original.map { !chosen.contains($0) } ?? true }
            guard !studies.isEmpty else { throw AssistantError("当前范围内没有可用于\(task.rawValue)的文献，请指定文档") }
            targets = studies.map(\.id)
        } else if !named.isEmpty {
            targets = named
        } else if scope == .selected {
            targets = allowed.map(\.id)
        } else if (query.comparison || query.text.contains("共同")) && (query.text.contains("这些") || query.text.contains("项目") || currentID == nil) {
            targets = allowed.filter { $0.original.map { !ids.contains($0) } ?? true }.map(\.id)
        } else {
            targets = [self.selection?.documentID ?? currentID].compactMap { $0 }.filter(ids.contains)
        }
        // Explicit mentions also constrain discovery, including title, outline and related-document tools.
        let restrictToTargets = task != nil || !explicit.isEmpty || (query.originalOnly && !targets.isEmpty)
        let targetIDs = Set(targets)
        cards = restrictToTargets ? allowed.filter { targetIDs.contains($0.id) } : allowed
        active = cards.first(where: { $0.id == currentID })?.id
        self.focus = focus
        let versions = Dictionary(cards.map { ($0.id, $0.modified) }, uniquingKeysWith: { a, _ in a })
        load = { id in
            guard generation == library.generation, let version = versions[id],
                  let entry = library.find(id), entry.project == projectID, entry.kind.isDocument,
                  library.visible(entry), entry.modified == version else {
                throw AssistantError("文献已变更或不在阅读范围内，请重新提问")
            }
            return ReadingSource(entry)
        }
    }

    static func mentions(_ question: String, in cards: [DocumentCard]) throws -> [UUID] {
        var result: [UUID] = []
        var rest = question[...]
        while let at = rest.firstIndex(of: "@") {
            let tail = rest[rest.index(after: at)...]
            defer { rest = tail }
            if at > rest.startIndex {
                let c = rest[rest.index(before: at)]
                if c.isASCII && (c.isLetter || c.isNumber) { continue }
            }
            let matches = cards.filter { card in
                guard !card.name.isEmpty, tail.lowercased().hasPrefix(card.name.lowercased()) else { return false }
                guard let next = tail.dropFirst(card.name.count).first else { return true }
                return !next.isASCII || !(next.isLetter || next.isNumber || next == "_")
            }
            guard let longest = matches.max(by: { $0.name.count < $1.name.count }) else {
                if !cards.isEmpty { throw AssistantError("未找到 @ 指定的文献，请检查名称") }
                continue
            }
            guard matches.filter({ $0.name.count == longest.name.count }).count == 1 else {
                throw AssistantError("存在同名文献，请使用“指定文档”选择")
            }
            if !result.contains(longest.id) { result.append(longest.id) }
        }
        return result
    }

    func related(to id: UUID) -> [DocumentCard] {
        let original = cards.first { $0.id == id }?.original ?? id
        return cards.filter { $0.id != id && (relations[id]?[$0.id] != nil || $0.id == original || $0.original == original) }
    }

    func relationship(from id: UUID, to card: DocumentCard) -> String {
        relations[id]?[card.id] ?? (card.original == id ? "译文" : "关联原文或译本")
    }

    func history(_ messages: [Message]) -> [Message] {
        guard var last = messages.last else { return [] }
        last.quote = nil // Selection is a budgeted, citable evidence item.
        let ids = Set(cards.map(\.id))
        let safe = messages.dropLast().reversed().prefix(while: { item in
            if scope == .section { return false }
            if scope == .general { return item.scope == .general }
            if item.scope == .general { return false }
            guard let sources = item.sources else { return false }
            return Set(sources).isSubset(of: ids)
        })
        // Compress older turns only after checking every message against the current scope.
        var recent = Array(safe.prefix(10).reversed())
        let earlier = safe.dropFirst(10).prefix(20).filter { $0.role == "user" }.prefix(6)
        if !earlier.isEmpty, let first = recent.firstIndex(where: { $0.role == "user" }) {
            let topics = earlier.reversed().map { String($0.content.prefix(68)) }.joined(separator: " / ")
            recent[first].content = "更早的问题摘要（仅用于指代）" + topics + "\n" + recent[first].content
        }
        return recent + [last]
    }
}

struct Citation: Codable, Equatable, Identifiable {
    let id: Int
    let documentID: UUID
    let title: String
    let revision: String
    let page: Int?
    let block: Int
    let section: String?
    let snippet: String

    var label: String {
        "[\(id)] \(title)" + (page.map { " · 第 \($0 + 1) 页" } ?? "") + (section.map { " · \($0)" } ?? "")
    }
}

struct Evidence {
    let source: ReadingSource
    let block: Int
    let section: String?
    let text: String
    var image: Data?
    var selection = false
    var anchor: String?
    var interpretedImage = false

    func citation(_ id: Int) -> Citation {
        Citation(id: id, documentID: source.id, title: source.title, revision: source.revision,
                 page: source.kind == .pdf ? PassageStore.page(block) : nil, block: block, section: section,
                 snippet: String((anchor ?? text).prefix(180)))
    }
}

struct EvidencePool {
    private(set) var remaining: Int
    private(set) var granted = 0
    private let reserve: Int
    var expandable: Int { reserve - granted }
    private(set) var records: [Citation] = []
    private(set) var fragments: [String] = []
    private(set) var images: [Data] = []
    private(set) var truncated = false
    private var seen = Set<String>()

    init(tokens: Int, reserve: Int = 0) {
        remaining = max(0, tokens)
        self.reserve = max(0, reserve)
    }

    mutating func expand(by requested: Int) {
        let amount = min(max(0, requested), expandable)
        granted += amount
        remaining += amount
    }

    mutating func add(_ items: [Evidence], limit: Int) {
        var room = min(remaining, limit)
        for item in items {
            let variant = item.anchor == nil || item.interpretedImage ? "" : item.text
            let key = "\(item.source.id)/\(item.block)/\(item.selection)/\(item.image != nil || item.interpretedImage)/\(variant)"
            guard !seen.contains(key) else { continue }
            let citation = item.citation(records.count + 1)
            var header = String(citation.label.prefix(210)) + " · block=\(item.block)"
            if item.selection { header += " · 用户选段" }
            if item.image != nil { header += " · 附图 \(images.count + 1)" }
            header += "\n"
            let imageCost = item.image == nil ? 0 : 1600
            let available = room - TextBudget.tokens(header) - imageCost - 2
            guard available > 12 else { truncated = true; continue }
            let text = TextBudget(available * 3, tokens: available).excerpt(item.text)
            if text != item.text { truncated = true }
            let fragment = header + text
            let cost = TextBudget.tokens(fragment) + imageCost + 1
            if let image = item.image { images.append(image) }
            seen.insert(key)
            records.append(citation)
            fragments.append(fragment)
            remaining -= cost
            room -= cost
        }
    }
}

struct AgentBudget {
    let tokens: Int
    let rounds: Int

    init(_ query: ReadingQuery, selection: Bool, multiple: Bool, available: Int) {
        let desired: Int
        if multiple || query.comparison { desired = 20_000; rounds = 7 }
        else if selection { desired = 1500; rounds = 2 }
        else if query.overview { desired = 14_000; rounds = 5 }
        else if ["算法","机制","推导","algorithm","framework"].contains(where: query.text.contains) {
            desired = 9000; rounds = 6
        } else if query.sectionRequest || query.restrictToTitle || !query.pages.isEmpty {
            desired = 6000; rounds = 4
        } else if query.references.contains(where: { $0.hasPrefix("eq") }) || query.text.contains("公式") {
            desired = 2500; rounds = 3
        } else { desired = 3000; rounds = 3 }
        tokens = min(max(0, available), desired)
    }
}

struct AgentMetrics: Codable, Equatable {
    var rounds = 0
    var calls = 0
    var evidenceTokens = 0
    var workflowRequests = 0
    var usage: [ModelUsage]?
    var elapsedMS = 0
    var fallback = false
    var additionalTokens: Int?
    var unresolved: [String]?
    var reusedBlocks: Int?
}
