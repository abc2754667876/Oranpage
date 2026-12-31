import Combine
import CoreData
import Foundation
import Security

@MainActor
final class Library: ObservableObject {
    @Published private(set) var items: [Entry] = [] {
        didSet { imageIndexes.removeAll() }
    }
    @Published private(set) var generation = UUID()
    @Published private(set) var cloud: Bool
    @Published private(set) var syncError: String?
    @Published var error: String?
    private var container: NSPersistentContainer?
    private var context: NSManagedObjectContext { container!.viewContext }
    private var saveTask: Task<Void, Never>?
    private var subscriptions = Set<AnyCancellable>()
    private let storeURL: URL
    private var index: [UUID: Entry] = [:]
    private var imageIndexes: [UUID: MarkdownImages.Index] = [:]
    var ready: Bool { container != nil }

    init(url: URL? = nil, sync: Bool? = nil) {
        storeURL = url ?? NSPersistentContainer.defaultDirectoryURL().appendingPathComponent("Oranpage.sqlite")
        cloud = sync ?? (UserDefaults.standard.object(forKey: "cloud") as? Bool ?? true)
        open()
    }

    private static var supportsCloud: Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let services = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil) as? [String]
        else { return false }
        return services.contains("CloudKit")
        #elseif targetEnvironment(simulator)
        return FileManager.default.ubiquityIdentityToken != nil
        #else
        return true
        #endif
    }

    private func open() {
        let db = NSPersistentCloudKitContainer(name: "Oranpage", managedObjectModel: Entry.model())
        let store = NSPersistentStoreDescription(url: storeURL)
        store.shouldAddStoreAsynchronously = false
        store.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
        store.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
        if cloud {
            if Self.supportsCloud {
                store.cloudKitContainerOptions = .init(containerIdentifier: "iCloud.chengzhizhang.Oranpage")
            } else {
                syncError = "iCloud 不可用，已保存在本机"
            }
        }
        db.persistentStoreDescriptions = [store]
        var failure: Error?
        db.loadPersistentStores { _, problem in failure = problem }
        if let failure { error = failure.localizedDescription; return }
        db.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        db.viewContext.automaticallyMergesChangesFromParent = true
        container = db
        refresh()
        NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange, object: db.persistentStoreCoordinator)
            .debounce(for: .milliseconds(400), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSPersistentCloudKitContainer.eventChangedNotification, object: db)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                let event = note.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                    as? NSPersistentCloudKitContainer.Event
                if event?.endDate != nil { self?.syncError = event?.error?.localizedDescription }
            }.store(in: &subscriptions)
    }

    func changeSync(_ enabled: Bool) {
        guard enabled != cloud, flush() else { return }
        do {
            try KeyStore.changeSync(enabled)
            subscriptions.removeAll()
            if let coordinator = container?.persistentStoreCoordinator {
                for store in coordinator.persistentStores { try coordinator.remove(store) }
            }
            items = []
            index = [:]
            container = nil
            cloud = enabled
            syncError = nil
            UserDefaults.standard.set(enabled, forKey: "cloud")
            open()
            generation = UUID()
        } catch { self.error = error.localizedDescription }
    }

    private func refresh() {
        do {
            let request = NSFetchRequest<Entry>(entityName: "Entry")
            request.shouldRefreshRefetchedObjects = !context.hasChanges
            request.predicate = NSPredicate(format: "uid != nil AND project != nil AND modified != nil")
            let entries = try context.fetch(request)
            index = Dictionary(entries.map { ($0.uid, $0) }, uniquingKeysWith: { $0.modified > $1.modified ? $0 : $1 })
            items = entries
        } catch { self.error = error.localizedDescription }
    }

    @discardableResult
    func flush() -> Bool {
        saveTask?.cancel()
        guard ready, context.hasChanges else { return ready }
        do { try context.save(); return true }
        catch { self.error = error.localizedDescription; return false }
    }

    func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            if !Task.isCancelled { flush() }
        }
    }

    func find(_ id: UUID?) -> Entry? { id.flatMap { index[$0] } }

    func markdownImages(for document: Entry) -> MarkdownImages {
        // 滚动时会频繁更新阅读器，按项目复用目录索引。
        let project = document.project
        let images = imageIndexes[project] ?? MarkdownImages.Index(project: project, items: items)
        imageIndexes[project] = images
        return MarkdownImages(directory: document.parent ?? project, index: images)
    }

    func visible(_ entry: Entry) -> Bool {
        var node = entry
        while node.trashed == nil {
            guard let parent = node.parent else { return node.kind == .project }
            guard let next = find(parent) else { return false }
            node = next
        }
        return false
    }

    func children(_ parent: UUID?) -> [Entry] {
        items.filter { $0.parent == parent && $0.trashed == nil && ($0.kind.isDocument || $0.kind.isContainer) }
            .sorted {
                if $0.kind.isContainer != $1.kind.isContainer { return $0.kind.isContainer }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
    }

    var recent: [Entry] {
        items.filter { $0.kind.isDocument && $0.opened != nil && visible($0) }
            .sorted { $0.opened! > $1.opened! }
    }

    var trash: [Entry] {
        items.filter { $0.trashed != nil && ($0.parent == nil || find($0.parent).map(visible) == true) }
            .sorted { $0.trashed! > $1.trashed! }
    }

    func chats(_ project: UUID) -> [Entry] {
        items.filter { $0.project == project && $0.kind == .chat }.sorted { $0.modified > $1.modified }
    }

    private func unique(_ name: String, parent: UUID?, excluding id: UUID? = nil) -> String {
        let taken = Set(children(parent).filter { $0.uid != id }.map { $0.title.lowercased() })
        var result = name
        var n = 2
        while taken.contains(result.lowercased()) { result = "\(name) \(n)"; n += 1 }
        return result
    }

    @discardableResult
    func create(_ kind: Kind, _ name: String, in parent: Entry? = nil, text: String = "", data: Data? = nil) -> Entry {
        let item = Entry(entity: context.persistentStoreCoordinator!.managedObjectModel.entitiesByName["Entry"]!, insertInto: context)
        item.uid = UUID()
        item.project = parent?.project ?? item.uid
        item.category = kind.rawValue
        item.parent = parent?.uid
        item.title = unique(name, parent: parent?.uid)
        item.modified = Date()
        item.content = text
        item.payload = data
        index[item.uid] = item
        items.append(item)
        if kind == .markdown && text.contains("[[") && data == nil { linkNote(item) }
        flush()
        return item
    }

    func rename(_ item: Entry, to name: String) {
        item.title = unique(name, parent: item.parent, excluding: item.uid)
        item.modified = Date()
        imageIndexes[item.project] = nil
        objectWillChange.send()
        flush()
    }

    func toggleTrash(_ item: Entry) {
        if item.trashed == nil { item.trashed = Date() }
        else {
            item.title = unique(item.title, parent: item.parent)
            item.trashed = nil
        }
        imageIndexes[item.project] = nil
        objectWillChange.send()
        flush()
    }

    func purge(_ root: Entry) {
        var ids: Set<UUID> = [root.uid]
        let byParent = Dictionary(grouping: items, by: \.parent)
        var queue = [root.uid]
        while let parent = queue.popLast() {
            for child in byParent[parent] ?? [] where ids.insert(child.uid).inserted { queue.append(child.uid) }
        }
        // Links owned by another document must also disappear when their target is purged.
        for item in items where item.kind == .relation {
            if let id = UUID(uuidString: item.content), ids.contains(id) { ids.insert(item.uid) }
        }
        let removed = items.filter { ids.contains($0.uid) }
        items.removeAll { ids.contains($0.uid) }
        ids.forEach { index[$0] = nil }
        removed.forEach(context.delete)
        Task { await DocumentSearch.shared.remove(ids) }
        flush()
    }
}

