import Foundation
import AppKit
import ImageIO

// 插件隔离回归与隔离演示共用的假实现：不访问钥匙串，不联网，不读取真实凭据。

final class MemoryJiraCredentialStore: JiraCredentialStore {
    var saved: JiraCredentials?
    var failSave = false
    private(set) var loads = 0
    private(set) var saves = 0
    private(set) var clears = 0

    init(_ saved: JiraCredentials? = nil) { self.saved = saved }

    func load() -> JiraCredentials? {
        loads += 1
        return saved
    }

    func save(_ credentials: JiraCredentials) -> Bool {
        saves += 1
        guard !failSave else { return false }
        saved = credentials
        return true
    }

    func clear() {
        clears += 1
        saved = nil
    }
}

/// 内存中的假 Jira：按 REST v3 的路径与字段应答，流转会真的改变任务状态。
final class FakeJiraTransport: JiraTransport {
    struct Call {
        let method: String
        let host: String
        let path: String
        let query: String
        let authorization: String
        let body: [String: Any]
    }

    struct Issue {
        var key: String
        var summary: String
        var type: String
        var status: String
        var category: String
        var priority: String = "Medium"
        var assigneeID: String? = "acct-me"
        var assignee: String = "演示用户"
        var reporterID: String? = "acct-pm"
        var updated: String = "2026-12-01T10:00:00.000+0800"
    }

    var accountID = "acct-me"
    var displayName = "演示用户"
    var issues: [Issue]
    /// 设置后，Authorization 不一致的请求一律 401。
    var expectedAuthorization: String?
    /// 返回非 nil 时替代默认应答。
    var override: ((Call) -> Result<JiraResponse, JiraFailure>?)?
    var truncated = false
    /// 「最近查看」里的单号，最近查看的在前；应答按 maxResults 与 nextPageToken 分页。
    var viewedKeys: [String] = []
    /// 为 true 时，翻页应答把上一页的最后一条重复带回，用于验证去重。
    var repeatsAcrossPages = false
    /// 为 true 时应答暂存，直到 flush()；用于验证过期回调被丢弃。
    var hold = false
    var delay: TimeInterval = 0
    private(set) var calls: [Call] = []
    private var pending: [() -> Void] = []

    init(issues: [Issue] = FakeJiraTransport.sampleIssues) {
        self.issues = issues
    }

    static let sampleIssues: [Issue] = [
        Issue(key: "DEMO-101", summary: "登录页验证码偶现失效", type: "Bug", status: "开发中", category: "indeterminate", priority: "High"),
        Issue(key: "DEMO-98", summary: "任务列表支持批量导出", type: "需求", status: "待办", category: "new"),
        Issue(key: "DEMO-95", summary: "导出文件名缺少时间戳", type: "缺陷", status: "待办", category: "new", priority: "Low"),
        Issue(key: "DEMO-90", summary: "设置页文案走查", type: "任务", status: "开发中", category: "indeterminate"),
        Issue(key: "DEMO-77", summary: "支付回调偶发超时", type: "Bug", status: "开发中", category: "indeterminate",
              assigneeID: "acct-dev", assignee: "后端同学", reporterID: "acct-me"),
    ]

    /// 已完成的历史任务：不在未完成列表里，只会出现在「最近查看」中。
    static func history(_ count: Int) -> [Issue] {
        (1...max(1, count)).map {
            Issue(key: "HIST-\($0)", summary: "历史任务 \($0)", type: $0 % 5 == 0 ? "Bug" : "任务",
                  status: "已完成", category: "done")
        }
    }

    var paths: [String] { calls.map { "\($0.method) \($0.path)" } }

