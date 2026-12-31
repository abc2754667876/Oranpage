import Foundation

@MainActor
func agentChecks(db: Library, directory: URL) async throws {
    let search = DocumentSearch(directory: directory.appendingPathComponent("Agent"))
    let project = db.create(.project, "文献智能体")
    let other = db.create(.project, "隔离项目")
    let paper = db.create(.markdown, "AFlow", in: project, text: """
        # Introduction
        Opening facts
        # Methods
        Spectral clipping reduces error.
        ## Model
        Figure 2. Example
        $$x=3$$
        # Results
        FINAL_MEASURE 45%
        """)
    let second = db.create(.markdown, "LAS", in: project, text: "# Methods\nAlternate optimization.\n# Conclusion\nOther facts.")
    let hidden = db.create(.markdown, "Hidden", in: other, text: "OUT_OF_SCOPE")
    let trashed = db.create(.text, "Deleted", in: project, text: "DELETED")
    db.toggleTrash(trashed)
    func workspace(_ question: String, _ scope: ReadingScope = .automatic, selected: Set<UUID> = [],
                   selection: Reference? = nil, focus: ReadingFocus = .init()) throws -> AgentWorkspace {
        try AgentWorkspace(project: project, library: db, current: paper, scope: scope, selected: selected,
                           question: question, selection: selection, focus: focus)
    }
    let auto = try workspace("比较 @AFlow.pdf 和 @LAS.md 的方法")
    precondition(Set(auto.targets) == [paper.uid, second.uid] && auto.cards.count == 2)
    for id in [hidden.uid, trashed.uid] {
        do { _ = try auto.load(id); preconditionFailure("工具不得越过项目或回收站") } catch {}
    }
    do { _ = try workspace("@LAS", .document); preconditionFailure("范围限制优先于 @") } catch {}
    do { _ = try workspace("@不存在"); preconditionFailure("未知 @ 不应扩大检索范围") } catch {}
    let general = try workspace("你好", .general, selection: .init(text: "秘密", documentID: paper.uid))
    let prior = Message(role: "assistant", content: "秘密", scope: .automatic, sources: [paper.uid])
    let history = general.history([prior, Message(role: "user", content: "你好", quote: "秘密")])
    precondition(general.cards.isEmpty && general.selection == nil && history.count == 1 && history[0].quote == nil)
    let source = try auto.load(paper.uid)
    let restricted = try await search.index(source, focus: .init(text: "Spectral clipping reduces error."), restricted: true)
    precondition(restricted.current?.title == "Methods" && restricted.outline().contains("Model"))
    precondition(!restricted.info.contains("FINAL_MEASURE") && !restricted.info.contains("Opening"))
    let parentOnly = try await search.read(.init(operation: .read_section, section_id: restricted.current!.key,
                                                 include_subsections: false), index: restricted, vision: false)
    precondition(parentOnly.evidence.count == 1 && !parentOnly.evidence[0].text.contains("Figure"))
    let result = try await search.read(.init(operation: .read_section, section_id: restricted.current!.key),
                                       index: restricted, vision: false)
    let local = result.evidence.map(\.text).joined()
    precondition(local.contains("clipping") && local.contains("Figure") && !local.contains("FINAL_MEASURE"))
    for call in [ReadingCall(operation: .read_neighbors, block_id: 1), .init(operation: .read_blocks, block_id: Int.max),
                 .init(operation: .read_pages, page: Int.min), .init(operation: .view_page, page: 1),
                 .init(operation: .search_keyword, query: "FINAL_MEASURE")] {
        let invalid = try await search.read(call, index: restricted, vision: true)
        precondition(invalid.evidence.isEmpty)
    }
    for operation in [ReadingCall.Operation.search_figures, .search_equations] {
        let elements = try await search.read(.init(operation: operation), index: restricted, vision: false)
        precondition(elements.evidence.count == 1)
    }
    let fenced = try PassageStore(url: nil)
    let code = String(repeating: "a", count: 1370) + "\n" + String(repeating: "\u{60}", count: 3)
        + "python\n# Not a heading\n" + String(repeating: "b", count: 400)
        + "\n" + String(repeating: "\u{60}", count: 3) + "\n# Actual"
    try fenced.insert(page: 0, label: "", text: code)
    let headings = try fenced.headings()
    precondition(headings.map(\.title) == ["Actual"])
    let block = try fenced.body(1)
    precondition(block.contains(String(repeating: "b", count: 400)))
    var pool = EvidencePool(tokens: 150)
    pool.add(result.evidence + result.evidence, limit: 140)
    precondition(pool.remaining >= 10 && Set(pool.records.map(\.block)).count == pool.records.count)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AgentAPI.self]
    let api = Completion(provider: .openAI, key: "mock", session: URLSession(configuration: config))
    func run(_ question: String, _ space: AgentWorkspace) async throws -> AgentResult {
        let agent = LiteratureAgent(workspace: space, search: search, client: api, model: "gpt-4.1-mini", thinking: false)
        var text = ""
        let result = try await agent.run([Message(role: "user", content: question)]) { text += $0 }
        precondition(text == "证据[1]" || result.translation != nil)
        return result
    }
    let answer = try await run("你好", general)
    precondition(answer.citations.isEmpty && answer.metrics.rounds == 0)
    let comparison = try await run("比较 @AFlow.pdf 和 @LAS.md 的方法", auto)
    precondition(Set(comparison.citations.map(\.documentID)) == [paper.uid, second.uid])
    precondition(comparison.metrics.rounds == 2 && comparison.metrics.calls >= 3)
    let single = try await run("翻译一下引言部分", workspace("翻译一下引言部分"))
    precondition(single.citations.count == 1 && single.citations.first?.section == "Introduction" && single.metrics.rounds == 0)
    let selected = try await run("翻译选段", workspace("翻译选段", selection: .init(text: "clipping", documentID: paper.uid)))
    precondition(selected.citations.first?.snippet == "clipping" && selected.metrics.rounds == 0)
    let fallback = try await run("模拟降级", workspace("模拟降级", .document))
    precondition(fallback.metrics.fallback && !fallback.citations.isEmpty)
    let translation = try await run("翻译一下该文献", workspace("翻译一下该文献"))
    guard let translated = translation.translation else { preconditionFailure("全文翻译没有生成 Markdown") }
    precondition(translated.mapping.original == paper.uid && translated.mapping.segments.count == 4)
    precondition(translated.body.contains("FINAL_MEASURE") && translated.body.contains("Opening facts"))
    let cached = try await run("翻译一下该文献", workspace("翻译一下该文献"))
    precondition(cached.metrics.workflowRequests == 0 && cached.translation?.body == translated.body)
    let entry = db.create(.markdown, translated.title, in: project, text: translated.body,
                          data: try JSONEncoder().encode(translated.mapping))
    let related = try workspace("查找译文")
    precondition(related.related(to: paper.uid).map(\.id) == [entry.uid])
    precondition(DocumentWorkflow.split("<<<2>>>\n漏块", ids: [1,2]) == nil)
    let desk = Desk()
    let citation = single.citations[0]
    desk.reveal(citation, in: db, project: project.uid)
    precondition(desk.current == paper.uid && desk.jump?.citation == citation)
    let message = Message(role: "assistant", content: "证据[1]", citations: [citation], metrics: single.metrics)
    let persisted = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(message))
    precondition(message == persisted)
    let old = try JSONDecoder().decode(Message.self, from: Data(#"{"id":"00000000-0000-0000-0000-000000000001","role":"user","content":"以前"}"#.utf8))
    precondition(old.citations == nil)
    db.setRelation(.supplement, from: paper, to: second)
    let linked = try workspace("查看附件")
    let supplement = linked.related(to: paper.uid).first { $0.id == second.uid }!
    precondition(linked.relationship(from: paper.uid, to: supplement) == "补充材料")
    db.setRelation(nil, from: paper, to: second)
    let unlinked = try workspace("查看附件")
    precondition(!unlinked.related(to: paper.uid).contains { $0.id == second.uid })
    let fromProject = try await run("Alternate", workspace("Alternate", .project))
    precondition(fromProject.citations.contains { $0.documentID == second.uid })
    let long = db.create(.markdown, "LongPaper", in: project, text:
        "# Introduction\n" + String(repeating: "远处的背景材料。", count: 2300) + "\n# Results\nLAST_RESULT")
    let longSpace = try workspace("总结全文", .selected, selected: [long.uid])
    let summary = try await run("总结全文", longSpace)
    precondition(summary.metrics.workflowRequests > 1 && summary.citations.last?.section == "Results")
    let translatedLong = try await run("翻译全文", longSpace)
    precondition(translatedLong.translation?.body.contains("LAST_RESULT") == true)
    precondition(translatedLong.metrics.workflowRequests > 2)
    let targeted = try await run("补查数据", longSpace)
    precondition(targeted.metrics.rounds == 2 && targeted.citations.contains { $0.snippet.contains("LAST_RESULT") })
    let repeated = try await run("重复调用", longSpace)
    precondition(repeated.metrics.rounds == 2)
    let strict = try workspace("只根据原文解释", .automatic)
    precondition(strict.cards.map(\.id) == [paper.uid])
    let job = Task {
        try Task.checkCancellation()
        return try await run("翻译全文", workspace("翻译全文"))
    }
    job.cancel()
    do { _ = try await job.value; preconditionFailure("已停止的翻译不应产生结果") } catch is CancellationError {}
    paper.content += "\nChanged"
    paper.modified = Date()
    do { _ = try auto.load(paper.uid); preconditionFailure("旧版本工具请求应失效") } catch {}
    print("智能体范围隔离、章节树、元素工具、证据预算、函数调用与降级、跨文献问答、翻译映射和缓存通过")
}

private final class AgentAPI: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let input = request.httpBodyStream ?? InputStream(data: request.httpBody!)
        input.open()
        defer { input.close() }
        let body = try! JSONSerialization.jsonObject(with: input) as! [String: Any]
        let rows = body["messages"] as! [[String: String]]
        let system = rows[0]["content"]!, text = rows.last!["content"]!
        let stream = body["stream"] as? Bool == true
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": stream ? "text/event-stream" : "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        var output = ""
        if stream {
            if text == "你好" { precondition(!system.contains("AFlow") && !system.contains("Opening facts")) }
            if text.contains("引言") { precondition(system.contains("Opening facts") && !system.contains("clipping")) }
            output = "data: {\"choices\":[{\"delta\":{\"content\":\"证据[1]\"}}]}\n\ndata: [DONE]\n\n"
        } else {
            var message: [String: Any] = [:]
            if body["tools"] != nil && !text.contains("模拟降级") {
                let args: String
                if text.contains("补查数据") {
                    args = text.contains("search_keyword 新增") ? #"{"operation":"finish"}"# :
                        #"{"operation":"search_keyword","query":"LAST_RESULT","missing":"数据"}"#
                } else if text.contains("重复调用") {
                    args = #"{"operation":"get_document_info"}"#
                } else {
                    let operation = text.contains("get_document_outline 新增") ? "finish" : "get_document_outline"
                    args = "{\"operation\":\"\(operation)\"}"
                }
                message["tool_calls"] = [["function": ["name":"read_literature", "arguments":args]]]
            } else if system.contains("提炼本组") {
                message["content"] = "1\n结论"
            } else if let at = text.range(of: "<<<") {
                message["content"] = String(text[at.lowerBound...])
            } else { message["content"] = "模拟文本" }
            let data = try! JSONSerialization.data(withJSONObject: ["choices":[["message":message]]])
            output = String(decoding: data, as: UTF8.self)
        }
        client?.urlProtocol(self, didLoad: Data(output.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
