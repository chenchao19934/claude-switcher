import SwiftUI
import AppKit
import Combine

// MARK: - 全局 AI 模型
//
// 插件共用的一份 AI 模型配置与调用入口。插件不各自保存服务商与密钥，而是登记自己的「规则」
// （系统提示词与输出模板），调用时交给 AIService，由它按全局配置发出请求。
//
// 隐私与安全边界：
//   · API Key 只保存在本机钥匙串（服务名 local.claude-switcher.ai，按服务商分条），不写入文件、日志或诊断包；
//   · 服务商、模型名与规则文字不是凭据，保存在本 App 的偏好设置里；
//   · 只有用户在插件里点了生成，或在设置页点了测试、获取模型列表时才联网；启动与首页不读钥匙串、不联网；
//   · 只向所选服务商的官方地址，或用户亲手填写的地址发请求；除本机回环地址（本地模型）外一律要求 https；
//   · 拒绝一切重定向，密钥不会被带到其他主机；不伪造来源、不使用未公开接口；
//   · 发出去的内容就是用户交给插件的文字加上该插件的规则，除此之外不附带任何本机信息。

// MARK: 服务商

enum AIProtocol: String, Codable {
    /// OpenAI 兼容的 Chat Completions：POST {base}/chat/completions。
    case openAI
    /// Anthropic Messages：POST {base}/v1/messages。
    case anthropic
}

struct AIProvider: Identifiable, Equatable {
    let id: String
    let name: String
    let kind: AIProtocol
    /// 固定的接口地址；空串表示由用户填写（自定义服务商）。
    let baseURL: String
    /// 建议的模型名，可在设置页修改；空串表示需要用户自己填写或从列表里选。
    let model: String
    /// 申请密钥的页面；本地模型没有。
    let keyPage: String
    /// 设置页里显示的一行说明（是否有免费额度、网络要求等）。
    let note: String
    let needsKey: Bool

    var isCustom: Bool { baseURL.isEmpty }
}

