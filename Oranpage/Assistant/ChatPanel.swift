import SwiftUI
import CoreData

struct ChatPanel: View {
    @ObservedObject var project: Entry
    @ObservedObject var session: ChatSession
    var modal = false
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var library: Library
    @AppStorage("vendor") private var vendor = Provider.openAI.rawValue
    @AppStorage("model") private var model = Provider.openAI.models[0]
    @State private var settings = false
    @State private var rename = false
    @State private var title = ""
    @State private var remove = false
    @State private var saved: UUID?
    @FocusState private var focused: Bool

    private var provider: Provider { Provider(rawValue: vendor) ?? .openAI }
    private var current: Entry? {
        guard let entry = library.find(desk.current), entry.kind.isDocument else { return nil }
        return entry
    }
    private var thread: Entry? { library.find(session.selected) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            conversation
            if let problem = session.problem {
                HStack {
                    Text(problem).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("设置") { settings = true }
                    Button { session.problem = nil } label: { Image(systemName: "xmark") }
                }.buttonStyle(.plain).padding(.horizontal, 16)
            }
            composer
        }
        .sheet(isPresented: $settings) { Preferences().environmentObject(library).tint(.primary) }
        .alert("重命名对话", isPresented: $rename) {
            TextField("标题", text: $title)
            Button("取消", role: .cancel) {}
            Button("完成") {
                if let thread { library.rename(thread, to: title.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }.disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("删除对话？", isPresented: $remove) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                if let thread { session.switchTo(nil); library.purge(thread) }
            }
        }
        .onChange(of: session.reference?.text) { value in if value != nil { focused = true } }
        .onAppear { focused = session.reference != nil }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Menu {
                if let thread {
                    Button { title = thread.title; rename = true } label: { Label("重命名", systemImage: "pencil") }
                    Button(role: .destructive) { remove = true } label: { Label("删除对话", systemImage: "trash") }
                    Divider()
                }
                ForEach(library.chats(project.uid), id: \.uid) { chat in
                    Button { session.switchTo(chat) } label: {
                        Label(chat.title, systemImage: chat.uid == session.selected ? "checkmark" : "bubble.left")
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(thread?.title ?? "新对话").font(.headline).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption)
                }
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).disabled(session.running)
            Spacer(minLength: 0)
            Button { session.switchTo(nil); focused = true } label: { Image(systemName: "square.and.pencil") }
                .accessibilityLabel("新对话").help("新对话").disabled(session.running)
            Button { desk.assistant = false } label: { Image(systemName: "xmark") }
                .accessibilityLabel("关闭对话")
        }
        .buttonStyle(.plain).padding(.horizontal, 16).frame(height: modal ? 58 : 46)
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    if let thread {
                        Transcript(thread: thread, saved: $saved, project: project)
                    } else {
                        VStack(spacing: 14) {
                            Image(systemName: "text.bubble").font(.system(size: 32, weight: .light))
                            Text("询问文献").font(.headline)
                            if current != nil {
                                ForEach(["概括核心观点", "解释研究方法", "有哪些局限？"], id: \.self) { prompt in
                                    Button(prompt) { session.draft = prompt; focused = true }
                                        .buttonStyle(.plain).font(.callout).padding(.horizontal, 14).padding(.vertical, 9)
                                        .background(.primary.opacity(0.06), in: Capsule())
                                }
                            }
                        }.padding(.top, 54).frame(maxWidth: .infinity)
                    }
                    if session.running {
                        if session.partial.isEmpty { ProgressView().controlSize(.small) }
                        else { Text(verbatim: session.partial).textSelection(.enabled) }
                    }
                    Color.clear.frame(height: 1).id("end")
                }.padding(16)
            }
            .onChange(of: session.partial.count / 10) { _ in proxy.scrollTo("end") }
            .onChange(of: session.running) { _ in proxy.scrollTo("end") }
            .onChange(of: session.selected) { _ in proxy.scrollTo("end") }
            .onAppear { if thread != nil { proxy.scrollTo("end") } }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let reference = session.reference {
                HStack {
                    Image(systemName: "quote.opening")
                    Text(reference.text.isEmpty ? "框选图片" : reference.text).lineLimit(2)
                    Spacer()
                    Button { session.reference = nil } label: { Image(systemName: "xmark.circle.fill") }
                }.font(.caption).foregroundStyle(.secondary)
            }
            if let current {
                Label(current.title, systemImage: current.kind.icon)
                    .lineLimit(1).foregroundStyle(.secondary).font(.caption)
            }
            if let extra = library.find(session.extra), extra.uid != current?.uid, library.visible(extra) {
                Button { session.extra = nil } label: {
                    Label(extra.title, systemImage: "xmark.circle").font(.caption).lineLimit(1)
                }
            }
            TextField("提问", text: $session.draft, axis: .vertical)
                .lineLimit(1...7).textFieldStyle(.plain).focused($focused)
                .onSubmit { send() }
            HStack(spacing: 12) {
                Menu {
                    ForEach(library.items.filter {
                        $0.kind.isDocument && $0.project == project.uid && $0.uid != current?.uid && library.visible($0)
                    }, id: \.uid) { file in
                        Button { session.extra = file.uid } label: { Label(file.title, systemImage: file.kind.icon) }
                    }
                } label: {
                    Image(systemName: "paperclip")
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("引用项目文献")
                models
                Spacer(minLength: 0)
                if provider.supportsThinking(model) {
                    Button { session.thinking.toggle() } label: {
                        Image(systemName: "brain").padding(6).foregroundStyle(session.thinking ? Color.paper : .primary)
                            .background(session.thinking ? Color.primary : .clear, in: Circle())
                    }.help("深度思考").accessibilityLabel("深度思考")
                        .accessibilityValue(session.thinking ? "已开启" : "已关闭")
                }
                Button {
                    if session.running { session.stop() } else { send() }
                } label: {
                    Image(systemName: session.running ? "stop.circle.fill" : "arrow.up.circle.fill")
                        .font(.system(size: 30))
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!session.running && session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel(session.running ? "停止" : "发送")
            }
        }
        .buttonStyle(.plain).padding(14)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(.separatorColor, lineWidth: 0.7))
        .padding(12)
    }

    private var models: some View {
        Menu {
            ForEach(Provider.allCases) { option in
                Menu(option.rawValue) {
                    let custom = UserDefaults.standard.string(forKey: "custom.\(option.id)") ?? ""
                    ForEach(option.models + (custom.isEmpty ? [] : [custom]), id: \.self) { name in
                        Button {
                            vendor = option.id
                            model = name
                            session.thinking = false
                        } label: {
                            if model == name && vendor == option.id { Label(name, systemImage: "checkmark") }
                            else { Text(name) }
                        }
                    }
                }
            }
            Divider()
            Button("模型设置") { settings = true }
        } label: {
            HStack(spacing: 4) {
                Text(model).lineLimit(1).font(.caption)
                Image(systemName: "chevron.down").font(.caption2)
            }
        }.menuStyle(.borderlessButton).menuIndicator(.hidden)
    }

    private func send() {
        session.send(project: project, current: current, library: library, provider: provider, model: model,
                     focus: current.flatMap { desk.readingFocus[$0.uid]?.read() } ?? .init())
    }
}