    func send(_ request: URLRequest, completion: @escaping (Result<JiraResponse, JiraFailure>) -> Void) {
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let call = Call(method: request.httpMethod ?? "GET", host: request.url?.host ?? "",
                        path: request.url?.path ?? "", query: request.url?.query ?? "",
                        authorization: request.value(forHTTPHeaderField: "Authorization") ?? "", body: body)
        calls.append(call)
        let result = override?(call) ?? respond(call)
        let deliver = { completion(result) }
        if hold { pending.append(deliver) } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: deliver)
        }
    }

    func flush() {
        let queued = pending
        pending = []
        queued.forEach { $0() }
    }

    private func respond(_ call: Call) -> Result<JiraResponse, JiraFailure> {
        if let expected = expectedAuthorization, call.authorization != expected {
            return json(401, ["errorMessages": ["Client must be authenticated to access this resource."]])
        }
        let parts = call.path.split(separator: "/").map(String.init)
        switch (call.method, parts.count) {
        case ("GET", 4) where call.path == "/rest/api/3/myself":
            return json(200, ["accountId": accountID, "displayName": displayName])
        case ("POST", 5) where call.path == "/rest/api/3/search/jql":
            if call.body["jql"] as? String == JiraClient.viewedJQL { return viewedPage(call) }
            let open = issues.filter { $0.category != "done" }
            return json(200, ["issues": open.map(encode), "isLast": !truncated])
        case ("GET", 5) where parts[3] == "issue":
            guard let issue = issues.first(where: { $0.key == parts[4] }) else { return missing }
            return json(200, encode(issue))
        case ("GET", 6) where parts[3] == "issue" && parts[5] == "transitions":
            guard let issue = issues.first(where: { $0.key == parts[4] }) else { return missing }
            return json(200, ["transitions": workflow(issue.category).map { step in
                ["id": step.id, "name": step.name, "hasScreen": step.hasScreen,
                 "to": ["name": step.status, "statusCategory": ["key": step.category]]] as [String: Any]
            }])
        case ("POST", 6) where parts[3] == "issue" && parts[5] == "transitions":
            guard let index = issues.firstIndex(where: { $0.key == parts[4] }) else { return missing }
            let id = (call.body["transition"] as? [String: Any])?["id"] as? String
            guard let step = workflow(issues[index].category).first(where: { $0.id == id }) else {
                return json(400, ["errorMessages": ["该流转当前不可用"], "errors": [:] as [String: Any]])
            }
            issues[index].status = step.status
            issues[index].category = step.category
            return .success(JiraResponse(status: 204, body: Data()))
        default:
            return missing
        }
    }

    private func viewedPage(_ call: Call) -> Result<JiraResponse, JiraFailure> {
        let size = max(1, call.body["maxResults"] as? Int ?? 50)
        var start = 0
        if let token = call.body["nextPageToken"] as? String {
            guard token.hasPrefix("page-"), let offset = Int(token.dropFirst(5)), offset <= viewedKeys.count else {
                return json(400, ["errorMessages": ["The provided next page token is invalid or expired."]])
            }
            start = offset
        }
        let end = min(viewedKeys.count, start + size)
        let from = repeatsAcrossPages ? max(0, start - 1) : start
        let rows = viewedKeys[from..<end].compactMap { key in issues.first { $0.key == key } }
        var object: [String: Any] = ["issues": rows.map(encode), "isLast": end >= viewedKeys.count]
        if end < viewedKeys.count { object["nextPageToken"] = "page-\(end)" }
        return json(200, object)
    }

    private struct Step {
        let id: String
        let name: String
        let status: String
        let category: String
        var hasScreen = false
    }

    private func workflow(_ category: String) -> [Step] {
        switch category {
        case "new": return [Step(id: "11", name: "开始开发", status: "开发中", category: "indeterminate")]
        case "indeterminate": return [
            Step(id: "21", name: "标记为已解决", status: "已解决", category: "done", hasScreen: true),
            Step(id: "12", name: "退回待办", status: "待办", category: "new"),
        ]
        default: return [Step(id: "13", name: "重新打开", status: "待办", category: "new")]
        }
    }

    private var missing: Result<JiraResponse, JiraFailure> {
        json(404, ["errorMessages": ["Issue does not exist or you do not have permission to see it."]])
    }

    private func encode(_ issue: Issue) -> [String: Any] {
        var fields: [String: Any] = [
            "summary": issue.summary,
            "issuetype": ["name": issue.type],
            "priority": ["name": issue.priority],
            "updated": issue.updated,
            "status": ["name": issue.status, "statusCategory": ["key": issue.category]],
        ]
        if let id = issue.assigneeID { fields["assignee"] = ["accountId": id, "displayName": issue.assignee] }
        if let id = issue.reporterID { fields["reporter"] = ["accountId": id, "displayName": "报告人"] }
        return ["key": issue.key, "fields": fields]
    }

    private func json(_ status: Int, _ object: [String: Any]) -> Result<JiraResponse, JiraFailure> {
        .success(JiraResponse(status: status, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data()))
    }
}

