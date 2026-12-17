import SwiftUI
import AppKit

// 仅供隔离 UI 验证。没有路径参数就拒绝启动，绝不回退到真实安装的核心脚本。
final class FixtureDelegate: AppDelegate {
    override init() {
        guard CommandLine.arguments.count >= 2,
              FileManager.default.fileExists(atPath: CommandLine.arguments[1]) else {
            fatalError("隔离演示需要显式传入 fake-core.sh 路径")
        }
        let fakeCore = URL(fileURLWithPath: CommandLine.arguments[1])
        let fakeUpdater = fakeCore.deletingLastPathComponent().appendingPathComponent("macos-dev-updater.sh")
        guard FileManager.default.isReadableFile(atPath: fakeUpdater.path) else {
            fatalError("隔离演示需要与假核心位于同目录的 macos-dev-updater.sh；不会回退到真实更新组件")
        }
        super.init(vm: VM(core: fakeCore.path, updateCommand: ["/bin/bash", fakeUpdater.path]),
                   enableSystemIntegration: CommandLine.arguments.contains("--hotkey"),
                   guardSettings: .demo(core: CommandLine.arguments[1]),
                   plugins: Self.demoPlugins(enabled: CommandLine.arguments.contains("--plugins")))
    }

    /// 假 Jira、假 TinyPNG、本机 OCR、JSON 编辑器、待办与 AI 翻译（配假模型服务）：内存数据与内存凭据，不访问钥匙串、不联网、不保存偏好。
    /// OCR 使用真实的本机识别与系统剪贴板（图片不离开本机）；JSON 历史只在内存里，不读写真实的历史文件。
    /// 首页会像正式 App 一样读取系统剪贴板里的图片（只生成缩略图，放在内存里），方便预览「复制图片后呼出面板」的效果。
    /// `enabled` 为假时插件全部停用、「最近使用的应用」关闭，即首次安装的样子：首页只有「管理插件」「检查更新」。
    private static func demoPlugins(enabled: Bool) -> PluginHost {
        let store = MemoryJiraCredentialStore(JiraCredentials(site: "https://demo.atlassian.net",
                                                              email: "demo@example.com", token: "demo"))
        let transport = FakeJiraTransport()
        transport.delay = 0.3
        // 「最近查看」的演示数据：两条未完成的任务加 43 条已完成的历史任务，共三页。
        transport.issues += FakeJiraTransport.history(43)
        transport.viewedKeys = ["DEMO-101", "DEMO-90"] + (1...43).map { "HIST-\($0)" }
        let jira = JiraPlugin(store: store, transport: transport, environment: [:], preferences: nil,
                              opener: { print("DEMO open: \($0.absoluteString)"); fflush(stdout) })
        let ai = demoAI()
        let host = PluginHost(plugins: [jira, demoTinyPNG(), demoOCR(), ImageConvertPlugin(io: MemoryConversion().io), demoJSON(), demoTodo(ai), demoTranslate(ai)],
                              defaults: nil, ai: ai, apps: demoApps(enabled: enabled), clipboard: SystemPanelClipboard())
        guard enabled else { return host }
        host.setEnabled(PluginHost.switcherID, true)
        host.setEnabled("image-convert", true)
        host.setEnabled(jira.id, true)
        host.setEnabled("tinypng", true)
        host.setEnabled("ocr", true)
        host.setEnabled("json", true)
        host.setEnabled("todo", true)
        host.setEnabled("translate", true)
        return host
    }