enum AIProviders {
    /// 模型名与免费额度随服务商调整而变化：模型名可在设置页修改，也可用「获取模型列表」读取最新清单。
    static let all: [AIProvider] = [
        AIProvider(id: "zhipu", name: "智谱 GLM", kind: .openAI,
                   baseURL: "https://open.bigmodel.cn/api/paas/v4", model: "glm-4.7-flash",
                   keyPage: "https://open.bigmodel.cn/usercenter/apikeys",
                   note: "Flash 系列模型可免费调用，注册后申请 Key 即可，中国大陆可直连", needsKey: true),
        AIProvider(id: "siliconflow", name: "硅基流动", kind: .openAI,
                   baseURL: "https://api.siliconflow.cn/v1", model: "",
                   keyPage: "https://cloud.siliconflow.cn/account/ak",
                   note: "聚合多家开源模型，其中部分小模型免费；模型名请从列表里选", needsKey: true),
        AIProvider(id: "deepseek", name: "DeepSeek", kind: .openAI,
                   baseURL: "https://api.deepseek.com/v1", model: "deepseek-chat",
                   keyPage: "https://platform.deepseek.com/api_keys",
                   note: "按量计费", needsKey: true),
        AIProvider(id: "qwen", name: "通义千问（阿里云百炼）", kind: .openAI,
                   baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1", model: "qwen-plus",
                   keyPage: "https://bailian.console.aliyun.com/",
                   note: "新用户有免费额度，用完后按量计费", needsKey: true),
        AIProvider(id: "moonshot", name: "Kimi（月之暗面）", kind: .openAI,
                   baseURL: "https://api.moonshot.cn/v1", model: "",
                   keyPage: "https://platform.moonshot.cn/console/api-keys",
                   note: "按量计费；模型名请从列表里选", needsKey: true),
        AIProvider(id: "doubao", name: "豆包（火山方舟）", kind: .openAI,
                   baseURL: "https://ark.cn-beijing.volces.com/api/v3", model: "",
                   keyPage: "https://console.volcengine.com/ark",
                   note: "模型名填写方舟控制台里的模型 ID 或接入点 ID", needsKey: true),
        AIProvider(id: "openai", name: "OpenAI", kind: .openAI,
                   baseURL: "https://api.openai.com/v1", model: "gpt-5-mini",
                   keyPage: "https://platform.openai.com/api-keys",
                   note: "按量计费", needsKey: true),
        AIProvider(id: "anthropic", name: "Claude（Anthropic）", kind: .anthropic,
                   baseURL: "https://api.anthropic.com", model: "claude-opus-5-5",
                   keyPage: "https://platform.claude.com/settings/keys",
                   note: "按量计费", needsKey: true),
        AIProvider(id: "gemini", name: "Google Gemini", kind: .openAI,
                   baseURL: "https://generativelanguage.googleapis.com/v1beta/openai", model: "gemini-2.5-flash",
                   keyPage: "https://aistudio.google.com/apikey",
                   note: "AI Studio 的 Key 有免费额度（按模型限速），部分地区不可用", needsKey: true),
        AIProvider(id: "groq", name: "Groq", kind: .openAI,
                   baseURL: "https://api.groq.com/openai/v1", model: "",
                   keyPage: "https://console.groq.com/keys",
                   note: "有免费额度（按模型限速）；模型名请从列表里选", needsKey: true),
        AIProvider(id: "openrouter", name: "OpenRouter", kind: .openAI,
                   baseURL: "https://openrouter.ai/api/v1", model: "",
                   keyPage: "https://openrouter.ai/keys",
                   note: "一个 Key 调用多家模型；名称以 :free 结尾的模型免费（每日有次数上限）", needsKey: true),
        AIProvider(id: "xai", name: "xAI Grok", kind: .openAI,
                   baseURL: "https://api.x.ai/v1", model: "",
                   keyPage: "https://console.x.ai/",
                   note: "按量计费；模型名请从列表里选", needsKey: true),
        AIProvider(id: "ollama", name: "Ollama（本机模型）", kind: .openAI,
                   baseURL: "http://127.0.0.1:11434/v1", model: "",
                   keyPage: "",
                   note: "完全在本机运行，免费、不需要 Key，内容不离开这台电脑；需先安装并启动 Ollama", needsKey: false),
        AIProvider(id: "custom-openai", name: "自定义（OpenAI 兼容）", kind: .openAI,
                   baseURL: "", model: "", keyPage: "",
                   note: "填写任意 OpenAI 兼容服务的接口地址，例如 https://example.com/v1", needsKey: true),
        AIProvider(id: "custom-anthropic", name: "自定义（Anthropic 兼容）", kind: .anthropic,
                   baseURL: "", model: "", keyPage: "",
                   note: "填写任意 Anthropic 兼容服务的接口地址，例如 https://example.com", needsKey: true),
    ]

    static func find(_ id: String) -> AIProvider? { all.first { $0.id == id } }
}

enum AIEndpoint {
    /// 归一化接口地址：只接受 https；http 仅限本机回环地址（本地模型）。拒绝内嵌凭据、查询与片段。
    static func normalize(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let host = parts.host?.lowercased(), !host.isEmpty,
              host.range(of: "^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$", options: .regularExpression) != nil else { return nil }
        let loopback = host == "localhost" || host == "127.0.0.1"
        guard scheme == "https" || (scheme == "http" && loopback) else { return nil }
        guard loopback || host.contains(".") else { return nil }
        var path = parts.path
        while path.hasSuffix("/") { path.removeLast() }
        guard path.range(of: "^[A-Za-z0-9/._~-]*$", options: .regularExpression) != nil, !path.contains("..") else { return nil }
        let port = parts.port.map { ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)\(path)"
    }
}

// MARK: 配置

struct AIConfig: Codable, Equatable {
    var provider: String
    var model: String
    /// 仅自定义服务商使用。
    var endpoint: String

    static let empty = AIConfig(provider: "", model: "", endpoint: "")
}

/// 插件登记的一条规则：调用模型时的系统提示词，以及可选的输出模板。用户可以在「AI 模型」页修改。
struct AIRule: Identifiable, Equatable {
    /// 稳定标识，形如 <插件 id>.<用途>；发布后不得更改。
    let id: String
    /// 登记该规则的插件名称。
    let owner: String
    let title: String
    /// 说明这条规则在何时使用，以及提示词里可用的变量。
    let hint: String
    let system: String
    /// 没有输出模板的规则为空串。
    let template: String
}