// MARK: - TinyPNG

final class MemorySecretStore: PluginSecretStore {
    var saved: Data?
    var failSave = false
    private(set) var loads = 0
    private(set) var saves = 0
    private(set) var clears = 0

    init(_ saved: Data? = nil) { self.saved = saved }

    func load() -> Data? {
        loads += 1
        return saved
    }

    func save(_ data: Data) -> Bool {
        saves += 1
        guard !failSave else { return false }
        saved = data
        return true
    }

    func clear() {
        clears += 1
        saved = nil
    }
}

final class MemoryTinyPasteboard: TinyPasteboard {
    var files: [URL] = []
    var failWrite = false
    private(set) var written: [[URL]] = []

    func fileURLs() -> [URL] { files }

    func write(_ urls: [URL]) -> Bool {
        guard !failWrite else { return false }
        written.append(urls)
        return true
    }
}

/// 内存中的假 Tinify：按官方接口的路径、状态码与响应头应答，不联网。
final class FakeTinyTransport: TinyTransport {
    struct Call {
        let method: String
        let host: String
        let path: String
        let authorization: String
        let contentType: String
        let upload: URL?
    }

    private final class Flag {
        var live = true
    }

    var validKey = "demo-key"
    /// 把上传的原图变成「压缩结果」。默认截短到三分之一，只适合合成的测试文件；
    /// 隔离演示改为原样返回，避免「覆盖原图」时把无效内容写回真实图片。
    var shrinker: (Data) -> Data = { $0.prefix(max(1, $0.count / 3)) }
    /// 返回非 nil 时替代默认应答。
    var override: ((Call) -> Result<TinyResponse, TinyFailure>?)?
    /// 为 true 时应答暂存，直到 flush()。
    var hold = false
    var delay: TimeInterval = 0
    /// 为 true 时取消不拦截应答，用于验证调用方自行丢弃过期应答。
    var ignoresCancel = false
    /// 本月已用压缩次数，随每次压缩递增。
    var used = 0
    private(set) var calls: [Call] = []
    private(set) var canceled = 0
    /// 同时进行的请求数峰值。
    private(set) var peak = 0
    private var inFlight = 0
    private var outputs: [String: Data] = [:]
    private var serial = 0
    private var pending: [() -> Void] = []

    var paths: [String] { calls.map { "\($0.method) \($0.path)" } }

    func send(_ request: URLRequest, upload: URL?,
              completion: @escaping (Result<TinyResponse, TinyFailure>) -> Void) -> TinyCancel {
        let call = Call(method: request.httpMethod ?? "GET", host: request.url?.host ?? "",
                        path: request.url?.path ?? "",
                        authorization: request.value(forHTTPHeaderField: "Authorization") ?? "",
                        contentType: request.value(forHTTPHeaderField: "Content-Type") ?? "", upload: upload)
        calls.append(call)
        inFlight += 1
        peak = max(peak, inFlight)
        let result = override?(call) ?? respond(call)
        let flag = Flag()
        let deliver = { [weak self] in
            guard flag.live else { return }
            flag.live = false
            self?.inFlight -= 1
            completion(result)
        }
        if hold { pending.append(deliver) } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: deliver)
        }
        return { [weak self] in
            guard let self = self, flag.live else { return }
            self.canceled += 1
            guard !self.ignoresCancel else { return }
            flag.live = false
            self.inFlight -= 1
        }
    }

    func flush() {
        let queued = pending
        pending = []
        queued.forEach { $0() }
    }

    private func respond(_ call: Call) -> Result<TinyResponse, TinyFailure> {
        guard call.authorization == "Basic " + Data("api:\(validKey)".utf8).base64EncodedString() else {
            return json(401, ["error": "Unauthorized", "message": "Credentials are invalid."])
        }
        if call.method == "POST", call.path == "/shrink" {
            guard let file = call.upload, let data = try? Data(contentsOf: file), !data.isEmpty else {
                return json(400, ["error": "InputMissing", "message": "Input file is empty"])
            }
            let output = shrinker(data)
            serial += 1
            used += 1
            let id = "out\(serial)"
            outputs[id] = output
            let address = "https://api.tinify.com/output/\(id)"
            return json(201, ["input": ["size": data.count, "type": call.contentType],
                              "output": ["size": output.count, "type": call.contentType, "url": address]],
                        extra: ["location": address])
        }
        if call.method == "GET", call.path.hasPrefix("/output/"),
           let data = outputs[String(call.path.dropFirst("/output/".count))] {
            return .success(TinyResponse(status: 200, headers: ["compression-count": "\(used)"], body: data))
        }
        return json(404, ["error": "NotFound", "message": "Not found."])
    }

    private func json(_ status: Int, _ object: [String: Any], extra: [String: String] = [:]) -> Result<TinyResponse, TinyFailure> {
        var headers = extra
        headers["compression-count"] = "\(used)"
        return .success(TinyResponse(status: status, headers: headers,
                                     body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data()))
    }
}

