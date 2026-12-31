import SwiftUI

struct Preferences: View {
    @EnvironmentObject private var library: Library
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appearance") private var appearance = 0

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("外观", selection: $appearance) {
                        Text("跟随系统").tag(0)
                        Text("浅色").tag(1)
                        Text("深色").tag(2)
                    }.pickerStyle(.segmented)
                    Toggle("iCloud 同步", isOn: Binding(get: { library.cloud }, set: library.changeSync))
                    if let error = library.syncError, library.cloud {
                        Text(error).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("模型服务") {
                    ForEach(Provider.allCases) { provider in
                        NavigationLink { ProviderSettings(provider: provider) } label: { Text(provider.rawValue) }
                    }
                }
                Section {
                    NavigationLink("开源许可") {
                        ScrollView {
                            if let url = Bundle.main.url(forResource: "Licenses", withExtension: "txt"),
                               let content = try? String(contentsOf: url, encoding: .utf8) {
                                Text(verbatim: content).font(.caption).textSelection(.enabled).padding()
                            }
                        }.navigationTitle("开源许可")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(width: 480, height: 520)
        #endif
    }
}

private struct ProviderSettings: View {
    let provider: Provider
    @EnvironmentObject private var library: Library
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var custom = ""
    @State private var title = ""
    @State private var planner = ""
    @State private var workflow = ""
    @State private var vision = ""
    @State private var issue: String?
    @State private var loaded = false

    var body: some View {
        Form {
            Section {
                SecureField("API Key", text: $key)
                Link("获取 API Key", destination: URL(string: provider.portal)!)
            }
            Section("自定义模型") {
                TextField("对话模型", text: $custom, prompt: Text(provider.models[0]))
                TextField("标题模型", text: $title, prompt: Text(provider.titleModel))
                TextField("检索决策模型", text: $planner, prompt: Text("跟随对话模型"))
                TextField("翻译、总结与科研提取", text: $workflow, prompt: Text("跟随对话模型"))
                TextField("视觉解析模型", text: $vision, prompt: Text("默认由对话模型读图"))
                Text("指定视觉模型后，由它读取图像并将识别结果交给对话模型。请使用本服务支持图片输入的型号。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let issue { Text(issue).foregroundStyle(.secondary) }
            if !key.isEmpty {
                Button("移除 API Key", role: .destructive) { key = "" }
            }
        }
        .formStyle(.grouped)
        .autocorrectionDisabled()
        #if os(iOS)
        .textInputAutocapitalization(.never)
        #endif
        .navigationTitle(provider.rawValue)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save() }.disabled(!loaded)
            }
        }
        .onAppear {
            do {
                key = try KeyStore.read(provider, cloud: library.cloud)
                custom = UserDefaults.standard.string(forKey: "custom.\(provider.id)") ?? ""
                title = UserDefaults.standard.string(forKey: "title.\(provider.id)") ?? ""
                planner = UserDefaults.standard.string(forKey: "planner.\(provider.id)") ?? ""
                workflow = UserDefaults.standard.string(forKey: "workflow.\(provider.id)") ?? ""
                vision = provider.visionModel ?? ""
                loaded = true
            } catch { issue = error.localizedDescription }
        }
    }

    private func save() {
        do {
            let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
            try KeyStore.write(value, for: provider, cloud: library.cloud)
            let defaults = UserDefaults.standard
            if !library.cloud { defaults.set(true, forKey: "edited.\(provider.id)") }
            let model = custom.trimmingCharacters(in: .whitespacesAndNewlines)
            defaults.set(model, forKey: "custom.\(provider.id)")
            defaults.set(title.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "title.\(provider.id)")
            defaults.set(planner.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "planner.\(provider.id)")
            defaults.set(workflow.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "workflow.\(provider.id)")
            defaults.set(vision.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "vision.\(provider.id)")
            if !value.isEmpty {
                defaults.set(provider.id, forKey: "vendor")
                defaults.set(model.isEmpty ? provider.models[0] : model, forKey: "model")
            }
            dismiss()
        } catch { issue = error.localizedDescription }
    }
}
