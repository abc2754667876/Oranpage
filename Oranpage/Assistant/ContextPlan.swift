import Foundation

/// Local estimate shared by retrieval and section rendering. Three ASCII bytes
/// or one typical CJK character cost about one token. Also cap character count.
struct TextBudget {
    var characters: Int
    var units: Int

    init(_ characters: Int, tokens: Int? = nil) {
        self.characters = characters
        units = (tokens ?? characters * 2) * 3
    }

    static func tokens(_ text: String) -> Int { (text.utf8.count + 2) / 3 }

    func share(_ count: Int) -> Self {
        var part = self
        part.characters /= count
        part.units /= count
        return part
    }

    mutating func consume(_ text: String) {
        characters -= text.count
        units -= text.utf8.count
    }

    func fits(_ text: String) -> Bool {
        text.utf8.count <= units && text.count <= characters
    }

    func excerpt(_ text: String) -> String {
        if fits(text) { return text }
        guard characters > 1, units > 3 else { return "" }
        var bytes = units - 3
        let prefix = text.prefix(characters - 1).prefix { character in
            bytes -= character.utf8.count
            return bytes >= 0
        }
        return prefix.isEmpty ? "" : String(prefix) + "…"
    }
}

struct ContextPlan {
    let limit: Int
    let tokens: Int
    let sectionLimit: Int?

    init(query: ReadingQuery, hasQuote: Bool, available: Int) {
        let complex = query.comparison || query.overview || query.pages.count > 1 || query.references.count > 1
        if hasQuote && query.translation {
            limit = 1800
        } else if query.locationOnly {
            limit = 4200
        } else if hasQuote || query.local {
            limit = 9000
        } else {
            limit = complex ? 48_000 : 24_000
        }
        let desired = complex || query.fullSection ? 16_000 : (query.local || hasQuote ? 3000 : 8000)
        tokens = min(desired, available)
        sectionLimit = hasQuote ? nil : 24_000
    }

    // Application budgets, not claims about a provider's context window.
    // Leave space for instructions, output, reasoning and image input.
    static func available(provider: Provider, model: String, history: [Message],
                          thinking: Bool, image: Bool, extra: Bool) -> Int {
        let window = provider.models.contains(model) ? 32_768 : 8192
        let messages = Completion.recentMessages(history)
        let used = messages.reduce(0) { $0 + TextBudget.tokens($1["content"] ?? "") + 8 }
        let reserved = 512 + window / 4 + (thinking ? window / 8 : 0) + (image ? 1600 : 0)
        return max(0, window - reserved - used - (extra ? 2000 : 0))
    }
}
