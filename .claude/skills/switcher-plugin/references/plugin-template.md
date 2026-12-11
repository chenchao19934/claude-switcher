# 插件代码模板

动手写代码时读这一份。模板以一个假想的「Example」插件为例：用 API Key 调用一个固定的官方主机。把 `Example` / `example` 换成你的插件名。两份现成的参照：

- `app/plugins/JiraPlugin.swift` —— 用户自填站点、三字段凭据、列表 + 筛选 + 状态流转。
- `app/plugins/TinyPNGPlugin.swift` —— 固定官方主机、单个 API Key、文件拖放、批量队列、覆盖确认。

写之前先打开其中更接近的那一份读一遍，沿用它的分层与命名。

## 目录

1. 插件文件骨架
2. 传输层（真实实现）
3. 登记
4. 假实现
5. 场景测试
6. Python 侧登记与静态看守
7. 隔离演示
8. 清单
9. 常见坑
10. 需要保留内容时：注入的存储与 `flush()`

## 1. 插件文件骨架

`app/plugins/ExamplePlugin.swift`

```swift
import SwiftUI
import AppKit
import Combine

// MARK: - Example 插件
//
// 做什么：一句话。
// 数据去向：只向 api.example.com 发请求；API Key 保存在登录钥匙串；内容仅在内存。
// 迁移自 uTools 插件「xxx」（https://github.com/owner/repo，MIT）。
// 与上游的差异：只使用官方 API；未迁移访达选中直达。

// 1) 纯函数与值类型 —— 不做 I/O，可直接断言
enum ExampleFailure: Error, Equatable {
    case unauthorized, limited, server(Int), transport(String), malformed

    var message: String {
        switch self {
        case .unauthorized: return "API Key 无效或已失效"
        case .limited: return "请求过于频繁，请稍后再试"
        case .server(let status): return "服务暂时不可用（HTTP \(status)）"
        case .transport(let detail): return "无法连接服务：\(detail)"
        case .malformed: return "服务返回了无法识别的数据"
        }
    }
}

// 2) 依赖协议 —— 网络、剪贴板、打开链接等一律经协议或闭包注入
struct ExampleResponse {
    let status: Int
    /// 键一律小写。
    let headers: [String: String]
    let body: Data
}

typealias ExampleCancel = () -> Void

protocol ExampleTransport {
    /// completion 在主线程调用，且不会早于 send 返回。
    func send(_ request: URLRequest,
              completion: @escaping (Result<ExampleResponse, ExampleFailure>) -> Void) -> ExampleCancel
}

// 3) 客户端 —— 拼请求、解析应答、映射错误；主机写死
struct ExampleClient {
    static let host = "api.example.com"
    let key: String
    let transport: ExampleTransport

    static func failure(for response: ExampleResponse) -> ExampleFailure {
        switch response.status {
        case 401, 403: return .unauthorized
        case 429: return .limited
        default: return .server(response.status)
        }
    }
}

// 4) 插件模型
final class ExamplePlugin: ObservableObject, SwitcherPlugin {
    enum Access: Equatable { case idle, needsKey, verifying, ready }

    static let sourceKey = "plugin.example.source"

    let id = "example"                      // 发布后不得更改
    let title = "Example"
    let summary = "管理页的一行说明"
    let icon = "sparkles"                   // SF Symbol
    let keywords = "example 示例 关键词"
    let searchPlaceholder = "搜索…"
    var onChange: (() -> Void)?

    @Published private(set) var access: Access = .idle
    @Published private(set) var message = ""
    @Published private(set) var messageIsError = false
    @Published var keyInput = ""

    private let store: PluginSecretStore
    private let transport: ExampleTransport
    private let environment: [String: String]
    private let preferences: UserDefaults?
    private let now: () -> Date
    private var subscription: AnyCancellable?
    /// 每次重置自增；应答回来时代次不符即丢弃。
    private var generation = 0

    init(store: PluginSecretStore, transport: ExampleTransport, environment: [String: String],
         preferences: UserDefaults?, now: @escaping () -> Date = Date.init) {
        self.store = store
        self.transport = transport
        self.environment = environment
        self.preferences = preferences
        self.now = now
        // init 只接线，不读凭据、不联网。
        subscription = objectWillChange.sink { [weak self] _ in self?.onChange?() }
    }

    static func live() -> ExamplePlugin {
        ExamplePlugin(
            store: KeychainSecretStore(service: "local.claude-switcher.plugin.example", account: "api-key",
                                       label: "Claude 切换器 · Example 插件"),
            transport: URLSessionExampleTransport(),
            environment: ProcessInfo.processInfo.environment,
            preferences: .standard)
    }

    // 进入之前也会被调用：只能是纯字符串判断
    func claims(query: String) -> Bool { false }

    // 第一次进入时才读凭据；此处仍不为「恢复」而联网
    func activate(query: String) {
        guard access == .idle else { return }
        if let data = store.load(), !data.isEmpty { access = .ready } else { access = .needsKey }
    }

    func submit(query: String) {
        guard access == .ready else { return }
        // 回车动作
    }

    func deactivate() {}

    // 只有要在「关闭时保存」的插件才实现 flush()（见第 10 节）；协议有默认的空实现。

    func makeView(query: Binding<String>) -> AnyView {
        AnyView(ExamplePluginView(plugin: self, query: query))
    }
}

// 5) 视图 —— 只读写插件对象，只用 ClaudeTheme 记号
struct ExamplePluginView: View {
    @ObservedObject var plugin: ExamplePlugin
    @Binding var query: String

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if plugin.access == .needsKey {
                PluginIntro(title: "连接 Example", subtitle: "需要 API Key。Key 只保存在本机钥匙串，不写入文件或日志。")
                // 表单卡片：白底 + cardBorder 描边 + 圆角 12
            } else {
                // 主界面
            }
            PluginMessageBar(text: plugin.message, isError: plugin.messageIsError)
        }
    }
}
```

