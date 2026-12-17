import SwiftUI
import AppKit
import Combine
import ImageIO
import Security
import UniformTypeIdentifiers

// MARK: - 插件框架
//
// 插件是编译进 App 的独立附加功能，统一经 PluginHost 登记、启用与呈现。
//
// 边界（新增插件时必须保持）：
//   · 插件拿不到 VM、核心脚本、账号存档或守护进程，宿主只交给它一个搜索词绑定；
//   · 插件默认全部停用，全部停用时首页只保留管理插件和检查更新；
//   · 用户进入插件之前，插件不得读取凭据、访问钥匙串或发起网络请求；
//   · 插件不得写客户端日志或诊断包，也不得影响 14 项检查、账号切换与更新流程；
//   · 业务数据默认只放内存。确需跨次保留时，只写该插件在 Application Support 下的专属文件
//     （仅本人可读写、有上限、界面内可删除），不得写进 ~/.claude-switcher，不得存凭据；
//   · 需要调用 AI 模型的插件一律经 AIService（全局配置）发请求，不自带服务商与密钥；
//     只在用户点了生成之后调用，并在文档里写明发出去的内容；
//   · 插件之间不直接引用：要把内容交给别的插件（如把识别结果交给翻译），经宿主给的 PluginOutlet，
//     且只在用户点了入口之后进行。
//
// 首页的剪贴板图片：启用了接收图片的插件（acceptsImages）且用户没有关闭该选项时，面板显示时由宿主看一眼剪贴板，
// 有新复制的图片就在搜索框显示缩略图并默认选中该插件。插件自身仍然只在进入之后读取剪贴板。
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
    /// 进入后会读取剪贴板里的图片（如截图）。启用了这样的插件时，首页显示剪贴板里新出现的图片并默认选中它。
    var acceptsImages: Bool { get }
    /// 能接收其他插件交来的文字时，给出入口按钮上的动作名（如「翻译」）；nil 表示不接收。
    var textAction: String? { get }
    /// 由宿主设置：把文字交给其他已启用的插件。用不到的插件不必声明。
    var outlet: PluginOutlet? { get set }
    /// 由宿主设置；插件状态变化时调用，用于刷新首页徽标。
    var onChange: (() -> Void)? { get set }
    /// 首页搜索词是否应直达本插件（例如一个任务单号）。
    func claims(query: String) -> Bool
    /// 用户进入插件。query 为从首页带入的搜索词，可能为空。
    func activate(query: String)
    /// 从首页的图片提示进入时才接收图片；会自行读取的插件无需实现。
    func acceptClipboardImage()
    /// 有明确的文字来源时，跳过自动填充。
    func activateForHandoff()
    /// 插件还开着，面板重新呼出。
    func resume()
    /// 用户在插件搜索框内按下回车。
    func submit(query: String)
    /// 用户离开插件。
    func deactivate()
    /// 插件仍处于打开状态，而面板即将收起或 App 即将退出：保存需要保留的内容。不得联网或弹出窗口。
    func flush()
    /// 接收其他插件交来的文字；宿主先切换到本插件（activate）再调用。
    func receive(text: String)
    func makeView(query: Binding<String>) -> AnyView
}

extension SwitcherPlugin {
    var badge: String? { nil }
    var keepsPanelOpen: Bool { false }
    var usesAI: Bool { false }
    var acceptsImages: Bool { false }
    var textAction: String? { nil }
    var outlet: PluginOutlet? {
        get { nil }
        set {}
    }
    func claims(query: String) -> Bool { false }
    func acceptClipboardImage() {}
    func activateForHandoff() { activate(query: "") }
    func resume() {}
    func submit(query: String) {}
    func deactivate() {}
    func flush() {}
    func receive(text: String) {}
}

// MARK: - 插件之间交接文字

