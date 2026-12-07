import SwiftUI
import Combine
import Security

// MARK: - 插件框架
//
// 插件是编译进 App 的独立附加功能，统一经 PluginHost 登记、启用与呈现。
//
// 边界（新增插件时必须保持）：
//   · 插件拿不到 VM、核心脚本、账号存档或守护进程，宿主只交给它一个搜索词绑定；
//   · 插件默认全部停用，全部停用时快捷面板与接入插件框架前完全一致；
//   · 用户进入插件之前，插件不得读取凭据、访问钥匙串或发起网络请求；
//   · 插件不得写客户端日志或诊断包，也不得影响 14 项检查、账号切换与更新流程；
//   · 业务数据默认只放内存。确需跨次保留时，只写该插件在 Application Support 下的专属文件
//     （仅本人可读写、有上限、界面内可删除），不得写进 ~/.claude-switcher，不得存凭据；
//   · 需要调用 AI 模型的插件一律经 AIService（全局配置）发请求，不自带服务商与密钥；
//     只在用户点了生成之后调用，并在文档里写明发出去的内容。
//
// 新增插件：在 app/plugins/ 下新建一个 Swift 文件实现 SwitcherPlugin，
// 并在 PluginHost.live() 中登记。构建脚本会编译该目录下的全部 Swift 文件。
// 迁移或开发插件的完整步骤见 docs/PLUGINS.md 与 .claude/skills/switcher-plugin/SKILL.md。

protocol SwitcherPlugin: AnyObject {
    /// 稳定标识，用于保存启用状态；发布后不得更改。
    var id: String { get }
    var title: String { get }
    /// 插件管理页的一行说明。
    var summary: String { get }
    /// SF Symbol 名称。
    var icon: String { get }
    /// 首页搜索关键词，空格分隔。
    var keywords: String { get }
    /// 进入插件后搜索框的占位文字。
    var searchPlaceholder: String { get }
    /// 首页图标右上角的徽标；nil 表示不显示。
    var badge: String? { get }
    /// 打开期间面板是否保持显示（切到其他应用时不自动收起），供需要从访达拖入文件的插件使用。
    var keepsPanelOpen: Bool { get }
    /// 是否会调用全局 AI 模型；启用了这样的插件时首页出现「AI 模型」入口。
    var usesAI: Bool { get }
    /// 由宿主设置；插件状态变化时调用，用于刷新首页徽标。
    var onChange: (() -> Void)? { get set }
    /// 首页搜索词是否应直达本插件（例如一个任务单号）。
    func claims(query: String) -> Bool
    /// 用户进入插件。query 为从首页带入的搜索词，可能为空。
    func activate(query: String)
    /// 用户在插件搜索框内按下回车。
    func submit(query: String)
    /// 用户离开插件。
    func deactivate()
    /// 插件仍处于打开状态，而面板即将收起或 App 即将退出：保存需要保留的内容。不得联网或弹出窗口。
    func flush()
    func makeView(query: Binding<String>) -> AnyView
}

extension SwitcherPlugin {
    var badge: String? { nil }
    var keepsPanelOpen: Bool { false }
    var usesAI: Bool { false }
    func claims(query: String) -> Bool { false }
    func submit(query: String) {}
    func deactivate() {}
    func flush() {}
}

final class PluginHost: ObservableObject {
    static let enabledKey = "enabledPlugins"

    let plugins: [SwitcherPlugin]
    @Published private(set) var enabledIDs: Set<String>
    @Published private(set) var activeID: String?
    /// 进入插件后搜索框的内容，由宿主持有并以绑定形式交给插件。
    @Published var query = ""
    /// 面板在插件内收到 Esc 时发出，由快捷面板负责返回首页。
    let exitRequests = PassthroughSubject<Void, Never>()
    /// 由快捷面板设置：首页为插件入口且当前不在首页时为 true，此时 Esc 先返回上一级。
    var escapeReturns = false
    /// 插件共用的 AI 模型配置；没有接入时为 nil，面板不出现任何 AI 入口。
    let ai: AIService?
    /// 首页的「最近使用的应用」；没有接入时为 nil。默认关闭，由用户在插件管理页打开。
    let apps: RecentApps?
    /// 插件请求打开「AI 模型」页时发出，由快捷面板负责跳转。
    let aiSettingsRequests = PassthroughSubject<Void, Never>()
    private let defaults: UserDefaults?
    private var subscriptions: Set<AnyCancellable> = []