要点：

- `init` 里那行 `objectWillChange.sink` 让首页徽标随插件状态刷新，别漏。
- 所有异步回调先比对 `generation`（或条目标识）再改状态。用户清空、断开、切换筛选后迟到的应答必须丢弃，这是最常见的一类 bug。
- 凭据验证失败时清楚地回到 `needsKey`，并让正在排队的工作停下，不要拿着坏 Key 继续发请求。

## 2. 传输层（真实实现）

```swift
final class URLSessionExampleTransport: NSObject, ExampleTransport, URLSessionTaskDelegate {
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    func send(_ request: URLRequest,
              completion: @escaping (Result<ExampleResponse, ExampleFailure>) -> Void) -> ExampleCancel {
        let task = session.dataTask(with: request) { data, response, error in
            let result: Result<ExampleResponse, ExampleFailure>
            if let http = response as? HTTPURLResponse {
                var headers: [String: String] = [:]
                for (name, value) in http.allHeaderFields {
                    if let name = name as? String, let value = value as? String { headers[name.lowercased()] = value }
                }
                result = .success(ExampleResponse(status: http.statusCode, headers: headers, body: data ?? Data()))
            } else {
                result = .failure(.transport(error?.localizedDescription ?? "未知网络错误"))
            }
            DispatchQueue.main.async { completion(result) }
        }
        task.resume()
        return { task.cancel() }
    }

    // 拒绝一切重定向：认证头不会被带到别的主机。
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
```

服务端在应答里给出后续地址（下载链接、分页链接）时，使用前校验：`https`、主机等于写死的主机、无用户信息、端口为空或 443、路径前缀符合预期。不符合就当作 `malformed`。

## 3. 登记

`app/plugins/PluginHost.swift`：

```swift
static func live() -> PluginHost {
    let ai = AIService.live()
    return PluginHost(plugins: [JiraPlugin.live(), TinyPNGPlugin.live(), OCRPlugin.live(), JSONEditorPlugin.live(),
                                TodoPlugin.live(ai: ai), TranslatePlugin.live(ai: ai), ExamplePlugin.live()],
                      defaults: .standard, ai: ai, apps: RecentApps.live(), clipboard: SystemPanelClipboard())
}
```

不要在 `app/main.swift` 里引用 `ExamplePlugin`。宿主需要新能力时，加到 `SwitcherPlugin` 协议并在 extension 里给默认值（`keepsPanelOpen` 与 `flush()` 就是这样加的），再让 `PluginHost` 转发。

