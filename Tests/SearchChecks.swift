import AppKit
import CoreText
import PDFKit
import Vision

private func makePaper() -> Data {
    let output = NSMutableData()
    var bounds = CGRect(x: 0, y: 0, width: 600, height: 800)
    let pdf = CGContext(consumer: CGDataConsumer(data: output)!, mediaBox: &bounds, nil)!
    for page in 1...330 {
        pdf.beginPDFPage(nil)
        let samples = [1: "See Figure 5 in the appendix", 303: "Figure 5. Wavelength spectrum",
                       304: "Table 7. Detailed measurements", 305: "x + y = z    (23)",
                       315: "Ablation study shows a large gain", 320: "3.2 Detailed analysis"]
        let string = samples[page] ?? "Ordinary material number \(page)"
        let line = NSAttributedString(string: string, attributes: [.font: NSFont.systemFont(ofSize: 16)])
        for row in 0..<((181...192).contains(page) ? 32 : 1) {
            pdf.textPosition = CGPoint(x: 25, y: 760 - CGFloat(row) * 22)
            CTLineDraw(CTLineCreateWithAttributedString(line), pdf)
        }
        pdf.endPDFPage()
    }
    pdf.closePDF()
    return output as Data
}

private func makeScan() -> Data {
    let output = NSMutableData()
    var bounds = CGRect(x: 0, y: 0, width: 600, height: 800)
    let pdf = CGContext(consumer: CGDataConsumer(data: output)!, mediaBox: &bounds, nil)!
    for name in ["Sunshine", "Moonlight", "Rainbow", "Telescope"] {
        let bitmap = CGContext(data: nil, width: 600, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
        bitmap.fill(bounds)
        bitmap.setFillColor(CGColor(gray: 0, alpha: 1))
        bitmap.textPosition = CGPoint(x: 60, y: 400)
        let line = NSAttributedString(string: name, attributes: [.font: NSFont.systemFont(ofSize: 64)])
        CTLineDraw(CTLineCreateWithAttributedString(line), bitmap)
        pdf.beginPDFPage(nil)
        pdf.draw(bitmap.makeImage()!, in: bounds)
        pdf.endPDFPage()
    }
    pdf.closePDF()
    return output as Data
}

@MainActor
func searchChecks(db: Library, directory: URL) async throws {
    let root = directory.appendingPathComponent("Search")
    let search = DocumentSearch(directory: root, recognitionLevel: .fast)
    let project = db.create(.project, "检索验证")
    let pdf = db.create(.pdf, "论文", in: project, data: makePaper())
    pdf.page = 110
    let paper = ReadingSource(pdf)
    await search.prepare(paper)
    let indexedPaper = try await search.index(paper, focus: .init(), restricted: false)
    let caption = try await search.read(.init(operation: .search_figures, query: "图 5"), index: indexedPaper, vision: false)
    precondition(caption.evidence.first?.citation(1).page == 302)
    let picture = try await search.read(.init(operation: .view_figure, page: 303), index: indexedPaper, vision: true)
    guard let data = picture.evidence.first?.image, let bitmap = NSImage(data: data)?.bitmap else {
        preconditionFailure("未返回可解码的图像")
    }
    var pixels = [UInt8](repeating: 255, count: 600 * 800)
    pixels.withUnsafeMutableBytes { bytes in
        let render = CGContext(data: bytes.baseAddress, width: 600, height: 800, bitsPerComponent: 8, bytesPerRow: 600,
                               space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        render.draw(bitmap, in: CGRect(x: 0, y: 0, width: 600, height: 800))
    }
    precondition(pixels.contains { $0 < 100 } && pixels.contains { $0 > 240 }, "图页不能为空白")
    let denied = try await search.read(.init(operation: .view_figure, page: 303), index: indexedPaper, vision: false)
    precondition(denied.evidence.isEmpty)
    try await visionChecks(db: db, project: project, document: pdf, search: search)
    let cases = [
        ("这里是怎么回事", "【阅读位置】第 111 页"),
        ("第 325 页讲的是什么", "number 325"),
        ("介绍第 312–314 页", "number 314"),
        ("Page 327", "number 327"),
        ("解释图 5", "【指定位置】第 303 页"),
        ("解释Figure 5", "Wavelength spectrum"),
        ("参照P325", "number 325"),
        ("第312页至第314页", "【指定位置】第 313 页"),
        ("表7", "Detailed measurements"),
        ("公式（23）", "x + y = z"),
        ("Section 3.2", "Detailed analysis"),
        ("分析消融实验", "Ablation study"),
        ("第999页", "未找到指定页码")
    ]
    for (question, expected) in cases {
        let result = try await search.excerpts(paper, question: question, limit: 1800)
        precondition(result.contains(expected), "\(question) -> \(result)")
        precondition(result.count <= 1800 + "《论文》\n".count)
    }
    for limit in [1800, 2000, 4200] {
        let range = try await search.excerpts(paper, question: "对比第181–192页", limit: limit)
        precondition(range.count <= limit + "《论文》\n".count)
        for page in 181...192 { precondition(range.contains("【指定位置】第 \(page) 页"), range) }
    }
    let visible = try await search.excerpts(paper, question: "这里", limit: 4200, focus: .init(page: 328))
    precondition(visible.contains("number 329") && visible.contains("number 328") && !visible.contains("第 1 页\n"))
    let request = try Completion(provider: .openAI, key: "test").answerRequest(model: "test", thinking: false,
        history: [Message(role: "user", content: "这里")], context: visible, image: nil)
    let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
    let messages = body["messages"] as! [[String: String]]
    precondition(messages.first?["content"]?.contains("【阅读位置】第 329 页") == true)
    let text = db.create(.markdown, "笔记", in: project,
        text: "开头无关材料\n" + String(repeating: "This is filler material. ", count: 32000) +
            "\n## 第三章 局部收敛性\n含有独特结论的段落。\n" + String(repeating: "another filler line. ", count: 1000) +
            "\n最后可见段落，蓝色光谱。")
    let first = ReadingSource(text)
    let chapter = try await search.excerpts(first, question: "第三章讲了什么", limit: 4200)
    precondition(chapter.contains("独特结论") && chapter.count <= 4200 + "《笔记》\n".count)
    let tail = try await search.excerpts(first, question: "这里", limit: 1800, focus: .init(offset: 1))
    precondition(tail.contains("蓝色光谱"))
    let anchor = try await search.excerpts(first, question: "这里", limit: 1800, focus: .init(text: "最后可见段落，蓝色光谱"))
    precondition(anchor.contains("蓝色光谱"))
    let found = try await DocumentSearch(directory: root, recognitionLevel: .fast).excerpts(first, question: "什么是局部收敛性", limit: 2000)
    precondition(found.contains("局部收敛性"))
    text.content = "## 第三章 观察\n" + String(repeating: "本章讨论一般问题。", count: 1500) +
        "\n光谱测量发现红移。\n" + String(repeating: "普通内容。", count: 220) +
        "\n## 第四章 方法\n" + String(repeating: "光谱测量没有变化。", count: 440)
    text.modified = Date()
    let scoped = try await search.excerpts(ReadingSource(text), question: "第三章的光谱测量", limit: 1800)
    precondition(scoped.contains("红移"))
    text.content = "新版本，仅保留重新编辑的段落"
    text.modified = Date()
    let edited = try await search.excerpts(ReadingSource(text), question: "局部收敛性", limit: 1800)
    precondition(edited.contains("新版本") && !edited.contains("局部收敛性"))
    let study = db.create(.pdf, "长文献", in: project, data: makeLongPaper())
    try await longPaperChecks(search, source: ReadingSource(study))
    let scan = db.create(.pdf, "扫描件", in: project, data: makeScan())
    let scanned = ReadingSource(scan)
    await search.prepare(scanned)
    for _ in 0..<100 {
        let cached = try PassageStore(url: root.appendingPathComponent(scan.uid.uuidString + ".sqlite"))
        if try cached.pages().values.allSatisfy({ !$0.pending }) { break }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    let pending = await search.pendingPages(scan.uid)
    precondition(pending == 0, "导入后应自动完成 OCR")
    let cachedScan = try PassageStore(url: root.appendingPathComponent(scan.uid.uuidString + ".sqlite"))
    let pages = try cachedScan.pages()
    precondition(pages.count == 4 && pages.values.allSatisfy { !$0.pending })
    await search.remove([scan.uid])
    let ocr = try await search.excerpts(scanned, question: "第4页", limit: 1800)
    precondition(ocr.lowercased().contains("telescope"), ocr)
    for _ in 0..<100 {
        if await search.pendingPages(scan.uid) == 0 { break }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    let indexed = try await DocumentSearch(directory: root, recognitionLevel: .fast).excerpts(scanned, question: "Rainbow", limit: 1800)
    precondition(indexed.lowercased().contains("rainbow") && !indexed.contains("仍在识别"), indexed)
    let chapterDoc = db.create(.markdown, "章节检索", in: project)
    try await sectionChecks(search, entry: chapterDoc)
    let lines = (1...110).map { "Observation \($0) shows how model mixing affects the outcome of the experiment." }
    let translation = db.create(.pdf, "跨页翻译", in: project, data: makeDiscussionPaper(lines))
    try await translationChecks(search, source: ReadingSource(translation), expected: lines)
    await search.remove([text.uid, pdf.uid, scan.uid, chapterDoc.uid, translation.uid, study.uid])
    let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
    precondition(files.isEmpty)
    print("全文检索、阅读区域、跨语言关键词、指定页码和编号、上下文预算、OCR、索引更新及清理通过")
}

private func makeDiscussionPaper(_ lines: [String]) -> Data {
    let output = NSMutableData()
    var bounds = CGRect(x: 0, y: 0, width: 600, height: 800)
    let pdf = CGContext(consumer: CGDataConsumer(data: output)!, mediaBox: &bounds, nil)!
    let pages: [[String]] = [
        ["Results", "Earlier material mentions Discussion.", "Discussion"] + Array(lines.prefix(55)),
        Array(lines.suffix(55)) + ["The final sentence.", "Methods", "Unrelated material."]
    ]
    for page in pages {
        pdf.beginPDFPage(nil)
        for (row, text) in page.enumerated() {
            let line = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 10)])
            pdf.textPosition = CGPoint(x: 25, y: 770 - CGFloat(row) * 13)
            CTLineDraw(CTLineCreateWithAttributedString(line), pdf)
        }
        pdf.endPDFPage()
    }
    pdf.closePDF()
    return output as Data
}

private func translationChecks(_ search: DocumentSearch, source: ReadingSource, expected: [String]) async throws {
    let prompts = ["翻译一下这篇文献的讨论部分", "把 Discussion 译成中文", "翻译一下讨论", "把 讨论 译成中文",
                   "Translate the Discussion section into Chinese."]
    for prompt in prompts {
        let context = try await search.mainContext(source, question: prompt, focus: .init(page: 1))
        precondition(context.contains("【章节】Discussion（PDF 第 1–2 页）"), prompt)
        precondition(!context.contains("节选") && !context.contains("Earlier") && !context.contains("Methods"))
        precondition(context.hasSuffix("The final sentence.") && context.count <= 24_000 + "《跨页翻译》\n".count)
        let observations = context.split(separator: "\n").filter { $0.hasPrefix("Observation ") }
        precondition(observations.map(String.init) == expected)
    }
    let local = try await search.mainContext(source, question: "翻译作者讨论的这句话")
    precondition(local.contains("【阅读位置】") && !local.contains("【章节】"))
    let quoted = try await search.mainContext(source, question: prompts[0], hasQuote: true, quote: "model mixing")
    precondition(quoted.count <= 1800 + "《跨页翻译》\n".count)
    let page = try await search.mainContext(source, question: "翻译第 2 页的讨论部分")
    precondition(page.contains("【指定位置】第 2 页") && !page.contains("第 1 页"))
    precondition(page.contains(expected[55]) && page.contains(expected.last!) && page.contains("The final sentence."))
    print("跨页章节翻译、中英文问法、正文顺序及选段和页码预算通过")
}

@MainActor
private func sectionChecks(_ search: DocumentSearch, entry: Entry) async throws {
    let question = "总结一下Methods部分，顺便告诉我这个部分在第几页"
    let body = String(repeating: "The independent experiments used the same settings.\n", count: 90)
    entry.content = """
    ## Discussion
    For details see Methods. Outside the requested section.
    ## Methods
    ### Agent definition
    The system has several agents.
    \(body)
    ### Setup
    Middle evidence from six benchmarks.
    \(body)
    ### Metrics
    Accuracy and cost were recorded.
    ## Data availability
    Irrelevant downstream citation to Methods.
    """
    let source = ReadingSource(entry)
    for prompt in [question, "概括一下方法部分", "Summarize the Methods section"] {
        let context = try await search.mainContext(source, question: prompt)
        precondition(context.count > 9000 && context.count < 24_000)
        precondition(context.contains("several agents") && context.contains("Middle evidence") && context.contains("Accuracy and cost"))
        precondition(!context.contains("Outside") && !context.contains("downstream") && !context.contains("节选"))
    }
    let compact = try await search.mainContext(source, question: "Methods 在第几页")
    precondition(compact.contains("分段节选") && compact.count <= 4200 + "《章节检索》\n".count)
    let quoted = try await search.mainContext(source, question: question, hasQuote: true, quote: "Setup")
    precondition(quoted.count <= 1800 + "《章节检索》\n".count && quoted.contains("分段节选"))
    entry.content = "Methods\nStart evidence.\n" + String(repeating: body, count: 7) +
        "\nEnd evidence.\nData availability\nOutside material."
    entry.modified = Date()
    let long = try await search.mainContext(ReadingSource(entry), question: question)
    precondition(long.contains("分段节选") && long.count <= 24_000 + "《章节检索》\n".count)
    precondition(long.contains("Start evidence") && !long.contains("Outside material"))
    let db = try PassageStore(url: nil)
    try db.insert(page: 11, label: "1168", text: "See Methods.\nMethods\nDefinition\nAgent body",
                  outline: ["methods": 2, "definition": 3])
    try db.insert(page: 12, label: "1169", text: "Setup\nStudy design", outline: ["setup": 3])
    try db.insert(page: 13, label: "1170", text: "Metrics and validation. Evidence", outline: ["metrics and validation": 4])
    try db.insert(page: 14, label: "1171", text: "Last line.\nData availability\nSee Methods for details.")
    let headings = try db.headings()
    let section = SectionExcerpt(headings: headings, pages: try db.pages(), pdf: true)
    let start = SectionHeading.requested(in: headings, query: ReadingQuery(question))!
    let result = try section.render(db, start: start, baseLimit: 4200, sectionLimit: 24_000)!
    precondition(result.contains("PDF 第 12–15 页") && result.contains("标签 1168") && result.contains("标签 1171"))
    precondition(result.contains("Agent body") && result.contains("Study design") && result.contains("Evidence"))
    precondition(result.hasSuffix("Last line.") && !result.contains("See Methods"))
    print("章节边界、正文覆盖、多页标签、节选和章节总结预算通过")
}

private func makeLongPaper() -> Data {
    let output = NSMutableData()
    var bounds = CGRect(x: 0, y: 0, width: 600, height: 800)
    let pdf = CGContext(consumer: CGDataConsumer(data: output)!, mediaBox: &bounds, nil)!
    let headings = [1: "1. Introduction", 6: "2. Related Work", 12: "3. Architecture",
                    16: "3.1 Optimization", 30: "4. Evaluation", 45: "5. Supplement"]
    let evidence = [1: "Opening distraction", 19: "Gradient instability reduced using spectral clipping.",
                    23: "Spectrum calibration A", 32: "Ablation gradient improvement was 13 percent.",
                    38: "Spectrum calibration B", 47: "Preceding derivation",
                    48: "Quartznet uses seven layers.", 49: "Following justification", 50: "Final note"]
    for page in 1...50 {
        pdf.beginPDFPage(nil)
        for row in 0..<32 {
            var text = "Control sample \(page) row \(row) contains only routine information for this study."
            if row == 0, let heading = headings[page] { text = heading }
            if row == 15, let phrase = evidence[page] { text = phrase }
            let line = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12)])
            pdf.textPosition = CGPoint(x: 22, y: 770 - CGFloat(row) * 22)
            CTLineDraw(CTLineCreateWithAttributedString(line), pdf)
        }
        pdf.endPDFPage()
    }
    pdf.closePDF()
    return output as Data
}

