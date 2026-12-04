import SwiftUI
import AppKit
import Combine

// MARK: - Jira 插件
//
// 通过 Jira Cloud REST API v3 查看分配给自己的任务与 Bug、最近查看过的任务，并直接流转状态。
//
// 隐私与安全边界：
//   · API Token 只保存在本机钥匙串，或由用户自行管理的环境变量提供；不写入文件、日志或诊断包；
//   · 任务内容只存在于内存，不落盘；
//   · 只向用户填写的 https 站点发请求，并拒绝一切重定向，Authorization 不会被带到其他主机；
//   · 用户进入插件前不读取钥匙串、不联网。

// MARK: 模型

enum JiraSite {
    /// 归一化为 https://host[:port]。只接受 https；丢弃路径与查询，拒绝内嵌凭据。
    static func normalize(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard let parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil,
              let host = parts.host?.lowercased(), host.contains("."),
              host.range(of: "^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$", options: .regularExpression) != nil else { return nil }
        if let port = parts.port, port != 443 { return "https://\(host):\(port)" }
        return "https://\(host)"
    }

    /// 形如 PIX-123 的任务单号；项目键至少两位，避免与账号字母等短输入混淆。
    static func issueKey(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard text.range(of: "^[A-Z][A-Z0-9_]{1,19}-[0-9]{1,9}$", options: .regularExpression) != nil else { return nil }
        return text
    }
}

struct JiraCredentials: Codable, Equatable {
    let site: String
    let email: String
    let token: String

    var authorization: String {
        "Basic " + Data("\(email):\(token)".utf8).base64EncodedString()
    }
}

struct JiraUser: Equatable {
    let accountID: String
    let displayName: String
}

struct JiraIssue: Identifiable, Equatable {
    let key: String
    let summary: String
    let type: String
    let status: String
    /// Jira 状态分类：new / indeterminate / done。
    let category: String
    let priority: String
    let assigneeID: String?
    let assignee: String
    let reporterID: String?
    /// yyyy-MM-dd。
    let updated: String

    var id: String { key }

    /// 类型名称因站点与语言而异，按常见命名识别。
    var isBug: Bool {
        let name = type.lowercased()
        return ["bug", "defect", "缺陷", "故障"].contains { name.contains($0) }
    }
}

struct JiraTransition: Identifiable, Equatable {
    let id: String
    let name: String
    /// 流转后的状态名称。
    let target: String
    /// 流转带有填写界面，直接流转可能因缺少必填字段被拒绝。
    let hasScreen: Bool
}

enum JiraFailure: Error, Equatable {
    case unauthorized
    case forbidden
    case notFound
    case rateLimited
    case rejected(String)
    case server(Int)
    case transport(String)
    case malformed

    var message: String {
        switch self {
        case .unauthorized: return "认证失败，请检查站点、邮箱与 API Token"
        case .forbidden: return "当前账号没有权限执行此操作"
        case .notFound: return "未找到对应的任务，或当前账号无权查看"
        case .rateLimited: return "请求过于频繁，请稍后再试"
        case .rejected(let detail): return detail.isEmpty ? "Jira 拒绝了本次请求" : "Jira 拒绝了本次请求：\(detail)"
        case .server(let code): return "Jira 服务暂时不可用（HTTP \(code)）"
        case .transport(let detail): return "无法连接 Jira：\(detail)"
        case .malformed: return "Jira 返回了无法识别的数据"
        }
    }
}

// MARK: 凭据

protocol JiraCredentialStore {
    func load() -> JiraCredentials?
    func save(_ credentials: JiraCredentials) -> Bool
    func clear()
}

/// 登录钥匙串中的一条通用密码项，内容为凭据的 JSON。
struct KeychainJiraCredentialStore: JiraCredentialStore {
    private let secrets: PluginSecretStore = KeychainSecretStore(
        service: "local.claude-switcher.plugin.jira", account: "credentials", label: "Claude 切换器 · Jira 插件")

    func load() -> JiraCredentials? {
        secrets.load().flatMap { try? JSONDecoder().decode(JiraCredentials.self, from: $0) }
    }

    func save(_ credentials: JiraCredentials) -> Bool {
        guard let data = try? JSONEncoder().encode(credentials) else { return false }
        return secrets.save(data)
    }

    func clear() {
        secrets.clear()
    }
}

enum JiraEnvironment {
    /// 从环境变量读取凭据；三项齐全且站点合法才返回。
    static func credentials(_ environment: [String: String]) -> JiraCredentials? {
        func value(_ names: [String]) -> String? {
            for name in names {
                if let text = environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    return text
                }
            }
            return nil
        }
        guard let site = value(["JIRA_BASE_URL"]).flatMap({ JiraSite.normalize($0) }),
              let email = value(["ATLASSIAN_EMAIL", "JIRA_EMAIL"]),
              let token = value(["ATLASSIAN_API_TOKEN", "JIRA_API_TOKEN", "ATLASSIAN_MCP_TOKEN"]) else { return nil }
        return JiraCredentials(site: site, email: email, token: token)
    }
}