// MARK: - OCR

/// 合成的测试图片：纯色块，不含任何真实内容。
enum OCRSample {
    static func image(width: Int = 48, height: Int = 24) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 4, y: 4, width: width / 2, height: height / 3))
        return context.makeImage()!
    }

    static func png(width: Int = 48, height: Int = 24) -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(destination, image(width: width, height: height), nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    /// 一行文字对应的片段；row 从 0 起，自上而下。
    static func line(_ text: String, row: Int, x: Double = 0.1) -> OCRFragment {
        OCRFragment(text: text, x: x, y: 0.8 - Double(row) * 0.1, width: 0.3, height: 0.05)
    }
}

/// 内存中的假文字识别：返回预设片段，不调用 Vision。
final class FakeOCRRecognizer: OCRRecognizer {
    struct Call {
        let width: Int
        let height: Int
        let multilingual: Bool
    }

    private final class Flag {
        var live = true
    }

    /// 之后每次识别的应答；在调用时取值，可在两次识别之间修改。
    var result: Result<[OCRFragment], OCRFailure> = .success([])
    /// 为 true 时应答暂存，直到调用 flush()。
    var hold = false
    /// 为 true 时取消不生效，应答照常送达（模拟迟到的结果）。
    var ignoresCancel = false
    private(set) var calls: [Call] = []
    private(set) var canceled = 0
    private var pending: [() -> Void] = []

    func recognize(_ image: CGImage, multilingual: Bool,
                   completion: @escaping (Result<[OCRFragment], OCRFailure>) -> Void) -> OCRCancel {
        calls.append(Call(width: image.width, height: image.height, multilingual: multilingual))
        let result = self.result
        let flag = Flag()
        let deliver = {
            guard flag.live else { return }
            flag.live = false
            completion(result)
        }
        if hold { pending.append(deliver) } else { DispatchQueue.main.async(execute: deliver) }
        return { [weak self] in
            guard let self = self, flag.live else { return }
            self.canceled += 1
            if !self.ignoresCancel { flag.live = false }
        }
    }

    func flush() {
        let queued = pending
        pending = []
        queued.forEach { $0() }
    }
}

/// 内存中的假剪贴板，并记录插件对它的每一次访问。
final class MemoryOCRPasteboard: OCRPasteboard {
    var failWrite = false
    /// 任何访问（变更计数、类型、内容、写入）的次数。
    private(set) var touches = 0
    /// 读取图片内容的次数。
    private(set) var reads = 0
    private(set) var written: [String] = []
    private var count = 0
    private var held: OCRInput?
    private var imageType = false

    /// 放入一张图片（复制了图片或截图）。
    func put(_ input: OCRInput) {
        count += 1
        held = input
        imageType = true
    }

    /// 放入纯文字。
    func putText() {
        count += 1
        held = nil
        imageType = false
    }

