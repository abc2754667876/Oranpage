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
    static let headerHeight: CGFloat = 44

    @EnvironmentObject private var library: Library
    @EnvironmentObject private var desk: Desk
    private var active: Entry? { library.find(desk.current ?? desk.primary ?? desk.secondary) }
    private var project: Entry? { library.find(active?.project) }
    private var folder: Entry? {
        guard let active else { return nil }
        return active.kind.isContainer ? active : library.find(active.parent)
    }

    var body: some View {
        GeometryReader { proxy in
            let narrow = proxy.size.width < 560
            HStack(spacing: 0) {
                ReadingArea()
                if desk.assistant, !narrow, let project {
                    ChatPanel(project: project, session: desk.session(project.uid))
                        .id(project.uid)
                        .modifier(ResizableAssistant(availableWidth: proxy.size.width))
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
            ToolbarItemGroup(placement: .primaryAction) {
                if let folder {
                    Menu { NewItems(folder: folder) } label: { Label("添加", systemImage: "plus") }
                }
                if desk.isSplit {
                    Button { desk.merge() } label: { Label("合并分栏", systemImage: "rectangle") }
                        .help("合并分栏")
                } else if desk.location != .trash {
                    Button { desk.split() } label: { Label("向右分栏", systemImage: "rectangle.split.2x1") }
                        .help(active?.kind.isDocument == true ? "将当前标签移到右栏" : "在右侧打开空栏")
                }
                if folder != nil {
                    Button { withAnimation { desk.assistant.toggle() } } label: {
                        Label("AI 对话", systemImage: desk.assistant ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
                    }.keyboardShortcut("j", modifiers: .command)
                }
            }
        }
    }
}

private struct ResizableAssistant: ViewModifier {
    let availableWidth: CGFloat
    @SceneStorage("assistantWidth") private var preferredWidth: Double?
    @GestureState private var drag: CGFloat?

    private func width(after translation: CGFloat) -> CGFloat {
        let minimum: CGFloat = 282
        let maximum = max(minimum, availableWidth - PaneDivider.thickness - 280)
        let initial = preferredWidth ?? min(420, availableWidth * 0.34)
        // 窗口缩小后，从当前可见的宽度开始拖动。
        let start = min(maximum, max(minimum, initial))
        return min(maximum, max(minimum, start - translation))
    }

    func body(content: Content) -> some View {
        let panelWidth = width(after: drag ?? 0)
        HStack(spacing: 0) {
            PaneDivider(axis: .horizontal, drag: $drag, label: "AI 对话宽度", length: panelWidth,
                        trailing: true) { preferredWidth = width(after: $0) }
            content.frame(width: panelWidth)
        }
    }
}

extension ShapeStyle where Self == Color {
    static var separatorColor: Color { .primary.opacity(0.14) }
}
