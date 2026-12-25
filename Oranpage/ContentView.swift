import SwiftUI
import CoreData

struct ContentView: View {
    @EnvironmentObject private var library: Library
    @Environment(\.horizontalSizeClass) private var widthClass
    @StateObject private var desk = Desk()
    @State private var columns = NavigationSplitViewVisibility.all

    var body: some View {
        Group {
            if !library.ready {
                Label("无法打开文献库", systemImage: "externaldrive.badge.exclamationmark")
            } else if widthClass == .compact {
                NavigationStack {
                    Sidebar()
                        .navigationDestination(isPresented: $desk.pushed) { Workspace() }
                }
            } else {
                NavigationSplitView(columnVisibility: $columns) {
                    Sidebar().navigationSplitViewColumnWidth(min: 200, ideal: 252, max: 380)
                } detail: {
                    Workspace()
                }.navigationSplitViewStyle(.balanced)
            }
        }
        .environmentObject(desk)
        .sheet(isPresented: $desk.settings) { Preferences().environmentObject(library).tint(.primary) }
        .fileImporter(isPresented: $desk.importing, allowedContentTypes: Kind.types,
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await desk.importFiles(urls, library: library) }
            case .failure(let error): library.error = error.localizedDescription
            }
        }
        .alert(desk.namePrompt, isPresented: $desk.naming) {
            TextField("名称", text: $desk.title)
            Button("取消", role: .cancel) {}
            Button("完成") { desk.submit(library) }
                .disabled(desk.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("永久删除“\(desk.deleting?.title ?? "")”？", isPresented: Binding(
            get: { desk.deleting != nil }, set: { if !$0 { desk.deleting = nil } }
        ), presenting: desk.deleting) { item in
            Button("取消", role: .cancel) {}
            Button("永久删除", role: .destructive) { library.purge(item) }
        } message: { _ in Text("此操作无法撤销。") }
        .alert("操作失败", isPresented: Binding(get: { library.error != nil },
                                           set: { if !$0 { library.error = nil } })) {
            Button("好") { library.error = nil }
        } message: { Text(library.error ?? "") }
        .onChange(of: library.items.map { $0.uid }) { _ in desk.clean(library) }
    }
}

struct Workspace: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var desk: Desk
    private var active: Entry? { library.find(desk.current) }
    private var project: Entry? { library.find(active?.project) }
    private var folder: Entry? {
        guard let active else { return nil }
        return active.kind.isContainer ? active : library.find(active.parent)
    }

    var body: some View {
        GeometryReader { proxy in
            let narrow = proxy.size.width < 560
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if !desk.tabs.isEmpty { TabStrip() }
                    if let left = library.find(desk.primary), left.kind.isDocument {
                        GeometryReader { area in
                            let layout = area.size.width >= 610 ? AnyLayout(HStackLayout(spacing: 0)) :
                                AnyLayout(VStackLayout(spacing: 0))
                            layout {
                                ReaderPane(entry: left).id(left.uid)
                                if let right = library.find(desk.secondary) {
                                    Rectangle().fill(.separatorColor)
                                        .frame(width: area.size.width >= 610 ? 1 : nil,
                                               height: area.size.width >= 610 ? nil : 1)
                                    ReaderPane(entry: right).id(right.uid)
                                }
                            }
                        }
                    } else {
                        Directory(folder: folder)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                if desk.assistant, !narrow, let project {
                    Divider()
                    ChatPanel(project: project, session: desk.session(project.uid))
                        .id(project.uid)
                        .frame(width: min(420, max(282, proxy.size.width * 0.34)))
                }
            }
            .sheet(isPresented: Binding(get: { narrow && desk.assistant && project != nil },
                                        set: { if !$0 { desk.assistant = false } })) {
                if let project {
                    ChatPanel(project: project, session: desk.session(project.uid), modal: true)
                        .environmentObject(desk).environmentObject(library).tint(.primary)
                        .presentationDragIndicator(.visible)
                }
            }
        }
        .navigationTitle(active?.title ?? (desk.location == .trash ? "回收站" : "最近阅读"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if let folder {
                ToolbarItemGroup(placement: .primaryAction) {
                    Menu { NewItems(folder: folder) } label: { Label("添加", systemImage: "plus") }
                    if active?.kind.isDocument == true {
                        if desk.secondary != nil {
                            Button {
                                if desk.rightFocused { desk.primary = desk.secondary }
                                desk.secondary = nil
                                desk.rightFocused = false
                            } label: { Label("合并分栏", systemImage: "rectangle") }
                        } else {
                            Menu {
                                ForEach(library.items.filter { $0.kind.isDocument && $0.uid != desk.primary && library.visible($0) },
                                        id: \.uid) { item in
                                    Button { desk.open(item, in: library, split: true) } label: {
                                        Label(item.title, systemImage: item.kind.icon)
                                    }
                                }
                            } label: { Label("分栏查看", systemImage: "rectangle.split.2x1") }
                        }
                    }
                    Button { withAnimation { desk.assistant.toggle() } } label: {
                        Label("AI 对话", systemImage: desk.assistant ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
                    }.keyboardShortcut("j", modifiers: .command)
                }
            }
        }
    }
}

extension ShapeStyle where Self == Color {
    static var separatorColor: Color { .primary.opacity(0.14) }
}

struct TabStrip: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var desk: Desk
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(desk.tabs, id: \.self) { id in
                        if let entry = library.find(id) {
                            HStack(spacing: 6) {
                                Button { desk.open(entry, in: library) } label: {
                                    Label(entry.title, systemImage: entry.kind.icon).lineLimit(1)
                                        .frame(maxWidth: 170)
                                }
                                Button { desk.close(id, in: library) } label: {
                                    Image(systemName: "xmark").font(.caption).frame(width: 22, height: 26)
                                }.accessibilityLabel("关闭标签页")
                            }
                            .font(.callout)
                            .buttonStyle(.plain)
                            .padding(.leading, 10).padding(.trailing, 3).padding(.vertical, 3)
                            .background(.primary.opacity(id == desk.current ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 8))
                            .contextMenu { ItemActions(item: entry) }
                            .id(id)
                        }
                    }
                }.padding(.horizontal, 12).padding(.vertical, 6)
            }
            .onChange(of: desk.current) { id in if let id { proxy.scrollTo(id) } }
        }
        Divider()
    }
}