/// 可以接收文字的插件，以及入口按钮上的动作名。
struct PluginTextTarget: Identifiable, Equatable {
    let id: String
    /// 插件名称，如「AI 翻译」。
    let title: String
    /// 动作名，如「翻译」。
    let action: String
}

/// 宿主交给插件的出口：把文字交给其他已启用的插件（例如把识别结果交给翻译）。
struct PluginOutlet {
    /// 当前可以接收文字的其他插件；没有时为空，插件据此决定是否显示入口。
    let targets: () -> [PluginTextTarget]
    /// 把文字交给指定插件并切换过去；返回是否成功。只在用户点了入口之后调用。
    let send: (_ text: String, _ target: String) -> Bool
}

// MARK: - 首页的方向键选择

enum PanelKey: Equatable {
    case left, right, up, down, enter, delete
}

/// 首页上可以用方向键选中的条目，按显示的行排列。
struct PanelGrid: Equatable {
    private(set) var rows: [[String]] = []

    /// 追加一个区块：按每行 columns 个折行。
    mutating func add(_ ids: [String], columns: Int) {
        guard columns > 0 else { return }
        var start = 0
        while start < ids.count {
            rows.append(Array(ids[start..<min(start + columns, ids.count)]))
            start += columns
        }
    }

    var isEmpty: Bool { rows.isEmpty }

    /// 按方向移动后的选中项。没有选中项（或它已不在列表里）时选中第一个；
    /// 左右在行首、行尾处接到上一行末尾、下一行开头；上下保持所在的列，越过边界时停在原处。
    func move(from current: String?, _ key: PanelKey) -> String? {
        guard let first = rows.first?.first else { return nil }
        guard let current = current, let row = rows.firstIndex(where: { $0.contains(current) }),
              let column = rows[row].firstIndex(of: current) else { return first }
        switch key {
        case .left:
            if column > 0 { return rows[row][column - 1] }
            return row > 0 ? rows[row - 1].last : current
        case .right:
            if column + 1 < rows[row].count { return rows[row][column + 1] }
            return row + 1 < rows.count ? rows[row + 1].first : current
        case .up:
            guard row > 0 else { return current }
            return rows[row - 1][min(column, rows[row - 1].count - 1)]
        case .down:
            guard row + 1 < rows.count else { return current }
            return rows[row + 1][min(column, rows[row + 1].count - 1)]
        case .enter, .delete:
            return current
        }
    }
}

// MARK: - 首页的剪贴板图片

/// 首页搜索框里显示的剪贴板图片。只放在内存里。
struct PanelClip {
    /// 缩略图。复制的是图片文件时为 nil：进入插件之前不读文件，只显示文件名。
    let thumbnail: NSImage?
    /// 文件名，或「剪贴板图片」。
    let label: String
}

protocol PanelClipboard {
    /// 变更计数：只读元数据，不读取内容。
    var changeCount: Int { get }
    /// 剪贴板里的图片；没有图片时为 nil。先看类型，确有图片数据才读取并缩成缩略图。
    func image() -> PanelClip?
}

struct SystemPanelClipboard: PanelClipboard {
    private static let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff]
    /// 缩略图的长边像素数。
    static let thumbnailPixels = 160
    /// 超过该大小的图片数据不生成缩略图，首页不提示。
    static let maxBytes = 50 * 1024 * 1024

    var changeCount: Int { NSPasteboard.general.changeCount }

    func image() -> PanelClip? {
        let board = NSPasteboard.general
        let types = board.types ?? []
        if types.contains(.fileURL) {
            // 在访达复制文件时剪贴板还带着文件图标，所以先看文件：按扩展名判断是不是图片，只取文件名，不读文件。
            let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            guard let url = urls.first(where: { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }) else {
                return nil
            }
            return PanelClip(thumbnail: nil, label: url.lastPathComponent)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.thumbnailPixels,
        ]
        for type in Self.imageTypes where types.contains(type) {
            guard let data = board.data(forType: type), data.count <= Self.maxBytes,
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { continue }
            return PanelClip(thumbnail: NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)),
                             label: "剪贴板图片")
        }
        return nil
    }
}

