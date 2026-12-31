import Foundation

/// The same normalization is used when indexing passages and parsing questions.
struct ReadingQuery {
    let text: String
    var pages: [Int] = []  // One-based PDF viewer numbers.
    let references: [String]
    let terms: [String]
    let overview: Bool
    let translation: Bool
    let fullSection: Bool
    let sectionRequest: Bool
    let local: Bool
    let comparison: Bool
    let locationOnly: Bool
    let followUp: Bool

    init(_ question: String, topic: String = "") {
        let prompt = Self.normalize(question)
        text = topic.isEmpty ? prompt : prompt + "\n" + Self.normalize(topic)
        local = ["这里", "此处", "这句话", "这段", "这一段", "这页", "本页", "当前页", "选中", "选段",
                 "this passage", "this paragraph", "this sentence", "this page"]
            .contains(where: prompt.contains) || prompt.range(of: #"\bhere\b"#, options: .regularExpression) != nil
        comparison = ["对比", "比较", "区别", "异同", "分别", "compare", "difference", "versus"]
            .contains(where: prompt.contains)
        followUp = prompt.range(of: #"^(那|那么|它|他[们]?|该方法|这种|这个|上述|前面|刚才|继续|还有|为什么呢|缺点呢|优点呢|what about|and |why[?]?$)|\b(it|its|they|their|that method)\b|呢[？?]?$"#,
                                options: .regularExpression) != nil
        let numbers = #"(\d{1,7})(?:\s*(?:页\s*)?(?:[-–—~至到]|to)\s*(?:第\s*)?(\d{1,7}))?"#
        let pattern = #"(?:第\s*)?"# + numbers + #"\s*页|(?<![a-z])(?:pages?|pp?)\.?\s*"# + numbers + #"(?!\d)"#
        for match in Self.matches(pattern, text) {
            let pair = match[1].isEmpty ? Array(match.suffix(2)) : [match[1], match[2]]
            guard let first = Int(pair[0]), first > 0 else { continue }
            let last = Int(pair[1]) ?? first
            guard last >= first else { continue }
            // Sample large ranges across their full extent without expanding untrusted numbers.
            let steps = min(last - first, 11)
            for i in 0...steps {
                let page = first + (last - first) * i / max(1, steps)
                if pages.count < 12 && !pages.contains(page) { pages.append(page) }
            }
            if pages.count >= 12 { break }
        }
        references = Self.markers(text).mentions
        let summary = ["总结", "概括", "概述", "梳理", "归纳", "summary", "summarize", "summarise", "overview"]
            .contains(where: prompt.contains)
        translation = prompt.range(of: Self.translationPattern, options: .regularExpression) != nil
        fullSection = summary || translation
        locationOnly = !fullSection && ["第几页", "哪几页", "在哪页", "在哪一页", "which page", "what page"]
            .contains(where: prompt.contains)
        sectionRequest = fullSection || locationOnly || ["讲了什么", "主要内容", "介绍一下"].contains(where: prompt.contains)
        overview = summary || ["全文", "创新点", "主要贡献"].contains(where: prompt.contains)
        var words = Self.tokens(text)
        // Local bilingual query expansion for common paper terminology.
        for (zh, en) in Self.glossary {
            if text.contains(zh) { words += Self.tokens(en) }
            if text.contains(en) { words += Self.tokens(zh) }
        }
        var seen = Set<String>()
        terms = Array(words.filter { $0.count > 1 && !Self.stop.contains($0) && seen.insert($0).inserted }.prefix(64))
    }

    /// Only use recent user turns in the same document to resolve anaphora.
    /// Never treat page numbers from generated answers as user instructions.
    func resolving(_ history: [Message], in source: ReadingSource) -> ReadingQuery {
        guard followUp, !local, pages.isEmpty, references.isEmpty else { return self }
        for message in history.suffix(10).reversed() where message.role == "user" {
            guard message.documentID.map({ $0 == source.id }) ?? (message.document == source.title) else { break }
            let previous = ReadingQuery(message.content)
            if let quote = message.quote, !quote.isEmpty, quote != "框选图片" {
                return ReadingQuery(text, topic: String(quote.prefix(180)))
            }
            if previous.local { break }
            if !previous.followUp || !previous.pages.isEmpty || !previous.references.isEmpty {
                return ReadingQuery(text, topic: String(message.content.prefix(240)))
            }
        }
        return self
    }

    var restrictToTitle: Bool {
        sectionRequest || comparison || ["部分", "章节", "一节", "section", "chapter"].contains(where: text.contains)
    }

    private static let translationPattern =
        #"翻译|译成|译为|翻成|译一下|译出|译文|中译|英译|(?<![a-z])translat(?:e|ing|ion of)(?![a-z])"#

    // A short title can also be a common verb, as in “翻译作者讨论的这句话”.
    func requestsShortTitle(_ title: String) -> Bool {
        let compact = text.filter { !$0.isWhitespace }
        if compact == title { return true }
        if ["部分", "章节", "一节", "这节", "在哪", "在第", "位于", "章", "节"].contains(where: {
            compact.contains(title + $0) || compact.contains($0 + title)
        }) { return true }
        guard translation else { return false }
        let pattern = NSRegularExpression.escapedPattern(for: title) + #"\s*(?:[。！？.!?]*$|"# + Self.translationPattern + ")"
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    private static let glossary = [
        ("消融", "ablation"), ("实验", "experiments"), ("局限", "limitations"), ("不足", "limitations"),
        ("贡献", "contributions"), ("方法", "method"), ("数据集", "dataset"), ("损失函数", "loss function"),
        ("结果", "results"), ("结论", "conclusion"), ("摘要", "abstract"), ("训练", "training"),
        ("复杂度", "complexity"), ("准确率", "accuracy"), ("基线", "baseline"), ("对比", "comparison"),
        ("梯度", "gradient gradients"), ("稳定", "stability stable"), ("不稳定", "instability unstable"),
        ("优化", "optimization"), ("过拟合", "overfitting"), ("开销", "overhead cost"),
        ("缺点", "limitations drawbacks"), ("参数", "parameters"), ("推导", "derivation")
    ]
    private static let stop: Set<String> = ["the", "how", "what", "and", "this", "that", "is", "of", "in", "to",
        "for", "are", "这里", "这个", "这段", "什么", "怎么", "如何", "解释", "一下", "为什么", "文献", "论文", "作者"]

    static func normalize(_ text: String) -> String {
        text.folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    // Split mixed English/CJK runs before FTS5's unicode61 tokenizer sees them.
    static func tokens(_ text: String) -> [String] {
        var result: [String] = []
        var word = ""
        var previous: Character?
        for c in text {
            if c.isASCII && (c.isLetter || c.isNumber) {
                previous = nil
                word.append(c)
            } else {
                if !word.isEmpty { result.append(word); word = "" }
                if c.isLetter {
                    if let previous { result.append(String([previous, c])) }
                    previous = c
                } else { previous = nil }
            }
        }
        if !word.isEmpty { result.append(word) }
        return result
    }

    private static let headingPrefix = try! NSRegularExpression(pattern: #"(?m)^[ \t]*#{0,6}[ \t]*"#)

    private static func matches(_ pattern: String, _ text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (0..<match.numberOfRanges).map { i in
                Range(match.range(at: i), in: text).map { String(text[$0]) } ?? ""
            }
        }
    }

    private static func number(_ value: String) -> String {
        if value.first?.isASCII == true { return value.replacingOccurrences(of: ".", with: "x") }
        let digits = Array("零一二三四五六七八九")
        var result = 0, digit = 0
        for c in value {
            if let n = digits.firstIndex(of: c) { digit = n }
            else { result += max(1, digit) * (c == "百" ? 100 : 10); digit = 0 }
        }
        return String(result + digit)
    }

    /// Prefer a caption, equation or heading over a passing mention elsewhere.
    static func markers(_ text: String) -> (anchors: [String], mentions: [String]) {
        var anchors: [String] = [], mentions: [String] = []
        let lines = headingPrefix.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                           withTemplate: "")
        let id = #"([0-9]+(?:\.[0-9]+)*[a-z]?|[零一二三四五六七八九十百]+)(?![0-9]|\.[0-9])"#
        let types = [
            ("algorithm", #"(?:算法|(?<![a-z])algorithm)\s*"# + id),
            ("fig", #"(?:图|(?<![a-z])fig(?:ure)?\.?)\s*"# + id),
            ("tbl", #"(?:表|(?<![a-z])table)\s*"# + id),
            ("eq", #"(?:公式|式|(?<![a-z])eq(?:uation)?\.?|\\tag)\s*[(\{]?\s*"# + id),
            ("sec", #"第\s*"# + id + #"\s*[章节]"#),
            ("sec", #"(?:(?<![a-z])(?:section|chapter)\s+|§\s*)"# + id)
        ]
        for (key, pattern) in types {
            for match in matches(pattern, text) {
                let label = key + number(match[1])
                if !mentions.contains(label) { mentions.append(label) }
                if lines.hasPrefix(match[0]) || lines.contains("\n" + match[0]) || match[0].hasPrefix("\\tag") {
                    anchors.append(label)
                }
            }
        }
        for match in matches(#"(?m)^"# + id + #"[.、]?[ \t]+\S"#, lines) {
            anchors.append("sec" + number(match[1]))
        }
        for match in matches(#"(?m)\(\s*"# + id + #"\s*\)[ \t]*$"#, text) {
            anchors.append("eq" + number(match[1]))
        }
        if anchors.contains(where: { $0.hasPrefix("sec") }) && (text.contains("....") || text.contains("……")) {
            anchors.removeAll { $0.hasPrefix("sec") }
        }
        return (anchors, mentions)
    }
}
