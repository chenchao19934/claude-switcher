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
                   plugins: CommandLine.arguments.contains("--plugins") ? Self.demoPlugins() : .none())
    }

    /// 假 Jira、假 TinyPNG、本机 OCR 与 JSON 编辑器：内存数据与内存凭据，不访问钥匙串、不联网、不保存偏好。
    /// OCR 使用真实的本机识别与系统剪贴板（图片不离开本机）；JSON 历史只在内存里，不读写真实的历史文件。
    private static func demoPlugins() -> PluginHost {
        let store = MemoryJiraCredentialStore(JiraCredentials(site: "https://demo.atlassian.net",
                                                              email: "demo@example.com", token: "demo"))
        let transport = FakeJiraTransport()
        transport.delay = 0.3
        let jira = JiraPlugin(store: store, transport: transport, environment: [:], preferences: nil,
                              opener: { print("DEMO open: \($0.absoluteString)"); fflush(stdout) })
        let host = PluginHost(plugins: [jira, demoTinyPNG(), demoOCR(), demoJSON()], defaults: nil)
        host.setEnabled(jira.id, true)
        host.setEnabled("tinypng", true)
        host.setEnabled("ocr", true)
        host.setEnabled("json", true)
        return host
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