enum DocumentRelation: String, CaseIterable {
    case translation = "译文"
    case supplement = "补充材料"
    case note = "笔记"
    case result = "实验结果"
    case version = "新版本"
}

extension Library {
    func setRelation(_ type: DocumentRelation?, from original: Entry, to target: Entry) {
        guard original.uid != target.uid, original.kind.isDocument, target.kind.isDocument,
              original.project == target.project, visible(original), visible(target) else { return }
        let existing = items.first { $0.kind == .relation && $0.parent == original.uid && $0.content == target.uid.uuidString }
        if let existing {
            if let type {
                existing.payload = nil
                existing.title = type.rawValue
                existing.modified = Date()
                objectWillChange.send()
                flush()
            } else { purge(existing) }
        } else if let type {
            create(.relation, type.rawValue, in: original, text: target.uid.uuidString)
        }
    }
}

extension Library {
    // Project entries have no document body. Store only the direction explicitly chosen by the user.
    func saveDirection(_ value: String, project: Entry) {
        guard project.kind == .project, visible(project) else { return }
        project.content = String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600))
        project.modified = Date()
        objectWillChange.send()
        flush()
    }

    @discardableResult
    func saveNote(_ reply: Message, title: String, project: Entry) -> Entry {
        let references = (reply.citations ?? []).filter { citation in
            guard let item = find(citation.documentID) else { return false }
            return item.project == project.uid && visible(item)
        }
        var body = reply.content
        if let reports = reply.studies {
            body += "\n\n## 证据核对\n\n" + reports.map { "- " + $0.line }.joined(separator: "\n")
        }
        if !references.isEmpty {
            body += "\n\n## 原文位置\n\n" + references.map { "- " + $0.label }.joined(separator: "\n")
        }
        let note = create(.markdown, title, in: project, text: body)
        for id in Set(references.map(\.documentID)) {
            if let source = find(id) { setRelation(.note, from: source, to: note) }
        }
        return note
    }

    // Only unambiguous wiki links create automatic associations. Never replace manual links.
    func linkNote(_ note: Entry) {
        guard note.kind == .markdown, note.payload == nil, visible(note) else { return }
        let marker = Data("wiki-v1".utf8)
        let existing = items.filter { $0.kind == .relation && $0.content == note.uid.uuidString }
        guard note.content.contains("[[") || !existing.isEmpty else { return }
        let candidates = items.filter { $0.project == note.project && $0.kind.isDocument && $0.uid != note.uid && visible($0) }
        let names = Dictionary(grouping: candidates, by: { $0.title.lowercased() })
        let text = note.content.lowercased()
        let linked = names.compactMap { name, documents -> Entry? in
            guard documents.count == 1, text.contains("[[\(name)]]") else { return nil }
            return documents.first
        }
        let existingParents = Set(existing.compactMap(\.parent))
        for link in existing where link.payload == marker && !linked.contains(where: { $0.uid == link.parent }) {
            purge(link)
        }
        for source in linked where !existingParents.contains(source.uid) {
            create(.relation, DocumentRelation.note.rawValue, in: source, text: note.uid.uuidString, data: marker)
        }
    }
}