    /// 假模型服务：密钥放在内存里，回答是写死的示例，不联网、不访问钥匙串、不保存偏好。
    private static func demoAI() -> AIService {
        let secrets = MemoryAISecrets()
        let transport = FakeAITransport()
        transport.delay = 0.6
        transport.responder = { call in
            if call.system.contains("JSON 数组") {
                return #"["确认演示需求的范围", "补充登录页的错误提示", "周五前完成联调并回归"]"#
            }
            if call.system.contains("翻译助手") {
                return "【演示译文，没有调用任何模型】\n" + call.user
            }
            if call.user.contains("\"tasks\"") {
                return "## 工作总结（演示）\n\n### 一、完成情况\n- 这是隔离演示里的示例回答，没有调用任何模型\n\n### 二、进行中与未完成\n- 无\n\n### 三、问题与风险\n- 无\n\n### 四、后续计划\n- 无"
            }
            return nil
        }
        let service = AIService(secrets: { secrets.store($0) }, transport: transport, preferences: nil,
                                opener: { print("DEMO open: \($0.absoluteString)"); fflush(stdout) })
        service.select(provider: "zhipu")
        service.keyInput = "demo-key"
        service.saveKey()
        service.clearMessage()
        return service
    }

    /// 待办：内存存储并带几条示例，退出演示即丢弃；不读写真实的待办文件。
    private static func demoTodo(_ ai: AIService) -> TodoPlugin {
        let now = Date().timeIntervalSince1970
        let groups = [TodoGroup(id: "work", name: "工作"), TodoGroup(id: "life", name: "生活")]
        let items = [
            TodoItem(id: "t1", group: "work", text: "整理本周的需求评审结论", done: false, created: now - 3_600, completed: nil),
            TodoItem(id: "t2", group: "work", text: "回复设计稿走查意见", done: true, created: now - 7_200, completed: now - 1_800),
            TodoItem(id: "t3", group: "work", text: "排查导出文件名缺少时间戳的问题", done: false, created: now - 90_000, completed: nil),
            TodoItem(id: "t4", group: "life", text: "预约周末的体检", done: false, created: now - 10_000, completed: nil),
        ]
        let store = MemoryTodoStore(.data(TodoData(groups: groups, items: items, hideDone: false, doneLast: true)))
        return TodoPlugin(store: store, ai: ai, copier: { text in
            let board = NSPasteboard.general
            board.clearContents()
            return board.setString(text, forType: .string)
        })
    }

    /// AI 翻译：假模型、内存剪贴板与临时偏好。
    private static func demoTranslate(_ ai: AIService) -> TranslatePlugin {
        let board = MemoryTranslateClipboard()
        board.text = "A small step forward."
        return TranslatePlugin(ai: ai, copier: { board.text = $0; return true }, preferences: nil, clipboard: board)
    }

    /// 最近使用的应用：写死的示例清单，不查询聚焦索引；点开只打印，不启动任何应用。
    private static func demoApps(enabled: Bool) -> RecentApps {
        let now = Date()
        let names = ["邮件", "日历", "备忘录", "计算器", "终端", "系统设置", "预览", "文本编辑"]
        let files = ["Mail", "Calendar", "Notes", "Calculator", "Utilities/Terminal", "System Settings", "Preview", "TextEdit"]
        let list = names.enumerated().map { index, name in
            LauncherApp(path: "/System/Applications/\(files[index]).app", name: name,
                        bundleID: "com.example.demo.\(index)", lastUsed: now.addingTimeInterval(-Double(index) * 600))
        }
        let apps = RecentApps(catalog: FakeAppCatalog(list), launcher: { url, done in
            print("DEMO open app: \(url.path)"); fflush(stdout)
            done(true)
        }, icons: { NSWorkspace.shared.icon(forFile: $0) }, preferences: nil, own: "local.claude-switcher.demo")
        if enabled { apps.setEnabled(true) }
        return apps
    }

    /// 本机 OCR：识别引擎与剪贴板是真实的，选项不保存到偏好。
    private static func demoOCR() -> OCRPlugin {
        OCRPlugin(recognizer: VisionOCRRecognizer(), pasteboard: SystemOCRPasteboard(), preferences: nil,
                  picker: OCRPlugin.openPanel,
                  background: { work in DispatchQueue.global(qos: .userInitiated).async { work() } })
    }