struct AIRuleText: Codable, Equatable {
    var system: String
    var template: String
}

enum AIPrompt {
    /// 把 {{name}} 替换为对应的值；未知变量原样保留。
    static func render(_ text: String, _ variables: [String: String]) -> String {
        var result = text
        for (name, value) in variables {
            result = result.replacingOccurrences(of: "{{\(name)}}", with: value)
        }
        return result
    }

    /// 去掉部分模型放在答案前面的思考段落与包裹全文的代码围栏。
    static func clean(_ raw: String) -> String {
        var text = raw
        while let open = text.range(of: "<think>"), let close = text.range(of: "</think>"),
              open.upperBound <= close.lowerBound {
            text.removeSubrange(open.lowerBound..<close.upperBound)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```"), text.hasSuffix("```"), text.count >= 6 {
            var lines = text.components(separatedBy: "\n")
            if lines.count >= 2 {
                lines.removeFirst()
                lines.removeLast()
                text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return text
    }
}

// MARK: 网络

enum AIFailure: Error, Equatable {
    case notConfigured
    case badEndpoint
    case missingKey
    case unauthorized
    case notFound
    case rateLimited
    /// 服务商账户余额不足或尚未开通付费（HTTP 402）。
    case noBalance
    case refused
    case tooLong
    case server(Int)
    case rejected(Int, String)
    case empty
    case transport(String)

    var message: String {
        switch self {
        case .notConfigured: return "尚未配置 AI 模型，请先在「AI 模型」里选择服务商并填写模型名"
        case .badEndpoint: return "接口地址无效：需要 https 地址（本机模型可用 http://127.0.0.1）"
        case .missingKey: return "尚未保存这个服务商的 API Key"
        case .unauthorized: return "API Key 无效或没有权限，请检查后重新保存"
        case .notFound: return "模型名或接口地址不存在，请检查模型名，或用「获取模型列表」重新选择"
        case .rateLimited: return "请求过于频繁或额度已用完，请稍后再试"
        case .noBalance: return "服务商账户余额不足：API Key 有效，但账户里没有可用额度。请到服务商控制台充值，或换一个服务商后重试"
        case .refused: return "模型拒绝了这次请求，请调整内容后重试"
        case .tooLong: return "内容过长（超过 \(AIClient.maxInputCharacters) 个字符），请删减后重试"
        case .server(let code): return "服务商暂时不可用（HTTP \(code)），请稍后重试"
        case .rejected(let code, let detail):
            return detail.isEmpty ? "请求被拒绝（HTTP \(code)）" : "请求被拒绝（HTTP \(code)）：\(detail)"
        case .empty: return "模型没有返回内容，请重试或更换模型"
        case .transport(let detail): return "无法连接服务商：\(detail)"
        }
    }
}

struct AIResponse {
    let status: Int
    let body: Data
}

protocol AITransport: AnyObject {
    /// completion 必须在主线程回调。
    func send(_ request: URLRequest, completion: @escaping (Result<AIResponse, AIFailure>) -> Void)
}

/// 临时会话：不保存 Cookie 与缓存；拒绝一切重定向。
final class URLSessionAITransport: NSObject, AITransport, URLSessionTaskDelegate {
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 180
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    func send(_ request: URLRequest, completion: @escaping (Result<AIResponse, AIFailure>) -> Void) {
        session.dataTask(with: request) { data, response, error in
            let result: Result<AIResponse, AIFailure>
            if let http = response as? HTTPURLResponse {
                result = .success(AIResponse(status: http.statusCode, body: data ?? Data()))
            } else {
                result = .failure(.transport(error?.localizedDescription ?? "未知网络错误"))
            }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// 按服务商的协议拼请求、解析应答。不保存任何状态。
struct AIClient {
    static let anthropicVersion = "2026-10-21"
    /// 非流式请求的输出上限（仅 Anthropic 协议必填）。
    static let maxTokens = 16000
    /// 单次请求里用户内容的字符上限，避免误把超大文本发出去。
    static let maxInputCharacters = 60_000

    let kind: AIProtocol
    let base: String
    let key: String

    private func request(_ path: String, method: String, body: Data? = nil) -> URLRequest? {
        guard let url = URL(string: base + path) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        switch kind {
        case .openAI:
            if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        case .anthropic:
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue(Self.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        }
        return request
    }

    func chat(model: String, system: String, user: String) -> URLRequest? {
        let payload: [String: Any]
        let path: String
        switch kind {
        case .openAI:
            path = "/chat/completions"
            var messages: [[String: String]] = []
            if !system.isEmpty { messages.append(["role": "system", "content": system]) }
            messages.append(["role": "user", "content": user])
            payload = ["model": model, "messages": messages, "stream": false]
        case .anthropic:
            path = "/v1/messages"
            var body: [String: Any] = ["model": model, "max_tokens": Self.maxTokens,
                                       "messages": [["role": "user", "content": user]]]
            if !system.isEmpty { body["system"] = system }
            payload = body
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return nil }
        return request(path, method: "POST", body: data)
    }

    func models() -> URLRequest? {
        request(kind == .anthropic ? "/v1/models" : "/models", method: "GET")
    }

    /// 服务商在错误应答里给出的说明；截断并去掉换行，不含请求内容。
    private static func detail(_ body: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return "" }
        var text = ""
        if let error = object["error"] as? [String: Any] { text = error["message"] as? String ?? "" }
        else if let error = object["error"] as? String { text = error }
        else if let message = object["message"] as? String { text = message }
        text = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return text.count > 160 ? String(text.prefix(160)) + "…" : text
    }

    static func failure(_ response: AIResponse) -> AIFailure? {
        switch response.status {
        case 200...299: return nil
        case 401, 403: return .unauthorized
        case 402: return .noBalance
        case 404: return .notFound
        case 429: return .rateLimited
        case 500...599: return .server(response.status)
        default: return .rejected(response.status, detail(response.body))
        }
    }

    func parseChat(_ response: AIResponse) -> Result<String, AIFailure> {
        if let failure = Self.failure(response) { return .failure(failure) }
        guard let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any] else {
            return .failure(.empty)
        }
        var text = ""
        switch kind {
        case .openAI:
            let choices = object["choices"] as? [[String: Any]] ?? []
            let message = choices.first?["message"] as? [String: Any]
            if let content = message?["content"] as? String { text = content }
            else if let parts = message?["content"] as? [[String: Any]] {
                text = parts.compactMap { $0["text"] as? String }.joined()
            }
        case .anthropic:
            // 被安全策略拒绝时仍返回 200，必须先看 stop_reason。
            if object["stop_reason"] as? String == "refusal" { return .failure(.refused) }
            let blocks = object["content"] as? [[String: Any]] ?? []
            text = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
        }
        let cleaned = AIPrompt.clean(text)
        return cleaned.isEmpty ? .failure(.empty) : .success(cleaned)
    }

    func parseModels(_ response: AIResponse) -> Result<[String], AIFailure> {
        if let failure = Self.failure(response) { return .failure(failure) }
        guard let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              let items = object["data"] as? [[String: Any]] else { return .failure(.empty) }
        let names = items.compactMap { $0["id"] as? String }.filter { !$0.isEmpty }
        return names.isEmpty ? .failure(.empty) : .success(Array(Set(names)).sorted())
    }
}

/// 一次进行中的调用；取消后回调不再触发。
final class AITask {
    private(set) var cancelled = false
    func cancel() { cancelled = true }
}

// MARK: 服务

final class AIService: ObservableObject {
    static let configKey = "ai.config"
    static let rulesKey = "ai.rules"
    /// 已保存过密钥的服务商标识（不是密钥本身），用来在不读钥匙串的前提下判断是否已配置。
    static let keyedKey = "ai.keyedProviders"
    static let keychainService = "local.claude-switcher.ai"
    static let maxRuleCharacters = 8000

    @Published private(set) var config: AIConfig
    @Published private(set) var keyed: Set<String>
    @Published private(set) var overrides: [String: AIRuleText]
    @Published private(set) var rules: [AIRule] = []
    @Published private(set) var models: [String] = []
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    @Published private(set) var messageIsError = false
    @Published var keyInput = ""

    /// 由面板设置：插件请求打开「AI 模型」页。
    var onOpenSettings: (() -> Void)?

    private let secrets: (String) -> PluginSecretStore
    private let transport: AITransport
    private let preferences: UserDefaults?
    private let opener: (URL) -> Void
    /// 配置代次：切换服务商后，旧请求的回调一律丢弃。
    private var generation = 0

    init(secrets: @escaping (String) -> PluginSecretStore, transport: AITransport,
         preferences: UserDefaults?, opener: @escaping (URL) -> Void) {
        self.secrets = secrets
        self.transport = transport
        self.preferences = preferences
        self.opener = opener
        let saved = preferences?.data(forKey: Self.configKey).flatMap { try? JSONDecoder().decode(AIConfig.self, from: $0) }
        config = saved.flatMap { AIProviders.find($0.provider) == nil ? nil : $0 } ?? .empty
        keyed = Set(preferences?.stringArray(forKey: Self.keyedKey) ?? [])
        overrides = preferences?.data(forKey: Self.rulesKey)
            .flatMap { try? JSONDecoder().decode([String: AIRuleText].self, from: $0) } ?? [:]
    }

    static func live() -> AIService {
        AIService(secrets: { provider in
            KeychainSecretStore(service: keychainService, account: provider, label: "Claude 切换器 · AI 模型 API Key")
        }, transport: URLSessionAITransport(), preferences: .standard, opener: { _ = NSWorkspace.shared.open($0) })
    }

    // MARK: 状态

    var provider: AIProvider? { AIProviders.find(config.provider) }

    /// 实际使用的接口地址；自定义服务商的地址无效时为 nil。
    var endpoint: String? {
        guard let provider = provider else { return nil }
        return provider.isCustom ? AIEndpoint.normalize(config.endpoint) : provider.baseURL
    }

    var hasKey: Bool { keyed.contains(config.provider) }

    /// 不读钥匙串、不联网的就绪判断，供插件决定是否显示 AI 入口的提示。
    var ready: Bool {
        guard let provider = provider, endpoint != nil, !config.model.isEmpty else { return false }
        return !provider.needsKey || hasKey
    }

    /// 给插件界面用的一行说明，例如「智谱 GLM · glm-4.7-flash」。
    var summary: String {
        guard let provider = provider else { return "未配置" }
        return config.model.isEmpty ? provider.name : "\(provider.name) · \(config.model)"
    }

    // MARK: 规则

    /// 插件在创建时登记自己的规则；只写内存。
    func register(_ rule: AIRule) {
        if let index = rules.firstIndex(where: { $0.id == rule.id }) { rules[index] = rule } else { rules.append(rule) }
    }

    func text(of id: String) -> AIRuleText {
        if let custom = overrides[id] { return custom }
        guard let rule = rules.first(where: { $0.id == id }) else { return AIRuleText(system: "", template: "") }
        return AIRuleText(system: rule.system, template: rule.template)
    }

    func isCustomized(_ id: String) -> Bool { overrides[id] != nil }

    @discardableResult
    func setRule(_ id: String, system: String, template: String) -> Bool {
        guard let rule = rules.first(where: { $0.id == id }) else { return false }
        let trimmed = system.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return report("系统提示词不能为空", error: true) }
        guard system.count <= Self.maxRuleCharacters, template.count <= Self.maxRuleCharacters else {
            return report("规则过长：系统提示词与输出模板各不超过 \(Self.maxRuleCharacters) 个字符", error: true)
        }
        if system == rule.system && template == rule.template { overrides[id] = nil }
        else { overrides[id] = AIRuleText(system: system, template: template) }
        saveRules()
        report("已保存「\(rule.title)」的规则", error: false)
        return true
    }

    func resetRule(_ id: String) {
        guard overrides[id] != nil else { return }
        overrides[id] = nil
        saveRules()
        report("已恢复默认规则", error: false)
    }

    private func saveRules() {
        guard let preferences = preferences else { return }
        if overrides.isEmpty { preferences.removeObject(forKey: Self.rulesKey) }
        else if let data = try? JSONEncoder().encode(overrides) { preferences.set(data, forKey: Self.rulesKey) }
    }

    // MARK: 配置

    func select(provider id: String) {
        guard id != config.provider, let target = AIProviders.find(id) else { return }
        generation += 1
        busy = false
        models = []
        keyInput = ""
        config = AIConfig(provider: id, model: target.model, endpoint: "")
        saveConfig()
        clearMessage()
    }

    func setModel(_ model: String) {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != config.model, trimmed.count <= 200 else { return }
        config.model = trimmed
        saveConfig()
    }

    /// 自定义服务商的接口地址；保留用户输入，是否有效由 endpoint 判断。
    func setEndpoint(_ raw: String) {
        guard provider?.isCustom == true, raw != config.endpoint, raw.count <= 500 else { return }
        generation += 1
        busy = false
        models = []
        config.endpoint = raw
        saveConfig()
    }

    private func saveConfig() {
        guard let preferences = preferences, let data = try? JSONEncoder().encode(config) else { return }
        preferences.set(data, forKey: Self.configKey)
    }

    func saveKey() {
        guard let provider = provider else { return }
        let key = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.count <= 500, !key.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            report("请粘贴完整的 API Key（不含空格与换行）", error: true)
            return
        }
        guard secrets(provider.id).save(Data(key.utf8)) else {
            report("无法写入钥匙串，API Key 未保存", error: true)
            return
        }
        keyInput = ""
        keyed.insert(provider.id)
        preferences?.set(keyed.sorted(), forKey: Self.keyedKey)
        report("已保存 \(provider.name) 的 API Key（仅存于本机钥匙串）", error: false)
    }

    func removeKey() {
        guard let provider = provider, keyed.contains(provider.id) else { return }
        generation += 1
        busy = false
        secrets(provider.id).clear()
        keyed.remove(provider.id)
        preferences?.set(keyed.sorted(), forKey: Self.keyedKey)
        report("已移除 \(provider.name) 的 API Key", error: false)
    }

    func openKeyPage() {
        guard let page = provider?.keyPage, let url = URL(string: page), url.scheme == "https" else { return }
        opener(url)
    }

    func openSettings() { onOpenSettings?() }

    func clearMessage() {
        message = ""
        messageIsError = false
    }

    @discardableResult
    private func report(_ text: String, error: Bool) -> Bool {
        message = text
        messageIsError = error
        return !error
    }

    // MARK: 调用

    /// 读取钥匙串并构造客户端。只在用户发起调用、测试或获取模型列表时执行。
    private func client() -> Result<AIClient, AIFailure> {
        guard let provider = provider else { return .failure(.notConfigured) }
        guard let base = endpoint else { return .failure(provider.isCustom ? .badEndpoint : .notConfigured) }
        var key = ""
        if provider.needsKey {
            guard keyed.contains(provider.id), let data = secrets(provider.id).load(),
                  let text = String(data: data, encoding: .utf8), !text.isEmpty else { return .failure(.missingKey) }
            key = text
        }
        return .success(AIClient(kind: provider.kind, base: base, key: key))
    }

    /// 按规则调用模型。variables 用来替换规则里的 {{变量}}；input 是用户交给插件的内容。
    @discardableResult
    func complete(rule id: String, variables: [String: String] = [:], input: String,
                  completion: @escaping (Result<String, AIFailure>) -> Void) -> AITask {
        let task = AITask()
        let finish: (Result<String, AIFailure>) -> Void = { result in
            if !task.cancelled { completion(result) }
        }
        guard input.count <= AIClient.maxInputCharacters else {
            finish(.failure(.tooLong))
            return task
        }
        guard !config.model.isEmpty else {
            finish(.failure(.notConfigured))
            return task
        }
        let client: AIClient
        switch self.client() {
        case .failure(let failure):
            finish(.failure(failure))
            return task
        case .success(let value): client = value
        }
        let text = self.text(of: id)
        var values = variables
        values["template"] = AIPrompt.render(text.template, variables)
        guard let request = client.chat(model: config.model, system: AIPrompt.render(text.system, values), user: input) else {
            finish(.failure(.badEndpoint))
            return task
        }
        transport.send(request) { result in
            switch result {
            case .failure(let failure): finish(.failure(failure))
            case .success(let response): finish(client.parseChat(response))
            }
        }
        return task
    }

    /// 设置页的「测试连接」：发一条极短的消息，确认地址、密钥与模型名可用。
    func test() {
        guard !busy else { return }
        guard !config.model.isEmpty else {
            report("请先填写模型名，或用「获取模型列表」选择", error: true)
            return
        }
        let client: AIClient
        switch self.client() {
        case .failure(let failure):
            report(failure.message, error: true)
            return
        case .success(let value): client = value
        }
        guard let request = client.chat(model: config.model, system: "", user: "请只回复两个字：正常") else {
            report(AIFailure.badEndpoint.message, error: true)
            return
        }
        generation += 1
        let current = generation
        busy = true
        report("正在测试连接…", error: false)
        transport.send(request) { [weak self] result in
            guard let self = self, self.generation == current else { return }
            self.busy = false
            switch result.flatMap({ client.parseChat($0) }) {
            case .success: self.report("连接正常：\(self.summary)", error: false)
            case .failure(let failure): self.report(failure.message, error: true)
            }
        }
    }

    func loadModels() {
        guard !busy else { return }
        let client: AIClient
        switch self.client() {
        case .failure(let failure):
            report(failure.message, error: true)
            return
        case .success(let value): client = value
        }
        guard let request = client.models() else {
            report(AIFailure.badEndpoint.message, error: true)
            return
        }
        generation += 1
        let current = generation
        busy = true
        report("正在获取模型列表…", error: false)
        transport.send(request) { [weak self] result in
            guard let self = self, self.generation == current else { return }
            self.busy = false
            switch result.flatMap({ client.parseModels($0) }) {
            case .success(let names):
                self.models = names
                self.report("已获取 \(names.count) 个模型，请从列表里选择", error: false)
            case .failure(let failure):
                self.report(failure == .empty ? "服务商没有返回模型列表，请手动填写模型名" : failure.message, error: true)
            }
        }
    }
}

// MARK: - 界面

/// 「AI 模型」页：选择服务商、保存密钥、填写模型名，以及修改各插件的规则。
struct AISettingsView: View {
    @ObservedObject var service: AIService
    @State private var modelInput = ""
    @State private var endpointInput = ""
    @State private var editing: String?
    @State private var systemDraft = ""
    @State private var templateDraft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            PluginIntro(title: "AI 模型",
                        subtitle: "所有插件共用这一份配置。只有你在插件里点了生成时，才会把交给插件的内容连同该插件的规则发送给所选服务商；API Key 只保存在本机钥匙串。")
            providerCard
            PluginMessageBar(text: service.message, isError: service.messageIsError)
            if !service.rules.isEmpty { rulesSection }
        }
        .foregroundColor(ClaudeTheme.ink)
        .onAppear(perform: sync)
        .onChange(of: service.config) { _ in sync() }
    }