private struct Transcript: View {
    @ObservedObject var thread: Entry
    @Binding var saved: UUID?
    let project: Entry
    @EnvironmentObject private var library: Library

    var body: some View {
        ForEach(thread.messages) { item in
            if item.role == "user" {
                VStack(alignment: .trailing, spacing: 6) {
                    if let document = item.document { Text(document).font(.caption2).foregroundStyle(.secondary) }
                    if let quote = item.quote { Text(quote).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
                    Text(verbatim: item.content).textSelection(.enabled)
                }
                .padding(12).background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 15))
                .padding(.leading, 24).frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    RenderedReply(text: item.content)
                    HStack(spacing: 16) {
                        Text(item.model ?? "").font(.caption).lineLimit(1)
                        Spacer()
                        Button {
                            #if os(macOS)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(item.content, forType: .string)
                            #else
                            UIPasteboard.general.string = item.content
                            #endif
                        } label: { Image(systemName: "doc.on.doc") }.accessibilityLabel("复制").help("复制")
                        Button {
                            library.create(.markdown, thread.title, in: project, text: item.content)
                            saved = item.id
                        } label: { Image(systemName: saved == item.id ? "checkmark" : "doc.badge.plus") }
                        .accessibilityLabel("存为 Markdown").help("存为 Markdown")
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
        }
    }
}
