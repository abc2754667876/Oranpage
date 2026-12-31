import Foundation

@MainActor
func researchChecks(db: Library, directory: URL) async throws {
    let store = directory.appendingPathComponent("Direction.sqlite")
    let savedID: UUID
    do {
        let first = Library(url: store, sync: false)
        let project = first.create(.project, "长期记忆")
        savedID = project.uid
        first.saveDirection("跨会话研究主题", project: project)
    }
    let restored = Library(url: store, sync: false)
    precondition(restored.find(savedID)?.content == "跨会话研究主题")
    precondition(restored.create(.project, "独立项目").content.isEmpty)
    let root = db.create(.project, "科研")
    let search = DocumentSearch(directory: directory.appendingPathComponent("Research"))
    let a = db.create(.markdown, "Experiment A", in: root, text: """
        # Results
        Alpha uses regression. Evaluation uses Dataset-A and accuracy. Accuracy is 87%.
        # Discussion
        Alpha has a small sample.
        """)
    let b = db.create(.markdown, "Experiment B", in: root, text: """
        # Results
        Beta uses regression. Evaluation uses Dataset-B and precision. Precision is 68%.
        # Discussion
        Beta has a small sample.
        """)
    let note = db.create(.markdown, "笔记", in: root, text: "[[Experiment A]]")
    let map = TranslationMap(original: a.uid, revision: ReadingSource(a).revision,
        segments: [.init(block: 1, page: 0, section: "Results", start: 0, length: 7)])
    let translation = db.create(.markdown, "Alpha.zh", in: root, text: "准确率为87%", data: try JSONEncoder().encode(map))
    db.saveDirection("关注实验可复现性", project: root)
    let closure: (String, ReadingScope) throws -> AgentWorkspace = { question, scope in
        try AgentWorkspace(project: root, library: db, current: a, scope: scope,
                           selected: [a.uid, b.uid], question: question, selection: nil, focus: .init())
    }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ResearchAPI.self]
    func run(_ question: String, _ scope: ReadingScope = .automatic, prior: [Message] = []) async throws -> (AgentResult, String) {
        let client = Completion(provider: .openAI, key: "offline", session: URLSession(configuration: config))
        let agent = LiteratureAgent(workspace: try closure(question, scope), search: search, client: client,
                                    model: "gpt-4.1-mini", thinking: false)
        var content = ""
        let result = try await agent.run(prior + [Message(role: "user", content: question)]) { content += $0 }
        return (result, content)
    }

    let standard = try closure("方法", .automatic)
    precondition(standard.related(to: a.uid).contains { $0.id == note.uid })
    let privateSpace = try closure("文献综述", .general)
    precondition(privateSpace.direction.isEmpty && privateSpace.research == nil && privateSpace.cards.isEmpty)
    for task in ResearchTask.allCases {
        precondition(ResearchTask.detect(ReadingQuery(task.prompt + "。关注 研究空白与翻译方法")) == task)
        let workspace = try closure(task.prompt, .automatic)
        precondition(workspace.research == task, task.rawValue)
        precondition(workspace.direction == "关注实验可复现性")
        precondition(Set(workspace.targets) == [a.uid, b.uid], "笔记与译本不应算作独立研究")
        let (result, output) = try await run(task.prompt)
        let studies = result.studies!
        precondition(studies.count == 2 && studies.allSatisfy { !$0.fallback && !$0.missing.isEmpty })
        precondition(result.citations.allSatisfy { item in
            let original = item.documentID == a.uid ? a : b
            return original.content.contains(item.snippet)
        })
        precondition(!output.contains("999%") && output.contains("综合研究"))
        precondition(task.citationWarning("比较[1][999]", reports: studies) != nil)
        precondition(task.citationWarning("综合研究[1]", reports: studies) != nil)
        if task == .experiments {
            precondition(output.contains("禁止定量比较"))
            precondition(result.citations.contains { $0.snippet == "Accuracy is 87%." })
            precondition(result.citations.contains { $0.snippet == "Precision is 68%." })
            let (cached, _) = try await run(task.prompt)
            precondition(cached.metrics.workflowRequests == 1) // Cross-check only, both per-paper records came from cache.
            precondition(studies[0].links?.first?.kind == "证据不足")
        }
        if task == .conflicts {
            precondition(output.contains("禁止判定为直接冲突"))
            precondition(studies[0].links?.count == 1 && studies[0].links?.first?.kind == "证据不足")
        }
        if task == .methods { precondition(studies[0].links?.first?.kind == "共享机制") }
        if task == .review {
            let reply = Message(role: "assistant", content: output, citations: result.citations, research: task, studies: studies)
            let persisted = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(reply))
            precondition(persisted == reply)
            let saved = db.saveNote(reply, title: "综述笔记", project: root)
            precondition(saved.content.contains("原文位置") && saved.content.contains("证据核对"))
            let links = try closure("查找笔记", .automatic)
            for id in [a.uid, b.uid] { precondition(links.related(to: id).contains { $0.id == saved.uid }) }
        }
    }

    let (limited, abstain) = try await run(ResearchTask.conflicts.prompt, .document)
    precondition(limited.studies?.count == 1 && abstain.contains("至少两份"))
    let long = db.create(.markdown, "Long study", in: root, text:
        "# Results\nAlpha uses regression.\n" + String(repeating: "Follow-up data is limited. ", count: 1400))
    let (supplemented, _) = try await run("撰写文献综述 @Long study")
    precondition(supplemented.metrics.workflowRequests == 2)
    precondition(supplemented.studies?.first?.references["局限"] != nil)
    precondition(supplemented.citations.allSatisfy { $0.documentID == long.uid })
    let (repeated, _) = try await run("撰写文献综述 @Long study")
    precondition(repeated.metrics.workflowRequests == 0 && repeated.studies == supplemented.studies)
    let primary = try await search.index(ReadingSource(a), focus: .init(), restricted: false)
    let translated = try await search.index(ReadingSource(translation), focus: .init(), restricted: false)
    let forward = try await search.counterpart(from: primary, block: 1, to: translated)
    let reverse = try await search.counterpart(from: translated, block: 1, to: primary)
    precondition(forward?.text == translation.content && reverse?.text.contains("87%") == true)
    let (mapped, _) = try await run("查找对应译文")
    precondition(mapped.citations.first?.documentID == translation.uid)
    do { _ = try await run("查找对应译文", .document); preconditionFailure("不得越界读取译文") }
    catch is AssistantError {}

    let section = try await search.read(.init(operation: .get_document_info, section_id: 1), index: primary, vision: false)
    precondition(section.note.contains("87%") && !section.note.contains("small sample"))
    precondition(primary.summary.contains("small sample") && primary.summary.contains("87%"), primary.summary)
    let (budget, _) = try await run("验证预算缺口", .document)
    precondition(budget.metrics.additionalTokens == 1500 && budget.metrics.rounds == 2)
    var check = EvidenceCheck()
    check.update([.init(name: "混合编号", document_id: a.uid, evidence_ids: [1, 999])], records: budget.citations)
    precondition(check.missing.count == 1)
    check.update([.init(name: "错误来源", document_id: b.uid, evidence_ids: [1])], records: budget.citations)
    precondition(check.missing.count == 1)
    check.update([.init(name: "已定位", document_id: a.uid, evidence_ids: [1])], records: budget.citations)
    precondition(check.missing.isEmpty)
    let answer = Message(role: "assistant", content: "第一项[1]", scope: .document, sources: [a.uid], citations: budget.citations)
    let prior = [Message(role: "user", content: "Alpha", documentID: a.uid, scope: .document, sources: [a.uid]), answer]
    let (follow, _) = try await run("那它呢？", .document, prior: prior)
    precondition((follow.metrics.reusedBlocks ?? 0) > 0)
    let history = standard.history((0..<10).flatMap { _ in prior } + [Message(role: "user", content: "为什么")])
    precondition(history.count <= 11 && history.first?.content.contains("更早的问题摘要") == true)

    let code = db.create(.markdown, "算法", in: root, text: "# Model\nAlgorithm 3\nInput X\nReturn X\n$$x=1$$")
    let idx = try await search.index(ReadingSource(code), focus: .init(), restricted: false)
    let pseudo = try await search.read(.init(operation: .search_algorithms, query: "算法3"), index: idx, vision: false)
    precondition(pseudo.evidence.first?.text.contains("Return X") == true)
    note.content = "无链接"
    db.linkNote(note)
    let removed = try closure("查找笔记", .automatic)
    precondition(!removed.related(to: a.uid).contains { $0.id == note.uid })
    db.saveDirection("", project: root)
    let cleared = try closure("文献综述", .automatic)
    precondition(cleared.direction.isEmpty)
    print("六类科研流程、逐字证据校验、实验可比性与冲突约束、记忆隔离、自动笔记、摘要、预算补查、追问与双向译文通过")
}