    private func sync() {
        modelInput = service.config.model
        endpointInput = service.config.endpoint
    }

    private var providerCard: some View {
        VStack(alignment: .leading, spacing: 13) {
            row("服务商") {
                Picker("服务商", selection: Binding(get: { service.config.provider },
                                                 set: { service.select(provider: $0) })) {
                    if service.provider == nil { Text("请选择").tag("") }
                    ForEach(AIProviders.all) { provider in Text(provider.name).tag(provider.id) }
                }
                .labelsHidden().frame(width: 260)
                if let page = service.provider?.keyPage, !page.isEmpty {
                    Button("申请 Key…") { service.openKeyPage() }.controlSize(.small)
                }
            }
            if let provider = service.provider {
                Text(provider.note).font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if provider.isCustom {
                    row("接口地址") {
                        TextField(provider.kind == .anthropic ? "https://example.com" : "https://example.com/v1",
                                  text: $endpointInput)
                            .textFieldStyle(.roundedBorder).font(.system(size: 12))
                            .onChange(of: endpointInput) { service.setEndpoint($0) }
                    }
                    if !endpointInput.isEmpty && service.endpoint == nil {
                        Text(AIFailure.badEndpoint.message).font(.system(size: 11)).foregroundColor(ClaudeTheme.error)
                    }
                } else {
                    row("接口地址") {
                        Text(provider.baseURL).font(.system(size: 11, design: .monospaced))
                            .foregroundColor(ClaudeTheme.muted).textSelection(.enabled)
                    }
                }
                if provider.needsKey {
                    row("API Key") {
                        SecureField(service.hasKey ? "已保存，输入新的可替换" : "粘贴 API Key", text: $service.keyInput)
                            .textFieldStyle(.roundedBorder).font(.system(size: 12))
                            .onSubmit { service.saveKey() }
                        Button("保存") { service.saveKey() }.controlSize(.small)
                            .disabled(service.keyInput.trimmingCharacters(in: .whitespaces).isEmpty)
                        if service.hasKey { Button("移除") { service.removeKey() }.controlSize(.small) }
                    }
                }
                row("模型") {
                    TextField("模型名", text: $modelInput)
                        .textFieldStyle(.roundedBorder).font(.system(size: 12))
                        .onChange(of: modelInput) { service.setModel($0) }
                    if !service.models.isEmpty {
                        Menu("选择") {
                            ForEach(service.models, id: \.self) { name in
                                Button(name) { modelInput = name }
                            }
                        }
                        .controlSize(.small).fixedSize()
                    }
                    Button("获取模型列表") { service.loadModels() }.controlSize(.small).disabled(service.busy)
                }
                HStack(spacing: 10) {
                    Text(service.ready ? "已就绪" : "尚未就绪")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(service.ready ? ClaudeTheme.success : ClaudeTheme.muted)
                    Spacer()
                    if service.busy { ProgressView().scaleEffect(0.6).frame(width: 16, height: 16) }
                    Button("测试连接") { service.test() }
                        .buttonStyle(.borderedProminent).tint(ClaudeTheme.accent).controlSize(.small)
                        .disabled(service.busy || !service.ready)
                }
            }
        }
        .padding(16).background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(ClaudeTheme.cardBorder))
    }

    private func row<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.system(size: 12)).frame(width: 62, alignment: .leading)
            content()
        }
    }

    private var rulesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("插件规则").font(.system(size: 13, weight: .semibold))
                Text("每个插件调用模型时使用自己的规则（系统提示词与输出模板）。可以按需修改，也可以随时恢复默认。")
                    .font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(service.rules) { rule in ruleCard(rule) }
        }
    }

    private func ruleCard(_ rule: AIRule) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(rule.title).font(.system(size: 12, weight: .medium))
                        Text(rule.owner).font(.system(size: 10)).foregroundColor(ClaudeTheme.muted)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(ClaudeTheme.iconWell).clipShape(Capsule())
                        if service.isCustomized(rule.id) {
                            Text("已修改").font(.system(size: 10)).foregroundColor(ClaudeTheme.accentDeep)
                        }
                    }
                    Text(rule.hint).font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if editing == rule.id {
                    Button("取消") { editing = nil }.controlSize(.small)
                    Button("保存") {
                        if service.setRule(rule.id, system: systemDraft, template: templateDraft) { editing = nil }
                    }
                    .controlSize(.small)
                } else {
                    if service.isCustomized(rule.id) {
                        Button("恢复默认") { service.resetRule(rule.id) }.controlSize(.small)
                    }
                    Button("编辑") {
                        let text = service.text(of: rule.id)
                        systemDraft = text.system
                        templateDraft = text.template
                        editing = rule.id
                    }
                    .controlSize(.small)
                }
            }
            if editing == rule.id {
                editor("系统提示词", text: $systemDraft, height: 150)
                if !rule.template.isEmpty { editor("输出模板（提示词里用 {{template}} 引用）", text: $templateDraft, height: 110) }
            }
        }
        .padding(13).background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(ClaudeTheme.cardBorder))
    }

    private func editor(_ label: String, text: Binding<String>, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
            TextEditor(text: text)
                .font(.system(size: 11, design: .monospaced))
                .frame(height: height)
                .padding(4)
                .background(ClaudeTheme.background)
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(ClaudeTheme.cardBorder))
        }
    }
}