// MARK: 网络

struct JiraResponse {
    let status: Int
    let body: Data
}

protocol JiraTransport: AnyObject {
    /// completion 必须在主线程回调。
    func send(_ request: URLRequest, completion: @escaping (Result<JiraResponse, JiraFailure>) -> Void)
}

/// 临时会话：不保存 Cookie 与缓存；拒绝一切重定向。
final class URLSessionJiraTransport: NSObject, JiraTransport, URLSessionTaskDelegate {
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    func send(_ request: URLRequest, completion: @escaping (Result<JiraResponse, JiraFailure>) -> Void) {
        session.dataTask(with: request) { data, response, error in
            let result: Result<JiraResponse, JiraFailure>
            if let http = response as? HTTPURLResponse {
                result = .success(JiraResponse(status: http.statusCode, body: data ?? Data()))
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

private struct JiraUserDTO: Decodable {
    let accountId: String?
    let displayName: String?
}

private struct JiraNamedDTO: Decodable {
    let name: String?
}

private struct JiraCategoryDTO: Decodable {
    let key: String?
}

private struct JiraStatusDTO: Decodable {
    let name: String?
    let statusCategory: JiraCategoryDTO?
}

private struct JiraFieldsDTO: Decodable {
    let summary: String?
    let status: JiraStatusDTO?
    let issuetype: JiraNamedDTO?
    let priority: JiraNamedDTO?
    let assignee: JiraUserDTO?
    let reporter: JiraUserDTO?
    let updated: String?
}

private struct JiraIssueDTO: Decodable {
    let key: String
    let fields: JiraFieldsDTO?

    var issue: JiraIssue {
        JiraIssue(key: key,
                  summary: fields?.summary ?? "",
                  type: fields?.issuetype?.name ?? "",
                  status: fields?.status?.name ?? "",
                  category: fields?.status?.statusCategory?.key ?? "",
                  priority: fields?.priority?.name ?? "",
                  assigneeID: fields?.assignee?.accountId,
                  assignee: fields?.assignee?.displayName ?? "未分配",
                  reporterID: fields?.reporter?.accountId,
                  updated: String((fields?.updated ?? "").prefix(10)))
    }
}

private struct JiraSearchDTO: Decodable {
    let issues: [JiraIssueDTO]
    let isLast: Bool?
    let nextPageToken: String?
}

private struct JiraTransitionDTO: Decodable {
    let id: String
    let name: String?
    let to: JiraStatusDTO?
    let hasScreen: Bool?
}

private struct JiraTransitionsDTO: Decodable {
    let transitions: [JiraTransitionDTO]
}

struct JiraIssuePage: Equatable {
    let issues: [JiraIssue]
    /// 结果超过一页，只取了最近更新的部分。
    let truncated: Bool
    /// 读取下一页用的令牌；没有下一页时为 nil。
    var next: String? = nil
}

struct JiraClient {
    static let fields = ["summary", "status", "issuetype", "priority", "assignee", "reporter", "updated"]
    static let openJQL = "(assignee = currentUser() OR reporter = currentUser()) AND statusCategory != Done ORDER BY updated DESC"
    static let pageSize = 100
    /// Jira 自带的「最近查看」筛选器：当前账号查看过的任务，最近查看的在前。
    static let viewedJQL = "issuekey in issueHistory() ORDER BY lastViewed DESC"
    static let viewedPageSize = 20

    let credentials: JiraCredentials
    let transport: JiraTransport

    func myself(done: @escaping (Result<JiraUser, JiraFailure>) -> Void) {
        perform(request("GET", "/rest/api/3/myself"), done: done) { data in
            guard let dto = try? JSONDecoder().decode(JiraUserDTO.self, from: data),
                  let accountID = dto.accountId, !accountID.isEmpty else { return nil }
            return JiraUser(accountID: accountID, displayName: dto.displayName ?? "")
        }
    }

    /// 我负责或我报告、且尚未完成的任务，按最近更新排序。
    func openIssues(done: @escaping (Result<JiraIssuePage, JiraFailure>) -> Void) {
        search(jql: Self.openJQL, size: Self.pageSize, after: nil, done: done)
    }

    /// 我最近查看过的任务，分页读取；token 为上一页返回的令牌，第一页传 nil。
    func viewedIssues(after token: String?, done: @escaping (Result<JiraIssuePage, JiraFailure>) -> Void) {
        search(jql: Self.viewedJQL, size: Self.viewedPageSize, after: token, done: done)
    }

    private func search(jql: String, size: Int, after token: String?,
                        done: @escaping (Result<JiraIssuePage, JiraFailure>) -> Void) {
        var body: [String: Any] = ["jql": jql, "fields": Self.fields, "maxResults": size]
        if let token = token { body["nextPageToken"] = token }
        perform(request("POST", "/rest/api/3/search/jql", body: body), done: done) { data in
            guard let dto = try? JSONDecoder().decode(JiraSearchDTO.self, from: data) else { return nil }
            let next = dto.isLast == true ? nil : dto.nextPageToken.flatMap { $0.isEmpty ? nil : $0 }
            return JiraIssuePage(issues: dto.issues.map { $0.issue }, truncated: dto.isLast == false, next: next)
        }
    }

    func issue(_ key: String, done: @escaping (Result<JiraIssue, JiraFailure>) -> Void) {
        let query = [URLQueryItem(name: "fields", value: Self.fields.joined(separator: ","))]
        perform(request("GET", "/rest/api/3/issue/\(key)", query: query), done: done) { data in
            (try? JSONDecoder().decode(JiraIssueDTO.self, from: data))?.issue
        }
    }

    func transitions(_ key: String, done: @escaping (Result<[JiraTransition], JiraFailure>) -> Void) {
        perform(request("GET", "/rest/api/3/issue/\(key)/transitions"), done: done) { data in
            guard let dto = try? JSONDecoder().decode(JiraTransitionsDTO.self, from: data) else { return nil }
            return dto.transitions.map {
                JiraTransition(id: $0.id, name: $0.name ?? $0.to?.name ?? $0.id,
                               target: $0.to?.name ?? "", hasScreen: $0.hasScreen ?? false)
            }
        }
    }

    func transition(_ key: String, to id: String, done: @escaping (Result<Bool, JiraFailure>) -> Void) {
        let body: [String: Any] = ["transition": ["id": id]]
        perform(request("POST", "/rest/api/3/issue/\(key)/transitions", body: body), done: done) { _ in true }
    }

    private func request(_ method: String, _ path: String, query: [URLQueryItem] = [], body: [String: Any]? = nil) -> URLRequest? {
        guard var parts = URLComponents(string: credentials.site) else { return nil }
        parts.path = path
        if !query.isEmpty { parts.queryItems = query }
        guard let url = parts.url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(credentials.authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body = body {
            guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
            request.httpBody = data
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func perform<Value>(_ request: URLRequest?, done: @escaping (Result<Value, JiraFailure>) -> Void,
                                decode: @escaping (Data) -> Value?) {
        guard let request = request else { done(.failure(.malformed)); return }
        transport.send(request) { result in
            switch result {
            case .failure(let failure):
                done(.failure(failure))
            case .success(let response):
                if let failure = Self.failure(for: response) {
                    done(.failure(failure))
                } else if let value = decode(response.body) {
                    done(.success(value))
                } else {
                    done(.failure(.malformed))
                }
            }
        }
    }

    static func failure(for response: JiraResponse) -> JiraFailure? {
        switch response.status {
        case 200..<300: return nil
        case 300..<400: return .rejected("站点地址发生了跳转，请填写最终的 Jira 地址")
        case 401: return .unauthorized
        case 403: return .forbidden
        case 404: return .notFound
        case 429: return .rateLimited
        case 500...: return .server(response.status)
        default: return .rejected(detail(response.body))
        }
    }

    /// 提取 Jira 的错误说明；限制长度，避免把整段响应放进界面。
    static func detail(_ body: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return "" }
        var parts = object["errorMessages"] as? [String] ?? []
        if let errors = object["errors"] as? [String: Any] {
            parts += errors.keys.sorted().compactMap { errors[$0] as? String }
        }
        return String(parts.joined(separator: "；").prefix(200))
    }
}

// MARK: 插件

final class JiraPlugin: ObservableObject, SwitcherPlugin {
    enum Connection: Equatable {
        /// 尚未进入过插件：没有读取任何凭据。
        case idle
        case disconnected
        case connecting
        /// 已保存凭据但连接失败，可重试。
        case failed(String)
        case connected(JiraUser)
    }

    enum Source: String {
        case keychain
        case environment
    }

    enum Filter: String, CaseIterable, Identifiable {
        case mine = "我负责的"
        case active = "进行中"
        case todo = "待办"
        case bugs = "Bug"
        case reported = "我报告的"
        /// Jira 的「最近查看」：单独分页读取，不限于未完成的任务。
        case viewed = "最近查看"

        var id: String { rawValue }
    }

    static let sourceKey = "plugin.jira.source"
    static let staleAfter: TimeInterval = 60
    /// 「最近查看」最多保留在内存里的条数。
    static let maxViewed = 500

    let id = "jira"
    let title = "Jira 任务"
    let summary = "查看分配给你的任务、Bug 与最近查看的任务，并直接流转状态"
    let icon = "checklist"
    let keywords = "jira atlassian 任务 工单 需求 bug 缺陷 issue task"
    let searchPlaceholder = "筛选任务，或输入单号后回车查找…"
    var onChange: (() -> Void)?

    @Published private(set) var connection: Connection = .idle
    /// 正在用已保存的凭据恢复连接（区别于表单提交）。
    @Published private(set) var restoring = false
    @Published private(set) var site = ""
    @Published private(set) var source: Source = .keychain
    @Published private(set) var issues: [JiraIssue] = []
    @Published private(set) var truncated = false
    @Published private(set) var loading = false
    /// 「最近查看」已读取的部分，按查看时间排序。
    @Published private(set) var viewed: [JiraIssue] = []
    @Published private(set) var viewedLoading = false
    /// 「最近查看」还有下一页，滚动到末尾时继续读取。
    @Published private(set) var viewedHasMore = false
    @Published private(set) var message = ""
    @Published private(set) var messageIsError = false
    @Published private(set) var expandedKey: String?
    @Published private(set) var transitions: [JiraTransition] = []
    @Published private(set) var transitionsLoading = false
    @Published private(set) var transitioning = false
    @Published private(set) var lookedUp: JiraIssue?
    @Published var filter: Filter = .mine {
        didSet { if filter == .viewed, oldValue != .viewed { loadViewedIfNeeded() } }
    }
    @Published var siteInput = ""
    @Published var emailInput = ""
    @Published var tokenInput = ""

    private let store: JiraCredentialStore
    private let transport: JiraTransport
    private let environment: [String: String]
    private let preferences: UserDefaults?
    private let opener: (URL) -> Void
    private let now: () -> Date
    private var client: JiraClient?
    /// 连接代次：断开或重连后，旧请求的回调一律丢弃。
    private var generation = 0
    private var reloadSerial = 0
    private var loadedAt: Date?
    private var viewedNext: String?
    private var viewedLoadedAt: Date?
    private var viewedSerial = 0
    private var pendingLookup: String?
    private var subscription: AnyCancellable?

    init(store: JiraCredentialStore, transport: JiraTransport, environment: [String: String],
         preferences: UserDefaults?, opener: @escaping (URL) -> Void, now: @escaping () -> Date = Date.init) {
        self.store = store
        self.transport = transport
        self.environment = environment
        self.preferences = preferences
        self.opener = opener
        self.now = now
        subscription = objectWillChange.sink { [weak self] _ in self?.onChange?() }
    }

    static func live() -> JiraPlugin {
        JiraPlugin(store: KeychainJiraCredentialStore(), transport: URLSessionJiraTransport(),
                   environment: ProcessInfo.processInfo.environment, preferences: .standard,
                   opener: { _ = NSWorkspace.shared.open($0) })
    }

    // MARK: SwitcherPlugin

    var badge: String? {
        guard case .connected = connection else { return nil }
        let active = count(.active)
        return active > 0 ? String(min(active, 99)) : nil
    }

    func claims(query: String) -> Bool { JiraSite.issueKey(query) != nil }

    func activate(query: String) {
        pendingLookup = JiraSite.issueKey(query)
        switch connection {
        case .idle: restore()
        case .connected:
            if isStale { reload() }
            loadViewedIfNeeded()
            runPendingLookup()
        case .disconnected, .connecting, .failed: break
        }
    }

    func submit(query: String) {
        guard let key = JiraSite.issueKey(query) else { return }
        pendingLookup = key
        runPendingLookup()
    }

    func makeView(query: Binding<String>) -> AnyView {
        AnyView(JiraPluginView(plugin: self, query: query))
    }

    // MARK: 连接

    var environmentAvailable: Bool { JiraEnvironment.credentials(environment) != nil }

    /// 首次进入插件时才读取保存的凭据。
    func restore() {
        guard connection != .connecting else { return }
        let saved = Source(rawValue: preferences?.string(forKey: Self.sourceKey) ?? "") ?? .keychain
        let credentials = saved == .environment ? JiraEnvironment.credentials(environment) : store.load()
        guard let credentials = credentials else {
            connection = .disconnected
            if saved == .environment { setMessage("未读取到 Jira 环境变量，请重新连接", error: true) }
            return
        }
        siteInput = credentials.site
        emailInput = credentials.email
        connect(credentials, source: saved, persist: false)
    }

    func connectFromForm() {
        guard connection != .connecting else { return }
        guard let site = JiraSite.normalize(siteInput) else {
            setMessage("请填写 https 的 Jira 站点地址，例如 your-team.atlassian.net", error: true)
            return
        }
        let email = emailInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard email.contains("@"), !token.isEmpty else {
            setMessage("请填写 Atlassian 邮箱与 API Token", error: true)
            return
        }
        connect(JiraCredentials(site: site, email: email, token: token), source: .keychain, persist: true)
    }

    func connectFromEnvironment() {
        guard connection != .connecting, let credentials = JiraEnvironment.credentials(environment) else { return }
        connect(credentials, source: .environment, persist: true)
    }

    /// 断开并删除本机保存的凭据。
    func disconnect() {
        generation += 1
        store.clear()
        preferences?.removeObject(forKey: Self.sourceKey)
        let usedEnvironment = source == .environment
        client = nil
        issues = []
        truncated = false
        loading = false
        viewed = []
        viewedLoading = false
        viewedHasMore = false
        viewedNext = nil
        viewedLoadedAt = nil
        lookedUp = nil
        pendingLookup = nil
        loadedAt = nil
        collapse()
        transitioning = false
        restoring = false
        tokenInput = ""
        site = ""
        source = .keychain
        connection = .disconnected
        setMessage(usedEnvironment ? "已断开连接；环境变量仍由你自行管理" : "已断开连接，本机保存的凭据已删除")
    }

    private func connect(_ credentials: JiraCredentials, source: Source, persist: Bool) {
        generation += 1
        let token = generation
        let candidate = JiraClient(credentials: credentials, transport: transport)
        restoring = !persist
        connection = .connecting
        setMessage("")
        candidate.myself { [weak self] result in
            guard let self = self, self.generation == token else { return }
            self.restoring = false
            switch result {
            case .failure(let failure):
                // 表单提交失败留在表单；恢复连接时网络类失败保留凭据并允许重试。
                if persist || failure == .unauthorized {
                    self.connection = .disconnected
                    self.setMessage(failure.message, error: true)
                } else {
                    self.connection = .failed(failure.message)
                }
            case .success(let user):
                if persist {
                    if source == .keychain, !self.store.save(credentials) {
                        self.connection = .disconnected
                        self.setMessage("无法写入钥匙串，凭据未保存", error: true)
                        return
                    }
                    self.preferences?.set(source.rawValue, forKey: Self.sourceKey)
                }
                self.client = candidate
                self.site = credentials.site
                self.source = source
                self.tokenInput = ""
                self.connection = .connected(user)
                self.reload()
                self.loadViewedIfNeeded()
                self.runPendingLookup()
            }
        }
    }

    // MARK: 任务

    private var accountID: String? {
        if case .connected(let user) = connection { return user.accountID }
        return nil
    }

    private var isStale: Bool {
        guard let loadedAt = loadedAt else { return true }
        return now().timeIntervalSince(loadedAt) > Self.staleAfter
    }

    func matches(_ issue: JiraIssue, _ filter: Filter) -> Bool {
        let mine = issue.assigneeID != nil && issue.assigneeID == accountID
        switch filter {
        case .mine: return mine
        case .active: return mine && issue.category == "indeterminate"
        case .todo: return mine && issue.category == "new"
        case .bugs: return issue.isBug
        case .reported: return issue.reporterID != nil && issue.reporterID == accountID
        case .viewed: return viewed.contains { $0.key == issue.key }
        }
    }

    func count(_ filter: Filter) -> Int {
        filter == .viewed ? viewed.count : issues.filter { matches($0, filter) }.count
    }

    /// 筛选标签上的数量。「最近查看」读取之前不显示数量，还有下一页时带「+」。
    func countLabel(_ filter: Filter) -> String {
        guard filter == .viewed else { return String(count(filter)) }
        guard viewedLoadedAt != nil else { return "" }
        return "\(viewed.count)\(viewedHasMore ? "+" : "")"
    }

    /// 无搜索词时按当前筛选显示；有搜索词时在全部已加载任务中按单号与标题查找。
    func visible(query: String) -> [JiraIssue] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return filter == .viewed ? viewed : issues.filter { matches($0, filter) } }
        let hit: (JiraIssue) -> Bool = { ($0.key + " " + $0.summary).localizedCaseInsensitiveContains(term) }
        var rows = issues.filter(hit)
        rows += viewed.filter { issue in hit(issue) && !rows.contains { $0.key == issue.key } }
        if let extra = lookedUp, JiraSite.issueKey(term) == extra.key, !rows.contains(where: { $0.key == extra.key }) {
            rows.insert(extra, at: 0)
        }
        return rows
    }

    func reload() {
        guard let client = client, case .connected = connection else { return }
        reloadSerial += 1
        let serial = reloadSerial
        let token = generation
        loading = true
        client.openIssues { [weak self] result in
            guard let self = self, self.generation == token, self.reloadSerial == serial else { return }
            self.loading = false
            switch result {
            case .failure(let failure):
                self.setMessage(failure.message, error: true)
            case .success(let page):
                self.issues = page.issues
                self.truncated = page.truncated
                self.loadedAt = self.now()
                if self.messageIsError { self.setMessage("") }
                if let key = self.expandedKey, self.lookedUp?.key != key,
                   !page.issues.contains(where: { $0.key == key }), !self.viewed.contains(where: { $0.key == key }) {
                    self.collapse()
                }
            }
        }
    }

    /// 刷新按钮：重读未完成的任务；正在看「最近查看」时从第一页重读，否则下次切过去时再读。
    func refresh() {
        reload()
        if filter == .viewed { loadViewed(reset: true) } else { viewedLoadedAt = nil }
    }

    /// 首次切到「最近查看」，或上次读取已超过一分钟时，读取第一页。
    private func loadViewedIfNeeded() {
        guard filter == .viewed, !viewedLoading else { return }
        if let loadedAt = viewedLoadedAt, now().timeIntervalSince(loadedAt) <= Self.staleAfter { return }
        loadViewed(reset: true)
    }

    /// 列表滚动到末尾时调用：读取「最近查看」的下一页。
    func loadMoreViewed() {
        guard filter == .viewed, viewedHasMore, !viewedLoading else { return }
        loadViewed(reset: false)
    }

    private func loadViewed(reset: Bool) {
        guard let client = client, case .connected = connection else { return }
        if !reset && viewedNext == nil { return }
        viewedSerial += 1
        let serial = viewedSerial
        let token = generation
        viewedLoading = true
        client.viewedIssues(after: reset ? nil : viewedNext) { [weak self] result in
            guard let self = self, self.generation == token, self.viewedSerial == serial else { return }
            self.viewedLoading = false
            switch result {
            case .failure(let failure):
                self.setMessage(failure.message, error: true)
            case .success(let page):
                // 翻页期间又查看了别的任务时，后面的页可能带回已有的任务，按单号去重。
                var rows = reset ? [] : self.viewed
                var seen = Set(rows.map { $0.key })
                rows += page.issues.filter { seen.insert($0.key).inserted }
                self.viewed = Array(rows.prefix(Self.maxViewed))
                self.viewedNext = page.next
                self.viewedHasMore = page.next != nil && rows.count < Self.maxViewed
                if reset { self.viewedLoadedAt = self.now() }
                if self.messageIsError { self.setMessage("") }
                if reset, let key = self.expandedKey, self.lookedUp?.key != key,
                   !self.issues.contains(where: { $0.key == key }), !self.viewed.contains(where: { $0.key == key }) {
                    self.collapse()
                }
            }
        }
    }

    /// 流转后只重读这一条，保留「最近查看」已经读取的各页。
    private func refreshViewed(_ key: String) {
        guard let client = client, viewed.contains(where: { $0.key == key }) else { return }
        let token = generation
        client.issue(key) { [weak self] result in
            guard let self = self, self.generation == token, case .success(let issue) = result,
                  let index = self.viewed.firstIndex(where: { $0.key == key }) else { return }
            self.viewed[index] = issue
        }
    }

    /// 展开或收起一条任务；展开时读取可用的流转。
    func toggle(_ key: String) {
        if expandedKey == key { collapse(); return }
        collapse()
        guard let client = client else { return }
        expandedKey = key
        transitionsLoading = true
        let token = generation
        client.transitions(key) { [weak self] result in
            guard let self = self, self.generation == token, self.expandedKey == key else { return }
            self.transitionsLoading = false
            switch result {
            case .failure(let failure): self.setMessage("\(key)：\(failure.message)", error: true)
            case .success(let list): self.transitions = list
            }
        }
    }

    func perform(_ transition: JiraTransition, on key: String) {
        guard let client = client, !transitioning else { return }
        transitioning = true
        let token = generation
        client.transition(key, to: transition.id) { [weak self] result in
            guard let self = self, self.generation == token else { return }
            self.transitioning = false
            switch result {
            case .failure(let failure):
                let hint = transition.hasScreen ? "；该流转需要填写额外信息，请在浏览器中完成" : ""
                self.setMessage("\(key) 流转失败：\(failure.message)\(hint)", error: true)
            case .success:
                let target = transition.target.isEmpty ? transition.name : transition.target
                self.setMessage("\(key) 已流转为「\(target)」")
                self.collapse()
                if self.lookedUp?.key == key { self.refreshLookedUp(key) }
                self.refreshViewed(key)
                self.reload()
            }
        }
    }

    func open(_ key: String) {
        guard !site.isEmpty, JiraSite.issueKey(key) == key, let url = URL(string: "\(site)/browse/\(key)") else { return }
        opener(url)
    }

    private func collapse() {
        expandedKey = nil
        transitions = []
        transitionsLoading = false
    }

    private func runPendingLookup() {
        guard let key = pendingLookup, client != nil, case .connected = connection else { return }
        pendingLookup = nil
        if issues.contains(where: { $0.key == key }) { return }
        refreshLookedUp(key)
    }

    private func refreshLookedUp(_ key: String) {
        guard let client = client else { return }
        let token = generation
        client.issue(key) { [weak self] result in
            guard let self = self, self.generation == token else { return }
            switch result {
            case .failure(let failure): self.setMessage("\(key)：\(failure.message)", error: true)
            case .success(let issue): self.lookedUp = issue
            }
        }
    }

    private func setMessage(_ text: String, error: Bool = false) {
        message = text
        messageIsError = error && !text.isEmpty
    }
}

// MARK: 界面

struct JiraPluginView: View {
    @ObservedObject var plugin: JiraPlugin
    @Binding var query: String
    @State private var copiedKey = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch plugin.connection {
            case .idle:
                progress("正在准备…")
            case .connecting:
                if plugin.restoring { progress("正在连接 Jira…") } else { form }
            case .disconnected:
                form
            case .failed(let reason):
                failed(reason)
            case .connected(let user):
                board(user)
            }
        }
        .foregroundColor(ClaudeTheme.ink)
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().scaleEffect(0.7).frame(width: 18, height: 18)
            Text(text).font(.system(size: 12)).foregroundColor(ClaudeTheme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 40)
    }

    private var messageBar: some View {
        PluginMessageBar(text: plugin.message, isError: plugin.messageIsError)
    }

    // MARK: 连接表单

    private var form: some View {
        let connecting = plugin.connection == .connecting
        return VStack(alignment: .leading, spacing: 16) {
            PluginIntro(title: "连接 Jira", subtitle: "使用 Atlassian 邮箱与 API Token 连接。Token 只保存在本机钥匙串，不写入文件或日志。")
            VStack(spacing: 11) {
                field("站点") {
                    TextField("your-team.atlassian.net", text: $plugin.siteInput)
                }
                field("邮箱") {
                    TextField("name@company.com", text: $plugin.emailInput)
                }
                field("API Token") {
                    SecureField("粘贴 API Token", text: $plugin.tokenInput)
                }
            }
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12))
            .onSubmit { plugin.connectFromForm() }
            .disabled(connecting)
            .padding(16).background(ClaudeTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(ClaudeTheme.cardBorder))
            messageBar
            HStack(spacing: 12) {
                if let link = URL(string: "https://id.atlassian.com/manage-profile/security/api-tokens") {
                    Link("创建 API Token ↗", destination: link)
                        .font(.system(size: 12)).foregroundColor(ClaudeTheme.accentDeep)
                }
                Spacer()
                if connecting { ProgressView().scaleEffect(0.65).frame(width: 18, height: 18) }
                if plugin.environmentAvailable {
                    Button("使用环境变量连接") { plugin.connectFromEnvironment() }
                        .disabled(connecting)
                        .help("读取 JIRA_BASE_URL、ATLASSIAN_EMAIL 与 API Token 环境变量，不写入钥匙串")
                }
                Button("连接") { plugin.connectFromForm() }
                    .buttonStyle(.borderedProminent).tint(ClaudeTheme.accent)
                    .disabled(connecting)
            }
        }
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(label).font(.system(size: 12)).foregroundColor(ClaudeTheme.muted)
                .frame(width: 70, alignment: .leading)
            content()
        }
    }

    private func failed(_ reason: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            PluginIntro(title: "暂时无法连接 Jira", subtitle: reason)
            HStack(spacing: 12) {
                Button("重试") { plugin.restore() }
                    .buttonStyle(.borderedProminent).tint(ClaudeTheme.accent)
                Button("断开并删除凭据") { plugin.disconnect() }
                Spacer()
            }
        }
    }

    // MARK: 任务列表

    private func board(_ user: JiraUser) -> some View {
        let rows = plugin.visible(query: query)
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 7) {
                ForEach(JiraPlugin.Filter.allCases) { filter in chip(filter, dimmed: searching) }
                Spacer()
                if plugin.loading || (plugin.viewedLoading && plugin.viewed.isEmpty) {
                    ProgressView().scaleEffect(0.6).frame(width: 16, height: 16)
                }
                Button { plugin.refresh() } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 12))
                        .foregroundColor(ClaudeTheme.muted).frame(width: 24, height: 24)
                }
                .buttonStyle(.plain).disabled(plugin.loading)
                .help("刷新任务").accessibilityLabel("刷新任务")
            }
            messageBar
            let paging = plugin.filter == .viewed && !searching
            if rows.isEmpty && !(paging && plugin.viewedHasMore) {
                empty(searching: searching)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(rows) { issue in row(issue) }
                    // 滚动到这一行时读取下一页；每读完一页换一次标识，仍在可见范围内时继续读取。
                    if paging && plugin.viewedHasMore { loadMoreRow.id(plugin.viewed.count) }
                }
            }
            if plugin.truncated && !paging {
                Text("未完成的任务较多，仅显示最近更新的 \(JiraClient.pageSize) 条")
                    .font(.system(size: 10)).foregroundColor(ClaudeTheme.muted)
            }
            HStack(spacing: 8) {
                Image(systemName: "link").font(.system(size: 10))
                Text(connectionLabel(user)).font(.system(size: 10)).lineLimit(1)
                Spacer()
                Button("断开连接") { plugin.disconnect() }
                    .buttonStyle(.plain).font(.system(size: 10))
                    .help("断开并删除本机保存的凭据")
            }
            .foregroundColor(ClaudeTheme.muted)
        }
    }

    private var loadMoreRow: some View {
        HStack(spacing: 8) {
            if plugin.viewedLoading {
                ProgressView().scaleEffect(0.55).frame(width: 14, height: 14)
                Text("正在加载更多…")
            } else {
                Button("加载更多") { plugin.loadMoreViewed() }.buttonStyle(.plain)
                    .help("读取更早查看过的任务")
            }
        }
        .font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
        .frame(maxWidth: .infinity).padding(.vertical, 8)
        .onAppear { plugin.loadMoreViewed() }
    }

    private func connectionLabel(_ user: JiraUser) -> String {
        let host = plugin.site.replacingOccurrences(of: "https://", with: "")
        let origin = plugin.source == .environment ? " · 环境变量" : ""
        return user.displayName.isEmpty ? host + origin : "\(host) · \(user.displayName)\(origin)"
    }

    private func chip(_ filter: JiraPlugin.Filter, dimmed: Bool) -> some View {
        let selected = plugin.filter == filter && !dimmed
        let count = plugin.countLabel(filter)
        return Button { plugin.filter = filter; query = "" } label: {
            HStack(spacing: 5) {
                Text(filter.rawValue)
                if !count.isEmpty {
                    Text(count).monospacedDigit()
                        .foregroundColor(selected ? ClaudeTheme.accentDeep : ClaudeTheme.muted)
                }
            }
            .font(.system(size: 11, weight: selected ? .semibold : .regular))
            .foregroundColor(selected ? ClaudeTheme.accentDeep : ClaudeTheme.ink)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(selected ? ClaudeTheme.accentTint : ClaudeTheme.iconWell)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count.isEmpty ? filter.rawValue : "\(filter.rawValue)，\(count) 项")
    }

    private func empty(searching: Bool) -> some View {
        VStack(spacing: 8) {
            Image(systemName: searching ? "magnifyingglass" : "checkmark.circle").font(.title2)
            Text(searching ? "没有匹配的任务"
                 : plugin.filter != .viewed ? "这里没有未完成的任务"
                 : plugin.viewedLoading ? "正在读取最近查看的任务…" : "还没有最近查看过的任务").font(.callout)
            if searching {
                Text("输入完整单号后按回车，可查找不在列表中的任务").font(.caption)
            }
        }
        .foregroundColor(ClaudeTheme.muted)
        .frame(maxWidth: .infinity).padding(.vertical, 28)
    }

    private func row(_ issue: JiraIssue) -> some View {
        let expanded = plugin.expandedKey == issue.key
        return VStack(alignment: .leading, spacing: 0) {
            Button { plugin.toggle(issue.key) } label: {
                HStack(spacing: 10) {
                    Text(issue.key)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(ClaudeTheme.muted).lineLimit(1)
                        .frame(width: 96, alignment: .leading)
                    Text(issue.summary).font(.system(size: 12)).foregroundColor(ClaudeTheme.ink)
                        .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 8)
                    if !issue.type.isEmpty {
                        tag(issue.type, color: issue.isBug ? ClaudeTheme.error : ClaudeTheme.muted)
                    }
                    tag(issue.status.isEmpty ? "未知状态" : issue.status, color: statusColor(issue.category))
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9)).foregroundColor(ClaudeTheme.muted)
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(issue.key)，\(issue.summary)，\(issue.type)，\(issue.status)")
            .help(issue.summary)
            if expanded {
                Divider().overlay(ClaudeTheme.divider)
                detail(issue)
            }
        }
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(expanded ? ClaudeTheme.accent.opacity(0.5) : ClaudeTheme.cardBorder))
    }

    private func detail(_ issue: JiraIssue) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(meta(issue)).font(.system(size: 10)).foregroundColor(ClaudeTheme.muted).lineLimit(1)
                Spacer()
                Button(copiedKey == issue.key ? "已复制" : "复制单号") { copy(issue.key) }.controlSize(.small)
                Button("在浏览器打开") { plugin.open(issue.key) }.controlSize(.small)
            }
            HStack(spacing: 8) {
                Text("流转到").font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
                if plugin.transitionsLoading {
                    ProgressView().scaleEffect(0.55).frame(width: 14, height: 14)
                } else if plugin.transitions.isEmpty {
                    Text("没有可用的流转").font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(plugin.transitions) { transition in
                                Button(transition.name) { plugin.perform(transition, on: issue.key) }
                                    .controlSize(.small)
                                    .help(transition.target.isEmpty ? transition.name : "流转后状态：\(transition.target)")
                            }
                        }
                    }
                    .disabled(plugin.transitioning)
                }
                if plugin.transitioning { ProgressView().scaleEffect(0.55).frame(width: 14, height: 14) }
            }
        }
        .padding(12)
    }

    private func meta(_ issue: JiraIssue) -> String {
        var parts: [String] = []
        if !issue.priority.isEmpty { parts.append("优先级 \(issue.priority)") }
        parts.append("经办人 \(issue.assignee)")
        if !issue.updated.isEmpty { parts.append("更新于 \(issue.updated)") }
        return parts.joined(separator: " · ")
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text).font(.system(size: 10, weight: .medium)).lineLimit(1)
            .foregroundColor(color)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(color.opacity(0.1))
            .clipShape(Capsule())
    }

    private func statusColor(_ category: String) -> Color {
        switch category {
        case "indeterminate": return ClaudeTheme.accentDeep
        case "done": return ClaudeTheme.success
        default: return ClaudeTheme.muted
        }
    }

    private func copy(_ key: String) {
        NSPasteboard.general.clearContents()
        _ = NSPasteboard.general.setString(key, forType: .string)
        copiedKey = key
    }
}