@MainActor
func visionChecks(db: Library, project: Entry, document: Entry, search: DocumentSearch) async throws {
    let question = "解释图 5"
    let space = try AgentWorkspace(project: project, library: db, current: document, scope: .document,
                                   selected: [], question: question, selection: nil, focus: .init())
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ResearchAPI.self]
    for attempt in 0..<2 {
        let client = Completion(provider: .qwen, key: "offline", session: URLSession(configuration: config))
        let agent = LiteratureAgent(workspace: space, search: search, client: client, model: "qwen-plus",
                                    thinking: false, visionModel: "vision-test")
        let result = try await agent.run([Message(role: "user", content: question)]) { _ in }
        let calls = result.metrics.usage?.filter { $0.model == "vision-test" }.count
        precondition(calls == 1 - attempt)
        precondition(result.citations.contains { $0.page == 302 && $0.snippet == "附图（整页）" })
    }
    print("图注定位、独立视觉模型、跨轮图像转写缓存通过")
}

private final class ResearchAPI: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let input = request.httpBodyStream ?? InputStream(data: request.httpBody!)
        input.open()
        defer { input.close() }
        let body = try! JSONSerialization.jsonObject(with: input) as! [String: Any]
        let rows = body["messages"] as! [[String: Any]]
        let system = rows[0]["content"] as! String
        let text = rows.last!["content"] as? String ?? ""
        let stream = body["stream"] as? Bool == true
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": stream ? "text/event-stream" : "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        var output: Data
        if stream {
            if text == "解释图 5" { precondition(system.contains("模拟波长光谱")) }
            if system.contains("科研任务") {
                precondition(system.contains("关注实验可复现性") && !system.contains("999%"))
            }
            output = Data("data: {\"choices\":[{\"delta\":{\"content\":\"综合研究[1][2]\"}}]}\n\ndata: [DONE]\n\n".utf8)
        } else {
            var message: [String: Any] = [:]
            if body["model"] as? String == "vision-test" {
                let parts = rows.last!["content"] as! [[String: Any]]
                let image = parts.last!["image_url"] as! [String: String]
                precondition(image["url"]!.hasPrefix("data:image/jpeg;base64,"))
                message["content"] = "模拟波长光谱"
            } else if body["tools"] != nil {
                let requestMore = text.contains("验证预算缺口") && !text.contains("search_content 新增")
                let args = requestMore ?
                    #"{"operation":"finish","extra_tokens":999999,"requirements":[{"name":"指标","evidence_ids":[999],"query":"accuracy"}]}"# :
                    #"{"operation":"finish","requirements":[{"name":"指标","evidence_ids":[1]}]}"#
                message["tool_calls"] = [["function": ["name":"read_literature", "arguments":args]]]
            } else if system.contains("交叉核查两篇") {
                let ids = text.matches(of: #/主证据 (\d+)｜/#).compactMap { Int($0.1) }
                precondition(ids.count == 2)
                let kind = system.contains("观点冲突检测") ? "直接冲突" : (system.contains("共享机制") ? "共享机制" : "同条件可比")
                let links = [
                    StudyLink(left: ids[0], right: ids[1], kind: kind),
                    StudyLink(left: ids[1], right: ids[0], kind: kind),
                    StudyLink(left: ids[0], right: 999, kind: kind)
                ]
                message["content"] = String(decoding: try! JSONEncoder().encode(["links":links]), as: UTF8.self)
            } else {
                precondition(system.contains("单篇论文提取"))
                let alpha = text.contains("Alpha uses")
                let quote = alpha ? "Alpha uses regression." : "Beta uses regression."
                let value = alpha ? "Accuracy is 87%." : "Precision is 68%."
                var facts: [[String: Any]] = [
                    ["field":"problem","block":1,"quote":quote],
                    ["field":"method","block":1,"quote":quote],
                    ["field":"result","block":1,"quote":value],
                    ["field":"claim","block":1,"quote":value],
                    ["field":"setting","block":1,"quote":"999%"],
                    ["field":"metric","block":9999,"quote":value]
                ]
                if text.contains("@Long study") && !system.contains("method =") {
                    let ids = text.matches(of: #/<<<(\d+)>>>/#).compactMap { Int($0.1) }
                    precondition(!ids.contains(1))
                    facts.append(["field":"limit","block":ids.first!,"quote":"Follow-up data is limited."])
                }
                let data = try! JSONSerialization.data(withJSONObject: ["facts":facts])
                message["content"] = String(decoding: data, as: UTF8.self)
            }
            output = try! JSONSerialization.data(withJSONObject: ["choices":[["message":message]]])
        }
        client?.urlProtocol(self, didLoad: output)
        client?.urlProtocolDidFinishLoading(self)
    }
}
