import SwiftUI
import Combine
import CoreData

@MainActor
final class ChatSession: ObservableObject {
    @Published var selected: UUID?
    @Published var draft = ""
    @Published var reference: Reference?
    @Published var scope: ReadingScope = .automatic
    @Published var documents = Set<UUID>()
    @Published private(set) var progress = ""
    @Published var thinking = false
    @Published private(set) var streamingMessages: [Message]?
    var running: Bool { streamingMessages != nil }
    @Published var problem: String?
    private var task: Task<Void, Never>?

    func switchTo(_ thread: Entry?) {
        guard !running else { return }
        selected = thread?.uid
        reference = nil
        documents = []
        scope = .automatic
        draft = ""
        problem = nil
    }

    func stop() { task?.cancel() }

    func send(project: Entry, current: Entry?, library: Library, provider: Provider, model: String,
              focus: ReadingFocus = .init()) {
        let question = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !running, !question.isEmpty else { return }
        let key: String
        do { key = try KeyStore.read(provider, cloud: library.cloud) }
        catch { problem = error.localizedDescription; return }
        guard !key.isEmpty else { problem = "请配置 \(provider.rawValue) 的 API Key"; return }
        let client = Completion(provider: provider, key: key)
        let workspace: AgentWorkspace
        do {
            workspace = try AgentWorkspace(project: project, library: library, current: current, scope: scope,
                                           selected: documents, question: question, selection: reference, focus: focus)
        } catch { problem = error.localizedDescription; return }
        let original = workspace.selection
        if let original, original.text.isEmpty, !provider.supportsImages(model), provider.visionModel == nil {
            problem = "未识别到文字，请切换到支持图片的模型"
            return
        }
        let primary = library.find(workspace.targets.first)
        let thread = library.find(selected) ?? library.create(.chat, String(question.prefix(16)), in: project)
        let id = thread.uid
        selected = id
        let initialName = thread.title
        let quote = original.map { $0.text.isEmpty ? "框选图片" : $0.text }
        var messages = thread.messages
        let first = messages.isEmpty
        messages.append(Message(role: "user", content: question, quote: quote, document: primary?.title,
                                documentID: primary?.uid, scope: workspace.scope, sources: workspace.targets))
        thread.messages = messages
        library.objectWillChange.send()
        library.flush()
        let reasoning = thinking && provider.supportsThinking(model)
        let generation = library.generation
        draft = ""
        reference = nil
        problem = nil
        // 流式预览和保存后的回复共用同一个 ID，让对话列表保留已排版的视图。
        var reply = Message(role: "assistant", content: "", model: model, scope: workspace.scope)
        progress = first ? "生成对话标题" : "准备回答"
        streamingMessages = messages + [reply]
        task = Task {
            defer {
                streamingMessages = nil
                task = nil
                progress = ""
            }
            do {
                if first, let title = try? await client.title(question: question),
                   library.generation == generation, let chat = library.find(id), chat.title == initialName {
                    library.rename(chat, to: title)
                }
                try Task.checkCancellation()
                let agent = LiteratureAgent(workspace: workspace, client: client, model: model, thinking: reasoning) {
                    self.progress = $0
                }
                var nextRefresh = ContinuousClock.now
                let result = try await agent.run(messages) {
                    reply.content += $0
                    // 合并逐字回调，避免每个字都触发 Markdown 和公式的完整排版。
                    let now = ContinuousClock.now
                    if now >= nextRefresh {
                        self.streamingMessages = messages + [reply]
                        nextRefresh = now + .milliseconds(80)
                    }
                }
                try Task.checkCancellation()
                guard library.generation == generation, let chat = library.find(id), library.visible(chat) else { return }
                reply.metrics = result.metrics
                reply.sources = Array(Set(result.citations.map(\.documentID) + workspace.targets))
                reply.research = workspace.research
                reply.studies = result.studies
                reply.citations = result.studies != nil ? result.citations : result.citations.filter { reply.content.contains("[\($0.id)]") }
                if let output = result.translation {
                    _ = try workspace.load(output.mapping.original)
                    guard let source = library.find(output.mapping.original),
                          let parent = library.find(source.parent), library.visible(parent) else {
                        throw AssistantError("原文已被移除，无法保存翻译件")
                    }
                    let data = try JSONEncoder().encode(output.mapping)
                    let translated = library.create(.markdown, output.title, in: parent, text: output.body, data: data)
                    reply.content = "已生成《\(translated.title)》Markdown 译文，共 \(output.mapping.segments.count) 个原文块。"
                    if !output.warnings.isEmpty { reply.content += "\n\n" + output.warnings.joined(separator: "\n") }
                    reply.artifactID = translated.uid
                    let snapshot = ReadingSource(translated)
                    Task(priority: .utility) { await DocumentSearch.shared.prepare(snapshot) }
                }
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
                if !reply.content.isEmpty {
                    reply.content += Task.isCancelled ? "\n\n_已停止生成。_" : "\n\n_连接中断，回复不完整。_"
                }
            }
            guard library.generation == generation, let chat = library.find(id), library.visible(chat) else { return }
            if !reply.content.isEmpty {
                messages.append(reply)
                chat.messages = messages
                library.objectWillChange.send()
                library.flush()
            } else {
                // Keep the unsent turn editable and avoid duplicating it on retry.
                chat.messages = Array(messages.dropLast())
                if draft.isEmpty { draft = question; reference = original }
                library.flush()
            }
        }
    }
}
