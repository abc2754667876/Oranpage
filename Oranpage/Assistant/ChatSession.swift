import SwiftUI
import Combine
import CoreData

@MainActor
final class ChatSession: ObservableObject {
    @Published var selected: UUID?
    @Published var draft = ""
    @Published var reference: Reference?
    @Published var extra: UUID?
    @Published var thinking = false
    @Published private(set) var streamingMessages: [Message]?
    var running: Bool { streamingMessages != nil }
    @Published var problem: String?
    private var task: Task<Void, Never>?

    func switchTo(_ thread: Entry?) {
        guard !running else { return }
        selected = thread?.uid
        reference = nil
        extra = nil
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
        let supportsImage = provider == .openAI || provider == .minimax ||
            model.hasPrefix("kimi-k2.") || model.hasPrefix("qwen3.5") || model == "deepseek-flash"
        let original = reference
        let image = supportsImage ? reference?.image : nil
        if image == nil, let reference, reference.text.isEmpty {
            problem = "未识别到文字，请切换到支持图片的模型"
            return
        }

        let thread = library.find(selected) ?? library.create(.chat, String(question.prefix(16)), in: project)
        let id = thread.uid
        selected = id
        let initialName = thread.title
        let quote = reference.map { $0.text.isEmpty ? "框选图片" : $0.text }
        var messages = thread.messages
        let first = messages.isEmpty
        messages.append(Message(role: "user", content: question, quote: quote, document: current?.title, documentID: current?.uid))
        thread.messages = messages
        library.objectWillChange.send()
        library.flush()
        let main = current.map(ReadingSource.init)
        let other = library.find(extra).flatMap {
            $0.uid != current?.uid && $0.project == project.uid && library.visible($0) ? ReadingSource($0) : nil
        }
        let reasoning = thinking && provider.supportsThinking(model)
        let generation = library.generation
        draft = ""
        reference = nil
        problem = nil
        // 流式预览和保存后的回复共用同一个 ID，让对话列表保留已排版的视图。
        var reply = Message(role: "assistant", content: "", model: model)
        streamingMessages = messages + [reply]
        task = Task {
            defer {
                streamingMessages = nil
                task = nil
            }
            do {
                if first, let title = try? await client.title(question: question),
                   library.generation == generation, let chat = library.find(id), chat.title == initialName {
                    library.rename(chat, to: title)
                }
                try Task.checkCancellation()
                let attachment = await Task.detached(priority: .userInitiated) {
                    image ?? (supportsImage && quote == nil ? main?.preview() : nil)
                }.value
                var parts: [String] = []
                if let main {
                    if main.kind == .image && attachment != nil { parts.append("《\(main.title)》") }
                    else {
                        let fromCurrent = original?.documentID == main.id
                        var location = focus
                        if fromCurrent, let page = original?.page { location.page = page }
                        let available = ContextPlan.available(provider: provider, model: model, history: messages,
                            thinking: reasoning, image: attachment != nil, extra: other != nil)
                        parts.append(try await DocumentSearch.shared.mainContext(main, question: question,
                            focus: location, hasQuote: quote != nil, quote: fromCurrent ? original?.text : nil,
                            history: Array(messages.dropLast().suffix(10)), available: available))
                    }
                }
                if let other {
                    parts.append(try await DocumentSearch.shared.excerpts(other, question: question, limit: 2000))
                }
                let fragments = parts.joined(separator: "\n")
                try Task.checkCancellation()
                guard library.generation == generation, let chat = library.find(id), library.visible(chat) else { return }
                var nextRefresh = ContinuousClock.now
                try await client.answer(model: model, thinking: reasoning, history: messages, context: fragments, image: attachment) {
                    reply.content += $0
                    // 合并逐字回调，避免每个字都触发 Markdown 和公式的完整排版。
                    let now = ContinuousClock.now
                    if now >= nextRefresh {
                        self.streamingMessages = messages + [reply]
                        nextRefresh = now + .milliseconds(80)
                    }
                }
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
            guard library.generation == generation, let chat = library.find(id) else { return }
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
