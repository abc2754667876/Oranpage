import SwiftUI
import CoreData
import Combine

@MainActor
final class Desk: ObservableObject {
    enum Location { case recent, trash, library }
    enum Pane { case primary, secondary }
    @Published var location = Location.recent
    @Published private(set) var primary: UUID?
    @Published private(set) var secondary: UUID?
    @Published private(set) var isSplit = false
    @Published private(set) var focusedPane = Pane.primary
    @Published private(set) var tabs: [UUID] = []
    @Published private var secondaryIDs = Set<UUID>()
    @Published var expanded = Set<UUID>()
    @Published var settings = false
    @Published var assistant = false
    struct Jump: Equatable {
        let id = UUID()
        let citation: Citation
    }
    @Published var jump: Jump?

    func reveal(_ citation: Citation, in library: Library, project: UUID) {
        guard let entry = library.find(citation.documentID), entry.project == project,
              entry.kind.isDocument, library.visible(entry) else {
            library.error = "引用文献已移除或不在当前项目中"
            return
        }
        guard ReadingSource(entry).revision == citation.revision else {
            library.error = "文献已变更，原引用位置可能失效。请重新提问。"
            return
        }
        open(entry, in: library)
        jump = Jump(citation: citation)
    }

    @Published var pushed = false
    @Published var importing = false
    @Published var naming = false
    @Published var title = ""
    @Published var deleting: Entry?
    var parent: Entry?
    var renaming: Entry?
    var creating = Kind.project
    var readingFocus: [UUID: (owner: Namespace.ID, read: () -> ReadingFocus)] = [:]
    private var sessions: [UUID: ChatSession] = [:]
    func session(_ project: UUID) -> ChatSession {
        if let session = sessions[project] { return session }
        let session = ChatSession()
        sessions[project] = session
        return session
    }
    var current: UUID? { focusedPane == .secondary ? secondary : primary }
    var primaryTabs: [UUID] { tabs.filter { !secondaryIDs.contains($0) } }
    var secondaryTabs: [UUID] { tabs.filter { secondaryIDs.contains($0) } }
    var namePrompt: String {
        if renaming != nil { return "重命名" }
        switch creating {
        case .project: return "新建项目"
        case .folder: return "新建文件夹"
        default: return "新建 Markdown"
        }
    }

    private func showSingle(_ id: UUID?) {
        primary = id
        secondary = nil
        secondaryIDs.removeAll()
        isSplit = false
        focusedPane = .primary
    }

    func split() {
        guard !isSplit else { return }
        isSplit = true
        if let primary, tabs.contains(primary) {
            secondaryIDs.insert(primary)
            secondary = primary
            self.primary = primaryTabs.last
        }
        focusedPane = .secondary
    }

    func merge() {
        showSingle(current ?? primary ?? secondary)
    }

    func navigate(_ place: Location) {
        location = place
        showSingle(nil)
        assistant = false
        pushed = true
    }

    func focus(_ uid: UUID) {
        if uid == secondary { focusedPane = .secondary }
        else if uid == primary { focusedPane = .primary }
    }

    func focus(_ pane: Pane) {
        if isSplit { focusedPane = pane }
    }

    func moveTab(_ id: UUID, to pane: Pane, before target: UUID?) {
        guard tabs.contains(id), pane == .primary || isSplit else { return }
        let destination = pane == .primary ? primaryTabs : secondaryTabs
        if let target, target == id || !destination.contains(target) { return }
        let source = destination.firstIndex(of: id)
        if let source, destination.dropFirst(source + 1).first == target { return }
        var ordered = tabs.filter { $0 != id }
        if let target, let index = ordered.firstIndex(of: target) {
            ordered.insert(id, at: index)
        } else if let last = destination.last, let index = ordered.firstIndex(of: last) {
            ordered.insert(id, at: index + 1)
        } else {
            ordered.append(id)
        }
        tabs = ordered
        guard source == nil else { return }
        if pane == .secondary {
            secondaryIDs.insert(id)
            if primary == id { primary = primaryTabs.last }
            secondary = id
        } else {
            secondaryIDs.remove(id)
            if secondary == id { secondary = secondaryTabs.last }
            primary = id
        }
        focusedPane = pane
        location = .library
    }

    func open(_ item: Entry, in library: Library, split: Bool = false) {
        guard library.visible(item) else { return }
        if library.find(current ?? primary ?? secondary)?.project != item.project { assistant = false }
        location = .library
        pushed = true
        var folder = item.parent
        while let id = folder {
            expanded.insert(id)
            folder = library.find(id)?.parent
        }
        if item.kind.isContainer {
            expanded.insert(item.uid)
            showSingle(item.uid)
            return
        }
        guard item.kind.isDocument else { return }
        let isNew = !tabs.contains(item.uid)
        if isNew { tabs.append(item.uid) }
        let openInSplit = split && primary != item.uid && library.find(primary)?.kind.isDocument == true
        if openInSplit { isSplit = true }
        if openInSplit || (isNew && focusedPane == .secondary) {
            secondaryIDs.insert(item.uid)
        }
        if secondaryIDs.contains(item.uid) {
            secondary = item.uid
        } else {
            primary = item.uid
        }
        focus(item.uid)
        item.opened = Date()
        library.objectWillChange.send()
        library.scheduleSave()
    }

    func close(_ id: UUID, in library: Library) {
        tabs.removeAll { $0 == id }
        secondaryIDs.remove(id)
        if id == secondary {
            if let next = secondaryTabs.last { secondary = next }
            else if let primary { showSingle(primary) }
            else { navigate(.recent) }
        }
        if id == primary {
            if let next = primaryTabs.last { primary = next }
            else { showSingle(secondary) }
            if primary == nil { navigate(.recent) }
        }
    }

    func clean(_ library: Library) {
        let valid: (UUID) -> Bool = { library.find($0).map(library.visible) == true }
        tabs.removeAll { !valid($0) }
        secondaryIDs.formIntersection(tabs)
        if let right = secondary, !valid(right) { close(right, in: library) }
        if let left = primary, !valid(left) { close(left, in: library) }
    }

    func prompt(_ kind: Kind, in container: Entry? = nil, edit: Entry? = nil) {
        parent = container
        creating = kind
        renaming = edit
        title = edit?.title ?? ""
        naming = true
    }

    func submit(_ library: Library) {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if let renaming { library.rename(renaming, to: clean) }
        else {
            let item = library.create(creating, clean, in: parent)
            open(item, in: library)
        }
        renaming = nil
    }

    func pick(in container: Entry?) {
        parent = container
        importing = true
    }

    func importFiles(_ urls: [URL], library: Library) async {
        var container = parent
        var first: Entry?
        for url in urls {
            do {
                let (kind, data, text) = try await Task.detached(priority: .userInitiated) {
                    try Kind.imported(from: url)
                }.value
                let name = url.deletingPathExtension().lastPathComponent
                if container == nil { container = library.create(.project, name) }
                guard let container, library.find(container.uid) != nil else { return }
                let item = library.create(kind, name, in: container, text: text, data: data.isEmpty ? nil : data)
                let source = ReadingSource(item)
                Task(priority: .utility) { await DocumentSearch.shared.prepare(source) }
                if first == nil { first = item }
            } catch { library.error = url.lastPathComponent + "\n" + error.localizedDescription }
        }
        if let first { open(first, in: library) }
    }
}