    /// JSON 编辑器：历史放在内存里并带几条示例，退出演示即丢弃。
    private static func demoJSON() -> JSONEditorPlugin {
        let now = Date().timeIntervalSince1970
        let samples = [
            (#"{"code":0,"data":{"list":[{"id":1,"name":"示例"}],"total":1},"message":"ok"}"#, 600.0),
            (#"{"name":"claude-switcher","version":"1.0.0","private":true}"#, 86_400.0),
            (#"[{"sku":"A-100","qty":3},{"sku":"B-220","qty":1}]"#, 259_200.0),
        ]
        let records = samples.enumerated().map { index, sample in
            JSONRecord(id: "demo-\(index)", title: JSONSummary.title(sample.0), text: sample.0,
                       updated: now - sample.1)
        }
        return JSONEditorPlugin(store: MemoryJSONHistoryStore(records), copier: { text in
            let board = NSPasteboard.general
            board.clearContents()
            return board.setString(text, forType: .string)
        }, now: Date.init, makeID: { UUID().uuidString })
    }

    /// 假 TinyPNG：可以拖入、选择真实图片试用界面，但图片不会离开本机。
    /// 「压缩结果」与原图字节完全相同，因此演示里点「覆盖原图」也不会改变文件内容。
    private static func demoTinyPNG() -> TinyPNGPlugin {
        let transport = FakeTinyTransport()
        transport.delay = 0.4
        transport.shrinker = { $0 }
        return TinyPNGPlugin(
            store: MemorySecretStore(Data(transport.validKey.utf8)), transport: transport,
            environment: [:], preferences: nil,
            tempRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("claude-switcher-demo.tinypng", isDirectory: true),
            pasteboard: SystemTinyPasteboard(), picker: TinyPNGPlugin.openPanel,
            background: { work in DispatchQueue.global(qos: .userInitiated).async { work() } })
    }

    override func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.appearance = NSAppearance(named: CommandLine.arguments.contains("--dark") ? .darkAqua : .aqua)
        super.applicationDidFinishLaunching(notification)
        mainWindow?.title = "Claude 切换器 · 隔离演示"
        print("DEMO activation policy: \(NSApplication.shared.activationPolicy().rawValue)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            let buttons = NSApplication.shared.windows.flatMap { window in
                Self.statusButtons(in: window.contentView)
            }
            print("DEMO native status buttons: \(buttons.count)")
            for button in buttons {
                print("DEMO status icon template: \(button.image?.isTemplate == true)")
                print("DEMO status label: \(button.accessibilityLabel() ?? "")")
                print("DEMO status title: \(button.accessibilityTitle() ?? "")")
                print("DEMO status help: \(button.accessibilityHelp() ?? "")")
                print("DEMO image description: \(button.image?.accessibilityDescription ?? "")")
            }
            fflush(stdout)
        }
        if let window = mainWindow {
            print("DEMO window frame: \(window.frame), visible screen: \(window.screen?.visibleFrame ?? .zero)")
        }
    }

    override func togglePanel() {
        super.togglePanel()
        print("DEMO toggle panel visible: \(mainWindow?.isVisible == true)")
        fflush(stdout)
    }

    override func hidePanel() {
        super.hidePanel()
        print("DEMO hide panel visible: \(mainWindow?.isVisible == true)")
        fflush(stdout)
    }

    private static func statusButtons(in view: NSView?) -> [NSStatusBarButton] {
        guard let view = view else { return [] }
        return (view as? NSStatusBarButton).map { [$0] } ?? view.subviews.flatMap { statusButtons(in: $0) }
    }
}

@main
struct MenuBarFixture: App {
    @NSApplicationDelegateAdaptor(FixtureDelegate.self) var appDelegate

    var body: some Scene {
        SwitcherMenu(vm: appDelegate.vm, controller: appDelegate)
            .commands {
                // 隔离演示的辅助操作入口；原生菜单栏右键菜单另由 AppDelegate 管理。
                CommandMenu("菜单内容预览") {
                    MenuBarContent(vm: appDelegate.vm, showWindow: appDelegate.showMainWindow,
                                   canOperate: { !appDelegate.guardSettings.isApplying })
                }
                CommandMenu("演示外观") {
                    Button("浅色") { NSApplication.shared.appearance = NSAppearance(named: .aqua) }
                    Button("深色") { NSApplication.shared.appearance = NSAppearance(named: .darkAqua) }
                }
            }
    }
}
