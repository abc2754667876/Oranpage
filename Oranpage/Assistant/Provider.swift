import Foundation
import Security

enum Provider: String, CaseIterable, Identifiable, Codable {
    case openAI = "OpenAI"
    case moonshot = "月之暗面"
    case qwen = "阿里千问"
    case minimax = "MiniMax"
    case deepseek = "深度求索"
    case glm = "智谱 AI"
    var id: String { rawValue }

    var endpoint: String {
        switch self {
        case .openAI: return "https://api.openai.com/v1"
        case .moonshot: return "https://api.moonshot.cn/v1"
        case .qwen: return "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .minimax: return "https://api.minimax.cn/v1"
        case .deepseek: return "https://api.deepseek.com"
        case .glm: return "https://open.bigmodel.cn/api/paas/v4"
        }
    }

    var portal: String {
        switch self {
        case .openAI: return "https://platform.openai.com/api-keys"
        case .moonshot: return "https://platform.moonshot.cn/console/api-keys"
        case .qwen: return "https://bailian.console.aliyun.com/?tab=model#/api-key"
        case .minimax: return "https://platform.minimaxi.com/user-center/basic-information/interface-key"
        case .deepseek: return "https://platform.deepseek.com/api_keys"
        case .glm: return "https://bigmodel.cn/usercenter/proj-mgmt/apikeys"
        }
    }

    var models: [String] {
        switch self {
        case .openAI: return ["gpt-4.1-mini", "gpt-5.1", "gpt-4.1-nano"]
        case .moonshot: return ["kimi-k2.6", "kimi-k2.5"]
        case .qwen: return ["qwen-plus", "qwen3.5-plus", "qwen-flash"]
        case .minimax: return ["MiniMax-M3.1-Flash", "MiniMax-M4"]
        case .deepseek: return ["deepseek-flash", "deepseek-v4-pro"]
        case .glm: return ["glm-4.7", "glm-4.7-flash"]
        }
    }

    var titleModel: String {
        switch self {
        case .deepseek, .minimax: return models[0]
        default: return models.last!
        }
    }

    func supportsThinking(_ model: String) -> Bool {
        switch self {
        case .openAI: return model.hasPrefix("gpt-5.") && !model.hasSuffix("-pro")
        case .moonshot: return ["kimi-k2.5", "kimi-k2.6"].contains(model)
        case .minimax: return false
        case .deepseek: return model != "deepseek-reasoner"
        case .qwen: return true
        case .glm: return model.hasPrefix("glm-4.7") || model.hasPrefix("glm-4.6")
        }
    }

    func configure(_ body: inout [String: Any], model: String, thinking: Bool) {
        guard supportsThinking(model) else { return }
        switch self {
        case .qwen: body["enable_thinking"] = thinking
        case .openAI: body["reasoning_effort"] = thinking ? "high" : "none"
        default: body["thinking"] = ["type": thinking ? "enabled" : "disabled"]
        }
    }
}

enum KeyStore {
    private static func query(_ provider: Provider, cloud: Bool) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "chengzhizhang.Oranpage.api",
         kSecAttrAccount as String: provider.endpoint,
         kSecUseDataProtectionKeychain as String: true,
         kSecAttrSynchronizable as String: cloud]
    }

    static func read(_ provider: Provider, cloud: Bool) throws -> String {
        var attributes = query(provider, cloud: cloud)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = result as? Data else { throw problem(status) }
        return String(decoding: data, as: UTF8.self)
    }

    static func write(_ key: String, for provider: Provider, cloud: Bool) throws {
        let attributes = query(provider, cloud: cloud)
        if key.isEmpty {
            let status = SecItemDelete(attributes as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound { throw problem(status) }
            return
        }
        let values = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(attributes as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            var added = attributes
            added[kSecValueData as String] = Data(key.utf8)
            added[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            status = SecItemAdd(added as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw problem(status) }
    }

    static func changeSync(_ enabled: Bool) throws {
        for provider in Provider.allCases {
            let key = try read(provider, cloud: !enabled)
            // Disconnecting must never remove the user's key on other devices.
            if !enabled || UserDefaults.standard.bool(forKey: "edited.\(provider.id)") {
                try write(key, for: provider, cloud: enabled)
            }
        }
        if enabled {
            for provider in Provider.allCases {
                try write("", for: provider, cloud: false)
                UserDefaults.standard.removeObject(forKey: "edited.\(provider.id)")
            }
        }
    }

    private static func problem(_ code: OSStatus) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(code), userInfo: [
            NSLocalizedDescriptionKey: SecCopyErrorMessageString(code, nil) as String? ?? "无法访问钥匙串"
        ])
    }
}

extension Provider {
    var visionModel: String? {
        guard let id = UserDefaults.standard.string(forKey: "vision.\(self.id)"), !id.isEmpty else { return nil }
        return id
    }

    func supportsImages(_ model: String) -> Bool {
        self == .openAI || self == .minimax || model.hasPrefix("kimi-k2.") ||
        model.hasPrefix("qwen3.5") || model == "deepseek-flash"
    }
}