    /// 类型像图片但读不出来（例如在访达复制了一个非图片文件）。
    func putUnreadable() {
        count += 1
        held = nil
        imageType = true
    }

    var changeCount: Int {
        touches += 1
        return count
    }

    var mayHoldImage: Bool {
        touches += 1
        return imageType
    }

    func image() -> OCRInput? {
        touches += 1
        reads += 1
        return held
    }

    func write(_ text: String) -> Bool {
        touches += 1
        guard !failWrite else { return false }
        count += 1
        held = nil
        imageType = false
        written.append(text)
        return true
    }
}

// MARK: - JSON 编辑器

/// 内存中的历史存储，并记录读写次数。
final class MemoryJSONHistoryStore: JSONHistoryStore {
    var records: [JSONRecord]
    var failSave = false
    private(set) var loads = 0
    private(set) var saves = 0

    init(_ records: [JSONRecord] = []) { self.records = records }

    func load() -> [JSONRecord] {
        loads += 1
        return records
    }

    func save(_ records: [JSONRecord]) -> Bool {
        saves += 1
        guard !failSave else { return false }
        self.records = records
        return true
    }
}

// MARK: - AI 模型

/// 按服务商分开的内存凭据，并记录是否被访问过。
final class MemoryAISecrets {
    private(set) var stores: [String: MemorySecretStore] = [:]
    /// 为 true 时保存一律失败（模拟钥匙串被拒）。
    var failSave = false
    /// 取用凭据存储的次数：进入插件或设置页之前应为 0。
    private(set) var requests = 0

    func store(_ provider: String) -> PluginSecretStore {
        requests += 1
        let store = stores[provider] ?? MemorySecretStore()
        store.failSave = failSave
        stores[provider] = store
        return store
    }

    func saved(_ provider: String) -> String? {
        stores[provider]?.saved.flatMap { String(data: $0, encoding: .utf8) }
    }
}

/// 内存中的假模型服务：按 OpenAI 兼容与 Anthropic 两种协议的形状应答，不联网。
final class FakeAITransport: AITransport {
    struct Call {
        let method: String
        let url: String
        let host: String
        let path: String
        let headers: [String: String]
        let body: [String: Any]

        /// 请求里的系统提示词（两种协议位置不同）。
        var system: String {
            if let system = body["system"] as? String { return system }
            let messages = body["messages"] as? [[String: Any]] ?? []
            return messages.first { $0["role"] as? String == "system" }?["content"] as? String ?? ""
        }

        /// 请求里的用户内容。
        var user: String {
            let messages = body["messages"] as? [[String: Any]] ?? []
            return messages.last { $0["role"] as? String == "user" }?["content"] as? String ?? ""
        }
    }

    /// 模型回答的文字。
    var reply = "好的"
    /// 返回非 nil 时按请求内容决定回答的文字。
    var responder: ((Call) -> String?)?
    /// 返回非 nil 时替代默认应答。
    var override: ((Call) -> Result<AIResponse, AIFailure>?)?
    var modelNames = ["glm-4.7-flash", "glm-4-plus", "glm-4.7-flash"]
    /// 为 true 时应答暂存，直到 flush()；用于验证取消与过期回调被丢弃。
    var hold = false
    var delay: TimeInterval = 0
    private(set) var calls: [Call] = []
    private var pending: [() -> Void] = []

    func send(_ request: URLRequest, completion: @escaping (Result<AIResponse, AIFailure>) -> Void) {
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let call = Call(method: request.httpMethod ?? "GET", url: request.url?.absoluteString ?? "",
                        host: request.url?.host ?? "", path: request.url?.path ?? "",
                        headers: request.allHTTPHeaderFields ?? [:], body: body)
        calls.append(call)
        let result = override?(call) ?? .success(respond(call))
        let deliver = { completion(result) }
        if hold { pending.append(deliver) }
        else if delay > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: deliver) }
        else { DispatchQueue.main.async(execute: deliver) }
    }

    func flush() {
        let queued = pending
        pending = []
        queued.forEach { $0() }
    }

    static func json(_ status: Int, _ object: Any) -> AIResponse {
        AIResponse(status: status, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }

    private func respond(_ call: Call) -> AIResponse {
        let text = responder?(call) ?? reply
        if call.path.hasSuffix("/models") {
            return Self.json(200, ["data": modelNames.map { ["id": $0] }])
        }
        if call.path.hasSuffix("/v1/messages") {
            return Self.json(200, ["content": [["type": "text", "text": text]], "stop_reason": "end_turn"])
        }
        if call.path.hasSuffix("/chat/completions") {
            return Self.json(200, ["choices": [["message": ["role": "assistant", "content": text]]]])
        }
        return Self.json(404, ["error": ["message": "not found"]])
    }
}

