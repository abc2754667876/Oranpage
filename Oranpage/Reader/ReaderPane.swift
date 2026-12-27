import SwiftUI
import Combine
import CoreData
import PDFKit

struct ReaderPane: View {
    @ObservedObject var entry: Entry
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var desk: Desk
    @StateObject private var paper = PaperController()
    @Namespace private var focusID
    @State private var source = false
    @State private var selecting = false
    @State private var rect = CGRect.zero
    @State private var busy = false
    @State private var selectedText = ""
    @State private var visibleText = ""
    private var visual: Bool { entry.kind == .pdf || entry.kind == .image }
    private var quote: String { visual ? paper.selection : selectedText }
    private let timer = Timer.publish(every: 0.65, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if desk.isSplit {
                    Button { desk.focus(entry.uid) } label: {
                        Text(entry.title).lineLimit(1).font(.callout.weight(.medium))
                            .foregroundStyle(desk.current == entry.uid ? .primary : .secondary)
                    }
                }
                Spacer(minLength: 0)
                if visual {
                    #if os(iOS)
                    if UIDevice.current.userInterfaceIdiom == .pad {
                        Button {
                            selecting = false
                            paper.drawing.toggle()
                        } label: {
                            Image(systemName: paper.drawing ? "pencil.tip.crop.circle.fill" : "pencil.tip.crop.circle")
                        }.accessibilityLabel("手写批注")
                    }
                    #endif
                    Button {
                        paper.drawing = false
                        selecting.toggle()
                    } label: {
                        Image(systemName: selecting ? "xmark.circle" : "viewfinder")
                    }.accessibilityLabel("框选提问").help("框选提问")
                    Button { paper.view.zoomOut(nil) } label: { Image(systemName: "minus.magnifyingglass") }
                        .accessibilityLabel("缩小")
                    Button { paper.view.zoomIn(nil) } label: { Image(systemName: "plus.magnifyingglass") }
                        .accessibilityLabel("放大")
                    Button { paper.view.autoScales = true } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                        .accessibilityLabel("适应窗口")
                } else if entry.kind == .markdown {
                    Picker("阅读模式", selection: $source) {
                        Text("阅读").tag(false)
                        Text("源码").tag(true)
                    }.pickerStyle(.segmented).frame(width: 132).labelsHidden()
                        .onChange(of: source) { _ in selectedText = "" }
                }
            }
            .font(.body).buttonStyle(.plain).padding(.horizontal, 16).frame(height: 44)
            .contentShape(Rectangle()).onTapGesture { desk.focus(entry.uid) }
            Divider()
            ZStack {
                if visual {
                    PaperView(controller: paper, entry: entry, library: library)
                        .onReceive(timer) { _ in paper.track() }
                        .onDisappear { paper.track(); paper.drawing = false }
                    if selecting { region }
                    if busy { ProgressView() }
                    if paper.count > 1 && !selecting {
                        VStack {
                            Spacer()
                            HStack(spacing: 14) {
                                Button { paper.go(paper.page - 1) } label: { Image(systemName: "chevron.left") }
                                    .disabled(paper.page == 0)
                                Text("\(paper.page + 1) / \(paper.count)").monospacedDigit()
                                Button { paper.go(paper.page + 1) } label: { Image(systemName: "chevron.right") }
                                    .disabled(paper.page + 1 >= paper.count)
                            }
                            .font(.callout).buttonStyle(.plain).padding(.horizontal, 16).frame(height: 36)
                            .background(.regularMaterial, in: Capsule()).padding(.bottom, 14)
                        }
                    }
                } else {
                    MarkdownView(text: entry.content, mode: source || entry.kind == .text ? "source" : "document",
                                 images: !source && entry.kind == .markdown ? library.markdownImages(for: entry) : nil,
                                 offset: entry.offset, edit: { value in
                        entry.content = value
                        entry.modified = Date()
                        library.scheduleSave()
                    }, select: { selectedText = $0 }, scroll: {
                        entry.offset = $0
                        library.scheduleSave()
                    }, visible: { visibleText = $0 })
                }
                if !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !selecting {
                    VStack {
                        HStack {
                            Spacer()
                            Button { ask(Reference(text: quote, page: visual ? paper.selectionPage : nil)) } label: {
                                Label("询问 AI", systemImage: "bubble.left")
                                    .font(.callout.weight(.medium)).padding(12)
                                    .foregroundStyle(Color.paper).background(Color.primary, in: Capsule())
                            }.buttonStyle(.plain).padding()
                        }
                        Spacer()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .simultaneousGesture(TapGesture().onEnded { desk.focus(entry.uid) })
        }
        .overlay(alignment: .top) {
            if desk.isSplit && desk.current == entry.uid { Color.primary.frame(height: 2) }
        }
        .onAppear {
            if entry.content.isEmpty { source = true }
            if visual {
                desk.readingFocus[entry.uid] = (focusID, { [weak controller = paper] in controller?.readingFocus() ?? .init() })
            } else {
                desk.readingFocus[entry.uid] = (focusID, { [state = _visibleText] in ReadingFocus(text: state.wrappedValue) })
            }
        }
        .onDisappear {
            // 跨栏移动时，新阅读器可能先于旧阅读器消失完成注册。
            if desk.readingFocus[entry.uid]?.owner == focusID { desk.readingFocus[entry.uid] = nil }
            library.flush()
        }
    }

    private var region: some View {
        Color.clear.contentShape(Rectangle())
            .overlay(alignment: .topLeading) {
                Rectangle().fill(.gray.opacity(0.15))
                    .overlay(Rectangle().stroke(.primary, style: .init(lineWidth: 2, dash: [5])))
                    .frame(width: rect.width, height: rect.height).offset(x: rect.minX, y: rect.minY)
            }
            .gesture(DragGesture(minimumDistance: 2).onChanged { value in
                rect = CGRect(origin: value.startLocation, size: value.translation).standardized
            }.onEnded { _ in
                defer { rect = .zero; selecting = false }
                guard let image = paper.crop(rect) else { return }
                let page = paper.readingFocus().page
                busy = true
                Task {
                    let text = await Task.detached { ReadingSource.recognize(image) }.value
                    busy = false
                    ask(Reference(text: String(text.prefix(3000)), image: ReadingSource.jpeg(image), page: page))
                }
            })
    }

    private func ask(_ ref: Reference) {
        desk.focus(entry.uid)
        var reference = ref
        reference.documentID = entry.uid
        desk.session(entry.project).reference = reference
        desk.assistant = true
    }
}
