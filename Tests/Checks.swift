import Foundation
import CoreData
import PDFKit

@main
struct Checks {
    @MainActor static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Checks.sqlite")
        let db = Library(url: url, sync: false)
        precondition(db.ready, db.error ?? "open")
        let project = db.create(.project, "阅读")
        let folder = db.create(.folder, "笔记", in: project)
        let page = db.create(.markdown, "要点", in: folder, text: "# 测试")
        let second = db.create(.markdown, "要点", in: folder, text: "笔记")
        precondition(second.title == "要点 2")
        let ink = db.create(.ink, "批注", in: page, data: Data([1,2,3]))
        ink.page = 4
        let thread = db.create(.chat, "验证", in: project)
        thread.messages = [Message(role: "user", content: "问题"), Message(role: "assistant", content: "回复")]
        page.offset = 0.58
        let desk = Desk()
        desk.open(page, in: db)
        desk.open(second, in: db, split: true)
        precondition(desk.current == second.uid && desk.primary == page.uid && desk.tabs.count == 2)
        desk.close(second.uid, in: db)
        precondition(desk.current == page.uid && desk.secondary == nil)
        let third = db.create(.markdown, "对照", in: folder)
        let fourth = db.create(.markdown, "补充", in: folder)
        let layout = Desk()
        layout.open(project, in: db)
        layout.split()
        precondition(layout.isSplit && layout.primary == project.uid && layout.secondary == nil)
        layout.open(page, in: db)
        precondition(layout.secondaryTabs == [page.uid] && layout.current == page.uid)
        layout.merge()
        layout.split()
        precondition(layout.isSplit && layout.primary == nil && layout.secondary == page.uid)
        layout.focus(.primary)
        layout.open(second, in: db)
        layout.open(third, in: db)
        layout.moveTab(third.uid, to: .primary, before: second.uid)
        precondition(layout.primaryTabs == [third.uid, second.uid] && layout.current == third.uid)
        layout.moveTab(third.uid, to: .secondary, before: page.uid)
        precondition(layout.primary == second.uid && layout.secondaryTabs == [third.uid, page.uid])
        layout.moveTab(third.uid, to: .secondary, before: nil)
        precondition(layout.secondaryTabs == [page.uid, third.uid])
        layout.moveTab(second.uid, to: .secondary, before: nil)
        precondition(layout.primary == nil && layout.secondary == second.uid && layout.isSplit)
        layout.moveTab(second.uid, to: .primary, before: nil)
        precondition(layout.secondary == third.uid && layout.primary == second.uid)
        layout.merge()
        layout.moveTab(second.uid, to: .primary, before: page.uid)
        layout.open(third, in: db)
        precondition(layout.tabs == [second.uid, page.uid, third.uid] && !layout.isSplit)
        layout.split()
        precondition(layout.secondary == third.uid && layout.primary == page.uid)
        layout.moveTab(third.uid, to: .primary, before: second.uid)
        precondition(layout.isSplit && layout.secondary == nil && layout.primaryTabs == [third.uid, second.uid, page.uid])
        layout.merge()
        precondition(!layout.isSplit && layout.current == third.uid)
        desk.open(second, in: db)
        desk.open(third, in: db)
        desk.open(second, in: db, split: true)
        desk.open(fourth, in: db)
        precondition(desk.primaryTabs == [page.uid, third.uid] && desk.secondaryTabs == [second.uid, fourth.uid])
        desk.open(page, in: db)
        precondition(desk.current == page.uid && desk.secondary == fourth.uid)
        desk.open(second, in: db)
        precondition(desk.current == second.uid && desk.primary == page.uid)
        desk.merge()
        precondition(desk.primaryTabs == [page.uid, second.uid, third.uid, fourth.uid])
        precondition(desk.primary == second.uid && desk.secondary == nil && desk.secondaryTabs.isEmpty)
        desk.open(third, in: db, split: true)
        desk.open(fourth, in: db, split: true)
        desk.close(fourth.uid, in: db)
        precondition(desk.secondary == third.uid && desk.primary == second.uid)
        desk.close(second.uid, in: db)
        precondition(desk.primary == page.uid && desk.current == third.uid)
        db.toggleTrash(page)
        desk.clean(db)
        precondition(desk.primary == third.uid && desk.secondary == nil && desk.primaryTabs == [third.uid])
        db.toggleTrash(project)
        precondition(db.trash == [project] && db.recent.isEmpty)
        db.toggleTrash(project)
        precondition(db.trash == [page] && db.visible(second))
        db.toggleTrash(page)
        db.rename(page, to: "摘要")
        let copy = Library(url: url, sync: false)
        precondition(copy.find(ink.uid)?.payload == Data([1,2,3]))
        precondition(copy.find(page.uid)?.offset == 0.58 && copy.find(page.uid)?.title == "摘要")
        precondition(copy.find(thread.uid)?.messages == thread.messages)
        let id = project.uid
        copy.purge(copy.find(id)!)
        precondition(copy.items.isEmpty && copy.find(id) == nil)
        print("文献层级、标签页、批注、阅读位置、对话、回收站通过")

        markdownImageChecks(db: db)
        try await searchChecks(db: db, directory: dir)
        try await agentChecks(db: db, directory: dir)
        try await researchChecks(db: db, directory: dir)

        let token = try Completion.parse(#"data: {"choices":[{"delta":{"content":"你好"}}]}"#)
        let ignored = try Completion.parse(#"data: {"choices":[{"delta":{"reasoning_content":"private"}}]}"#)
        let stop = try Completion.parse("data: [DONE]")
        precondition(token.0 == "你好" && !token.1 && ignored.0.isEmpty && stop.1)
        for vendor in Provider.allCases {
            let api = Completion(provider: vendor, key: "test")
            for model in vendor.models {
                let request = try api.request(model: model, messages: [["role":"user","content":"你好"]], thinking: false, stream: true)
                precondition(request.url?.scheme == "https")
                let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String:Any]
                precondition(body["stream"] as? Bool == true && body["model"] as? String == model)
                if vendor.supportsThinking(model) {
                    switch vendor {
                    case .openAI: precondition(body["reasoning_effort"] as? String == "none")
                    case .qwen: precondition(body["enable_thinking"] as? Bool == false)
                    default: precondition((body["thinking"] as? [String:String])?["type"] == "disabled")
                    }
                }
            }
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineAPI.self]
        let api = Completion(provider: .openAI, key: "test", session: URLSession(configuration: config))
        let generated = try await api.title(question: "标题测试")
        precondition(generated == "文献标题")
        var response = ""
        let messages = [Message(role: "user", content: "解释实验")]
        try await api.answer(model: "gpt-4.1-mini", thinking: false, history: messages, context: "测试文献", image: nil) {
            response += $0
        }
        precondition(response == "测试回复")
        print("标题生成和跨数据包的中文流式响应通过")
        print("六家模型请求、思考参数、SSE 解析通过")
    }
}

final class OfflineAPI: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer test")
        let stream = request.value(forHTTPHeaderField: "Accept") == "text/event-stream"
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": stream ? "text/event-stream" : "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body = stream ? """
        : keep-alive

        data: {"choices":[{"delta":{"role":"assistant"}}]}

        data: {"choices":[{"delta":{"content":"测试"}}]}

        data: {"choices":[{"delta":{"content":"回复"}}]}

        data: [DONE]

        """ : #"{"choices":[{"message":{"content":"文献标题"}}]}"#
        for byte in body.utf8 {
            client?.urlProtocol(self, didLoad: Data([byte]))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}