    /// defaults 为 nil 时不保存启用状态（测试与隔离演示使用）。
    init(plugins: [SwitcherPlugin], defaults: UserDefaults?, ai: AIService? = nil, apps: RecentApps? = nil) {
        self.plugins = plugins
        self.defaults = defaults
        self.ai = ai
        self.apps = apps
        let known = Set(plugins.map { $0.id })
        enabledIDs = Set(defaults?.stringArray(forKey: Self.enabledKey) ?? []).intersection(known)
        for plugin in plugins {
            plugin.onChange = { [weak self] in self?.objectWillChange.send() }
        }
        ai?.onOpenSettings = { [weak self] in self?.aiSettingsRequests.send() }
        apps?.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
    }

    /// 不含任何插件的宿主：面板行为与接入插件框架前一致。
    static func none() -> PluginHost { PluginHost(plugins: [], defaults: nil) }

    /// 正式运行时的插件清单。新增插件在此登记。
    static func live() -> PluginHost {
        let ai = AIService.live()
        return PluginHost(plugins: [JiraPlugin.live(), TinyPNGPlugin.live(), OCRPlugin.live(), JSONEditorPlugin.live(),
                                    TodoPlugin.live(ai: ai)],
                          defaults: .standard, ai: ai, apps: RecentApps.live())
    }

    var enabled: [SwitcherPlugin] { plugins.filter { enabledIDs.contains($0.id) } }
    var active: SwitcherPlugin? { activeID.flatMap { plugin($0) } }
    /// 当前打开的插件要求面板保持显示。
    var keepsPanelOpen: Bool { active?.keepsPanelOpen ?? false }
    /// 已启用的插件里有会调用 AI 模型的：首页显示「AI 模型」入口。
    var showsAI: Bool { ai != nil && enabled.contains { $0.usesAI } }

    func plugin(_ id: String) -> SwitcherPlugin? { plugins.first { $0.id == id } }
    func isEnabled(_ id: String) -> Bool { enabledIDs.contains(id) }

    func setEnabled(_ id: String, _ enabled: Bool) {
        guard plugin(id) != nil, isEnabled(id) != enabled else { return }
        if enabled {
            enabledIDs.insert(id)
        } else {
            if activeID == id { close() }
            enabledIDs.remove(id)
        }
        defaults?.set(enabledIDs.sorted(), forKey: Self.enabledKey)
    }

    /// 空搜索词返回全部已启用插件；否则按名称、关键词或插件自行认领的输入匹配。
    func matching(_ term: String) -> [SwitcherPlugin] {
        enabled.filter {
            term.isEmpty || ($0.title + " " + $0.keywords).localizedCaseInsensitiveContains(term)
                || $0.claims(query: term)
        }
    }

    /// 停用的插件不能被打开；返回是否已进入插件。
    @discardableResult
    func open(_ id: String, query: String = "") -> Bool {
        guard isEnabled(id), let target = plugin(id) else { return false }
        if let current = active, current.id != id { current.deactivate() }
        self.query = query
        activeID = id
        target.activate(query: query)
        return true
    }

    func close() {
        guard let current = active else { return }
        current.deactivate()
        activeID = nil
        query = ""
    }

