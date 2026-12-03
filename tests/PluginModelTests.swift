import Foundation
import AppKit
import SwiftUI
import Combine

// 插件框架与各插件（Jira、TinyPNG、OCR、JSON 编辑器）的隔离回归：只使用 PluginFixtures.swift 中的假实现，
// 不访问钥匙串、不联网、不读取真实凭据，也不启动核心脚本。
// TinyPNG 的图片都是写在隔离临时目录里的合成字节。

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

private func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw TestFailure(description: message) }
}

private func spin(until condition: () -> Bool, timeout: TimeInterval = 4) throws {
    let limit = Date().addingTimeInterval(timeout)
    while !condition(), Date() < limit {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    try expect(condition(), "等待异步结果超时")
}

private func pump(_ seconds: TimeInterval = 0.05) {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

private final class ProbePlugin: SwitcherPlugin {
    let id: String
    let title: String
    let summary = "测试插件"
    let icon = "puzzlepiece.extension"
    let keywords: String
    let searchPlaceholder = "搜索"
    var onChange: (() -> Void)?
    var keepsPanelOpen = false
    var claimed: Set<String> = []
    private(set) var events: [String] = []

    init(id: String, title: String, keywords: String = "") {
        self.id = id
        self.title = title
        self.keywords = keywords
    }

    func claims(query: String) -> Bool { claimed.contains(query) }
    func activate(query: String) { events.append("activate:\(query)") }
    func submit(query: String) { events.append("submit:\(query)") }
    func deactivate() { events.append("deactivate") }
    func makeView(query: Binding<String>) -> AnyView { AnyView(EmptyView()) }
}

private let site = "https://team.atlassian.net"
private let credentials = JiraCredentials(site: site, email: "dev@example.com", token: "synthetic-token")

/// 一组互相关联的假依赖。
private final class JiraFixture {
    let store: MemoryJiraCredentialStore
    let transport = FakeJiraTransport()
    var environment: [String: String] = [:]
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private(set) var opened: [URL] = []
    let suite = "claude-switcher-plugin-tests-\(UUID().uuidString)"
    let defaults: UserDefaults

    init(saved: JiraCredentials? = nil) throws {
        store = MemoryJiraCredentialStore(saved)
        guard let defaults = UserDefaults(suiteName: suite) else { throw TestFailure(description: "无法创建隔离偏好") }
        self.defaults = defaults
    }

    deinit { defaults.removePersistentDomain(forName: suite) }

    func plugin() -> JiraPlugin {
        JiraPlugin(store: store, transport: transport, environment: environment, preferences: defaults,
                   opener: { [weak self] in self?.opened.append($0) }, now: { [unowned self] in self.clock })
    }

    func connected() throws -> JiraPlugin {
        store.saved = credentials
        let plugin = plugin()
        plugin.activate(query: "")
        try spin { plugin.connection == .connected(JiraUser(accountID: "acct-me", displayName: "演示用户")) && !plugin.loading }
        return plugin
    }
}

private let tinyKey = "demo-key"
private let tinyAuthorization = "Basic " + Data("api:demo-key".utf8).base64EncodedString()

/// TinyPNG 的假依赖与一个隔离的临时目录。
private final class TinyFixture {
    let store: MemorySecretStore
    let transport = FakeTinyTransport()
    let pasteboard = MemoryTinyPasteboard()
    var environment: [String: String] = [:]
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    var picked: [URL] = []
    let root: URL
    let suite = "claude-switcher-plugin-tests-\(UUID().uuidString)"
    let defaults: UserDefaults

    /// 存放合成图片的目录。
    var input: URL { root.appendingPathComponent("input", isDirectory: true) }
    /// 交给插件的临时目录。
    var temp: URL { root.appendingPathComponent("plugin-temp", isDirectory: true) }

    init(key: String? = nil) throws {
        store = MemorySecretStore(key.map { Data($0.utf8) })
        guard let defaults = UserDefaults(suiteName: suite) else { throw TestFailure(description: "无法创建隔离偏好") }
        self.defaults = defaults
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-switcher-tiny-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("input", isDirectory: true),
                                                withIntermediateDirectories: true)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }

    func plugin() -> TinyPNGPlugin {
        TinyPNGPlugin(store: store, transport: transport, environment: environment, preferences: defaults,
                      tempRoot: temp, pasteboard: pasteboard,
                      picker: { [unowned self] done in done(self.picked) },
                      background: { $0() }, now: { [unowned self] in self.clock })
    }

    func ready() throws -> TinyPNGPlugin {
        store.saved = Data(tinyKey.utf8)
        let plugin = plugin()
        plugin.activate(query: "")
        try expect(plugin.access == .ready, "已保存 Key 时应直接就绪")
        return plugin
    }

    @discardableResult
    func file(_ relative: String, bytes: Int = 900) throws -> URL {
        let url = input.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: UInt8(bytes % 251), count: bytes).write(to: url)
        return url
    }

    /// 添加并等到这一批全部结束。
    func compress(_ plugin: TinyPNGPlugin, _ urls: [URL]) throws -> TinyBatch {
        let before = plugin.batches.count
        plugin.add(urls)
        try spin { plugin.batches.count == before + 1 && plugin.batches.last?.images.allSatisfy { !$0.isActive } == true }
        guard let batch = plugin.batches.last else { throw TestFailure(description: "没有生成批次") }
        return batch
    }
}

/// OCR 的假依赖与一个隔离的临时目录。
private final class OCRFixture {
    let recognizer = FakeOCRRecognizer()
    let pasteboard = MemoryOCRPasteboard()
    var picked: [URL] = []
    private(set) var pickerCalls = 0
    let root: URL
    let suite = "claude-switcher-plugin-tests-\(UUID().uuidString)"
    let defaults: UserDefaults

    init() throws {
        guard let defaults = UserDefaults(suiteName: suite) else { throw TestFailure(description: "无法创建隔离偏好") }
        self.defaults = defaults
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-switcher-ocr-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }

    func plugin() -> OCRPlugin {
        OCRPlugin(recognizer: recognizer, pasteboard: pasteboard, preferences: defaults,
                  picker: { [unowned self] done in
                      self.pickerCalls += 1
                      done(self.picked)
                  },
                  background: { $0() })
    }

    func shot(width: Int = 48) -> OCRInput {
        OCRInput(image: OCRSample.image(width: width), label: "剪贴板图片")
    }

    func file(_ name: String, _ data: Data) throws -> URL {
        let url = root.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }
}

/// JSON 编辑器的假依赖：内存历史、假剪贴板、固定时钟与可预期的记录标识。
private final class JSONFixture {
    let store: MemoryJSONHistoryStore
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    var failCopy = false
    private(set) var copied: [String] = []
    private var serial = 0

    init(_ records: [JSONRecord] = []) { store = MemoryJSONHistoryStore(records) }

    func plugin() -> JSONEditorPlugin {
        JSONEditorPlugin(store: store, copier: { [unowned self] text in
            guard !self.failCopy else { return false }
            self.copied.append(text)
            return true
        }, now: { [unowned self] in self.clock }, makeID: { [unowned self] in
            self.serial += 1
            return "r\(self.serial)"
        })
    }

    func entered() -> JSONEditorPlugin {
        let plugin = plugin()
        plugin.activate(query: "")
        return plugin
    }
}

private func jsonTree(_ text: String) throws -> JSONValue {
    switch JSONParser.parse(text) {
    case .success(let value): return value
    case .failure(let error): throw TestFailure(description: "应能解析：\(text)（\(error.reason)）")
    }
}

private func isFailed(_ image: TinyImage, containing text: String) -> Bool {
    if case .failed(let reason) = image.stage { return reason.contains(text) }
    return false
}