final class PluginHost: ObservableObject {
    /// 内置切换器共用启用清单。它的页面和安全操作由宿主呈现，不把权限交给普通插件。
    static let switcherID = "switcher"
    var switcherEnabled: Bool { !launcher || isEnabled(Self.switcherID) }

    static let enabledKey = "enabledPlugins"
    /// 「首页显示剪贴板里的图片」开关；默认打开，只在启用了接收图片的插件时才起作用。
    static let clipboardKey = "launcher.clipboardImage"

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
    /// 首页的剪贴板来源；没有接入时为 nil，首页不读取剪贴板。
    let clipboard: PanelClipboard?
    /// 首页搜索框里显示的剪贴板图片；没有时为 nil。
    @Published private(set) var clip: PanelClip?
    /// 用户是否允许首页显示剪贴板里的图片。
    @Published private(set) var showsClipboardImage: Bool
    /// 首页当前用方向键选中的条目标识；nil 表示没有选中，回车按搜索词执行。
    @Published private(set) var selection: String?
    /// 由快捷面板设置：首页（功能入口）正在显示。
    var homeVisible = false
    /// 首页收到方向键或回车时发出，由快捷面板移动选择或打开选中的条目。
    let keyRequests = PassthroughSubject<PanelKey, Never>()
    private let defaults: UserDefaults?
    private var subscriptions: Set<AnyCancellable> = []
    private var homeQueryEmpty = true
    /// 已经提示过的剪贴板变更计数：同一份内容只提示一次。
    private var offeredClipboard: Int?

    /// defaults 为 nil 时不保存启用状态（测试与隔离演示使用）。
    init(plugins: [SwitcherPlugin], defaults: UserDefaults?, ai: AIService? = nil, apps: RecentApps? = nil,
         clipboard: PanelClipboard? = nil) {
        self.plugins = plugins
        self.defaults = defaults
        self.ai = ai
        self.apps = apps
        self.clipboard = clipboard
        var known = Set(plugins.map { $0.id })
        if !plugins.isEmpty { known.insert(Self.switcherID) }
        enabledIDs = Set(defaults?.stringArray(forKey: Self.enabledKey) ?? []).intersection(known)
        showsClipboardImage = defaults?.object(forKey: Self.clipboardKey) as? Bool ?? true
        for plugin in plugins {
            plugin.onChange = { [weak self] in self?.objectWillChange.send() }
            let source = plugin.id
            plugin.outlet = PluginOutlet(
                targets: { [weak self] in self?.textTargets(excluding: source) ?? [] },
                send: { [weak self] text, target in self?.handOff(text: text, from: source, to: target) ?? false })
        }
        ai?.onOpenSettings = { [weak self] in self?.aiSettingsRequests.send() }
        apps?.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
    }

    /// 不含任何插件的宿主：面板行为与接入插件框架前一致。
    static func none() -> PluginHost { PluginHost(plugins: [], defaults: nil) }