// MARK: - 待办

/// 内存中的待办存储，并记录读写次数。
final class MemoryTodoStore: TodoStore {
    var state: TodoLoad
    var failSave = false
    private(set) var loads = 0
    private(set) var saves = 0

    init(_ state: TodoLoad = .none) { self.state = state }

    var data: TodoData? {
        if case .data(let data) = state { return data }
        return nil
    }

    func load() -> TodoLoad {
        loads += 1
        return state
    }

    func save(_ data: TodoData) -> Bool {
        saves += 1
        guard !failSave else { return false }
        state = .data(data)
        return true
    }
}

// MARK: - 最近使用的应用

/// 内存中的应用清单，并记录查询次数。
final class FakeAppCatalog: AppCatalog {
    var apps: [LauncherApp]
    /// 为 true 时结果暂存，直到 flush()。
    var hold = false
    private(set) var loads = 0
    private var pending: [() -> Void] = []

    init(_ apps: [LauncherApp] = []) { self.apps = apps }

    func load(completion: @escaping ([LauncherApp]) -> Void) {
        loads += 1
        let found = apps
        if hold { pending.append { completion(found) } } else { completion(found) }
    }

    func flush() {
        let queued = pending
        pending = []
        queued.forEach { $0() }
    }
}

// MARK: - 首页的剪贴板图片

/// 内存中的假剪贴板（首页用），并记录每一次访问。
final class MemoryPanelClipboard: PanelClipboard {
    /// 任何访问（变更计数或内容）的次数。
    private(set) var touches = 0
    /// 读取内容的次数。
    private(set) var reads = 0
    private var count = 0
    private var held: PanelClip?

    /// 复制了一张图片或截图。
    func putImage() {
        count += 1
        held = PanelClip(thumbnail: NSImage(size: NSSize(width: 8, height: 8)), label: "剪贴板图片")
    }

    /// 在访达复制了一个图片文件：只有文件名，没有缩略图。
    func putFile(_ name: String) {
        count += 1
        held = PanelClip(thumbnail: nil, label: name)
    }

    /// 复制了文字等不是图片的内容。
    func putText() {
        count += 1
        held = nil
    }

    var changeCount: Int {
        touches += 1
        return count
    }

    func image() -> PanelClip? {
        touches += 1
        reads += 1
        return held
    }
}

final class MemoryTranslateClipboard: TranslateClipboard {
    var text: String? { didSet { count += 1 } }
    private var count = 0
    private(set) var touches = 0
    private(set) var reads = 0
    var changeCount: Int { touches += 1; return count }
    func plainText() -> String? { reads += 1; return text }
}

/// 仅模拟图片列表、另存与定位，不访问文件、系统剪贴板或访达。
final class MemoryConversion {
    let folder = URL(fileURLWithPath: "/demo", isDirectory: true)
    var fail = false
    var delay: UInt64 = 0
    var touches = 0
    var io: ConversionIO {
        ConversionIO(choose: {
            self.touches += 1
            return ["示例.png", "插图.jpg"].map { self.folder.appendingPathComponent($0) }
        }, paste: {
            self.touches += 1
            return [.clipboard(Data([1, 2]))]
        }, folder: {
            self.touches += 1
            return self.folder
        }, convert: { input, _, to, directory in
            if self.delay > 0 { try? await Task.sleep(nanoseconds: self.delay) }
            if self.fail && input.name == "插图.jpg" { throw ConversionFailure.encode }
            return directory.appendingPathComponent(input.name).deletingPathExtension().appendingPathExtension(to.suffix)
        }, reveal: { _ in self.touches += 1 })
    }
}