private func longPaperChecks(_ search: DocumentSearch, source: ReadingSource) async throws {
    let topic = try await search.mainContext(source, question: "Quartznet 有多少层？", focus: .init(page: 0))
    precondition(topic.contains("第 48 页") && topic.contains("seven layers") && !topic.contains("Opening distraction"))
    precondition(topic.contains("Preceding derivation") && topic.contains("Following justification"))
    precondition(topic.contains("【目录节选】") && topic.contains("3.1 Optimization"))
    precondition(topic.components(separatedBy: "seven layers").count == 2)
    precondition(topic.components(separatedBy: "第 48 页").count == 2)
    let quoted = try await search.mainContext(source, question: "解释这段", focus: .init(page: 47),
                                              hasQuote: true, quote: "Quartznet uses seven layers.")
    precondition(quoted.contains("seven layers") && quoted.count > 1800 && !quoted.contains("Opening distraction"))
    let local = try await search.mainContext(source, question: "这里是什么意思", focus: .init(page: 0))
    precondition(local.contains("Opening distraction") && !local.contains("Quartznet"))
    let results = try await search.mainContext(source, question: "如何解决梯度不稳定，有消融实验吗？")
    precondition(results.contains("spectral clipping") && results.contains("13 percent"))
    for prompt in ["对比第3章和第4章的 spectrum", "Compare Architecture and Evaluation on spectrum"] {
        let both = try await search.mainContext(source, question: prompt)
        precondition(both.contains("calibration A") && both.contains("calibration B"), prompt)
        precondition(!both.contains("seven layers") && !both.contains("Opening distraction"))
    }
    let compare = try await search.mainContext(source, question: "第3章和第4章有什么区别？")
    precondition(compare.contains("Control sample 29 row 31") && compare.contains("Control sample 44 row 31"))
    let summary = try await search.mainContext(source, question: "总结第3章")
    precondition(summary.contains("3.1 Optimization") && summary.contains("分段节选") && !summary.contains("4. Evaluation"))
    let overview = try await search.mainContext(source, question: "总结全文")
    precondition(overview.contains("1. Introduction") && overview.contains("5. Supplement") && overview.contains("第 30 页"))
    let turns = [Message(role: "user", content: "Quartznet 有哪些特征", documentID: source.id),
                 Message(role: "assistant", content: "参见第 1 页"),
                 Message(role: "user", content: "那它有什么特点？", documentID: source.id)]
    let follow = try await search.mainContext(source, question: "那它有什么缺点？", history: turns)
    precondition(follow.contains("seven layers") && !follow.contains("Opening distraction"))
    let unrelated = [Message(role: "user", content: "Quartznet", document: source.title, documentID: UUID())]
    let newTopic = try await search.mainContext(source, question: "那它有什么缺点？", history: unrelated)
    precondition(!newTopic.contains("seven layers"))
    let small = try await search.mainContext(source, question: "Quartznet", available: 500)
    precondition(TextBudget.tokens(small) <= 500 && small.contains("seven layers"))
    let section = try await search.mainContext(source, question: "总结第3章", available: 500)
    precondition(TextBudget.tokens(section) <= 500 && section.contains("分段节选"))
    let noMatch = try await search.mainContext(source, question: "unreportedxyz")
    precondition(noMatch.contains("未检索到匹配片段"))
    var budget = TextBudget(5000, tokens: 400)
    budget.consume("目录")
    let trimmed = budget.excerpt(String(repeating: "光谱测量", count: 500))
    precondition(trimmed.hasSuffix("…") && TextBudget.tokens("目录" + trimmed) <= 400)
    let custom = ContextPlan.available(provider: .openAI, model: "custom", history: turns,
                                         thinking: true, image: true, extra: false)
    let standard = ContextPlan.available(provider: .openAI, model: "gpt-4.1-mini", history: turns,
                                           thinking: false, image: false, extra: false)
    precondition(custom > 0 && custom < standard)
    print("50 页远页问答、跨页扩展、章节对比、目录、追问隔离及动态预算通过")
}