    /// 正式运行时的插件清单。新增插件在此登记。
    static func live() -> PluginHost {
        let ai = AIService.live()
        return PluginHost(plugins: [JiraPlugin.live(), TinyPNGPlugin.live(), OCRPlugin.live(), ImageConvertPlugin.live(), JSONEditorPlugin.live(),
                                    TodoPlugin.live(ai: ai), TranslatePlugin.live(ai: ai)],
                          defaults: .standard, ai: ai, apps: RecentApps.live(), clipboard: SystemPanelClipboard())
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
        guard plugin(id) != nil || (launcher && id == Self.switcherID), isEnabled(id) != enabled else { return }
        if enabled {
            enabledIDs.insert(id)
        } else {
            if activeID == id { close() }
            enabledIDs.remove(id)
            // 停用了接收图片的插件后，首页不再保留剪贴板图片。
            if imagePlugin == nil { dropClip() }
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
    func open(_ id: String, query: String = "", forHandoff: Bool = false) -> Bool {
        guard isEnabled(id), let target = plugin(id) else { return false }
        if let current = active, current.id != id { current.deactivate() }
        self.query = query
        activeID = id
        // 接收图片的插件进入后自己读取剪贴板，首页的提示到此为止。
        let hasImage = target.acceptsImages && clip != nil && query.isEmpty && offeredClipboard == clipboard?.changeCount
        if target.acceptsImages { dropClip() }
        if forHandoff { target.activateForHandoff() } else { target.activate(query: query) }
        if hasImage { target.acceptClipboardImage() }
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
    /// 「管理插件」「检查更新」常驻首页，内置切换器和其他插件按需启用。
    /// 不带任何插件的宿主（隔离测试使用）保持原来的切换器首页。
    var launcher: Bool { !plugins.isEmpty }

    /// 面板即将显示或回到首页时调用：首页为功能入口且用户打开了「最近使用的应用」时刷新清单；
    /// 启用了接收图片的插件时看一眼剪贴板。其余情况什么也不做（不查询、不读文件、不读剪贴板）。
    func panelWillShow() {
        guard launcher else { return }
        active?.resume()
        apps?.refresh()
        peekClipboard()
    }

    /// 面板收起后调用：首页不再保留剪贴板图片，同一份内容下次呼出时不再提示。
    func panelDidHide() {
        dropClip()
    }

    // MARK: 首页的剪贴板图片

    /// 已启用的插件里第一个接收图片的。
    private var imagePlugin: SwitcherPlugin? { enabled.first { $0.acceptsImages } }
    /// 首页显示着剪贴板图片时，回车或点击会进入的插件。
    var clipTarget: SwitcherPlugin? { clip == nil ? nil : imagePlugin }
    /// 管理页是否提供「首页显示剪贴板里的图片」开关：接入了剪贴板，且有插件能接收图片。
    var offersClipboardOption: Bool { clipboard != nil && plugins.contains { $0.acceptsImages } }

    func setShowsClipboardImage(_ value: Bool) {
        guard value != showsClipboardImage else { return }
        showsClipboardImage = value
        defaults?.set(value, forKey: Self.clipboardKey)
        if !value {
            dropClip()
            offeredClipboard = nil
        }
    }

    /// 看一眼剪贴板。只在首页是功能入口、用户没有关闭该选项、且启用了接收图片的插件时进行，否则不访问剪贴板。
    /// 先比变更计数，变了才看类型与内容；同一份内容只提示一次。
    private func peekClipboard() {
        guard launcher, showsClipboardImage, let board = clipboard, let target = imagePlugin else {
            dropClip()
            return
        }
        let count = board.changeCount
        guard count != offeredClipboard else { return }
        offeredClipboard = count
        // 接收图片的插件正开着时由它自己读取，首页不重复提示。
        guard activeID != target.id, let found = board.image() else {
            dropClip()
            return
        }
        clip = found
        selection = defaultSelection
    }

    private func dropClip() {
        guard clip != nil else { return }
        let wasDefault = selection != nil && selection == defaultSelection
        clip = nil
        if wasDefault { selection = nil }
    }

    /// 用户移除首页的剪贴板图片（退格或点关闭按钮）；同一份内容不再提示。
    func dismissClip() {
        dropClip()
    }

    // MARK: 首页的方向键选择

    static func entry(plugin id: String) -> String { "plugin:" + id }

    /// 搜索框为空且显示着剪贴板图片时，默认选中接收图片的插件，回车即可进入。
    private var defaultSelection: String? {
        guard homeQueryEmpty, let target = clipTarget else { return nil }
        return Self.entry(plugin: target.id)
    }

    /// 首页搜索框的内容变了（或回到了首页）：方向键的选择回到默认状态。
    func homeQueryChanged(empty: Bool) {
        homeQueryEmpty = empty
        select(defaultSelection)
    }

    func select(_ entry: String?) {
        if selection != entry { selection = entry }
    }

    /// 首页的按键：方向键移动选择，回车打开选中的条目，搜索框为空时退格移除剪贴板图片。
    /// 返回 true 表示已处理；不在首页或没有可处理的内容时返回 false，按键交还给输入框。
    /// 搜索框里有文字且还没有选中条目时，左右键留给输入框移动光标；按上下键进入选择后左右键才移动选择。
    func handleHomeKey(_ key: PanelKey) -> Bool {
        guard launcher, homeVisible, activeID == nil else { return false }
        switch key {
        case .delete:
            guard clip != nil, homeQueryEmpty else { return false }
            dismissClip()
            return true
        case .enter:
            guard selection != nil else { return false }
        case .left, .right:
            guard homeQueryEmpty || selection != nil else { return false }
        case .up, .down:
            break
        }
        keyRequests.send(key)
        return true
    }

    // MARK: 插件之间交接文字

    /// 已启用、可以接收文字的其他插件。
    func textTargets(excluding source: String) -> [PluginTextTarget] {
        enabled.compactMap { plugin in
            guard plugin.id != source, let action = plugin.textAction else { return nil }
            return PluginTextTarget(id: plugin.id, title: plugin.title, action: action)
        }
    }

    /// 把正在使用的插件里的文字交给另一个插件并切换过去。
    /// 只有来源插件处于打开状态（用户在它的界面里点了入口）、目标已启用且声明接收文字时才进行。
    @discardableResult
    func handOff(text: String, from source: String, to id: String) -> Bool {
        guard activeID == source, id != source, let target = plugin(id), target.textAction != nil,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, open(id, forHandoff: true) else { return false }
        target.receive(text: text)
        return true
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
                Text("默认全部停用。启用后可在首页打开，停用后从首页和搜索中移除。")
                    .font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if host.plugins.isEmpty {
                Text("当前版本没有可用的插件").font(.system(size: 12)).foregroundColor(ClaudeTheme.muted)
            } else {
                option(icon: "shield.lefthalf.filled", title: "Claude 切换器",
                       detail: "检查环境、切换账号。停用隐藏相关入口，后台安全监测和守护进程继续运行。") {
                    controls(PluginHost.switcherID, title: "Claude 切换器")
                }
            }
            ForEach(host.plugins.map { $0.id }, id: \.self) { id in
                if let plugin = host.plugin(id) { row(plugin) }
            }
            if host.apps != nil || host.ai != nil || host.offersClipboardOption {
                Text("首页与 AI").font(.system(size: 13, weight: .semibold)).foregroundColor(ClaudeTheme.ink)
                    .padding(.top, 4)
            }
            if host.offersClipboardOption {
                option(icon: "photo.on.rectangle", title: "首页显示剪贴板里的图片",
                       detail: "呼出面板时，剪贴板里若有新复制的图片或截图，在搜索框显示缩略图并选中能处理它的插件，回车即可进入。只在启用了这类插件（如 OCR 文字识别）时读取剪贴板；图片只在本机内存里用于显示，不保存、不上传。") {
                    Toggle("首页显示剪贴板里的图片", isOn: Binding(get: { host.showsClipboardImage },
                                                             set: { host.setShowsClipboardImage($0) }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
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
        option(icon: plugin.icon, title: plugin.title, detail: plugin.summary) {
            controls(plugin.id, title: plugin.title)
        }
    }

    @ViewBuilder private func controls(_ id: String, title: String) -> some View {
        if host.isEnabled(id) {
            Button("打开") { open(id) }.controlSize(.small)
        }
        Toggle("启用" + title, isOn: Binding(
            get: { host.isEnabled(id) },
            set: { host.setEnabled(id, $0) }
        ))
        .labelsHidden().toggleStyle(.switch).controlSize(.small)
    }
}
