import SwiftUI
import AppKit
import Combine

// MARK: - 最近使用的应用
//
// 首页为功能入口时，在插件下方列出最近使用的应用，并支持按名称（含拼音）搜索后打开，形态参考 uTools。
//
// 边界：
//   · 默认关闭，由用户在「管理插件」页打开；关闭时不查询、不显示，面板与此前完全一致；
//   · 应用清单来自系统的聚焦（Spotlight）索引：只读应用的名称、路径、标识与上次使用时间，
//     不读取应用内的任何数据，不写文件、不联网，清单只放在内存里；
//   · 打开应用交给系统（NSWorkspace），不启动子进程；
//   · Claude 桌面版不出现在这里：它只能从「Claude 切换器」启动，以保证每次启动前都完成环境检查。

struct LauncherApp: Identifiable, Equatable {
    let path: String
    let name: String
    let bundleID: String
    var lastUsed: Date?
    /// 用于搜索的小写文本：名称、全拼与拼音首字母。
    let search: String

    var id: String { path }

    init(path: String, name: String, bundleID: String, lastUsed: Date?) {
        self.path = path
        self.name = name
        self.bundleID = bundleID
        self.lastUsed = lastUsed
        self.search = Self.searchText(name)
    }

    static func searchText(_ name: String) -> String {
        let lower = name.lowercased()
        guard lower.unicodeScalars.contains(where: { $0.value > 0x2E7F }),
              let latin = name.applyingTransform(.toLatin, reverse: false)?
                .applyingTransform(.stripDiacritics, reverse: false)?.lowercased() else { return lower }
        let words = latin.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return [lower, words.joined(), String(words.compactMap { $0.first })].joined(separator: " ")
    }
}

protocol AppCatalog: AnyObject {
    /// 读取已安装的应用；completion 必须在主线程回调。
    func load(completion: @escaping ([LauncherApp]) -> Void)
}

/// 用系统的聚焦索引列出应用及其上次使用时间。
final class SpotlightAppCatalog: NSObject, AppCatalog {
    private var query: NSMetadataQuery?
    private var pending: [([LauncherApp]) -> Void] = []

    func load(completion: @escaping ([LauncherApp]) -> Void) {
        pending.append(completion)
        guard query == nil else { return }
        let query = NSMetadataQuery()
        query.predicate = NSPredicate(format: "kMDItemContentType == 'com.apple.application-bundle'")
        query.searchScopes = ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications"]
        NotificationCenter.default.addObserver(self, selector: #selector(finished(_:)),
                                               name: .NSMetadataQueryDidFinishGathering, object: query)
        self.query = query
        if !query.start() { deliver([]) }
    }

    @objc private func finished(_ notification: Notification) {
        guard let query = query else { return }
        query.disableUpdates()
        var apps: [LauncherApp] = []
        for case let item as NSMetadataItem in query.results {
            guard let path = item.value(forAttribute: NSMetadataItemPathKey) as? String else { continue }
            let file = (path as NSString).lastPathComponent
            let name = (item.value(forAttribute: NSMetadataItemDisplayNameKey) as? String)
                ?? (file as NSString).deletingPathExtension
            apps.append(LauncherApp(
                path: path, name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name,
                bundleID: item.value(forAttribute: "kMDItemCFBundleIdentifier") as? String ?? "",
                lastUsed: item.value(forAttribute: "kMDItemLastUsedDate") as? Date))
        }
        deliver(apps)
    }

    private func deliver(_ apps: [LauncherApp]) {
        if let query = query {
            query.stop()
            NotificationCenter.default.removeObserver(self, name: .NSMetadataQueryDidFinishGathering, object: query)
        }
        query = nil
        let callbacks = pending
        pending = []
        callbacks.forEach { $0(apps) }
    }
}

final class RecentApps: ObservableObject {
    static let enabledKey = "launcher.recentApps"
    /// 首页与搜索结果各自最多显示的数量（两行）。
    static let shown = 12
    static let staleAfter: TimeInterval = 60

    @Published private(set) var enabled: Bool
    @Published private(set) var apps: [LauncherApp] = []
    @Published private(set) var message = ""

    private let catalog: AppCatalog
    private let launcher: (URL, @escaping (Bool) -> Void) -> Void
    private let icons: (String) -> NSImage?
    private let preferences: UserDefaults?
    private let now: () -> Date
    private let own: String
    private var loadedAt: Date?
    private var loading = false
    private var generation = 0

