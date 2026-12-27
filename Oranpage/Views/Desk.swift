import SwiftUI
import CoreData
import Combine

@MainActor
final class Desk: ObservableObject {
    enum Location { case recent, trash, library }
    @Published var location = Location.recent
    @Published var primary: UUID?
    @Published var secondary: UUID?
    @Published var rightFocused = false
    @Published var tabs: [UUID] = []
    @Published var expanded = Set<UUID>()
    @Published var settings = false
    @Published var assistant = false
    @Published var pushed = false
    @Published var importing = false
    @Published var naming = false
    @Published var title = ""
    @Published var deleting: Entry?
    var parent: Entry?
    var renaming: Entry?
    var creating = Kind.project
    var readingFocus: [UUID: () -> ReadingFocus] = [:]
    private var sessions: [UUID: ChatSession] = [:]
    func session(_ project: UUID) -> ChatSession {
        if let session = sessions[project] { return session }
        let session = ChatSession()
        sessions[project] = session
        return session
    }
    var current: UUID? { rightFocused ? secondary : primary }
    var namePrompt: String {
        if renaming != nil { return "重命名" }
        switch creating {
        case .project: return "新建项目"
        case .folder: return "新建文件夹"
        default: return "新建 Markdown"
        }
    }

    func navigate(_ place: Location) {
        location = place
        primary = nil
        secondary = nil
        rightFocused = false
        assistant = false
        pushed = true
    }

    func focus(_ uid: UUID) {
        rightFocused = uid == secondary
    }

    func open(_ item: Entry, in library: Library, split: Bool = false) {
        guard library.visible(item) else { return }
        if library.find(current)?.project != item.project { assistant = false }
        location = .library
        pushed = true
        var folder = item.parent
        while let id = folder {
            expanded.insert(id)
            folder = library.find(id)?.parent
        }
        if item.kind.isContainer {
            expanded.insert(item.uid)
            secondary = nil
            primary = item.uid
            rightFocused = false
            return
        }
        guard item.kind.isDocument else { return }
        if !tabs.contains(item.uid) { tabs.append(item.uid) }
        if split, let primary, library.find(primary)?.kind.isDocument == true, primary != item.uid {
            secondary = item.uid
            rightFocused = true
        } else if primary == item.uid || secondary == item.uid {
            focus(item.uid)
        } else if rightFocused {
            secondary = item.uid
        } else {
            primary = item.uid
        }
        item.opened = Date()
        library.objectWillChange.send()
        library.scheduleSave()
    }

    func close(_ id: UUID, in library: Library) {
        tabs.removeAll { $0 == id }
        if id == secondary { secondary = nil; rightFocused = false }
        if id == primary {
            primary = secondary ?? tabs.last
            secondary = nil
            rightFocused = false
            if primary == nil { navigate(.recent) }
        }
    }

    func clean(_ library: Library) {
        let valid: (UUID) -> Bool = { library.find($0).map(library.visible) == true }
        tabs.removeAll { !valid($0) }
        if let right = secondary, !valid(right) { secondary = nil; rightFocused = false }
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