@main
struct PluginModelTests {
    static func main() {
        do {
            guard CommandLine.arguments.count == 2 else { throw TestFailure(description: "缺少测试场景") }
            let name = CommandLine.arguments[1]
            switch name {

            // MARK: 插件框架

            case "host_default_disabled":
                let probe = ProbePlugin(id: "probe", title: "探针", keywords: "probe")
                let host = PluginHost(plugins: [probe], defaults: nil)
                try expect(host.enabled.isEmpty && host.matching("").isEmpty, "插件必须默认停用")
                try expect(host.matching("probe").isEmpty && host.matching("探针").isEmpty, "停用的插件不能出现在搜索结果中")
                try expect(!host.open("probe") && host.activeID == nil && probe.events.isEmpty, "停用的插件不能被打开或收到任何回调")
                try expect(!host.requestExit(), "没有插件打开时不应拦截 Esc")
                let empty = PluginHost.none()
                try expect(empty.plugins.isEmpty && empty.matching("").isEmpty && !empty.requestExit(), "空宿主不应提供任何插件能力")
            case "host_enable_persists":
                let suite = "claude-switcher-plugin-tests-\(UUID().uuidString)"
                guard let defaults = UserDefaults(suiteName: suite) else { throw TestFailure(description: "无法创建隔离偏好") }
                defer { defaults.removePersistentDomain(forName: suite) }
                let first = PluginHost(plugins: [ProbePlugin(id: "probe", title: "探针")], defaults: defaults)
                first.setEnabled("probe", true)
                first.setEnabled("unknown", true)
                try expect(defaults.stringArray(forKey: PluginHost.enabledKey) == ["probe"], "只应保存已登记插件的启用状态")
                let second = PluginHost(plugins: [ProbePlugin(id: "probe", title: "探针")], defaults: defaults)
                try expect(second.isEnabled("probe"), "启用状态应在重启后保留")
                second.setEnabled("probe", false)
                try expect(defaults.stringArray(forKey: PluginHost.enabledKey) == [], "停用应同步保存")
                defaults.set(["probe", "removed-plugin"], forKey: PluginHost.enabledKey)
                let third = PluginHost(plugins: [ProbePlugin(id: "probe", title: "探针")], defaults: defaults)
                try expect(third.enabledIDs == ["probe"], "已不存在的插件标识应被忽略")
            case "host_open_close":
                let probe = ProbePlugin(id: "probe", title: "探针")
                let other = ProbePlugin(id: "other", title: "另一个")
                let host = PluginHost(plugins: [probe, other], defaults: nil)
                host.setEnabled("probe", true); host.setEnabled("other", true)
                try expect(host.open("probe", query: "abc") && host.activeID == "probe" && host.query == "abc", "打开插件应带入搜索词")
                host.query = "  xyz  "
                host.submit()
                try expect(probe.events == ["activate:abc", "submit:xyz"], "回车应把去除空白后的搜索词交给当前插件")
                try expect(host.open("other") && probe.events.last == "deactivate" && other.events == ["activate:"], "切换插件应先通知前一个离开")
                host.close()
                try expect(host.activeID == nil && host.query.isEmpty && other.events.last == "deactivate", "关闭插件应清空搜索词并通知离开")
                host.close()
                try expect(other.events.filter { $0 == "deactivate" }.count == 1, "重复关闭不应重复通知")
            case "host_matching":
                let probe = ProbePlugin(id: "probe", title: "探针", keywords: "alpha beta")
                probe.claimed = ["ZZ-9"]
                let host = PluginHost(plugins: [probe], defaults: nil)
                host.setEnabled("probe", true)
                try expect(host.matching("").count == 1, "空搜索词应返回全部已启用插件")
                try expect(host.matching("ALPHA").count == 1 && host.matching("探").count == 1, "应按名称与关键词匹配，忽略大小写")
                try expect(host.matching("ZZ-9").count == 1 && host.matching("ZZ-8").isEmpty, "插件认领的输入应直达该插件")
            case "host_escape":
                let probe = ProbePlugin(id: "probe", title: "探针")
                let host = PluginHost(plugins: [probe], defaults: nil)
                host.setEnabled("probe", true)
                var exits = 0
                let subscription = host.exitRequests.sink { exits += 1 }
                defer { subscription.cancel() }
                try expect(!host.requestExit() && exits == 0, "未打开插件时 Esc 应交还给面板")
                host.open("probe")
                try expect(host.requestExit() && exits == 1, "插件打开时 Esc 应请求返回首页")
                host.close()
                try expect(!host.requestExit() && exits == 1, "返回首页后 Esc 恢复为收起面板")
                host.escapeReturns = true
                try expect(host.requestExit() && exits == 2, "面板不在首页时 Esc 应先返回上一级")
                host.escapeReturns = false
                try expect(!host.requestExit() && exits == 2, "回到首页后 Esc 交还给面板")
            case "host_disable_closes_active":
                let probe = ProbePlugin(id: "probe", title: "探针")
                let host = PluginHost(plugins: [probe], defaults: nil)
                host.setEnabled("probe", true)
                host.open("probe")
                var changes = 0
                let subscription = host.objectWillChange.sink { changes += 1 }
                defer { subscription.cancel() }
                probe.onChange?()
                try expect(changes == 1, "插件状态变化应刷新宿主（首页徽标）")
                host.setEnabled("probe", false)
                try expect(host.activeID == nil && probe.events.last == "deactivate" && !host.isEnabled("probe"), "停用正在使用的插件应先关闭它")
            case "panel_search_opens_plugin":
                _ = NSApplication.shared
                let probe = ProbePlugin(id: "probe", title: "探针", keywords: "alpha")
                probe.claimed = ["ZZ-9"]
                let host = PluginHost(plugins: [probe], defaults: nil)
                let vm = VM(core: "/nonexistent/claude-switch.sh", monitorInterval: nil)
                let view = QuickPanelView(vm: vm, onDismiss: {}, plugins: host)
                view.performSearchResult(for: "alpha")
                try expect(host.activeID == nil && probe.events.isEmpty, "停用的插件不能经搜索进入")
                host.setEnabled("probe", true)
                view.performSearchResult(for: "alpha")
                try expect(host.activeID == "probe" && probe.events == ["activate:"], "按关键词命中时不带入搜索词")
                host.close()
                view.performSearchResult(for: "ZZ-9")
                try expect(host.activeID == "probe" && probe.events.last == "activate:ZZ-9", "插件认领的输入应带入插件")
                try expect(!vm.isBusy && vm.current == "?", "进入插件不得触发检查或账号切换")
            case "panel_escape_exits_plugin":
                let probe = ProbePlugin(id: "probe", title: "探针")
                let host = PluginHost(plugins: [probe], defaults: nil)
                host.setEnabled("probe", true)
                let delegate = AppDelegate(vm: VM(core: "/nonexistent/claude-switch.sh", monitorInterval: nil), plugins: host)
                NSApplication.shared.setActivationPolicy(.accessory)
                delegate.showMainWindow()
                pump(0.4)
                try expect(delegate.mainWindow?.isVisible == true, "面板应已显示")
                host.open("probe")
                delegate.handleEscape()
                try spin { host.activeID == nil }
                try expect(delegate.mainWindow?.isVisible == true && probe.events.last == "deactivate", "插件打开时 Esc 应退回首页而不是收起面板")
                delegate.handleEscape()
                try expect(delegate.mainWindow?.isVisible == false, "回到首页后 Esc 恢复为收起面板")
                let plain = AppDelegate(vm: VM(core: "/nonexistent/claude-switch.sh", monitorInterval: nil))
                plain.showMainWindow()
                plain.handleEscape()
                try expect(plain.mainWindow?.isVisible == false, "没有插件时 Esc 行为与原来一致")
            case "delegate_default_no_plugins":
                _ = NSApplication.shared
                let delegate = AppDelegate(vm: VM(core: "/nonexistent/claude-switch.sh", monitorInterval: nil))
                try expect(delegate.plugins.plugins.isEmpty, "测试与隔离入口默认不得带任何插件")

            // MARK: Jira 输入解析

            case "jira_site_normalize":
                try expect(JiraSite.normalize("team.atlassian.net") == site, "应补全 https")
                try expect(JiraSite.normalize("  https://Team.Atlassian.net/jira/software/projects/X?y=1 ") == site, "应丢弃路径与查询并统一小写")
                try expect(JiraSite.normalize("https://jira.example.com:8443/") == "https://jira.example.com:8443", "应保留非默认端口")
                try expect(JiraSite.normalize("https://jira.example.com:443") == "https://jira.example.com", "默认端口应省略")
                for bad in ["", "   ", "http://team.atlassian.net", "ftp://team.atlassian.net", "https://user:pw@team.atlassian.net",
                            "https://localhost", "https://", "team atlassian net", "https://exa mple.com", "javascript:alert(1)"] {
                    try expect(JiraSite.normalize(bad) == nil, "应拒绝不安全或无效的站点：\(bad)")
                }
            case "jira_issue_key":
                try expect(JiraSite.issueKey(" pix-123 ") == "PIX-123" && JiraSite.issueKey("AB_C2-7") == "AB_C2-7", "应识别并规范化单号")
                for bad in ["", "A", "B-1", "PIX", "PIX-", "-12", "PIX-12a", "PIX 12", "PIX-1/../x", "1AB-2"] {
                    try expect(JiraSite.issueKey(bad) == nil, "不应把「\(bad)」当作单号")
                }
            case "jira_environment":
                try expect(JiraEnvironment.credentials([:]) == nil, "环境变量缺失时不应返回凭据")
                try expect(JiraEnvironment.credentials(["JIRA_BASE_URL": "team.atlassian.net", "ATLASSIAN_EMAIL": "dev@example.com"]) == nil, "缺少 Token 时不应返回凭据")
                try expect(JiraEnvironment.credentials(["JIRA_BASE_URL": "http://team.atlassian.net", "ATLASSIAN_EMAIL": "dev@example.com", "JIRA_API_TOKEN": "t"]) == nil, "环境变量中的非 https 站点同样拒绝")
                let found = JiraEnvironment.credentials(["JIRA_BASE_URL": " https://team.atlassian.net/ ", "ATLASSIAN_EMAIL": "dev@example.com", "ATLASSIAN_MCP_TOKEN": " synthetic-token "])
                try expect(found == credentials, "应读取并规范化环境变量凭据")

            // MARK: Jira 连接

            case "jira_idle_no_io":
                let f = try JiraFixture(saved: credentials)
                f.environment = ["JIRA_BASE_URL": site, "ATLASSIAN_EMAIL": "dev@example.com", "ATLASSIAN_API_TOKEN": "synthetic-token"]
                let plugin = f.plugin()
                let host = PluginHost(plugins: [plugin], defaults: nil)
                host.setEnabled("jira", true)
                _ = host.matching(""); _ = host.matching("PIX-1"); _ = plugin.badge; _ = plugin.visible(query: "")
                pump()
                try expect(plugin.connection == .idle && f.store.loads == 0 && f.transport.calls.isEmpty, "进入插件前不得读取凭据或联网")
                try expect(plugin.badge == nil, "未连接时不显示徽标")
            case "jira_connect_form_success":
                let f = try JiraFixture()
                f.transport.expectedAuthorization = credentials.authorization
                let plugin = f.plugin()
                plugin.activate(query: "")
                try expect(plugin.connection == .disconnected && f.store.loads == 1 && f.transport.calls.isEmpty, "没有保存的凭据时应显示连接表单且不联网")
                plugin.siteInput = "team.atlassian.net/jira"
                plugin.emailInput = " dev@example.com "
                plugin.tokenInput = " synthetic-token "
                plugin.connectFromForm()
                try expect(plugin.connection == .connecting && !plugin.restoring, "表单提交应进入连接中且保留表单")
                plugin.connectFromForm()
                try spin { plugin.connection != .connecting && !plugin.loading }
                try expect(plugin.connection == .connected(JiraUser(accountID: "acct-me", displayName: "演示用户")), "连接成功应记录当前用户")
                try expect(f.store.saved == credentials && f.store.saves == 1, "验证通过后才保存规范化的凭据")
                try expect(f.defaults.string(forKey: JiraPlugin.sourceKey) == "keychain", "应记录凭据来源")
                try expect(plugin.tokenInput.isEmpty && plugin.site == site, "连接后应清空表单中的 Token")
                try expect(f.transport.paths == ["GET /rest/api/3/myself", "POST /rest/api/3/search/jql"], "重复点击连接不应重复请求")
                try expect(f.transport.calls.allSatisfy { $0.host == "team.atlassian.net" && $0.authorization == credentials.authorization }, "请求只应发往填写的站点")
                try expect(plugin.issues.count == 5 && !plugin.truncated, "连接后应加载未完成的任务")
            case "jira_connect_form_validation":
                let f = try JiraFixture()
                let plugin = f.plugin()
                plugin.activate(query: "")
                plugin.siteInput = "http://team.atlassian.net"; plugin.emailInput = "dev@example.com"; plugin.tokenInput = "t"
                plugin.connectFromForm()
                try expect(plugin.connection == .disconnected && plugin.messageIsError && plugin.message.contains("https"), "非 https 站点应在本地拒绝")
                plugin.siteInput = "team.atlassian.net"; plugin.emailInput = "not-an-email"
                plugin.connectFromForm()
                try expect(plugin.connection == .disconnected && plugin.messageIsError, "邮箱格式不对应在本地拒绝")
                plugin.emailInput = "dev@example.com"; plugin.tokenInput = "   "
                plugin.connectFromForm()
                try expect(plugin.connection == .disconnected && f.transport.calls.isEmpty && f.store.saves == 0, "校验失败不得联网或保存")
            case "jira_connect_unauthorized":
                let f = try JiraFixture()
                f.transport.expectedAuthorization = "Basic other"
                let plugin = f.plugin()
                plugin.activate(query: "")
                plugin.siteInput = site; plugin.emailInput = "dev@example.com"; plugin.tokenInput = "synthetic-token"
                plugin.connectFromForm()
                try spin { plugin.connection != .connecting }
                try expect(plugin.connection == .disconnected && plugin.messageIsError && plugin.message.contains("认证失败"), "401 应提示认证失败并留在表单")
                try expect(f.store.saves == 0 && f.defaults.string(forKey: JiraPlugin.sourceKey) == nil, "认证失败不得保存凭据")
                try expect(plugin.tokenInput == "synthetic-token", "失败时保留输入，便于修改后重试")
                try expect(!plugin.message.contains("synthetic-token") && !plugin.message.contains("Basic"), "错误信息不得包含凭据")
            case "jira_connect_keychain_failure":
                let f = try JiraFixture()
                f.store.failSave = true
                let plugin = f.plugin()
                plugin.activate(query: "")
                plugin.siteInput = site; plugin.emailInput = "dev@example.com"; plugin.tokenInput = "synthetic-token"
                plugin.connectFromForm()
                try spin { plugin.connection != .connecting }
                try expect(plugin.connection == .disconnected && plugin.message.contains("钥匙串"), "钥匙串写入失败应如实提示")
                try expect(f.defaults.string(forKey: JiraPlugin.sourceKey) == nil && plugin.issues.isEmpty, "保存失败不得进入已连接状态")
                try expect(f.transport.paths == ["GET /rest/api/3/myself"], "保存失败后不应继续请求任务")
            case "jira_restore_keychain":
                let f = try JiraFixture(saved: credentials)
                let plugin = f.plugin()
                plugin.activate(query: "")
                try expect(plugin.connection == .connecting && plugin.restoring && f.store.loads == 1, "首次进入应读取一次保存的凭据并恢复连接")
                try spin { plugin.connection != .connecting && !plugin.loading }
                try expect(plugin.issues.count == 5 && f.store.saves == 0, "恢复连接不应重复写入钥匙串")
                try expect(plugin.tokenInput.isEmpty, "保存的 Token 不得回填到表单")
                let calls = f.transport.calls.count
                plugin.deactivate(); plugin.activate(query: "")
                pump()
                try expect(f.transport.calls.count == calls && f.store.loads == 1, "数据仍新鲜时再次进入不应重复请求或重读钥匙串")
                f.clock = f.clock.addingTimeInterval(JiraPlugin.staleAfter + 1)
                plugin.activate(query: "")
                try spin { !plugin.loading }
                try expect(f.transport.paths.last == "POST /rest/api/3/search/jql" && f.transport.calls.count == calls + 1, "数据过期后再次进入应刷新一次")
            case "jira_restore_offline_retry":
                let f = try JiraFixture(saved: credentials)
                var offline = true
                f.transport.override = { _ in offline ? .failure(.transport("网络连接已中断")) : nil }
                let plugin = f.plugin()
                plugin.activate(query: "")
                try spin { plugin.connection != .connecting }
                try expect(plugin.connection == .failed(JiraFailure.transport("网络连接已中断").message), "网络故障应进入可重试状态")
                try expect(f.store.saved == credentials && f.store.clears == 0, "网络故障不得删除已保存的凭据")
                offline = false
                plugin.restore()
                try spin { plugin.connection != .connecting && !plugin.loading }
                try expect(plugin.issues.count == 5, "重试成功后应加载任务")
            case "jira_restore_revoked":
                let f = try JiraFixture(saved: credentials)
                f.transport.expectedAuthorization = "Basic rotated"
                let plugin = f.plugin()
                plugin.activate(query: "")
                try spin { plugin.connection != .connecting }
                try expect(plugin.connection == .disconnected && plugin.message.contains("认证失败"), "Token 失效应回到连接表单")
                try expect(plugin.siteInput == site && plugin.emailInput == "dev@example.com" && plugin.tokenInput.isEmpty, "只回填站点与邮箱")
            case "jira_environment_source":
                let f = try JiraFixture()
                f.environment = ["JIRA_BASE_URL": site, "ATLASSIAN_EMAIL": "dev@example.com", "ATLASSIAN_MCP_TOKEN": "synthetic-token"]
                let plugin = f.plugin()
                try expect(plugin.environmentAvailable, "三项环境变量齐全时应提供环境变量连接")
                plugin.activate(query: "")
                try expect(plugin.connection == .disconnected && f.transport.calls.isEmpty, "未经用户选择不得自动使用环境变量")
                plugin.connectFromEnvironment()
                try spin { plugin.connection != .connecting && !plugin.loading }
                try expect(plugin.source == .environment && f.store.saves == 0 && f.store.saved == nil, "环境变量来源不得写入钥匙串")
                try expect(f.defaults.string(forKey: JiraPlugin.sourceKey) == "environment", "应只记录来源，不保存 Token")
                let again = f.plugin()
                again.activate(query: "")
                try spin { again.connection != .connecting && !again.loading }
                try expect(again.source == .environment && again.issues.count == 5 && f.store.loads == 1, "下次进入应继续使用环境变量且不读钥匙串")
                again.disconnect()
                try expect(f.defaults.string(forKey: JiraPlugin.sourceKey) == nil && again.message.contains("环境变量"), "断开后应清除来源记录")
                let missing = try JiraFixture()
                missing.defaults.set("environment", forKey: JiraPlugin.sourceKey)
                let gone = missing.plugin()
                gone.activate(query: "")
                try expect(gone.connection == .disconnected && gone.messageIsError && missing.transport.calls.isEmpty, "环境变量消失后应提示重新连接")

            // MARK: Jira 任务

            case "jira_filters_and_badge":
                let f = try JiraFixture()
                let plugin = try f.connected()
                try expect(plugin.count(.mine) == 4 && plugin.count(.active) == 2 && plugin.count(.todo) == 2, "应按经办人与状态分类统计")
                try expect(plugin.count(.bugs) == 3 && plugin.count(.reported) == 1, "Bug 应覆盖我负责与我报告的缺陷类任务")
                try expect(plugin.badge == "2", "徽标显示我负责的进行中任务数")
                plugin.filter = .todo
                try expect(plugin.visible(query: "").map { $0.key } == ["DEMO-98", "DEMO-95"], "应保持 Jira 返回的更新顺序")
                plugin.filter = .reported
                try expect(plugin.visible(query: "").map { $0.key } == ["DEMO-77"], "我报告的任务应单独可见")
                let issue = plugin.issues[0]
                try expect(issue.updated == "2026-12-01" && issue.isBug && issue.priority == "High", "应解析日期、类型与优先级")
                try expect(plugin.issues[2].isBug && !plugin.issues[1].isBug, "中文缺陷类型应识别为 Bug，需求不应")
                f.transport.truncated = true
                plugin.reload()
                try spin { !plugin.loading }
                try expect(plugin.truncated, "结果超过一页时应提示只显示部分")
            case "jira_search_visible":
                let f = try JiraFixture()
                let plugin = try f.connected()
                plugin.filter = .todo
                try expect(plugin.visible(query: "demo-101").map { $0.key } == ["DEMO-101"], "搜索应忽略当前筛选并忽略大小写")
                try expect(plugin.visible(query: "超时").map { $0.key } == ["DEMO-77"], "应按标题搜索")
                try expect(plugin.visible(query: "不存在的内容").isEmpty, "无匹配时返回空")
            case "jira_lookup_by_key":
                let f = try JiraFixture()
                f.transport.issues.append(.init(key: "OPS-7", summary: "机房巡检", type: "任务", status: "已完成", category: "done",
                                                assigneeID: "acct-ops", assignee: "运维同学"))
                let plugin = try f.connected()
                try expect(plugin.claims(query: "ops-7") && !plugin.claims(query: "B") && !plugin.claims(query: "bug"), "只认领单号形式的输入")
                let before = f.transport.calls.count
                plugin.submit(query: "DEMO-98")
                pump()
                try expect(f.transport.calls.count == before, "列表中已有的任务不需要额外请求")
                plugin.submit(query: "ops-7")
                try spin { plugin.lookedUp != nil }
                try expect(f.transport.paths.last == "GET /rest/api/3/issue/OPS-7", "应按单号查找不在列表中的任务")
                try expect(f.transport.calls.last?.query.contains("fields=summary") == true, "单条查询应限定字段")
                try expect(plugin.visible(query: "OPS-7").map { $0.key } == ["OPS-7"] && plugin.visible(query: "").allSatisfy { $0.key != "OPS-7" }, "查到的任务只在搜索该单号时显示")
                plugin.submit(query: "NOPE-1")
                try spin { plugin.messageIsError }
                try expect(plugin.message.hasPrefix("NOPE-1：") && plugin.message.contains("未找到"), "查不到应如实提示")
                // 从首页带单号进入：连接完成后再查找。
                let cold = try JiraFixture(saved: credentials)
                cold.transport.issues.append(.init(key: "OPS-7", summary: "机房巡检", type: "任务", status: "已完成", category: "done"))
                let late = cold.plugin()
                late.activate(query: "OPS-7")
                try spin { late.lookedUp?.key == "OPS-7" }
                try expect(cold.transport.paths.first == "GET /rest/api/3/myself", "应先完成连接再查找")
            case "jira_transition_success":
                let f = try JiraFixture()
                let plugin = try f.connected()
                plugin.filter = .todo
                plugin.toggle("DEMO-98")
                try expect(plugin.expandedKey == "DEMO-98" && plugin.transitionsLoading, "展开时应读取可用流转")
                try spin { !plugin.transitionsLoading }
                try expect(plugin.transitions == [JiraTransition(id: "11", name: "开始开发", target: "开发中", hasScreen: false)], "应解析流转名称与目标状态")
                plugin.perform(plugin.transitions[0], on: "DEMO-98")
                plugin.perform(plugin.transitions[0], on: "DEMO-98")
                try expect(plugin.transitioning, "流转进行中")
                try spin { !plugin.transitioning && !plugin.loading }
                let posts = f.transport.calls.filter { $0.method == "POST" && $0.path == "/rest/api/3/issue/DEMO-98/transitions" }
                try expect(posts.count == 1, "重复点击不应重复流转")
                try expect((posts[0].body["transition"] as? [String: Any])?["id"] as? String == "11", "请求体应携带流转 ID")
                try expect(plugin.message == "DEMO-98 已流转为「开发中」" && !plugin.messageIsError, "应提示流转结果")
                try expect(plugin.expandedKey == nil && plugin.issues.first { $0.key == "DEMO-98" }?.status == "开发中", "流转后应收起并刷新列表")
                try expect(plugin.count(.active) == 3 && plugin.badge == "3", "统计与徽标应随之更新")
                plugin.toggle("DEMO-90"); plugin.toggle("DEMO-90")
                try expect(plugin.expandedKey == nil && !plugin.transitionsLoading, "收起后不应停留在加载中")
                pump()
                try expect(plugin.transitions.isEmpty, "收起后到达的流转结果应丢弃")
            case "jira_transition_rejected":
                let f = try JiraFixture()
                let plugin = try f.connected()
                plugin.toggle("DEMO-101")
                try spin { !plugin.transitionsLoading }
                let resolve = plugin.transitions[0]
                try expect(resolve.hasScreen && resolve.target == "已解决", "应识别带填写界面的流转")
                f.transport.override = { call in
                    guard call.method == "POST", call.path.hasSuffix("/transitions") else { return nil }
                    let body = try? JSONSerialization.data(withJSONObject: ["errorMessages": [String](), "errors": ["resolution": "解决结果为必填项"]] as [String: Any])
                    return .success(JiraResponse(status: 400, body: body ?? Data()))
                }
                plugin.perform(resolve, on: "DEMO-101")
                try spin { !plugin.transitioning }
                try expect(plugin.messageIsError && plugin.message.contains("解决结果为必填项") && plugin.message.contains("浏览器"), "被拒绝时应展示原因并引导到浏览器")
                try expect(plugin.expandedKey == "DEMO-101" && plugin.issues[0].status == "开发中", "失败后保持展开且不改动列表")
            case "jira_disconnect_drops_stale":
                let f = try JiraFixture()
                let plugin = try f.connected()
                f.transport.hold = true
                plugin.reload()
                plugin.toggle("DEMO-101")
                plugin.disconnect()
                try expect(plugin.connection == .disconnected && plugin.issues.isEmpty && plugin.expandedKey == nil, "断开应立即清空任务")
                try expect(f.store.clears == 1 && f.store.saved == nil && f.defaults.string(forKey: JiraPlugin.sourceKey) == nil, "断开应删除保存的凭据")
                try expect(plugin.message.contains("已删除") && plugin.badge == nil, "应提示凭据已删除")
                f.transport.flush()
                pump()
                try expect(plugin.issues.isEmpty && plugin.transitions.isEmpty && !plugin.loading, "断开前发出的请求结果必须丢弃")
                let calls = f.transport.calls.count
                plugin.reload(); plugin.toggle("DEMO-101"); plugin.submit(query: "DEMO-1")
                try expect(f.transport.calls.count == calls, "断开后不得再发请求")
            case "jira_error_mapping":
                func failure(_ status: Int, _ body: String = "") -> JiraFailure? {
                    JiraClient.failure(for: JiraResponse(status: status, body: Data(body.utf8)))
                }
                try expect(failure(200) == nil && failure(204) == nil, "2xx 为成功")
                try expect(failure(401) == .unauthorized && failure(403) == .forbidden && failure(404) == .notFound && failure(429) == .rateLimited, "常见状态码应映射为明确原因")
                try expect(failure(503) == .server(503), "5xx 应提示服务不可用")
                if case .rejected(let reason)? = failure(302) { try expect(reason.contains("跳转"), "重定向应提示填写最终地址") }
                else { throw TestFailure(description: "重定向必须被拒绝") }
                try expect(failure(400, "{\"errorMessages\":[\"甲\"],\"errors\":{\"b\":\"丙\",\"a\":\"乙\"}}") == .rejected("甲；乙；丙"), "应合并 Jira 的错误说明")
                try expect(failure(400, "<html>proxy error</html>") == .rejected(""), "非 JSON 响应不应原样展示")
                let long = String(repeating: "长", count: 500)
                if case .rejected(let reason)? = failure(400, "{\"errorMessages\":[\"\(long)\"]}") { try expect(reason.count == 200, "错误说明应限制长度") }
                else { throw TestFailure(description: "400 应映射为被拒绝") }
                let f = try JiraFixture()
                let plugin = try f.connected()
                f.transport.override = { _ in .success(JiraResponse(status: 200, body: Data("not json".utf8))) }
                plugin.reload()
                try spin { !plugin.loading }
                try expect(plugin.messageIsError && plugin.message == JiraFailure.malformed.message && plugin.issues.count == 5, "无法解析的响应应提示并保留已有任务")
            case "jira_request_shape":
                let f = try JiraFixture()
                _ = try f.connected()
                guard let search = f.transport.calls.first(where: { $0.path == "/rest/api/3/search/jql" }) else { throw TestFailure(description: "缺少搜索请求") }
                try expect(search.method == "POST" && search.body["jql"] as? String == JiraClient.openJQL, "应使用增强版 JQL 搜索接口")
                try expect(search.body["fields"] as? [String] == JiraClient.fields && search.body["maxResults"] as? Int == JiraClient.pageSize, "应限定字段与分页大小")
                try expect(JiraClient.openJQL.contains("currentUser()") && JiraClient.openJQL.contains("statusCategory != Done"), "只查询与我相关且未完成的任务")
                try expect(credentials.authorization == "Basic " + Data("dev@example.com:synthetic-token".utf8).base64EncodedString(), "应使用 Basic 认证")
            case "jira_open_browser":
                let f = try JiraFixture()
                let plugin = try f.connected()
                plugin.open("DEMO-101")
                plugin.open("../../admin")
                plugin.open("demo-101")
                try expect(f.opened.map { $0.absoluteString } == ["https://team.atlassian.net/browse/DEMO-101"], "只为规范的单号打开对应站点的任务页")

            // MARK: 面板保持显示

            case "host_keeps_panel_open":
                let pinned = ProbePlugin(id: "pinned", title: "常驻")
                pinned.keepsPanelOpen = true
                let plain = ProbePlugin(id: "plain", title: "普通")
                let host = PluginHost(plugins: [pinned, plain], defaults: nil)
                host.setEnabled("pinned", true); host.setEnabled("plain", true)
                let delegate = AppDelegate(vm: VM(core: "/nonexistent/claude-switch.sh", monitorInterval: nil), plugins: host)
                NSApplication.shared.setActivationPolicy(.accessory)
                delegate.showMainWindow()
                pump(0.4)
                try expect(delegate.canAutoDismiss && !host.keepsPanelOpen, "没有插件打开时保持原有的失焦收起")
                host.open("plain")
                try expect(!host.keepsPanelOpen && delegate.canAutoDismiss, "普通插件不改变失焦收起")
                host.open("pinned")
                try expect(host.keepsPanelOpen && !delegate.canAutoDismiss, "需要拖入文件的插件打开时面板不应失焦收起")
                delegate.dismissOnDeactivation()
                try expect(delegate.mainWindow?.isVisible == true, "失焦后面板应保持显示")
                delegate.handleEscape()
                try spin { host.activeID == nil }
                try expect(delegate.canAutoDismiss, "退出插件后恢复失焦收起")
                delegate.dismissOnDeactivation()
                try expect(delegate.mainWindow?.isVisible == false, "回到首页后失焦应照常收起")

            // MARK: TinyPNG 解析与收集

            case "tiny_format":
                try expect(TinyFormat.bytes(0) == "0B" && TinyFormat.bytes(938) == "938.00 B", "字节数应保留两位小数")
                try expect(TinyFormat.bytes(1024) == "1.00 KB" && TinyFormat.bytes(51425) == "50.22 KB", "应按 1024 进制换算")
                try expect(TinyFormat.bytes(3 * 1024 * 1024) == "3.00 MB", "应换算到 MB")
                try expect(TinyFormat.percent(0.6679) == "66.79%" && TinyFormat.percent(0) == "0.00%" && TinyFormat.percent(1) == "100.00%", "百分比保留两位小数")
                let now = Date(timeIntervalSince1970: 1_800_000_000)
                func age(_ seconds: TimeInterval) -> String { TinyFormat.age(since: now.addingTimeInterval(-seconds), now: now) }
                try expect(age(30) == "刚刚" && age(125) == "2 分钟前" && age(7300) == "2 小时前" && age(180_000) == "2 天前", "应显示相对时间")
            case "tiny_scanner":
                let f = try TinyFixture()
                defer { f.cleanup() }
                try f.file("shots/b.JPG", bytes: 300)
                try f.file("shots/a.png", bytes: 500)
                try f.file("shots/notes.txt")
                try f.file("shots/.hidden.png")
                try f.file("shots/.cache/d.png")
                try f.file("shots/node_modules/x.png")
                try f.file("shots/deep/c.webp", bytes: 700)
                let single = try f.file("single.jpeg", bytes: 123)
                let shots = f.input.appendingPathComponent("shots", isDirectory: true)
                try FileManager.default.createSymbolicLink(at: shots.appendingPathComponent("loop"), withDestinationURL: f.input)
                let scan = TinyScanner.collect([shots, single])
                try expect(scan.images.map { $0.name } == ["shots/a.png", "shots/b.JPG", "shots/deep/c.webp", "single.jpeg"],
                           "应递归收集图片并跳过隐藏项、node_modules、符号链接与其他类型：\(scan.images.map { $0.name })")
                try expect(scan.images.map { $0.size } == [500, 300, 700, 123] && scan.duplicates.isEmpty && !scan.truncated, "应记录原图大小")
                let twice = TinyScanner.collect([single, single])
                try expect(twice.images.count == 1 && twice.duplicates == ["single.jpeg"], "同名文件只处理一次并如实记录")
                try expect(TinyScanner.collect([f.input.appendingPathComponent("missing.png")]).images.isEmpty, "不存在的路径不产生任何图片")
                try expect(TinyScanner.collect([f.input.appendingPathComponent("shots/notes.txt")]).images.isEmpty, "非图片文件不处理")
                try expect(TinyScanner.path(from: " /tmp/a b/c.png ")?.path == "/tmp/a b/c.png", "绝对路径应识别并去除首尾空白")
                try expect(TinyScanner.path(from: "~/Pictures/x.png")?.path == NSHomeDirectory() + "/Pictures/x.png", "应展开波浪号")
                for text in ["", "a.png", "PIX-12", "tiny", "./a.png", "~x"] {
                    try expect(TinyScanner.path(from: text) == nil, "不应把「\(text)」当作路径")
                }
                for index in 0..<(TinyScanner.maxImages + 5) { try f.file("many/\(index).png", bytes: 1) }
                let many = TinyScanner.collect([f.input.appendingPathComponent("many", isDirectory: true)])
                try expect(many.images.count == TinyScanner.maxImages && many.truncated, "单批数量应有上限")

            // MARK: TinyPNG API Key

            case "tiny_idle_no_io":
                let f = try TinyFixture(key: tinyKey)
                defer { f.cleanup() }
                f.environment = ["TINIFY_API_KEY": "env-key"]
                try FileManager.default.createDirectory(at: f.temp.appendingPathComponent("stale"), withIntermediateDirectories: true)
                let plugin = f.plugin()
                let host = PluginHost(plugins: [plugin], defaults: nil)
                host.setEnabled("tinypng", true)
                _ = host.matching(""); _ = host.matching("/tmp/a.png"); _ = plugin.badge
                plugin.add([f.input]); plugin.submit(query: f.input.path)
                pump()
                try expect(plugin.access == .idle && f.store.loads == 0 && f.transport.calls.isEmpty, "进入插件前不得读取凭据或联网")
                try expect(FileManager.default.fileExists(atPath: f.temp.appendingPathComponent("stale").path) && plugin.batches.isEmpty, "进入插件前不得改动或扫描文件")
                try expect(plugin.claims(query: "/no/such/dir/pic.PNG") && plugin.claims(query: "~/x.webp"), "图片路径应直达插件")
                try expect(!plugin.claims(query: "/no/such/dir") && !plugin.claims(query: "pic.png") && !plugin.claims(query: "tiny"), "只按字面认领图片路径")
                try expect(plugin.badge == nil && plugin.keepsPanelOpen, "空闲时不显示徽标；打开期间保持面板以便拖入文件")
                try expect(host.open("tinypng") && plugin.access == .ready && f.store.loads == 1 && f.transport.calls.isEmpty, "已保存 Key 时进入即就绪，且不为此联网")
                try expect(!FileManager.default.fileExists(atPath: f.temp.path), "首次进入应清理上次运行遗留的压缩结果")
                try expect(host.keepsPanelOpen, "宿主应得知面板需要保持显示")
                host.close()
                try expect(!host.keepsPanelOpen, "离开插件后恢复默认")
            case "tiny_key_save":
                let f = try TinyFixture()
                defer { f.cleanup() }
                let plugin = f.plugin()
                plugin.activate(query: "")
                try expect(plugin.access == .needsKey && !plugin.hasKey && f.store.loads == 1 && f.transport.calls.isEmpty, "没有 Key 时应显示表单且不联网")
                plugin.keyInput = "   "
                plugin.saveKey()
                try expect(plugin.access == .needsKey && plugin.messageIsError && f.transport.calls.isEmpty, "空 Key 应在本地拒绝")
                plugin.keyInput = " demo-key "
                plugin.saveKey(); plugin.saveKey()
                try expect(plugin.access == .verifying, "保存前应先校验")
                try spin { plugin.access != .verifying }
                try expect(plugin.access == .ready && plugin.hasKey && plugin.source == .keychain && plugin.keyInput.isEmpty, "校验通过后就绪并清空输入")
                try expect(f.store.saved == Data(tinyKey.utf8) && f.store.saves == 1, "校验通过后才把去除空白的 Key 写入钥匙串")
                try expect(f.defaults.string(forKey: TinyPNGPlugin.sourceKey) == "keychain", "应记录 Key 来源")
                try expect(f.transport.paths == ["POST /shrink"] && f.transport.calls[0].upload == nil, "校验 Key 不上传任何图片，重复点击不重复请求")
                try expect(f.transport.calls[0].host == "api.tinify.com" && f.transport.calls[0].authorization == tinyAuthorization, "应以 api:<Key> 的 Basic 认证请求官方接口")
                try expect(plugin.used == 0, "应记录本月已用次数")
                plugin.changeKey()
                try expect(plugin.access == .needsKey && plugin.hasKey, "更换 Key 时保留原有 Key")
                plugin.cancelKeyChange()
                try expect(plugin.access == .ready && f.transport.calls.count == 1, "取消更换应回到就绪状态")
            case "tiny_key_rejected":
                let f = try TinyFixture()
                defer { f.cleanup() }
                let plugin = f.plugin()
                plugin.activate(query: "")
                plugin.keyInput = "wrong-key"
                plugin.saveKey()
                try spin { plugin.access != .verifying }
                try expect(plugin.access == .needsKey && plugin.messageIsError && plugin.message.contains("API Key"), "401 应提示 Key 无效并留在表单")
                try expect(f.store.saves == 0 && f.defaults.string(forKey: TinyPNGPlugin.sourceKey) == nil && !plugin.hasKey, "校验失败不得保存")
                try expect(plugin.keyInput == "wrong-key" && !plugin.message.contains("wrong-key") && !plugin.message.contains("Basic"), "保留输入便于修改，错误信息不得包含凭据")
                plugin.cancelKeyChange()
                try expect(plugin.access == .needsKey, "没有可用 Key 时不能取消表单")
                f.transport.override = { _ in .failure(.transport("网络连接已中断")) }
                plugin.keyInput = tinyKey
                plugin.saveKey()
                try spin { plugin.access != .verifying }
                try expect(plugin.access == .needsKey && plugin.message.contains("无法连接") && f.store.saves == 0, "无法校验时不得保存")
                f.transport.override = { _ in .success(TinyResponse(status: 503, headers: [:], body: Data())) }
                plugin.saveKey()
                try spin { plugin.access != .verifying }
                try expect(plugin.access == .needsKey && plugin.message.contains("503") && f.store.saves == 0, "服务故障时不得保存")
                f.transport.override = nil
                f.store.failSave = true
                plugin.saveKey()
                try spin { plugin.access != .verifying }
                try expect(plugin.access == .needsKey && plugin.message.contains("钥匙串") && !plugin.hasKey, "钥匙串写入失败应如实提示")
                try expect(f.defaults.string(forKey: TinyPNGPlugin.sourceKey) == nil, "保存失败不得记录来源")
            case "tiny_environment_source":
                try expect(TinyEnvironment.key([:]) == nil && TinyEnvironment.key(["TINIFY_API_KEY": "  "]) == nil, "环境变量缺失或为空时不返回 Key")
                try expect(TinyEnvironment.key(["TINYPNG_API_KEY": " b ", "TINIFY_API_KEY": " a "]) == "a", "优先使用 TINIFY_API_KEY")
                let f = try TinyFixture()
                defer { f.cleanup() }
                f.environment = ["TINYPNG_API_KEY": " demo-key "]
                let plugin = f.plugin()
                try expect(plugin.environmentAvailable, "存在环境变量时应提供该来源")
                plugin.activate(query: "")
                try expect(plugin.access == .needsKey && f.transport.calls.isEmpty, "未经用户选择不得自动使用环境变量")
                plugin.useEnvironment()
                try spin { plugin.access != .verifying }
                try expect(plugin.access == .ready && plugin.source == .environment && f.store.saves == 0 && f.store.saved == nil, "环境变量来源不得写入钥匙串")
                try expect(f.defaults.string(forKey: TinyPNGPlugin.sourceKey) == "environment", "应只记录来源，不保存 Key")
                let again = f.plugin()
                again.activate(query: "")
                try expect(again.access == .ready && again.source == .environment && f.store.loads == 1, "下次进入继续使用环境变量且不读钥匙串")
                again.removeKey()
                try expect(again.access == .needsKey && f.defaults.string(forKey: TinyPNGPlugin.sourceKey) == nil && again.message.contains("环境变量"), "移除后应清除来源记录")
                let missing = try TinyFixture()
                defer { missing.cleanup() }
                missing.defaults.set("environment", forKey: TinyPNGPlugin.sourceKey)
                let gone = missing.plugin()
                gone.activate(query: "")
                try expect(gone.access == .needsKey && gone.messageIsError && missing.store.loads == 0, "环境变量消失后应提示重新填写")

            // MARK: TinyPNG 压缩

            case "tiny_compress_flow":
                let f = try TinyFixture()
                defer { f.cleanup() }
                try f.file("shots/a.png", bytes: 900)
                try f.file("shots/b.jpg", bytes: 600)
                try f.file("shots/d.jpeg", bytes: 1200)
                try f.file("shots/deep/c.webp", bytes: 300)
                try f.file("shots/e.png", bytes: 90)
                let plugin = try f.ready()
                // 先暂存应答再检查中间状态：靠短延迟抢时间窗口，在慢机器上会有上传提前完成。
                f.transport.hold = true
                plugin.add([f.input.appendingPathComponent("shots", isDirectory: true)])
                try spin { plugin.batches.count == 1 }
                try expect(plugin.badge == "5" && plugin.current?.totals.complete == false, "压缩期间徽标显示未结束的图片数")
                try expect(plugin.batches[0].images.filter { $0.stage == .uploading }.count == TinyPNGPlugin.concurrency, "同时压缩的数量应受限")
                f.transport.hold = false
                f.transport.delay = 0.02
                f.transport.flush()
                try spin { plugin.current?.totals.complete == true }
                let batch = plugin.batches[0]
                try expect(batch.images.map { $0.name } == ["shots/a.png", "shots/b.jpg", "shots/d.jpeg", "shots/deep/c.webp", "shots/e.png"], "名称应相对所选文件夹的上级目录")
                try expect(batch.images.allSatisfy { $0.isDone } && batch.images.map { $0.compressedSize } == [300, 200, 400, 100, 30], "应记录压缩后的大小")
                for image in batch.images {
                    let written = try Data(contentsOf: image.output)
                    try expect(written.count == image.compressedSize && image.output.path.hasPrefix(f.temp.path + "/"), "压缩结果应写入插件的临时目录")
                    try expect((try Data(contentsOf: image.source)).count == image.size && !image.replaced, "压缩不得改动原图")
                }
                let totals = batch.totals
                try expect(totals.success == 5 && totals.failed == 0 && totals.canceled == 0 && totals.progress == 1, "应统计成功与进度")
                try expect(totals.reduced == 2060 && abs(totals.ratio - 2060.0 / 3090.0) < 0.000_001, "应统计共减少的体积与比例")
                try expect(f.transport.peak == TinyPNGPlugin.concurrency, "并发请求数不得超过上限")
                let uploads = f.transport.calls.filter { $0.method == "POST" }
                try expect(uploads.count == 5 && uploads.allSatisfy { $0.path == "/shrink" && $0.upload != nil }, "每张图片上传一次")
                try expect(Set(uploads.compactMap { $0.upload?.lastPathComponent }) == ["a.png", "b.jpg", "d.jpeg", "c.webp", "e.png"], "上传的应是所选原图")
                try expect(uploads.first { $0.upload?.lastPathComponent == "c.webp" }?.contentType == "image/webp"
                           && uploads.first { $0.upload?.lastPathComponent == "d.jpeg" }?.contentType == "image/jpeg"
                           && uploads.first { $0.upload?.lastPathComponent == "a.png" }?.contentType == "image/png", "应按扩展名声明内容类型")
                let downloads = f.transport.calls.filter { $0.method == "GET" }
                try expect(downloads.count == 5 && downloads.allSatisfy { $0.path.hasPrefix("/output/") }, "每张图片下载一次压缩结果")
                try expect(f.transport.calls.allSatisfy { $0.host == "api.tinify.com" && $0.authorization == tinyAuthorization }, "请求只应发往官方接口")
                try expect(plugin.used == 5 && plugin.badge == nil && !plugin.messageIsError, "应更新本月已用次数，结束后徽标消失")
                try expect(plugin.label(for: batch) == "刚刚 · 5 张", "批次标签显示相对时间与数量")
                f.clock = f.clock.addingTimeInterval(125)
                try expect(plugin.label(for: batch) == "2 分钟前 · 5 张", "相对时间应随时间推移")
            case "tiny_large_batch_confirm":
                let f = try TinyFixture()
                defer { f.cleanup() }
                for index in 0..<TinyPNGPlugin.confirmAbove { try f.file("few/\(index).png", bytes: 30) }
                for index in 0...TinyPNGPlugin.confirmAbove { try f.file("many/\(index).png", bytes: 30) }
                let plugin = try f.ready()
                let many = f.input.appendingPathComponent("many", isDirectory: true)
                plugin.add([many])
                try spin { plugin.pending != nil }
                try expect(plugin.pending?.images.count == 21 && plugin.batches.isEmpty && f.transport.calls.isEmpty, "数量较多时必须先确认，确认前不上传")
                plugin.discardPending()
                pump()
                try expect(plugin.pending == nil && plugin.batches.isEmpty && f.transport.calls.isEmpty, "放弃后不应压缩")
                plugin.add([many])
                try spin { plugin.pending != nil }
                plugin.confirmPending()
                try spin { plugin.current?.totals.complete == true }
                try expect(plugin.batches.count == 1 && plugin.batches[0].totals.success == 21 && plugin.pending == nil, "确认后才开始压缩")
                let few = try f.compress(plugin, [f.input.appendingPathComponent("few", isDirectory: true)])
                try expect(few.totals.success == 20 && plugin.batches.count == 2, "不超过阈值的批次无需确认")
            case "tiny_cancel_retry":
                let f = try TinyFixture()
                defer { f.cleanup() }
                for name in ["a.png", "b.png", "c.png", "d.png"] { try f.file(name) }
                let plugin = try f.ready()
                f.transport.hold = true
                plugin.add([f.input])
                try spin { plugin.batches.count == 1 }
                let id = plugin.batches[0].id
                func ref(_ index: Int) -> TinyRef { TinyRef(batch: id, image: index) }
                func stage(_ index: Int) -> TinyImage.Stage? { plugin.image(ref(index))?.stage }
                try expect(stage(0) == .uploading && stage(2) == .uploading && stage(3) == .waiting && f.transport.calls.count == 3, "超出并发上限的图片应排队")
                plugin.cancel(ref(0))
                try expect(stage(0) == .canceled && f.transport.canceled == 1, "取消应中止进行中的请求")
                try expect(stage(3) == .uploading && f.transport.calls.count == 4, "取消后应让排队的图片开始")
                plugin.cancel(ref(0))
                try expect(f.transport.canceled == 1, "重复取消不应有副作用")
                f.transport.flush(); f.transport.flush()
                try expect(stage(1) == .done && stage(2) == .done && stage(3) == .done && stage(0) == .canceled, "其余图片照常完成")
                try expect(!FileManager.default.fileExists(atPath: plugin.batches[0].images[0].output.path), "已取消的图片不应产生结果")
                try expect(plugin.batches[0].totals.complete && plugin.batches[0].totals.canceled == 1 && plugin.batches[0].totals.success == 3, "取消计入已结束")
                plugin.retry(ref(1))
                try expect(stage(1) == .done && f.transport.calls.count == 7, "已完成的图片不能重试")
                plugin.retry(ref(0))
                try expect(stage(0) == .uploading, "已取消的图片可以重试")
                f.transport.flush(); f.transport.flush()
                try expect(stage(0) == .done && plugin.batches[0].totals.success == 4, "重试后应完成")
                // 取消之后才到达的旧应答必须丢弃。
                let late = try TinyFixture()
                defer { late.cleanup() }
                try late.file("x.png")
                let other = try late.ready()
                late.transport.hold = true
                late.transport.ignoresCancel = true
                other.add([late.input])
                try spin { other.batches.count == 1 }
                let only = TinyRef(batch: other.batches[0].id, image: 0)
                other.cancel(only)
                late.transport.flush()
                pump()
                try expect(other.image(only)?.stage == .canceled && late.transport.paths == ["POST /shrink"], "取消后到达的应答不得继续下载或改变状态")
            case "tiny_failures":
                func failure(_ status: Int, _ body: String = "") -> TinyFailure? {
                    TinyClient.failure(for: TinyResponse(status: status, headers: [:], body: Data(body.utf8)))
                }
                try expect(failure(200) == nil && failure(201) == nil, "2xx 为成功")
                try expect(failure(401) == .unauthorized && failure(415) == .unsupported && failure(429) == .limited && failure(503) == .server(503), "常见状态码应映射为明确原因")
                if case .rejected(let reason)? = failure(302) { try expect(reason.contains("重定向"), "重定向应被拒绝") }
                else { throw TestFailure(description: "重定向必须被拒绝") }
                try expect(failure(400, "{\"error\":\"InputMissing\",\"message\":\"Input file is empty\"}") == .rejected("Input file is empty"), "应提取接口的错误说明")
                try expect(failure(400, "<html>proxy error</html>") == .rejected(""), "非 JSON 响应不应原样展示")
                let long = String(repeating: "长", count: 500)
                if case .rejected(let reason)? = failure(400, "{\"message\":\"\(long)\"}") { try expect(reason.count == 200, "错误说明应限制长度") }
                else { throw TestFailure(description: "400 应映射为被拒绝") }
                try expect(TinyClient.outputURL("https://api.tinify.com/output/abc")?.absoluteString == "https://api.tinify.com/output/abc", "官方主机上的结果地址应接受")
                for bad in ["http://api.tinify.com/output/abc", "https://evil.example.com/output/abc", "https://api.tinify.com.evil.example.com/output/abc",
                            "https://user:pw@api.tinify.com/output/abc", "https://api.tinify.com:8443/output/abc", "https://api.tinify.com/shrink", "not a url"] {
                    try expect(TinyClient.outputURL(bad) == nil, "不得把 Authorization 发往「\(bad)」")
                }
                let located = TinyClient.shrunk(TinyResponse(status: 201, headers: ["location": "https://api.tinify.com/output/zz", "compression-count": "7"], body: Data("{}".utf8)))
                try expect(located?.output.path == "/output/zz" && located?.used == 7, "响应体缺少地址时回退到 Location 头")

                // 保存的 Key 已失效：排队中的图片不再逐张请求，并回到 Key 表单。
                let f = try TinyFixture()
                defer { f.cleanup() }
                for name in ["a.png", "b.png", "c.png", "d.png", "e.png"] { try f.file(name) }
                let plugin = try f.ready()
                f.transport.validKey = "rotated-key"
                let revoked = try f.compress(plugin, [f.input])
                try expect(revoked.images.allSatisfy { isFailed($0, containing: "API Key") } && f.transport.calls.count == TinyPNGPlugin.concurrency, "Key 失效时排队中的图片不应再上传")
                try expect(plugin.access == .needsKey && plugin.hasKey && plugin.messageIsError && plugin.batches.count == 1, "应回到 Key 表单并保留记录")
                plugin.keyInput = "rotated-key"
                plugin.saveKey()
                try spin { plugin.access == .ready }
                plugin.retryFailed(in: revoked.id)
                try spin { plugin.current?.totals.complete == true }
                try expect(plugin.batches[0].totals.success == 5 && f.store.saved == Data("rotated-key".utf8), "更换 Key 后可重试失败项")

                // 额度用完：同样停止排队中的图片，但 Key 仍然有效。
                let limited = try TinyFixture()
                defer { limited.cleanup() }
                for name in ["a.png", "b.png", "c.png", "d.png"] { try limited.file(name) }
                let capped = try limited.ready()
                limited.transport.override = { call in
                    call.upload == nil ? nil : .success(TinyResponse(status: 429, headers: [:], body: Data("{\"error\":\"TooManyRequests\"}".utf8)))
                }
                let quota = try limited.compress(capped, [limited.input])
                try expect(quota.images.allSatisfy { isFailed($0, containing: "额度") } && limited.transport.calls.count == TinyPNGPlugin.concurrency, "额度用完后不应继续上传")
                try expect(capped.access == .ready && capped.messageIsError, "额度问题不应要求重新填写 Key")

                // 单张失败不影响其他图片；结果地址不在官方主机时拒绝下载。
                let mixed = try TinyFixture()
                defer { mixed.cleanup() }
                for name in ["a.png", "b.png", "c.png", "d.png"] { try mixed.file(name) }
                let huge = mixed.input.appendingPathComponent("huge.png")
                FileManager.default.createFile(atPath: huge.path, contents: nil)
                let handle = try FileHandle(forWritingTo: huge)
                try handle.truncate(atOffset: UInt64(TinyPNGPlugin.maxFileSize) + 1)
                try handle.close()
                let partial = try mixed.ready()
                mixed.transport.override = { call in
                    switch call.upload?.lastPathComponent {
                    case "a.png": return .success(TinyResponse(status: 500, headers: [:], body: Data()))
                    case "b.png":
                        let body = "{\"output\":{\"size\":10,\"url\":\"https://evil.example.com/output/steal\"}}"
                        return .success(TinyResponse(status: 201, headers: [:], body: Data(body.utf8)))
                    case "c.png": return .success(TinyResponse(status: 415, headers: [:], body: Data()))
                    default: return nil
                    }
                }
                let result = try mixed.compress(partial, [mixed.input])
                func named(_ name: String) throws -> TinyImage {
                    guard let image = result.images.first(where: { $0.name == "input/" + name }) else { throw TestFailure(description: "缺少 \(name)") }
                    return image
                }
                try expect(isFailed(try named("a.png"), containing: "500") && isFailed(try named("c.png"), containing: "不支持"), "应逐张展示失败原因")
                try expect(isFailed(try named("b.png"), containing: "无法识别") && mixed.transport.calls.allSatisfy { $0.host == "api.tinify.com" }, "结果地址不在官方主机时不得请求")
                try expect(isFailed(try named("huge.png"), containing: "64 MB") && !mixed.transport.calls.contains { $0.upload?.lastPathComponent == "huge.png" }, "过大的文件不上传")
                try expect(try named("d.png").isDone && result.totals.success == 1 && result.totals.failed == 4 && result.totals.complete, "其余图片照常完成")
                try expect(partial.access == .ready && !partial.messageIsError, "单张失败不应打断整批")

            // MARK: TinyPNG 复制与覆盖

            case "tiny_replace_confirm":
                let f = try TinyFixture()
                defer { f.cleanup() }
                let a = try f.file("a.png", bytes: 900)
                let b = try f.file("b.png", bytes: 600)
                let plugin = try f.ready()
                let batch = try f.compress(plugin, [a, b])
                func ref(_ index: Int) -> TinyRef { TinyRef(batch: batch.id, image: index) }
                let originalA = try Data(contentsOf: a)
                let originalB = try Data(contentsOf: b)
                plugin.confirmReplace()
                try expect(try Data(contentsOf: a) == originalA, "未请求覆盖时确认不得有任何效果")
                plugin.requestReplace(.image(ref(0)))
                try expect(plugin.confirming == .image(ref(0)) && plugin.confirmCount == 1, "覆盖前必须先进入确认")
                try expect(try Data(contentsOf: a) == originalA, "确认之前不得改动原图")
                plugin.cancelReplace()
                try expect(plugin.confirming == nil && (try Data(contentsOf: a)) == originalA, "取消后原图保持不变")
                plugin.requestReplace(.image(ref(0)))
                plugin.confirmReplace()
                let compressedA = try Data(contentsOf: batch.images[0].output)
                try expect(try Data(contentsOf: a) == compressedA && compressedA.count == 300, "确认后原图应被压缩结果覆盖")
                try expect(plugin.image(ref(0))?.replaced == true && plugin.confirming == nil && plugin.message == "已覆盖 1 张原图", "应标记并提示结果")
                try expect(try Data(contentsOf: b) == originalB, "只覆盖所选的那一张")
                plugin.requestReplace(.batch(batch.id))
                try expect(plugin.confirmCount == 1, "批量覆盖只包含尚未覆盖的图片")
                plugin.confirmReplace()
                try expect((try Data(contentsOf: b)).count == 200 && plugin.image(ref(1))?.replaced == true, "批量覆盖其余图片")
                plugin.requestReplace(.batch(batch.id))
                try expect(plugin.confirming == nil, "没有可覆盖的图片时不进入确认")
                try FileManager.default.removeItem(at: batch.images[0].output)
                plugin.requestReplace(.image(ref(0)))
                plugin.confirmReplace()
                try expect(plugin.messageIsError && plugin.message.contains("失败") && (try Data(contentsOf: a)) == compressedA, "压缩结果丢失时应报错且不破坏原图")
                // 尚未完成的图片不能覆盖。
                f.transport.hold = true
                let c = try f.file("c.png")
                plugin.add([c])
                try spin { plugin.batches.count == 2 }
                plugin.requestReplace(.image(TinyRef(batch: plugin.batches[1].id, image: 0)))
                plugin.requestReplace(.batch(plugin.batches[1].id))
                try expect(plugin.confirming == nil, "压缩完成前不能覆盖原图")
            case "tiny_copy":
                let f = try TinyFixture()
                defer { f.cleanup() }
                let a = try f.file("a.png")
                let b = try f.file("b.png")
                let plugin = try f.ready()
                f.transport.override = { call in
                    call.upload?.lastPathComponent == "b.png" ? .success(TinyResponse(status: 500, headers: [:], body: Data())) : nil
                }
                let batch = try f.compress(plugin, [a, b])
                f.transport.override = nil
                func ref(_ index: Int) -> TinyRef { TinyRef(batch: batch.id, image: index) }
                plugin.copy(ref(1))
                try expect(f.pasteboard.written.isEmpty, "失败的图片没有可复制的结果")
                plugin.copy(ref(0))
                try expect(f.pasteboard.written == [[batch.images[0].output]] && plugin.message == "已复制 a.png", "复制的是压缩后的文件")
                plugin.retry(ref(1))
                try spin { plugin.image(ref(1))?.isDone == true }
                plugin.copyAll(in: batch.id)
                try expect(f.pasteboard.written.last == [batch.images[0].output, batch.images[1].output] && plugin.message.contains("2 张"), "复制所有应包含全部成功的图片")
                f.pasteboard.failWrite = true
                plugin.copyAll(in: batch.id)
                try expect(plugin.messageIsError && f.pasteboard.written.count == 2, "写入剪贴板失败应如实提示")
            case "tiny_inputs":
                let f = try TinyFixture()
                defer { f.cleanup() }
                let a = try f.file("one/a.png")
                try f.file("two/b.png")
                let c = try f.file("three/c.png")
                let plugin = try f.ready()
                plugin.paste()
                try expect(plugin.messageIsError && plugin.batches.isEmpty, "剪贴板没有文件时应提示")
                f.pasteboard.files = [a]
                plugin.paste()
                try spin { plugin.current?.totals.complete == true }
                try expect(plugin.batches.count == 1 && plugin.batches[0].images.map { $0.name } == ["a.png"] && !plugin.messageIsError, "应添加剪贴板中的文件")
                f.picked = [f.input.appendingPathComponent("two", isDirectory: true)]
                plugin.choose()
                try spin { plugin.batches.count == 2 && plugin.current?.totals.complete == true }
                try expect(plugin.current?.images.map { $0.name } == ["two/b.png"] && plugin.selected == plugin.batches[1].id, "应添加所选文件夹并切到新批次")
                plugin.submit(query: "three")
                plugin.submit(query: "  " + c.path + "  ")
                try spin { plugin.batches.count == 3 && plugin.current?.totals.complete == true }
                try expect(plugin.current?.images.map { $0.name } == ["c.png"], "搜索框里的路径回车后应添加")
                plugin.submit(query: f.input.appendingPathComponent("missing.png").path)
                try spin { plugin.messageIsError }
                try expect(plugin.batches.count == 3 && plugin.message.contains("没有找到"), "路径下没有图片时应提示")
                plugin.selected = plugin.batches[0].id
                try expect(plugin.current?.id == plugin.batches[0].id, "可切换查看之前的批次")
                plugin.add([f.input])
                try spin { plugin.batches.count == 4 && plugin.current?.totals.complete == true }
                let all = plugin.batches[3]
                try expect(all.images.map { $0.name } == ["input/one/a.png", "input/three/c.png", "input/two/b.png"], "文件夹内按名称排序")
                try expect(plugin.visible(in: all, query: " ONE/ ").map { $0.name } == ["input/one/a.png"], "应按文件名筛选并忽略大小写")
                try expect(plugin.visible(in: all, query: "").count == 3 && plugin.visible(in: all, query: c.path).count == 3, "空搜索词与路径不筛选")
                try expect(plugin.visible(in: all, query: "zzz").isEmpty, "无匹配时返回空")
                plugin.add([a, a])
                try spin { plugin.batches.count == 5 }
                try expect(plugin.message.contains("重名") && plugin.batches[4].images.count == 1, "重名文件应跳过并提示")
                // 从首页带路径进入：Key 就绪后再添加。
                let cold = try TinyFixture()
                defer { cold.cleanup() }
                let image = try cold.file("pic.png")
                let late = cold.plugin()
                late.activate(query: image.path)
                try expect(late.access == .needsKey && late.batches.isEmpty && cold.transport.calls.isEmpty, "没有 Key 时不得处理文件")
                late.keyInput = tinyKey
                late.saveKey()
                try spin { late.current?.totals.complete == true }
                try expect(late.batches.count == 1 && late.batches[0].images.map { $0.name } == ["pic.png"], "Key 就绪后应处理带入的路径")
                let warm = try cold.ready()
                warm.activate(query: image.path)
                try spin { warm.current?.totals.complete == true }
                try expect(warm.batches.count == 1, "已就绪时带入的路径直接添加")
            case "tiny_clear_and_remove_key":
                let f = try TinyFixture()
                defer { f.cleanup() }
                for name in ["a.png", "b.png", "c.png", "d.png"] { try f.file(name) }
                let plugin = try f.ready()
                let finished = try f.compress(plugin, [f.input.appendingPathComponent("a.png")])
                try expect(FileManager.default.fileExists(atPath: finished.images[0].output.path), "压缩结果应已写入")
                f.transport.hold = true
                plugin.add([f.input])
                try spin { plugin.batches.count == 2 }
                plugin.requestReplace(.batch(finished.id))
                plugin.clear()
                try expect(plugin.batches.isEmpty && plugin.badge == nil && plugin.confirming == nil && plugin.current == nil, "清空应移除全部记录")
                try expect(f.transport.canceled == TinyPNGPlugin.concurrency && !FileManager.default.fileExists(atPath: f.temp.path), "清空应取消进行中的请求并删除压缩结果")
                try expect(FileManager.default.fileExists(atPath: f.input.appendingPathComponent("a.png").path), "清空不得触及原图")
                f.transport.flush()
                pump()
                try expect(plugin.batches.isEmpty, "清空前发出的请求结果必须丢弃")
                plugin.add([f.input])
                try spin { plugin.batches.count == 1 }
                let calls = f.transport.calls.count
                plugin.removeKey()
                try expect(plugin.access == .needsKey && !plugin.hasKey && f.store.clears == 1 && f.store.saved == nil, "删除 Key 应清除钥匙串条目")
                try expect(f.defaults.string(forKey: TinyPNGPlugin.sourceKey) == nil && plugin.message.contains("已删除") && plugin.used == nil, "应清除来源记录并提示")
                try expect(plugin.batches[0].images.allSatisfy { $0.stage == .canceled } && plugin.badge == nil, "尚未结束的压缩应取消")
                f.transport.flush()
                plugin.retry(TinyRef(batch: plugin.batches[0].id, image: 0)); plugin.add([f.input]); plugin.submit(query: f.input.path)
                pump()
                try expect(f.transport.calls.count == calls && plugin.batches.count == 1, "没有 Key 时不得再发请求或处理文件")

            // MARK: OCR

            case "ocr_text_layout":
                let fragments = [
                    OCRFragment(text: "World", x: 0.5, y: 0.80, width: 0.2, height: 0.05),
                    OCRFragment(text: "第二行", x: 0.1, y: 0.60, width: 0.3, height: 0.05),
                    OCRFragment(text: " Hello ", x: 0.1, y: 0.81, width: 0.2, height: 0.05),
                    OCRFragment(text: "   ", x: 0.1, y: 0.40, width: 0.2, height: 0.05),
                ]
                try expect(OCRText.rows(fragments) == ["Hello World", "第二行"], "应自上而下、同行自左向右排列，并丢弃空白片段")
                try expect(OCRText.rows([]).isEmpty, "没有片段时没有行")
                try expect(OCRText.compose(["a", "b"], joined: false) == "a\nb", "默认保留换行")
                try expect(OCRText.compose(["你好", "世界"], joined: true) == "你好世界", "中文之间合并时不加空格")
                try expect(OCRText.compose(["Hello", "World"], joined: true) == "Hello World", "英文之间合并时以空格分隔")
                try expect(OCRText.compose(["你好", "World", "", "再见"], joined: true) == "你好 World 再见", "中英文之间以空格分隔，空行忽略")
                try expect(OCRImage.path(from: " /nonexistent-dir/a b.png ")?.path == "/nonexistent-dir/a b.png", "应识别绝对路径并去除首尾空白")
                try expect(OCRImage.path(from: "~/a.png")?.path == NSHomeDirectory() + "/a.png", "应展开 ~")
                try expect(OCRImage.path(from: "'/x/y.png'")?.path == "/x/y.png" && OCRImage.path(from: "\"/x/y.png\"")?.path == "/x/y.png", "应去掉成对的引号")
                try expect(OCRImage.path(from: "file:///x/a%20b.png")?.path == "/x/a b.png", "应识别 file:// 地址")
                try expect(OCRImage.path(from: "abc") == nil && OCRImage.path(from: "https://example.com/a.png") == nil && OCRImage.path(from: "") == nil, "其余输入不是本机路径")
            case "ocr_idle_no_io":
                let f = try OCRFixture()
                defer { f.cleanup() }
                f.pasteboard.put(f.shot())
                let target = try f.file("a.png", OCRSample.png())
                f.picked = [target]
                let plugin = f.plugin()
                plugin.pollClipboard(); plugin.readClipboard()
                plugin.submit(query: ""); plugin.submit(query: target.path)
                plugin.choose(); plugin.open(target); plugin.accept(OCRSample.png(), label: "拖入的图片"); plugin.copy()
                pump()
                try expect(f.pasteboard.touches == 0 && f.recognizer.calls.isEmpty && f.pickerCalls == 0, "进入插件之前不得读取剪贴板、访问文件或识别")
                try expect(plugin.stage == .empty && plugin.preview == nil && plugin.message.isEmpty && !plugin.autoCopy, "进入之前应保持空白")
            case "ocr_clipboard_auto":
                let f = try OCRFixture()
                defer { f.cleanup() }
                f.recognizer.result = .success([OCRSample.line("Hello", row: 0), OCRSample.line("世界", row: 1)])
                f.pasteboard.put(f.shot())
                let plugin = f.plugin()
                plugin.activate(query: "")
                try expect(plugin.stage == .recognizing && plugin.preview != nil && plugin.sourceLabel == "剪贴板图片", "进入插件应自动识别剪贴板里的图片")
                try spin { plugin.stage == .done }
                try expect(plugin.text == "Hello\n世界" && plugin.message == "已识别 8 个字符" && !plugin.messageIsError, "应给出按行排列的结果")
                plugin.pollClipboard(); plugin.pollClipboard()
                try expect(f.recognizer.calls.count == 1 && f.pasteboard.reads == 1, "剪贴板没有变化时不得重复读取或识别")
                f.pasteboard.putText()
                plugin.pollClipboard()
                try expect(f.pasteboard.reads == 1 && f.recognizer.calls.count == 1 && plugin.text == "Hello\n世界", "剪贴板里不是图片时不读取内容，也不清掉已有结果")
                f.pasteboard.putUnreadable()
                plugin.pollClipboard()
                try expect(f.pasteboard.reads == 2 && f.recognizer.calls.count == 1 && plugin.stage == .done && plugin.message == "已识别 8 个字符", "读不出图片时保持现状，不报错")
                f.recognizer.result = .success([OCRSample.line("第二张", row: 0)])
                f.pasteboard.put(f.shot(width: 64))
                plugin.pollClipboard()
                try spin { plugin.stage == .done && plugin.text == "第二张" }
                try expect(f.recognizer.calls.count == 2 && f.recognizer.calls[1].width == 64, "剪贴板出现新图片时应自动识别")
                plugin.copy()
                try expect(f.pasteboard.written == ["第二张"] && plugin.message == "已复制到剪贴板", "应能复制结果")
                plugin.pollClipboard()
                try expect(f.recognizer.calls.count == 2 && f.pasteboard.reads == 3, "自己写入剪贴板的结果不得被当成新输入")
                plugin.deactivate()
                f.pasteboard.put(f.shot())
                plugin.pollClipboard(); plugin.readClipboard()
                try expect(f.recognizer.calls.count == 2 && f.pasteboard.reads == 3, "离开插件后不得再读取剪贴板")
                f.recognizer.result = .success([OCRSample.line("第三张", row: 0)])
                plugin.activate(query: "")
                try spin { plugin.text == "第三张" }
                try expect(f.recognizer.calls.count == 3, "再次进入时应识别期间新复制的图片")
                plugin.readClipboard()
                try spin { f.recognizer.calls.count == 4 && plugin.stage == .done }
                try expect(plugin.text == "第三张", "主动读取时即使剪贴板没有变化也重新识别")
                f.pasteboard.putText()
                plugin.readClipboard()
                try expect(plugin.messageIsError && plugin.message.contains("剪贴板里没有图片") && plugin.text == "第三张", "主动读取但没有图片时应提示，并保留已有结果")
            case "ocr_options":
                let f = try OCRFixture()
                defer { f.cleanup() }
                f.recognizer.result = .success([OCRSample.line("你好", row: 0), OCRSample.line("世界", row: 1)])
                let plugin = f.plugin()
                plugin.activate(query: "")
                try expect(!plugin.multilingual && !plugin.joinLines && !plugin.autoCopy, "三个选项默认关闭")
                plugin.setMultilingual(true)
                try expect(f.recognizer.calls.isEmpty && f.defaults.bool(forKey: OCRPlugin.multilingualKey), "没有图片时切换语言范围只保存偏好")
                f.pasteboard.put(f.shot())
                plugin.pollClipboard()
                try spin { plugin.stage == .done }
                try expect(f.recognizer.calls.last?.multilingual == true && plugin.text == "你好\n世界", "识别应带上语言范围")
                plugin.setJoinLines(true)
                try expect(plugin.text == "你好世界" && f.recognizer.calls.count == 1 && f.defaults.bool(forKey: OCRPlugin.joinLinesKey), "忽略换行只重排文字，不重新识别")
                plugin.setJoinLines(false)
                try expect(plugin.text == "你好\n世界", "关闭后恢复换行")
                plugin.setMultilingual(false)
                try expect(plugin.stage == .recognizing && plugin.text.isEmpty, "切换语言范围应对当前图片重新识别")
                try spin { plugin.stage == .done }
                try expect(f.recognizer.calls.count == 2 && f.recognizer.calls[1].multilingual == false, "重新识别应使用新的语言范围")
                plugin.setAutoCopy(true)
                try expect(f.pasteboard.written.isEmpty && f.defaults.bool(forKey: OCRPlugin.autoCopyKey), "打开自动复制不应立刻改写剪贴板")
                plugin.readClipboard()
                try spin { plugin.stage == .done }
                try expect(f.pasteboard.written == ["你好\n世界"] && plugin.message == "已识别并复制 5 个字符", "识别完成后应自动复制")
                f.pasteboard.failWrite = true
                f.pasteboard.put(f.shot())
                plugin.pollClipboard()
                try spin { plugin.stage == .done }
                try expect(plugin.messageIsError && plugin.message.contains("无法写入剪贴板") && plugin.text == "你好\n世界", "写入失败应提示，结果仍保留")
                let restored = f.plugin()
                try expect(!restored.autoCopy, "进入之前不读取偏好")
                restored.activate(query: "")
                try expect(restored.autoCopy && !restored.multilingual && !restored.joinLines, "选项应在下次进入时恢复")
            case "ocr_copy_clear":
                let f = try OCRFixture()
                defer { f.cleanup() }
                let plugin = f.plugin()
                plugin.activate(query: "")
                plugin.copy()
                try expect(f.pasteboard.written.isEmpty, "没有结果时复制不做任何事")
                f.recognizer.hold = true
                f.recognizer.result = .success([OCRSample.line("第一张", row: 0)])
                f.pasteboard.put(f.shot())
                plugin.pollClipboard()
                try expect(plugin.stage == .recognizing, "应进入识别中")
                plugin.copy()
                try expect(f.pasteboard.written.isEmpty, "识别中不能复制")
                plugin.clear()
                try expect(plugin.stage == .empty && plugin.preview == nil && plugin.sourceLabel.isEmpty && f.recognizer.canceled == 1, "清空应取消进行中的识别")
                f.recognizer.flush(); pump()
                try expect(plugin.stage == .empty && plugin.text.isEmpty, "清空后不应再出现结果")
                f.recognizer.ignoresCancel = true
                f.pasteboard.put(f.shot())
                plugin.pollClipboard()
                f.recognizer.result = .success([OCRSample.line("第二张", row: 0)])
                f.pasteboard.put(f.shot(width: 64))
                plugin.pollClipboard()
                try expect(f.recognizer.calls.count == 3, "两张新图片都应发起识别")
                f.recognizer.flush(); pump()
                try expect(plugin.stage == .done && plugin.text == "第二张", "换图后旧图片迟到的结果必须丢弃")
                plugin.text = "改过的文字"
                plugin.copy()
                try expect(f.pasteboard.written == ["改过的文字"] && plugin.message == "已复制到剪贴板", "应复制用户修改后的文字")
                f.pasteboard.failWrite = true
                plugin.copy()
                try expect(plugin.messageIsError && plugin.message == "无法写入剪贴板", "写入失败应提示")
                f.pasteboard.failWrite = false
                f.pasteboard.put(f.shot())
                plugin.pollClipboard()
                plugin.clear()
                f.recognizer.flush(); pump()
                try expect(plugin.stage == .empty && plugin.preview == nil && plugin.text.isEmpty && plugin.message.isEmpty, "清空后迟到的结果不得把图片带回来")
            case "ocr_failures":
                let f = try OCRFixture()
                defer { f.cleanup() }
                let plugin = f.plugin()
                plugin.activate(query: "")
                f.recognizer.result = .failure(.engine("boom"))
                f.pasteboard.put(f.shot())
                plugin.pollClipboard()
                try spin { plugin.stage == .done }
                try expect(plugin.messageIsError && plugin.message == "识别失败：boom" && plugin.text.isEmpty && plugin.preview != nil, "识别失败应提示并保留图片")
                f.recognizer.result = .success([])
                plugin.readClipboard()
                try spin { plugin.stage == .done && !plugin.messageIsError }
                try expect(plugin.message.contains("没有识别到文字") && plugin.message.contains("多语言"), "没有文字时应提示可打开多语言")
                plugin.setMultilingual(true)
                try spin { plugin.stage == .done }
                try expect(plugin.message == "没有识别到文字", "已打开多语言时不再重复建议")
                plugin.setAutoCopy(true)
                plugin.readClipboard()
                try spin { plugin.stage == .done }
                try expect(f.pasteboard.written.isEmpty, "没有文字时不得改写剪贴板")
                try expect(OCRFailure.missing.message.contains("找不到") && OCRFailure.tooLarge.message.contains("50 MB")
                           && OCRFailure.unreadable.message.contains("无法读取"), "失败原因应是可读的中文")
            case "ocr_file_input":
                let f = try OCRFixture()
                defer { f.cleanup() }
                f.recognizer.result = .success([OCRSample.line("文件里的字", row: 0)])
                let good = try f.file("shot 1.png", OCRSample.png(width: 80))
                let broken = try f.file("broken.png", Data("not an image".utf8))
                let plugin = f.plugin()
                plugin.activate(query: "")
                plugin.submit(query: good.path)
                try spin { plugin.stage == .done }
                try expect(plugin.text == "文件里的字" && plugin.sourceLabel == "shot 1.png" && f.recognizer.calls.last?.width == 80, "粘贴路径回车应识别该文件")
                try expect(f.pasteboard.reads == 0, "按路径识别不读取剪贴板内容")
                plugin.submit(query: f.root.appendingPathComponent("missing.png").path)
                try spin { plugin.messageIsError }
                try expect(plugin.message == "找不到这个文件" && plugin.text == "文件里的字", "找不到文件时保留已有结果")
                plugin.submit(query: broken.path)
                try spin { plugin.message.contains("无法读取") }
                plugin.submit(query: f.root.path)
                try spin { plugin.message == "找不到这个文件" }
                plugin.submit(query: "abc")
                try expect(plugin.messageIsError && plugin.message.contains("完整路径"), "不是路径的输入应提示")
                let huge = f.root.appendingPathComponent("huge.png")
                try expect(FileManager.default.createFile(atPath: huge.path, contents: nil), "无法创建测试文件")
                let handle = try FileHandle(forWritingTo: huge)
                try handle.truncate(atOffset: UInt64(OCRImage.maxFileSize) + 1)
                try handle.close()
                plugin.open(huge)
                try spin { plugin.message.contains("50 MB") }
                try expect(f.recognizer.calls.count == 1, "失败的输入不得进入识别")
                f.picked = []
                plugin.choose()
                pump()
                try expect(f.pickerCalls == 1 && f.recognizer.calls.count == 1, "取消选择不做任何事")
                f.picked = [good]
                f.recognizer.result = .success([OCRSample.line("选中的图", row: 0)])
                plugin.choose()
                try spin { plugin.text == "选中的图" }
                f.recognizer.result = .success([OCRSample.line("拖入的字", row: 0)])
                plugin.accept(OCRSample.png(), label: "拖入的图片")
                try spin { plugin.text == "拖入的字" }
                try expect(plugin.sourceLabel == "拖入的图片", "拖入的图片数据应直接识别")
                plugin.accept(Data("x".utf8), label: "拖入的图片")
                try expect(plugin.messageIsError && plugin.message.contains("无法读取") && plugin.text == "拖入的字", "无法解码的数据应提示并保留已有结果")
                f.recognizer.result = .success([OCRSample.line("剪贴板的字", row: 0)])
                f.pasteboard.put(f.shot())
                plugin.submit(query: "")
                try spin { plugin.text == "剪贴板的字" }
                f.recognizer.hold = true
                f.recognizer.result = .success([OCRSample.line("识别中的图", row: 0)])
                plugin.readClipboard()
                try expect(plugin.stage == .recognizing, "应进入识别中")
                plugin.open(f.root.appendingPathComponent("missing.png"))
                try spin { plugin.message == "找不到这个文件" }
                f.recognizer.flush(); pump()
                try expect(plugin.stage == .done && plugin.text == "识别中的图", "读取文件失败不得打断进行中的识别")
            case "ocr_keeps_panel_open":
                let f = try OCRFixture()
                defer { f.cleanup() }
                let plugin = f.plugin()
                let host = PluginHost(plugins: [plugin], defaults: nil)
                try expect(host.matching("ocr").isEmpty, "OCR 插件默认停用")
                host.setEnabled("ocr", true)
                try expect(host.matching("文字识别").count == 1 && host.matching("OCR").count == 1 && plugin.badge == nil, "启用后可按名称与关键词找到")
                try expect(f.pasteboard.touches == 0, "启用但未进入时不得访问剪贴板")
                host.open("ocr")
                try expect(host.keepsPanelOpen, "还没有图片时面板保持显示，方便去截图或拖入")
                f.pasteboard.put(f.shot())
                plugin.pollClipboard()
                try expect(!host.keepsPanelOpen, "有图片后恢复失焦收起")
                try spin { plugin.stage == .done }
                plugin.clear()
                try expect(host.keepsPanelOpen, "清空后再次保持显示")
                host.close()
                try expect(!host.keepsPanelOpen, "退出插件后恢复原有行为")

            // MARK: JSON 编辑器

            case "json_parse_format":
                let source = #"{"b":1.0,"a":[1,2e5,-0.5,12345678901234567890],"s":"中\n/","e":{},"l":[],"t":true,"f":false,"n":null}"#
                let value = try jsonTree(source)
                try expect(JSONWriter.compact(value) == source, "压缩不得改变键的顺序、数字与字符串的写法")
                let pretty = #"""
                {
                  "b": 1.0,
                  "a": [
                    1,
                    2e5,
                    -0.5,
                    12345678901234567890
                  ],
                  "s": "中\n/",
                  "e": {},
                  "l": [],
                  "t": true,
                  "f": false,
                  "n": null
                }
                """#
                try expect(JSONWriter.pretty(value) == pretty, "格式化应每层缩进两个空格，空对象与空数组保持一行")
                try expect(JSONWriter.compact(try jsonTree(pretty)) == source, "格式化后再压缩应还原")
                try expect(try jsonTree(" \n\t[ ]\r\n ") == .array([]), "应忽略首尾空白")
                try expect(try jsonTree("\u{FEFF}{}") == .object([]), "应忽略开头的 BOM")
                for scalar in ["0", "-1", "1.5e-3", #""x""#, "true", "null"] {
                    try expect(JSONWriter.pretty(try jsonTree(scalar)) == scalar, "标量也是有效的 JSON：\(scalar)")
                }
                try expect(try jsonTree(#"{"a":1,"a":2}"#) == .object([JSONMember(key: #""a""#, value: .number("1")),
                                                                      JSONMember(key: #""a""#, value: .number("2"))]), "重复的键应原样保留")
                let nested = String(repeating: "[", count: 500) + String(repeating: "]", count: 500)
                try expect(JSONWriter.compact(try jsonTree(nested)) == nested, "应支持较深的嵌套")
                let tooDeep = String(repeating: "[", count: 600) + String(repeating: "]", count: 600)
                guard case .failure(let depthError) = JSONParser.parse(tooDeep) else { throw TestFailure(description: "过深的嵌套应被拒绝") }
                try expect(depthError.reason.contains("512"), "应说明嵌套上限")
            case "json_errors":
                let cases: [(String, Int, Int, String)] = [
                    ("", 1, 1, "内容为空"),
                    ("   ", 1, 4, "内容为空"),
                    (#"{"a":1,}"#, 1, 8, "结尾逗号"),
                    ("[1,2,]", 1, 6, "结尾逗号"),
                    ("{'a':1}", 1, 2, "键名必须用双引号"),
                    ("['a']", 1, 2, "不能用单引号"),
                    (#"{"a" 1}"#, 1, 6, "冒号"),
                    (#"{"a":1 "b":2}"#, 1, 8, "逗号或 }"),
                    ("[1 2]", 1, 4, "逗号或 ]"),
                    (#"{"a":}"#, 1, 6, "缺少一个值"),
                    (#"{"a":1"#, 1, 7, "缺少结尾的 }"),
                    ("[1,", 1, 4, "缺少结尾的 ]"),
                    (#""abc"#, 1, 1, "缺少结尾的双引号"),
                    ("\"a\nb\"", 1, 3, "不能直接换行"),
                    (#""\x""#, 1, 2, "无效的转义"),
                    (#""\u12g4""#, 1, 2, "4 位十六进制"),
                    ("01", 1, 2, "多余的 0"),
                    ("1.", 1, 3, "小数点后面"),
                    ("1e", 1, 3, "指数"),
                    ("-", 1, 2, "负号后面"),
                    ("tru", 1, 1, "true"),
                    ("True", 1, 1, "应该是一个值"),
                    ("{} x", 1, 4, "多余内容"),
                    ("// c\n{}", 1, 1, "不支持注释"),
                    ("{\"a\":1, // c\n\"b\":2}", 1, 9, "不支持注释"),
                    ("{\n  \"名字\": \"值\",\n  \"b\": oops\n}", 3, 8, "应该是一个值"),
                ]
                for (text, line, column, reason) in cases {
                    guard case .failure(let error) = JSONParser.parse(text) else { throw TestFailure(description: "不应通过：\(text)") }
                    let position = error.position(in: text)
                    try expect(position.line == line && position.column == column && error.reason.contains(reason),
                               "\(text) 应报第 \(line) 行第 \(column) 列（\(reason)），实际为第 \(position.line) 行第 \(position.column) 列：\(error.reason)")
                }
                for (text, column, utf16) in [(#"{"名": x}"#, 7, 6), (#"["😀", x]"#, 7, 7)] {
                    guard case .failure(let error) = JSONParser.parse(text) else { throw TestFailure(description: "不应通过：\(text)") }
                    let position = error.position(in: text)
                    try expect(position.column == column && position.utf16 == utf16, "列按字符计，光标位置按 UTF-16 计：\(text)")
                }
            case "json_path":
                try expect(JSONPath.parse("") == [] && JSONPath.parse("this") == [] && JSONPath.parse("$") == [], "空路径表示全部")
                try expect(JSONPath.parse(".data.items[0].name") == [.key("data"), .key("items"), .index(0), .key("name")], "应解析键与下标")
                try expect(JSONPath.parse("this.a[-1]") == [.key("a"), .index(-1)], "开头的 this 可省略，下标可为负")
                try expect(JSONPath.parse(#"$["a b"]['c']"#) == [.key("a b"), .key("c")], "方括号里可写带空格的键")
                try expect(JSONPath.parse("data.list[*].id") == [.key("data"), .key("list"), .wildcard, .key("id")], "开头的点可省略，[*] 表示每一项")
                try expect(JSONPath.parse(".*") == [.wildcard] && JSONPath.parse("thisThing.x") == [.key("thisThing"), .key("x")], "以 this 开头的键名不应被截断")
                for bad in [".", ".a.", "[", "[1", "[abc]", ".a b", #"["a""#, ".a]"] where bad != ".a]" {
                    try expect(JSONPath.parse(bad) == nil, "写法不完整的路径应判为无效：\(bad)")
                }
                let document = try jsonTree(#"{"data":{"items":[{"id":1,"name":"甲","tags":["x","y"]},{"id":2},{"id":3,"name":"丙"}],"a b":true},"key":7,"dup":1,"dup":2}"#)
                func pick(_ path: String) -> String? {
                    JSONPath.parse(path).flatMap { JSONPath.apply($0[...], to: document) }.map(JSONWriter.compact)
                }
                try expect(pick("") == JSONWriter.compact(document), "空路径返回全部")
                try expect(pick(".data.items[0].name") == #""甲""# && pick("data.items[-1].id") == "3", "应按键与下标取值")
                try expect(pick(".data.items[*].name") == #"["甲","丙"]"#, "通配之后缺少该键的项应略过")
                try expect(pick(".data.items[*].id") == "[1,2,3]" && pick(".data.items[0].tags[*]") == #"["x","y"]"#, "通配应返回数组")
                try expect(pick(#".data["a b"]"#) == "true" && pick(".key") == "7" && pick(".dup") == "2", "应支持带空格的键、转义写法的键，重复的键取最后一个")
                try expect(pick(".data.*")?.hasPrefix("[[{") == true && pick(".data.*")?.hasSuffix(",true]") == true, "通配也可作用于对象的每个值")
                try expect(pick(".missing") == nil && pick(".data.items[9]") == nil && pick(".data.items.name") == nil
                           && pick(".data[0]") == nil && pick(".key.x") == nil, "没有匹配时返回 nil")
            case "json_convert":
                try expect(JSONText.encode("a\"b\\c\n\t\u{01}中/") == #""a\"b\\c\n\t\u0001中/""#, "转义应覆盖引号、反斜杠与控制字符，不动中文与斜杠")
                try expect(JSONText.decode(#""a\"b中\n""#) == "a\"b中\n" && JSONText.decode("abc") == nil, "应能还原字符串字面量")
                try expect(JSONText.key(#""name""#, matches: "name") && !JSONText.key(#""name""#, matches: "nam")
                           && JSONText.key(#""key""#, matches: "key"), "键的比较应识别转义写法")
                let sorted = JSONWriter.compact(JSONConvert.sorted(try jsonTree(#"{"b":{"z":1,"a":2},"a":[{"y":1,"x":2}],"B":0}"#)))
                try expect(sorted == #"{"B":0,"a":[{"x":2,"y":1}],"b":{"a":2,"z":1}}"#, "应递归地按键名排序")
                let query = JSONConvert.fromQuery("a=1&b=hello%20world&c=x+y&a=2&empty=&flag")
                try expect(query == "{\n  \"a\": [\n    \"1\",\n    \"2\"\n  ],\n  \"b\": \"hello world\",\n  \"c\": \"x y\",\n  \"empty\": \"\",\n  \"flag\": \"\"\n}",
                           "URL 参数应转成对象：解码、同名合并为数组、值保留为字符串")
                try expect(JSONConvert.fromQuery("https://example.com/path?name=%E5%BC%A0%E4%B8%89&id=7#top") == "{\n  \"name\": \"张三\",\n  \"id\": \"7\"\n}",
                           "带查询串的链接只取参数部分")
                for plain in ["", #"{"a":1}"#, "[1]", #""a=b""#, "hello", "a = b", "https://example.com/a=b", "a=1\nb=2", "=x"] {
                    try expect(JSONConvert.fromQuery(plain) == nil, "不是 URL 参数的内容不得转换：\(plain)")
                }
                try expect(JSONSummary.title("{ \"a\" : 1 ,\n \"b\" : [ 1, 2 ] }") == #"{"a":1,"b":[1,2]}"#, "有效 JSON 的摘要取压缩后的开头")
                try expect(JSONSummary.title("  not   json\n at all ") == "not json at all", "其余内容的摘要去掉多余空白")
                try expect(JSONSummary.title(String(repeating: "x", count: 500)).count == 80, "摘要最多 80 个字符")
                try expect(JSONSummary.size("abc") == "3 B" && JSONSummary.size(String(repeating: "x", count: 1536)) == "1.5 KB", "大小应易读")
                try expect(JSONSummary.describe(try jsonTree(#"{"a":1,"b":2}"#)) == "对象 · 2 个键"
                           && JSONSummary.describe(try jsonTree("[1,2,3]")) == "数组 · 3 项", "状态栏应描述内容的类型与规模")
            case "json_idle_no_io":
                let f = JSONFixture([JSONRecord(id: "old", title: "{}", text: "{}", updated: 1)])
                let plugin = f.plugin()
                plugin.edit(#"{"a":1}"#); plugin.format(); plugin.minify(); plugin.sortKeys(); plugin.escape(); plugin.unescape()
                plugin.copy(); plugin.newDocument(); plugin.open("old"); plugin.remove("old"); plugin.requestClear(); plugin.confirmClear()
                plugin.submit(query: ".a"); plugin.locateError(); plugin.flush(); plugin.deactivate()
                try expect(!plugin.paste("a=1") && plugin.filter(".a") == .off, "进入之前粘贴与过滤都不生效")
                try expect(f.store.loads == 0 && f.store.saves == 0 && f.copied.isEmpty, "进入插件之前不得读取或写入历史，也不得改写剪贴板")
                try expect(plugin.text.isEmpty && plugin.history.isEmpty && plugin.status == .empty && plugin.message.isEmpty
                           && !plugin.confirmingClear, "进入之前应保持空白")
                let host = PluginHost(plugins: [plugin], defaults: nil)
                try expect(host.matching("json").isEmpty, "JSON 编辑器默认停用")
                host.setEnabled("json", true)
                try expect(host.matching("格式化").count == 1 && host.matching("JSON").count == 1 && plugin.badge == nil
                           && !plugin.keepsPanelOpen, "启用后可按名称与关键词找到，不改变面板的失焦收起")
                host.flush()
                try expect(f.store.loads == 0, "启用但未进入时不得读取历史")
                host.open("json")
                try expect(f.store.loads == 1 && plugin.history.count == 1, "进入插件时才读取历史")
                host.close(); host.open("json")
                try expect(f.store.loads == 1 && f.store.saves == 0, "历史只读取一次；没有内容时离开不写入")
            case "json_edit_actions":
                let f = JSONFixture()
                let plugin = f.entered()
                plugin.format()
                try expect(plugin.messageIsError && plugin.message.contains("请先输入") && plugin.status == .empty, "空内容时应提示")
                plugin.edit(#"{"b":1,"a":[1,2]}"#)
                try expect(plugin.status == .valid("对象 · 2 个键") && plugin.message.isEmpty, "输入后应立即校验并清掉旧提示")
                plugin.format()
                try expect(plugin.text == "{\n  \"b\": 1,\n  \"a\": [\n    1,\n    2\n  ]\n}" && plugin.message == "已格式化"
                           && plugin.document == 0, "格式化不换文档，因此可以撤销")
                plugin.sortKeys()
                try expect(plugin.text.hasPrefix("{\n  \"a\": [") && plugin.message == "已按键名排序", "应按键名排序")
                plugin.minify()
                try expect(plugin.text == #"{"a":[1,2],"b":1}"# && plugin.message == "已压缩为一行", "应压缩为一行")
                plugin.escape()
                try expect(plugin.text == #""{\"a\":[1,2],\"b\":1}""# && plugin.status == .valid("字符串"), "应转义为一个 JSON 字符串")
                plugin.unescape()
                try expect(plugin.text == #"{"a":[1,2],"b":1}"# && plugin.message == "已去转义", "应还原为原文")
                plugin.edit(#"{\"x\":1}"#)
                plugin.unescape()
                try expect(plugin.text == #"{"x":1}"#, "没有外层引号的转义片段也能还原")
                plugin.unescape()
                try expect(plugin.messageIsError && plugin.message.contains("无法去转义") && plugin.text == #"{"x":1}"#, "不是转义内容时应提示并保持原样")
                plugin.edit("{\n  \"名\": 1,\n  \"b\": oops\n}")
                guard case .invalid(let line, let column, let reason) = plugin.status else { throw TestFailure(description: "应判为无效") }
                try expect(line == 3 && column == 8 && reason.contains("应该是一个值") && plugin.focus == nil, "边输入边校验只更新状态，不移动光标")
                plugin.format()
                try expect(plugin.messageIsError && plugin.message.hasPrefix("第 3 行第 8 列：")
                           && plugin.focus == JSONFocus(serial: 1, offset: 19), "格式化失败应指出位置并把光标移过去")
                plugin.locateError()
                try expect(plugin.focus == JSONFocus(serial: 2, offset: 19), "「定位」应再次把光标移到出错处")
                let broken = plugin.text
                plugin.minify(); plugin.sortKeys()
                try expect(plugin.text == broken, "无效内容不得被改写")
                plugin.copy()
                try expect(f.copied == [broken] && plugin.message == "已复制到剪贴板", "应能复制编辑器内容")
                f.failCopy = true
                plugin.copy()
                try expect(plugin.messageIsError && plugin.message == "无法写入剪贴板", "写入失败应提示")
                plugin.edit("[" + String(repeating: "1,", count: JSONEditorPlugin.liveCheckBytes / 2) + "1]")
                try expect(plugin.status == .unchecked, "超过上限时不边输入边校验")
                plugin.edit("   ")
                f.failCopy = false
                plugin.escape(); plugin.unescape(); plugin.copy()
                try expect(plugin.status == .empty && plugin.text == "   " && f.copied.count == 1, "空白内容不参与转换与复制")
            case "json_history_record":
                let f = JSONFixture()
                let plugin = f.entered()
                plugin.edit(#"{"a":1}"#)
                try expect(f.store.saves == 0 && plugin.history.isEmpty && plugin.currentID == nil, "编辑过程中不写入历史")
                plugin.flush()
                try expect(f.store.saves == 1 && plugin.currentID == "r1"
                           && f.store.records == [JSONRecord(id: "r1", title: #"{"a":1}"#, text: #"{"a":1}"#, updated: 1_800_000_000)], "收起面板时应记入历史")
                plugin.flush(); plugin.deactivate()
                try expect(f.store.saves == 1, "内容没有变化时不重复写入")
                plugin.activate(query: "")
                try expect(plugin.text == #"{"a":1}"# && f.store.loads == 1, "同一次运行内再次进入，内容仍在")
                f.clock = f.clock.addingTimeInterval(60)
                plugin.edit(#"{"a":2}"#)
                plugin.deactivate()
                try expect(f.store.records.count == 1 && f.store.records[0].id == "r1" && f.store.records[0].text == #"{"a":2}"#
                           && f.store.records[0].updated == 1_800_000_060, "同一份文档继续编辑应更新原记录")
                plugin.activate(query: "")
                plugin.newDocument()
                try expect(plugin.text.isEmpty && plugin.currentID == nil && plugin.document == 1 && f.store.saves == 2, "新建不产生空记录")
                plugin.edit("[1,2,3]")
                plugin.newDocument()
                try expect(f.store.records.map { $0.id } == ["r2", "r1"] && plugin.text.isEmpty && plugin.document == 2, "新建前应先把当前内容记入历史，最近的在前")
                plugin.edit(#"{"a":2}"#)
                plugin.flush()
                try expect(f.store.records.map { $0.id } == ["r1", "r2"] && plugin.currentID == "r1", "与某条历史完全相同时不重复记录，只提到最前")
                plugin.newDocument()
                plugin.edit("  \n ")
                plugin.flush(); plugin.deactivate()
                try expect(f.store.records.count == 2, "空白内容不记入历史")
                plugin.activate(query: "")
                let saves = f.store.saves
                plugin.edit(String(repeating: "x", count: JSONEditorPlugin.maxRecordBytes + 1))
                plugin.flush()
                try expect(f.store.saves == saves && plugin.messageIsError && plugin.message.contains("1 MB"), "超过 1 MB 的内容不记入历史并提示")
                plugin.edit(#"{"c":3}"#)
                f.store.failSave = true
                plugin.flush()
                try expect(plugin.messageIsError && plugin.message.contains("历史保存失败") && plugin.history.count == 2 && plugin.currentID == nil, "保存失败应提示，界面不得显示没有写入的记录")
                f.store.failSave = false
                plugin.flush()
                try expect(f.store.records.first?.text == #"{"c":3}"# && plugin.history.count == 3, "保存恢复后应补记")
            case "json_history_open_remove":
                let seed = [JSONRecord(id: "b", title: "[2]", text: "[2]", updated: 20), JSONRecord(id: "a", title: "[1]", text: "[1]", updated: 10)]
                let f = JSONFixture(seed)
                let plugin = f.entered()
                try expect(plugin.history == seed && plugin.text.isEmpty && plugin.currentID == nil, "进入时读出历史，编辑器保持空白")
                plugin.open("a")
                try expect(plugin.text == "[1]" && plugin.currentID == "a" && plugin.document == 1 && plugin.status == .valid("数组 · 1 项")
                           && f.store.saves == 0, "打开历史应载入内容，且不改写历史")
                plugin.open("a"); plugin.flush(); plugin.deactivate(); plugin.activate(query: "")
                try expect(f.store.saves == 0 && plugin.history == seed, "没有改动时不写入，也不改变顺序")
                plugin.open("missing")
                try expect(plugin.text == "[1]" && plugin.document == 1, "不存在的记录不做任何事")
                plugin.edit("[1,1]")
                plugin.open("b")
                try expect(plugin.text == "[2]" && plugin.currentID == "b" && plugin.document == 2, "应切换到另一条")
                try expect(f.store.records.map { $0.id } == ["a", "b"] && f.store.records[0].text == "[1,1]", "切换前应先保存正在编辑的那条")
                plugin.edit("[2,2]")
                plugin.open("b")
                try expect(plugin.text == "[2,2]" && plugin.document == 2 && f.store.records[0].id == "b" && f.store.records[0].text == "[2,2]",
                           "点正在编辑的这一条只保存，不把内容换回旧的")
                plugin.remove("a")
                try expect(f.store.records.map { $0.id } == ["b"] && plugin.currentID == "b" && plugin.text == "[2,2]", "删除其他记录不影响当前内容")
                plugin.remove("b")
                try expect(f.store.records.isEmpty && plugin.currentID == nil && plugin.text == "[2,2]", "删除当前记录不清空编辑器")
                let saves = f.store.saves
                plugin.flush(); plugin.deactivate(); plugin.activate(query: "")
                try expect(f.store.saves == saves && plugin.history.isEmpty, "已删除的内容不改动就不再记入历史")
                plugin.edit("[2,2,2]")
                plugin.flush()
                try expect(f.store.records.count == 1 && f.store.records[0].text == "[2,2,2]", "再次修改后照常记录")
                plugin.newDocument(); plugin.edit("{}"); plugin.flush()
                try expect(plugin.history.count == 2, "应有两条历史")
                plugin.confirmClear()
                try expect(plugin.history.count == 2, "未经确认不能清空")
                plugin.requestClear()
                try expect(plugin.confirmingClear, "清空前应先确认")
                plugin.cancelClear()
                try expect(!plugin.confirmingClear && plugin.history.count == 2, "取消后历史不变")
                plugin.requestClear(); plugin.confirmClear()
                try expect(plugin.history.isEmpty && f.store.records.isEmpty && !plugin.confirmingClear && plugin.message == "已清空历史"
                           && plugin.text == "{}", "确认后清空全部历史，编辑器保持不动")
                plugin.flush()
                try expect(f.store.records.isEmpty, "清空后当前内容不改动就不再记入")
                plugin.requestClear()
                try expect(!plugin.confirmingClear, "没有历史时不需要确认")
                plugin.edit(#"{"k":1}"#); plugin.flush()
                f.store.failSave = true
                plugin.remove(plugin.history[0].id)
                try expect(plugin.history.count == 1 && plugin.messageIsError && plugin.message.contains("删除失败"), "删除失败应提示并保留记录")
                plugin.requestClear(); plugin.confirmClear()
                try expect(plugin.history.count == 1 && plugin.message.contains("清空失败"), "清空失败应提示并保留记录")
                f.store.failSave = false
                plugin.requestClear(); plugin.deactivate()
                try expect(!plugin.confirmingClear, "离开插件应撤销未完成的确认")
            case "json_history_limits":
                let many = (0..<60).map { JSONRecord(id: "s\($0)", title: "[\($0)]", text: "[\($0)]", updated: Double(1000 - $0)) }
                let seed = [JSONRecord(id: "blank", title: "", text: "", updated: 2000), many[0],
                            JSONRecord(id: "s0", title: "dup", text: "[\"dup\"]", updated: 1)] + many.dropFirst()
                let f = JSONFixture(seed)
                let plugin = f.entered()
                try expect(plugin.history.count == JSONEditorPlugin.maxRecords && plugin.history.first?.id == "s0" && plugin.history.first?.text == "[0]"
                           && plugin.history.last?.id == "s49", "读入时最多保留 50 条，丢弃空白、重复标识与较旧的记录")
                plugin.edit(#"{"new":true}"#)
                plugin.flush()
                try expect(f.store.records.count == 50 && f.store.records.first?.text == #"{"new":true}"# && f.store.records.last?.id == "s48", "新增时丢弃最旧的一条")
                let chunk = String(repeating: "x", count: JSONEditorPlugin.maxRecordBytes)
                let heavy = (0..<10).map { JSONRecord(id: "h\($0)", title: "x", text: chunk, updated: Double(100 - $0)) }
                try expect(JSONEditorPlugin.limited(heavy).map { $0.id } == (0..<8).map { "h\($0)" }, "总大小超过 8 MB 时从最旧的开始丢弃")
                let oversized = JSONRecord(id: "big", title: "x", text: chunk + "x", updated: 1)
                try expect(JSONEditorPlugin.limited([oversized, heavy[0]]).map { $0.id } == ["h0"], "单条超限的记录直接丢弃")
                let again = f.plugin()
                again.activate(query: "")
                try expect(again.history == f.store.records && again.text.isEmpty && again.currentID == nil, "重新启动后历史仍在，编辑器从空白开始")
            case "json_file_store":
                let root = FileManager.default.temporaryDirectory
                    .appendingPathComponent("claude-switcher-json-tests-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: root) }
                let url = root.appendingPathComponent("plugins/json/history.json")
                let store = FileJSONHistoryStore(url: url)
                try expect(store.load().isEmpty && !FileManager.default.fileExists(atPath: root.path), "读取不存在的历史不得创建任何文件")
                let records = [JSONRecord(id: "1", title: #"{"k":"值"}"#, text: "{\n  \"k\": \"值\"\n}", updated: 1_800_000_000.5)]
                try expect(store.save(records) && store.load() == records, "应能写入并原样读回")
                let fileMode = (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
                let folderMode = (try FileManager.default.attributesOfItem(atPath: url.deletingLastPathComponent().path)[.posixPermissions] as? NSNumber)?.intValue
                try expect(fileMode == 0o600 && folderMode == 0o700, "历史文件与目录应仅本人可读写")
                try expect(store.save([]) && store.load().isEmpty, "应能清空")
                try expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) == ["history.json"], "不应留下临时文件")
                try Data("not json".utf8).write(to: url)
                try expect(store.load().isEmpty, "损坏的文件按没有历史处理")
                try Data(#"{"version":2,"records":[]}"#.utf8).write(to: url)
                try expect(store.load().isEmpty, "不认识的版本不读取")
                try expect(store.save(records) && store.load() == records, "损坏后仍可重新写入")
                let outside = root.appendingPathComponent("outside.json")
                try Data(#"{"version":1,"records":[{"id":"x","title":"t","text":"[]","updated":1}]}"#.utf8).write(to: outside)
                try FileManager.default.removeItem(at: url)
                try FileManager.default.createSymbolicLink(at: url, withDestinationURL: outside)
                try expect(store.load().isEmpty, "历史文件是符号链接时不读取")
                try expect(store.save(records) && store.load() == records, "写入应替换符号链接本身")
                try expect(try String(contentsOf: outside, encoding: .utf8).contains(#""id":"x""#), "不得改动符号链接指向的文件")
                try expect(FileJSONHistoryStore.standard().url.path.hasSuffix("/Library/Application Support/claude-switcher/plugins/json/history.json"),
                           "正式位置应在本人的 Application Support 下")
            case "json_filter_copy":
                let f = JSONFixture()
                let plugin = f.entered()
                plugin.edit(#"{"data":{"items":[{"id":1},{"id":2}]}}"#)
                try expect(plugin.filter("") == .off && plugin.filter("   ") == .off, "搜索框为空时不过滤")
                try expect(plugin.filter(".data.items[*].id") == .result("[\n  1,\n  2\n]")
                           && plugin.filter(" this.data.items[1] ") == .result("{\n  \"id\": 2\n}"), "应显示格式化后的过滤结果")
                try expect(plugin.filter(".data.") == .invalidPath && plugin.filter(".nope") == .noMatch, "应区分路径不完整与没有匹配")
                plugin.submit(query: ".data.items[0].id")
                try expect(f.copied == ["1"] && plugin.message == "已复制过滤结果", "回车应复制过滤结果")
                plugin.submit(query: ".nope"); plugin.submit(query: "")
                try expect(f.copied.count == 1, "没有结果时回车不复制")
                plugin.edit(#"{"data":"#)
                try expect(plugin.filter(".data") == .invalidJSON, "内容无效时不能过滤")
                plugin.edit(#"{"data":5}"#)
                try expect(plugin.filter(".data") == .result("5"), "内容变化后过滤结果应随之更新")
                try expect(!plugin.paste("a=1&b=2") && plugin.text == #"{"data":5}"#, "编辑器不为空时按原样粘贴")
                plugin.newDocument()
                try expect(!plugin.paste(#"{"a":1}"#) && !plugin.paste("hello") && plugin.text.isEmpty, "普通内容按原样粘贴")
                try expect(plugin.paste("a=1&b=2") && plugin.text == "{\n  \"a\": \"1\",\n  \"b\": \"2\"\n}"
                           && plugin.message == "已把 URL 参数转换为 JSON" && plugin.document == 1, "往空编辑器粘贴 URL 参数应转成 JSON，且不换文档")
                plugin.deactivate()
                try expect(plugin.filter(".a") == .off, "离开插件后不再过滤")
            case "json_host_flush":
                let f = JSONFixture()
                let plugin = f.plugin()
                let probe = ProbePlugin(id: "probe", title: "探针")
                let host = PluginHost(plugins: [plugin, probe], defaults: nil)
                host.setEnabled("json", true); host.setEnabled("probe", true)
                let delegate = AppDelegate(vm: VM(core: "/nonexistent/claude-switch.sh", monitorInterval: nil), plugins: host)
                NSApplication.shared.setActivationPolicy(.accessory)
                delegate.showMainWindow()
                pump(0.4)
                delegate.hidePanel()
                try expect(f.store.loads == 0 && f.store.saves == 0, "没有进入插件时收起面板不触碰历史")
                delegate.showMainWindow()
                host.open("json")
                plugin.edit(#"{"a":1}"#)
                delegate.hidePanel()
                try expect(f.store.records.map { $0.text } == [#"{"a":1}"#] && host.activeID == "json", "收起面板时应把当前内容记入历史，插件保持打开")
                delegate.showMainWindow()
                plugin.edit(#"{"a":2}"#)
                delegate.handleEscape()
                try spin { host.activeID == nil }
                try expect(f.store.records.map { $0.text } == [#"{"a":2}"#], "按 Esc 离开插件时应更新这条记录")
                host.open("json")
                plugin.edit(#"{"a":3}"#)
                delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
                try expect(f.store.records.map { $0.text } == [#"{"a":3}"#], "退出 App 时应记入历史")
                host.open("probe")
                host.flush()
                try expect(probe.events == ["activate:"], "不需要保存内容的插件不受影响")
                delegate.hidePanel()
            default:
                throw TestFailure(description: "未知测试场景：\(name)")
            }
            print("PASS \(name)")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