    func submit() {
        active?.submit(query: query.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 首页是否为功能入口。带了插件框架就是（正式 App 始终如此，首次安装也一样），与是否启用了插件无关：
    /// 「Claude 切换器」「管理插件」「检查更新」常驻首页，启用的插件并列其后。
    /// 不带任何插件的宿主（隔离测试使用）保持原来的切换器首页。
    var launcher: Bool { !plugins.isEmpty }

    /// 面板即将显示或回到首页时调用：首页为功能入口且用户打开了「最近使用的应用」时刷新清单，
    /// 其余情况什么也不做（不查询、不读文件）。
    func panelWillShow() {
        guard launcher else { return }
        apps?.refresh()
    }

    /// 面板收起或 App 退出前调用：让正在使用的插件保存需要保留的内容。没有插件打开时什么也不做。
    func flush() {
        active?.flush()
    }

    /// 有插件处于打开状态，或面板要求先返回上一级时拦截 Esc；返回 false 表示交还给面板原有逻辑。
    func requestExit() -> Bool {
        guard activeID != nil || escapeReturns else { return false }
        exitRequests.send()
        return true
    }
}

// MARK: - 插件凭据存储

/// 插件保存单个凭据（API Token、API Key 等）的位置。正式实现为登录钥匙串，测试用内存实现。
protocol PluginSecretStore {
    func load() -> Data?
    func save(_ data: Data) -> Bool
    func clear()
}

/// 登录钥匙串中的一条通用密码项。service 约定为 local.claude-switcher.plugin.<插件 id>。
struct KeychainSecretStore: PluginSecretStore {
    let service: String
    let account: String
    /// 「钥匙串访问」中显示的名称。
    let label: String

    private var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func load() -> Data? {
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    func save(_ data: Data) -> Bool {
        let status = SecItemUpdate(item as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var created = item
        created[kSecValueData as String] = data
        created[kSecAttrLabel as String] = label
        return SecItemAdd(created as CFDictionary, nil) == errSecSuccess
    }

    func clear() {
        _ = SecItemDelete(item as CFDictionary)
    }
}

// MARK: - 插件界面组件

/// 插件页顶部的标题与说明。
struct PluginIntro: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 18, weight: .semibold)).foregroundColor(ClaudeTheme.ink)
            Text(subtitle).font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 插件的一行提示或错误；文字为空时不占位。
struct PluginMessageBar: View {
    let text: String
    let isError: Bool

    var body: some View {
        if !text.isEmpty {
            Text(text)
                .font(.system(size: 11))
                .foregroundColor(isError ? ClaudeTheme.error : ClaudeTheme.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(11).background(isError ? ClaudeTheme.error.opacity(0.08) : ClaudeTheme.iconWell)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }
}

/// 插件管理页：逐个启用或停用。
struct PluginManagerView: View {
    @ObservedObject var host: PluginHost
    let open: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 5) {
                Text("插件").font(.system(size: 18, weight: .semibold)).foregroundColor(ClaudeTheme.ink)
                Text("插件是独立的附加功能，默认全部停用。停用的插件不会读取凭据、访问文件或联网，也不影响环境检查与账号切换。")
                    .font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if host.plugins.isEmpty {
                Text("当前版本没有可用的插件").font(.system(size: 12)).foregroundColor(ClaudeTheme.muted)
            }
            ForEach(host.plugins.map { $0.id }, id: \.self) { id in
                if let plugin = host.plugin(id) { row(plugin) }
            }
            if host.apps != nil || host.ai != nil {
                Text("首页与 AI").font(.system(size: 13, weight: .semibold)).foregroundColor(ClaudeTheme.ink)
                    .padding(.top, 4)
            }
            if let apps = host.apps {
                option(icon: "square.grid.2x2", title: "显示最近使用的应用",
                       detail: "在首页列出最近使用的应用，并可按名称或拼音搜索后打开。应用清单来自系统的聚焦索引，只在本机内存中使用；Claude 桌面版不会出现在这里。") {
                    Toggle("显示最近使用的应用", isOn: Binding(get: { apps.enabled }, set: { apps.setEnabled($0) }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
            }
            if let ai = host.ai {
                option(icon: "sparkles", title: "AI 模型",
                       detail: "插件共用的模型服务商、API Key 与各插件的调用规则。当前：\(ai.ready ? ai.summary : "尚未配置")") {
                    Button("设置…") { ai.openSettings() }.controlSize(.small)
                }
            }
        }
    }

    private func option<Control: View>(icon: String, title: String, detail: String,
                                       @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 17))
                .foregroundColor(ClaudeTheme.ink)
                .frame(width: 38, height: 38)
                .background(ClaudeTheme.iconWell)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13, weight: .medium)).foregroundColor(ClaudeTheme.ink)
                Text(detail).font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            control()
        }
        .padding(13).background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(ClaudeTheme.cardBorder))
    }

    private func row(_ plugin: SwitcherPlugin) -> some View {
        let enabled = host.isEnabled(plugin.id)
        return HStack(spacing: 12) {
            Image(systemName: plugin.icon)
                .font(.system(size: 17))
                .foregroundColor(ClaudeTheme.ink)
                .frame(width: 38, height: 38)
                .background(ClaudeTheme.iconWell)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 4) {
                Text(plugin.title).font(.system(size: 13, weight: .medium)).foregroundColor(ClaudeTheme.ink)
                Text(plugin.summary).font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
            }
            Spacer()
            if enabled {
                Button("打开") { open(plugin.id) }.controlSize(.small)
            }
            Toggle("启用\(plugin.title)", isOn: Binding(
                get: { host.isEnabled(plugin.id) },
                set: { host.setEnabled(plugin.id, $0) }
            ))
            .labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
        .padding(13).background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(ClaudeTheme.cardBorder))
    }
}