## 4. 假实现

`tests/PluginFixtures.swift`（测试与演示共用，所以不要依赖测试专有的辅助函数）。通用的 `MemorySecretStore` 已经有了，直接用。

```swift
/// 内存中的假 Example 服务：按官方接口的路径、状态码与响应头应答，不联网。
final class FakeExampleTransport: ExampleTransport {
    struct Call { let method: String; let host: String; let path: String; let authorization: String }

    var validKey = "demo-key"
    /// 返回非 nil 时替代默认应答，用来模拟各种失败。
    var override: ((Call) -> Result<ExampleResponse, ExampleFailure>?)?
    /// 为 true 时应答暂存，直到 flush()，用来测试取消与过期应答。
    var hold = false
    var delay: TimeInterval = 0
    private(set) var calls: [Call] = []
    private var pending: [() -> Void] = []

    func send(_ request: URLRequest,
              completion: @escaping (Result<ExampleResponse, ExampleFailure>) -> Void) -> ExampleCancel {
        let call = Call(method: request.httpMethod ?? "GET", host: request.url?.host ?? "",
                        path: request.url?.path ?? "",
                        authorization: request.value(forHTTPHeaderField: "Authorization") ?? "")
        calls.append(call)
        var live = true
        let deliver = { if live { completion(self.answer(call)) } }
        if hold { pending.append(deliver) }
        else { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: deliver) }
        return { live = false }
    }

    func flush() { let queued = pending; pending = []; queued.forEach { $0() } }

    private func answer(_ call: Call) -> Result<ExampleResponse, ExampleFailure> {
        if let custom = override?(call) { return custom }
        // 按真实接口的形状应答：鉴权失败 401、成功 200 + JSON ……
        return .success(ExampleResponse(status: 200, headers: [:], body: Data("{}".utf8)))
    }
}
```

假服务的应答形状要照着官方文档或一次真实只读请求来写，别凭印象。条件允许时，用一个**无效 Key** 对真实服务发一次请求确认 401 的形状是安全的（不消耗额度、不泄露任何东西）；不要把用户的真实凭据打印或写进任何文件。

如果插件会写用户文件，假实现的默认行为要保证演示安全。例如 TinyPNG 的假压缩在测试里把字节截短（便于断言），在演示里改为原样返回，这样即使在演示中点了「覆盖原图」，文件内容也不变。

## 5. 场景测试

`tests/PluginModelTests.swift`。先加夹具，再在 `switch name` 里加 `case`。

```swift
/// 一组互相关联的假依赖。
private final class ExampleFixture {
    let store: MemorySecretStore
    let transport = FakeExampleTransport()
    var environment: [String: String] = [:]
    let suite = "claude-switcher-plugin-tests-\(UUID().uuidString)"
    let defaults: UserDefaults

    init(key: String? = nil) throws {
        store = MemorySecretStore(key.map { Data($0.utf8) })
        guard let defaults = UserDefaults(suiteName: suite) else { throw TestFailure(description: "无法创建隔离偏好") }
        self.defaults = defaults
    }

    deinit { defaults.removePersistentDomain(forName: suite) }

    func plugin() -> ExamplePlugin {
        ExamplePlugin(store: store, transport: transport, environment: environment, preferences: defaults)
    }
}
```

```swift
case "example_idle_no_io":
    let f = try ExampleFixture(key: "demo-key")
    let plugin = f.plugin()
    let host = PluginHost(plugins: [plugin], defaults: nil)
    host.setEnabled("example", true)
    _ = host.matching(""); _ = host.matching("anything"); _ = plugin.badge
    plugin.submit(query: "x")
    pump()
    try expect(plugin.access == .idle && f.store.loads == 0 && f.transport.calls.isEmpty, "进入插件前不得读取凭据或联网")
    try expect(host.open("example") && plugin.access == .ready && f.store.loads == 1, "进入后才读取凭据")
```

写法约定：

