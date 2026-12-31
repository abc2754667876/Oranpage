import SwiftUI
import CoreData

struct Sidebar: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var desk: Desk
    @State private var search = ""

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if search.isEmpty {
                        Button { desk.navigate(.recent) } label: {
                            Label("最近阅读", systemImage: "clock")
                                .sideRow(active: desk.location == .recent)
                        }
                        HStack {
                            Text("项目").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                            Spacer()
                            Button { desk.prompt(.project) } label: {
                                Image(systemName: "plus").frame(width: 28, height: 28)
                            }.accessibilityLabel("新建项目").keyboardShortcut("n", modifiers: [.command, .shift])
                        }.padding(.leading, 12).padding(.top, 16)
                        ForEach(library.children(nil), id: \.uid) { item in
                            Branch(item: item, depth: 0)
                        }
                        if library.children(nil).isEmpty {
                            Button { desk.prompt(.project) } label: {
                                Label("新建项目", systemImage: "plus.square").sideRow(active: false)
                            }.foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(library.items.filter {
                            ($0.kind.isContainer || $0.kind.isDocument) && library.visible($0)
                                && $0.title.localizedCaseInsensitiveContains(search)
                        }, id: \.uid) { item in
                            Branch(item: item, depth: 0, searching: true)
                        }
                    }
                }.padding(10)
            }
            Divider()
            HStack {
                Button { desk.navigate(.trash) } label: {
                    Label("回收站", systemImage: library.trash.isEmpty ? "trash" : "trash.fill")
                        .sideRow(active: desk.location == .trash)
                }
                Button { desk.settings = true } label: {
                    Image(systemName: "gearshape").frame(width: 38, height: 40)
                }.accessibilityLabel("设置")
            }.padding(10)
        }
        .buttonStyle(.plain)
        .navigationTitle("文献库")
        .searchable(text: $search, placement: .sidebar, prompt: "搜索文献")
        .toolbar {
            ToolbarItem {
                Button { desk.pick(in: nil) } label: {
                    Label("导入新项目", systemImage: "square.and.arrow.down")
                }.keyboardShortcut("o")
            }
        }
    }
}

private extension View {
    func sideRow(active: Bool) -> some View {
        self.lineLimit(1)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
            .background(.primary.opacity(active ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
    }
}

struct Branch: View {
    @ObservedObject var item: Entry
    let depth: Int
    var searching = false
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var desk: Desk
    @State private var hover = false
    private let disclosureWidth: CGFloat = 20
    private var expanded: Bool { desk.expanded.contains(item.uid) }
    var body: some View {
        HStack(spacing: 3) {
            if item.kind.isContainer && !searching {
                Button {
                    withAnimation {
                        if expanded { desk.expanded.remove(item.uid) } else { desk.expanded.insert(item.uid) }
                    }
                } label: {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .foregroundStyle(.secondary).frame(width: disclosureWidth, height: 32).contentShape(Rectangle())
                }.accessibilityLabel(expanded ? "收起" : "展开")
            } else if !searching {
                Spacer().frame(width: disclosureWidth)
            }
            Button { desk.open(item, in: library) } label: {
                HStack(spacing: 8) {
                    Image(systemName: item.kind.icon).frame(width: 20)
                    Text(item.title).lineLimit(1)
                    Spacer(minLength: 0)
                }.frame(minHeight: 36).contentShape(Rectangle())
            }
            if hover || desk.current == item.uid {
                Menu { ItemActions(item: item) } label: {
                    Image(systemName: "ellipsis").frame(width: 24, height: 32)
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
        }
        .padding(.leading, CGFloat(min(depth, 6)) * 14 + 3)
        .padding(.trailing, 6)
        .background(.primary.opacity(desk.current == item.uid ? 0.1 : hover ? 0.045 : 0),
                    in: RoundedRectangle(cornerRadius: 8))
        .contextMenu { ItemActions(item: item) }
        .onHover { hover = $0 }
        if expanded && item.kind.isContainer && !searching {
            ForEach(library.children(item.uid), id: \.uid) { child in
                Branch(item: child, depth: depth + 1)
            }
        }
    }
}

struct NewItems: View {
    let folder: Entry
    @EnvironmentObject private var desk: Desk
    var body: some View {
        Button { desk.prompt(.markdown, in: folder) } label: { Label("新建 Markdown", systemImage: "square.and.pencil") }
        Button { desk.prompt(.folder, in: folder) } label: { Label("新建文件夹", systemImage: "folder.badge.plus") }
        Button { desk.pick(in: folder) } label: { Label("导入文件", systemImage: "square.and.arrow.down") }
    }
}

struct ItemActions: View {
    let item: Entry
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var desk: Desk
    var body: some View {
        if item.kind.isContainer {
            NewItems(folder: item)
            Divider()
        } else if item.kind.isDocument && desk.primary != item.uid && library.find(desk.primary)?.kind.isDocument == true {
            Button { desk.open(item, in: library, split: true) } label: {
                Label("在分栏中打开", systemImage: "rectangle.split.2x1")
            }
        }
        if item.kind.isDocument {
            Menu("关联文献") {
                let candidates = library.items.filter {
                    $0.project == item.project && $0.kind.isDocument && $0.uid != item.uid && library.visible($0)
                }
                let existing = library.items.filter { $0.parent == item.uid && $0.kind == .relation }
                if candidates.isEmpty { Text("项目中暂无其他文献") }
                ForEach(candidates, id: \.uid) { other in
                    let type = existing.first { $0.content == other.uid.uuidString }?.title
                    Menu(other.title + (type.map { " · " + $0 } ?? "")) {
                        ForEach(DocumentRelation.allCases, id: \.self) { relation in
                            Button(relation.rawValue) { library.setRelation(relation, from: item, to: other) }
                        }
                        if type != nil { Button("解除关联") { library.setRelation(nil, from: item, to: other) } }
                    }
                }
            }
        }
        Button { desk.prompt(item.kind, edit: item) } label: { Label("重命名", systemImage: "pencil") }
        Button(role: .destructive) {
            library.toggleTrash(item)
            desk.clean(library)
        } label: { Label("移到回收站", systemImage: "trash") }
    }
}