    init(catalog: AppCatalog, launcher: @escaping (URL, @escaping (Bool) -> Void) -> Void,
         icons: @escaping (String) -> NSImage?, preferences: UserDefaults?,
         own: String = Bundle.main.bundleIdentifier ?? "", now: @escaping () -> Date = Date.init) {
        self.catalog = catalog
        self.launcher = launcher
        self.icons = icons
        self.preferences = preferences
        self.own = own
        self.now = now
        enabled = preferences?.bool(forKey: Self.enabledKey) ?? false
    }

    static func live() -> RecentApps {
        RecentApps(catalog: SpotlightAppCatalog(), launcher: { url, completion in
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { app, _ in
                DispatchQueue.main.async { completion(app != nil) }
            }
        }, icons: { NSWorkspace.shared.icon(forFile: $0) }, preferences: .standard)
    }

    /// Claude 桌面版只能经切换器的安检启动；嵌在其他应用包里的辅助程序与切换器自身也不列出。
    static func allowed(_ app: LauncherApp, own: String) -> Bool {
        let path = app.path
        guard path.hasSuffix(".app"), !path.dropLast(4).contains(".app/") else { return false }
        let file = ((path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
        let bundle = app.bundleID.lowercased()
        if file == "claude" || bundle.hasPrefix("com.anthropic.") { return false }
        if !own.isEmpty && bundle == own.lowercased() { return false }
        return !app.name.isEmpty
    }

    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        enabled = value
        preferences?.set(value, forKey: Self.enabledKey)
        generation += 1
        loading = false
        if value { refresh() } else {
            apps = []
            loadedAt = nil
            message = ""
        }
    }

    /// 首页显示时调用：未开启时什么也不做；一分钟内不重复查询。
    func refresh() {
        guard enabled, !loading else { return }
        if let loadedAt = loadedAt, now().timeIntervalSince(loadedAt) < Self.staleAfter { return }
        loading = true
        generation += 1
        let current = generation
        catalog.load { [weak self] found in
            guard let self = self, self.generation == current else { return }
            self.loading = false
            self.loadedAt = self.now()
            var seen: Set<String> = []
            self.apps = found.filter { Self.allowed($0, own: self.own) && seen.insert($0.path).inserted }
                .sorted(by: Self.newerFirst)
        }
    }

    private static func newerFirst(_ a: LauncherApp, _ b: LauncherApp) -> Bool {
        switch (a.lastUsed, b.lastUsed) {
        case let (x?, y?) where x != y: return x > y
        case (_?, nil): return true
        case (nil, _?): return false
        default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// 最近用过的应用，新的在前。
    var recent: [LauncherApp] {
        Array(apps.filter { $0.lastUsed != nil }.prefix(Self.shown))
    }

    /// 按名称、全拼或拼音首字母匹配；名称以搜索词开头的排在前面。
    func matching(_ term: String) -> [LauncherApp] {
        let key = term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard enabled, !key.isEmpty else { return [] }
        let hits = apps.filter { $0.search.contains(key) }
        let leading = hits.filter { $0.search.hasPrefix(key) }
        let rest = hits.filter { !$0.search.hasPrefix(key) }
        return Array((leading + rest).prefix(Self.shown))
    }

    func icon(for app: LauncherApp) -> NSImage? { icons(app.path) }

    func open(_ app: LauncherApp) {
        guard enabled, Self.allowed(app, own: own), let index = apps.firstIndex(of: app) else { return }
        message = ""
        var used = apps.remove(at: index)
        used.lastUsed = now()
        apps.insert(used, at: 0)
        launcher(URL(fileURLWithPath: app.path)) { [weak self] opened in
            if !opened { self?.message = "无法打开「\(app.name)」" }
        }
    }
}

/// 首页的应用图标：与插件图标同尺寸，显示应用自己的图标。
struct AppTile: View {
    let title: String
    let image: NSImage?
    /// 被方向键选中。
    var selected: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Group {
                    if let image = image {
                        Image(nsImage: image).resizable().interpolation(.high)
                    } else {
                        Image(systemName: "app").font(.system(size: 20)).foregroundColor(ClaudeTheme.ink)
                    }
                }
                .frame(width: 42, height: 42)
                Text(title).font(.system(size: 11)).foregroundColor(ClaudeTheme.ink).lineLimit(1)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 9)
            .background(selected ? ClaudeTheme.accentTint : (isHovered ? ClaudeTheme.highlight : Color.clear))
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(selected ? ClaudeTheme.accent : Color.clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("打开\(title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(title)
    }
}