- 一个场景一个 `case`，名字 `<插件>_<行为>`；每条 `expect` 的消息写「应该怎样」，失败时一眼能看懂。
- 等异步结果用 `try spin { 条件 }`（默认 4 秒超时）；只是让事件循环转一下用 `pump()`。断言里要调用会抛错的函数时直接写 `try expect(try …, "…")`。
- 涉及文件的场景在夹具里建独立临时目录，`defer { f.cleanup() }` 清掉。比较路径时别用字符串前缀——macOS 的临时目录有 `/var` 与 `/private/var` 两种写法。
- 涉及面板行为（Esc、失焦收起）的场景需要先 `delegate.showMainWindow()` 再 `pump(0.4)`，等 SwiftUI 视图挂载后订阅才生效。

建议的场景清单（按插件实际功能取舍）：

| 场景 | 断言重点 |
|---|---|
| `*_idle_no_io` | 进入前凭据读取次数为 0、请求数为 0、文件未动；`claims` 只认字面 |
| `*_key_save` / `*_connect_form_success` | 验证通过才保存；保存失败有提示且不进入就绪 |
| `*_key_rejected` / `*_connect_unauthorized` | 401 不保存、停在表单、文案正确 |
| `*_environment_source` | 环境变量方式不写钥匙串，只记来源 |
| 主流程 | 请求的方法、主机、路径、认证头形状；结果与汇总数值 |
| `*_failures` / `*_error_mapping` | 每种状态码 → 对应中文文案 |
| 取消与重试 | 取消后迟到的应答被丢弃；重试只重发失败项 |
| 破坏性操作确认 | 未确认不写文件；取消确认无副作用；确认后内容正确 |
| 清空与断开 | 钥匙串条目被清除、来源记录被清除、之后不再发请求 |

## 6. Python 侧登记与静态看守

`tests/test_plugin_model.py`：

```python
SCENARIOS = (
    ...,
    "example_idle_no_io", "example_key_save", ...
)
```

把新的类型名加进「宿主不得直接依赖具体插件」的列表：

```python
for name in ("JiraPlugin", "TinyPNGPlugin", "TinyClient", "ExamplePlugin"):
    self.assertNotIn(name, main, f"宿主界面不得直接依赖具体插件：{name}")
```

迁移时放弃了非官方通道的，加一条看守，防止以后被「顺手」改回去：

```python
def test_example_only_talks_to_the_official_api(self):
    source = (PROJECT / "app/plugins/ExamplePlugin.swift").read_text(encoding="utf-8")
    self.assertIn('static let host = "api.example.com"', source)
    for forbidden in ("X-Forwarded-For", "/internal/backend/path"):
        self.assertNotIn(forbidden, source, f"Example 插件不得使用非官方通道：{forbidden}")
```

注意：被禁止的字符串连注释里也不能出现，文件头描述差异时换个说法（如「不伪造来源 IP」）。

已有的 `test_plugins_do_not_reach_core_or_logs` 会自动扫描 `app/plugins/*.swift`，禁止 `claude-switch.sh`、`Process()`、`client.log`、`.claude-switcher/accounts`、`launchctl`、`VM(`。

## 7. 隔离演示

`tests/MenuBarFixture.swift` 的 `demoPlugins()`：用内存凭据（预置假服务认可的 Key）和假传输层构造插件，`preferences: nil`，加进 `PluginHost(plugins: [...], defaults: nil)` 并 `setEnabled`。给假传输层一点 `delay`，进度状态才看得见。

```bash
bash scripts/dev-macos.sh run --plugins
```

## 8. 清单

```bash
grep -n "app/plugins/" scripts/gen-sums.sh scripts/package-macos.sh tests/test_installer_version.py
```

在这三处各加一行新文件，然后：

```bash
bash scripts/gen-sums.sh
```

## 9. 常见坑

- **`-warnings-as-errors`**：未使用的变量、未处理的返回值都会让测试编译失败。先单独严格编译一次再跑场景：
  `swiftc -parse-as-library -warnings-as-errors -target "$(uname -m)-apple-macos13.0" app/main.swift app/plugins/*.swift -o _trash/strict -framework SwiftUI -framework AppKit`（`_trash/` 已被忽略）。
- **在 `init`、`claims` 或 `badge` 里顺手做了 I/O**：注入的环境变量字典只是内存里的一份拷贝，可以读；钥匙串、`FileManager`、`UserDefaults`、网络都要等到 `activate(query:)` 之后。
- **忘了 `objectWillChange` → `onChange`**：首页徽标不刷新。
- **回调里直接改状态**：没有比对代次，清空后旧结果又冒出来。
- **拖放与面板失焦**：需要拖入文件却没设 `keepsPanelOpen`，面板在用户切到访达时就收起了。
- **只在 `deactivate()` 里保存**：用户按快捷键收起面板或直接退出 App 时插件并没有「离开」，内容就丢了。同时实现 `flush()`。
- **读取文件时跟随了符号链接**：`URL.resourceValues(forKeys: [.isRegularFileKey])` 会跟随链接；要判断「是不是普通文件」用 `FileManager.attributesOfItem(atPath:)` 的 `.type`。
- **一个代次变量管两件事**：读文件和识别／请求共用同一个代次时，后一次读文件失败会让进行中的任务永远停在「进行中」。不同阶段各用各的代次。
- **在视图里放业务逻辑**：场景测试够不着。视图只调用插件方法。
- **新造颜色**：主题记号之外的 `Color(red:…)` 会让插件和整体观感脱节，也给以后换主题留坑。
- **演示里用了真实钥匙串或真实网络**：`run --plugins` 的承诺是不访问钥匙串、不联网。
- **宣称已验收**：隔离测试通过 ≠ 真实服务可用。真实连接、钥匙串、拖放没在真机上跑过，就写「未做真机验收」。

## 10. 需要保留内容时：注入的存储与 `flush()`

默认不落盘。只有用户明确要求跨次保留时才用这一节，规则见 `SKILL.md` 第 2 步第 5 条；现成的例子是 `app/plugins/JSONEditorPlugin.swift`。

存储经协议注入，真实实现只在 `live()` 里出现：

```swift
protocol ExampleHistoryStore {
    func load() -> [ExampleRecord]
    /// 返回是否写入成功；失败时插件给出提示，内存里的内容保持不变。
    func save(_ records: [ExampleRecord]) -> Bool
}

struct FileExampleHistoryStore: ExampleHistoryStore {
    let url: URL

    static func standard() -> FileExampleHistoryStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return FileExampleHistoryStore(url: base.appendingPathComponent("claude-switcher/plugins/example/history.json"))
    }

    func load() -> [ExampleRecord] {
        // 只读普通文件（不跟随符号链接），并限制体积。
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([ExampleRecord].self, from: data)) ?? []
    }

    func save(_ records: [ExampleRecord]) -> Bool {
        let folder = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let temp = folder.appendingPathComponent(".history-\(UUID().uuidString).tmp")
            guard FileManager.default.createFile(atPath: temp.path, contents: try JSONEncoder().encode(records),
                                                 attributes: [.posixPermissions: 0o600]) else { return false }
            guard rename(temp.path, url.path) == 0 else {
                try? FileManager.default.removeItem(at: temp)
                return false
            }
            return true
        } catch { return false }
    }
}
```

插件侧：

```swift
func activate(query: String) {
    if !loaded { loaded = true; history = Self.limited(store.load()) }   // 进入之后才读文件
    active = true
}

func deactivate() { record(); active = false }      // 离开插件
func flush() { if active { record() } }             // 面板收起或 App 退出，插件仍打开
```

`record()` 要处理：空白不记、与上一次相同不重复记、超过单条上限不记、超过条数或总量时丢最旧的、用户删除或清空后在再次编辑前不重新记录。

测试用内存实现（放在 `tests/PluginFixtures.swift`），演示也用它，绝不读写真实文件：

```swift
final class MemoryExampleHistoryStore: ExampleHistoryStore {
    var records: [ExampleRecord]
    var failSave = false
    private(set) var loads = 0
    private(set) var saves = 0
    init(_ records: [ExampleRecord] = []) { self.records = records }
    func load() -> [ExampleRecord] { loads += 1; return records }
    func save(_ records: [ExampleRecord]) -> Bool {
        saves += 1
        guard !failSave else { return false }
        self.records = records
        return true
    }
}
```

真实存储另写一个场景，在临时目录里验证：目录 `700`、文件 `600`、写后可读回、目标是符号链接时不读取、不残留临时文件。Python 侧加一条静态断言，钉住路径字面量与权限，并确认核心脚本不收集该目录。
