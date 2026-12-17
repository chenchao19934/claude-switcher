"""macOS plugin framework, shared AI model service, recent-apps launcher, launcher keyboard
selection, clipboard-image hint and plugin (Jira, TinyPNG, OCR, JSON editor, Todo, AI translate)
regression tests.

Only in-memory fakes from tests/PluginFixtures.swift are used: no Keychain access,
no network, no real credentials, no Spotlight query, no app launch and no core script.
TinyPNG scenarios work on synthetic files inside an isolated temporary directory.
"""
from pathlib import Path
import platform
import re
import shutil
import subprocess
import tempfile
import unittest

PROJECT = Path(__file__).resolve().parents[1]
SCENARIOS = (
    "host_default_disabled", "host_enable_persists", "host_open_close", "host_matching",
    "host_escape", "host_disable_closes_active", "panel_search_opens_plugin",
    "panel_escape_exits_plugin",
    "delegate_default_no_plugins",
    "jira_site_normalize", "jira_issue_key", "jira_environment",
    "jira_idle_no_io", "jira_connect_form_success", "jira_connect_form_validation",
    "jira_connect_unauthorized", "jira_connect_keychain_failure", "jira_restore_keychain",
    "jira_restore_offline_retry", "jira_restore_revoked", "jira_environment_source",
    "jira_filters_and_badge", "jira_search_visible", "jira_viewed_paging", "jira_viewed_failures", "jira_lookup_by_key",
    "jira_transition_success", "jira_transition_rejected", "jira_disconnect_drops_stale",
    "jira_error_mapping", "jira_request_shape", "jira_open_browser",
    "host_keeps_panel_open",
    "tiny_format", "tiny_scanner", "tiny_idle_no_io", "tiny_key_save", "tiny_key_rejected",
    "tiny_environment_source", "tiny_compress_flow", "tiny_large_batch_confirm",
    "tiny_cancel_retry", "tiny_failures", "tiny_replace_confirm", "tiny_copy", "tiny_inputs",
    "tiny_clear_and_remove_key",
    "ocr_text_layout", "ocr_idle_no_io", "ocr_clipboard_auto", "ocr_options", "ocr_copy_clear",
    "ocr_failures", "ocr_file_input", "ocr_keeps_panel_open",
    "json_parse_format", "json_errors", "json_path", "json_convert", "json_idle_no_io",
    "json_edit_actions", "json_history_record", "json_history_open_remove", "json_history_limits",
    "json_file_store", "json_filter_copy", "json_host_flush",
    "ai_endpoint_normalize", "ai_prompt", "ai_idle_no_io", "ai_key_save_remove", "ai_request_shape",
    "ai_error_mapping", "ai_models_and_test", "ai_rules", "ai_stale_dropped", "host_ai_entry",
    "todo_idle_no_io", "todo_tasks", "todo_groups", "todo_filters", "todo_limits_and_failures",
    "todo_file_store", "todo_ai_parse", "todo_ai_generate", "todo_ai_summary",
    "todo_ai_unconfigured_and_stale",
    "apps_default_off", "apps_refresh_sort_match", "apps_open", "panel_apps_search",
    "panel_grid_moves", "host_home_keys", "host_clipboard_peek", "panel_keys_open_entries",
    "ocr_handoff",
    "translate_detect", "translate_idle_no_io", "translate_flow", "translate_failures_and_stale",
    "panel_translate_claim", "translate_clipboard", "translate_clipboard_priority",
    "todo_rich_text", "todo_rich_editor", "convert_idle_no_io", "convert_batch", "convert_files", "convert_webp",
)


def plugin_sources():
    return [str(path) for path in sorted((PROJECT / "app/plugins").glob("*.swift"))]


@unittest.skipUnless(platform.system() == "Darwin" and shutil.which("swiftc"),
                     "SwiftUI plugin tests require macOS and swiftc")
class PluginModelTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        trash = PROJECT / "_trash"
        trash.mkdir(exist_ok=True)
        cls.build = tempfile.TemporaryDirectory(prefix="plugin-tests-", dir=trash)
        cls.addClassCleanup(cls.build.cleanup)
        cls.binary = Path(cls.build.name) / "PluginModelTests"
        result = subprocess.run(
            ["swiftc", "-parse-as-library", "-warnings-as-errors", "-D", "CLAUDE_SWITCHER_TESTS",
             "-target", f"{platform.machine()}-apple-macos13.0",
             "-module-cache-path", str(Path(cls.build.name) / "module-cache"),
             str(PROJECT / "app/main.swift"), *plugin_sources(),
             str(PROJECT / "tests/PluginFixtures.swift"),
             str(PROJECT / "tests/PluginModelTests.swift"),
             "-o", str(cls.binary), "-framework", "SwiftUI", "-framework", "AppKit"],
            cwd=PROJECT, capture_output=True, text=True, timeout=300,
        )
        if result.returncode:
            raise AssertionError(result.stdout + result.stderr)


def scenario_test(name):
    def test(self):
        result = subprocess.run(
            [str(self.binary), name], cwd=PROJECT,
            capture_output=True, text=True, timeout=20,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"PASS {name}", result.stdout)
    return test


for scenario in SCENARIOS:
    setattr(PluginModelTests, f"test_{scenario}", scenario_test(scenario))


class PluginIsolationStaticTests(unittest.TestCase):
    """Text-level guards for the boundaries the plugin framework promises."""

    def test_plugins_do_not_reach_core_or_logs(self):
        for path in sorted((PROJECT / "app/plugins").glob("*.swift")):
            source = path.read_text(encoding="utf-8")
            for forbidden in ("claude-switch.sh", "Process()", "client.log", ".claude-switcher/accounts",
                              "launchctl", "VM("):
                self.assertNotIn(forbidden, source, f"{path.name} 不得触及 {forbidden}")

    def test_live_registry_is_the_only_wiring(self):
        main = (PROJECT / "app/main.swift").read_text(encoding="utf-8")
        self.assertEqual(main.count("plugins = .live()"), 1, "只有正式入口登记真实插件")
        for name in ("ImageConvertPlugin", "ConversionIO", "JiraPlugin", "TinyPNGPlugin", "TinyClient", "OCRPlugin", "VisionOCRRecognizer",
                     "JSONEditorPlugin", "FileJSONHistoryStore", "TodoPlugin", "FileTodoStore", "TodoAI",
                     "TranslatePlugin", "TranslateAI", "TranslateText", "SystemPanelClipboard",
                     "URLSessionAITransport", "SpotlightAppCatalog", "KeychainSecretStore"):
            self.assertNotIn(name, main, f"宿主界面不得直接依赖具体插件：{name}")
        self.assertIn("plugins: PluginHost = .none()", main, "测试与隔离入口默认不带插件")

    def test_tinypng_only_talks_to_the_official_api(self):
        source = (PROJECT / "app/plugins/TinyPNGPlugin.swift").read_text(encoding="utf-8")
        self.assertIn('static let host = "api.tinify.com"', source)
        for forbidden in ("X-Forwarded-For", "/backend/opt/shrink", "tinyjpg.com", "tinify.cn"):
            self.assertNotIn(forbidden, source, f"TinyPNG 插件不得使用非官方通道：{forbidden}")

    def test_local_plugins_have_no_network_or_script_engine(self):
        for name in ("OCRPlugin.swift", "JSONEditorPlugin.swift", "ImageConvertPlugin.swift"):
            source = (PROJECT / "app/plugins" / name).read_text(encoding="utf-8")
            for forbidden in ("URLSession", "URLRequest", "NWConnection", "CFNetwork", "WKWebView",
                              "JavaScriptCore", "JSContext", "NSAppleScript"):
                self.assertNotIn(forbidden, source, f"{name} 只在本机处理，不得出现 {forbidden}")

    def test_json_history_stays_in_its_own_private_directory(self):
        source = (PROJECT / "app/plugins/JSONEditorPlugin.swift").read_text(encoding="utf-8")
        self.assertIn('"claude-switcher/plugins/json/history.json"', source)
        self.assertIn("0o600", source, "历史文件必须仅本人可读写")
        self.assertIn("0o700", source, "历史目录必须仅本人可访问")
        self.assertNotIn(".claude-switcher", source, "历史不得写进核心脚本与账号所在的目录")
        core = (PROJECT / "core/claude-switch.sh").read_text(encoding="utf-8")
        self.assertNotIn("plugins/json", core, "诊断导出与客户端日志不得收集 JSON 历史")

    def test_ai_service_only_uses_documented_channels(self):
        source = (PROJECT / "app/plugins/AIService.swift").read_text(encoding="utf-8")
        self.assertIn('static let keychainService = "local.claude-switcher.ai"', source, "密钥只进钥匙串")
        self.assertIn("completionHandler(nil)", source, "必须拒绝重定向，密钥不得被带到其他主机")
        self.assertIn("URLSessionConfiguration.ephemeral", source)
        self.assertIn("configuration.httpCookieStorage = nil", source)
        for forbidden in ("X-Forwarded-For", "X-Real-IP", "Referer", "User-Agent", "Origin\"",
                          "WKWebView", "JavaScriptCore", "JSContext", "NSAppleScript"):
            self.assertNotIn(forbidden, source, f"AI 调用不得伪造来源或加载运行时代码：{forbidden}")
        plain = re.findall(r"http://[^\s\"）]+", source)
        self.assertTrue(plain, "应包含本机模型的回环地址")
        for address in plain:
            self.assertTrue(address.startswith("http://127.0.0.1"), f"除本机回环地址外一律 https：{address}")
        hosts = re.findall(r'baseURL: "(https?://[^"]+)"', source)
        self.assertGreaterEqual(len(hosts), 10, "应内置主流服务商")
        self.assertEqual(len([host for host in hosts if not host.startswith("https://")]), 1, "只有本机模型使用 http")

    def test_ai_plugins_call_models_only_through_the_shared_service(self):
        """Plugins never carry their own provider, key or transport."""
        for path in sorted((PROJECT / "app/plugins").glob("*Plugin.swift")):
            source = path.read_text(encoding="utf-8")
            if "usesAI = true" not in source:
                continue
            for forbidden in ("URLSession", "URLRequest", "KeychainSecretStore", "api_key", "Authorization",
                              "chat/completions", "v1/messages"):
                self.assertNotIn(forbidden, source, f"{path.name} 必须经全局 AI 模型配置调用：{forbidden}")
            self.assertIn("ai.complete(rule:", source, f"{path.name} 应按登记的规则调用")
        for name in ("TodoPlugin.swift", "TranslatePlugin.swift"):
            source = (PROJECT / "app/plugins" / name).read_text(encoding="utf-8")
            self.assertIn("let usesAI = true", source, f"{name} 应声明会调用全局 AI 模型")

    def test_translate_keeps_text_in_memory_and_types_nothing_into_other_apps(self):
        source = (PROJECT / "app/plugins/TranslatePlugin.swift").read_text(encoding="utf-8")
        for forbidden in ("FileManager", "createFile", "write(to", "FileHandle", "CGEvent", "AXIsProcessTrusted",
                          "AXUIElement", "NSAppleScript", "WKWebView", "JavaScriptCore"):
            self.assertNotIn(forbidden, source, f"AI 翻译不写文件、不模拟按键、不加载运行时代码：{forbidden}")

    def test_home_clipboard_hint_is_gated_and_never_reads_files(self):
        host = (PROJECT / "app/plugins/PluginHost.swift").read_text(encoding="utf-8")
        self.assertIn("guard launcher, showsClipboardImage, let board = clipboard, let target = imagePlugin else {", host,
                      "没有启用接收图片的插件、用户关闭或不是功能入口首页时，不得访问剪贴板")
        self.assertIn("guard count != offeredClipboard else { return }", host, "同一份剪贴板内容只读取一次")
        self.assertIn('static let clipboardKey = "launcher.clipboardImage"', host)
        clipboard = host[host.index("struct SystemPanelClipboard"):host.index("final class PluginHost")]
        for forbidden in ("Data(contentsOf", "CGImageSourceCreateWithURL", "FileManager", "resourceValues",
                          "setString", "clearContents", "writeObjects"):
            self.assertNotIn(forbidden, clipboard, f"首页只读剪贴板，不读文件、不改写剪贴板：{forbidden}")
        for forbidden in ("URLSession", "URLRequest", "NWConnection"):
            self.assertNotIn(forbidden, host, f"插件框架本身不联网：{forbidden}")
        ocr = (PROJECT / "app/plugins/OCRPlugin.swift").read_text(encoding="utf-8")
        self.assertIn("let acceptsImages = true", ocr)
        self.assertNotIn("TranslatePlugin", ocr, "插件之间经宿主交接，不直接引用")
        main = (PROJECT / "app/main.swift").read_text(encoding="utf-8")
        self.assertIn("plugins.panelDidHide()", main, "面板收起后不保留剪贴板图片")

    def test_home_arrow_keys_leave_modified_and_composing_keys_to_the_text_field(self):
        main = (PROJECT / "app/main.swift").read_text(encoding="utf-8")
        self.assertIn("guard !composing, modifiers.intersection([.command, .option, .control, .shift]).isEmpty else { return nil }",
                      main, "带修饰键或输入法组字期间的按键必须留给输入框")
        self.assertIn("hasMarkedText()", main)
        host = (PROJECT / "app/plugins/PluginHost.swift").read_text(encoding="utf-8")
        self.assertIn("guard launcher, homeVisible, activeID == nil else { return false }", host,
                      "只有首页（功能入口）处理方向键，进入插件后按键留给插件")

    def test_todo_data_stays_in_its_own_private_directory(self):
        source = (PROJECT / "app/plugins/TodoPlugin.swift").read_text(encoding="utf-8")
        self.assertIn('"claude-switcher/plugins/todo/todos.json"', source)
        self.assertIn("0o600", source, "待办文件必须仅本人可读写")
        self.assertIn("0o700", source, "待办目录必须仅本人可访问")
        self.assertNotIn(".claude-switcher", source, "待办不得写进核心脚本与账号所在的目录")
        core = (PROJECT / "core/claude-switch.sh").read_text(encoding="utf-8")
        self.assertNotIn("plugins/todo", core, "诊断导出与客户端日志不得收集待办")
        self.assertNotIn("local.claude-switcher.ai", core, "核心脚本不得接触 AI 模型的钥匙串条目")

    def test_recent_apps_stay_read_only_and_never_list_claude(self):
        source = (PROJECT / "app/plugins/RecentApps.swift").read_text(encoding="utf-8")
        self.assertIn('bundle.hasPrefix("com.anthropic.")', source, "Claude 桌面版只能经切换器的安检启动")
        self.assertIn('file == "claude"', source)
        self.assertIn("?? false", source, "最近使用的应用必须默认关闭")
        for forbidden in ("URLSession", "URLRequest", "createFile", "write(to", "removeItem", "FileHandle",
                          "NSAppleScript", "open -a"):
            self.assertNotIn(forbidden, source, f"应用清单只读、不联网、不写文件：{forbidden}")
        main = (PROJECT / "app/main.swift").read_text(encoding="utf-8")
        self.assertIn("guard launcher, let apps = plugins.apps, apps.enabled else { return nil }", main,
                      "首页不是功能入口或用户未打开时，首页不得出现应用")

    def test_home_is_the_launcher_by_default_and_shortcut_lives_on_update_page(self):
        host = (PROJECT / "app/plugins/PluginHost.swift").read_text(encoding="utf-8")
        self.assertIn("var launcher: Bool { !plugins.isEmpty }", host, "首页形态不得再取决于是否启用了插件")
        main = (PROJECT / "app/main.swift").read_text(encoding="utf-8")
        self.assertIn("private var launcher: Bool { plugins.launcher }", main)
        self.assertIn("vm.start(audit: !plugins.launcher, loadAccounts: plugins.switcherEnabled)", main, "首页为功能入口时启动不做 14 项检查")
        update = main.index('detailIntro("检查新版本"')
        self.assertIn("shortcutSettings", main[update:update + 600], "呼出快捷键的设置在「检查更新」页")
        settings = main.index("private var settingsContent: some View")
        self.assertNotIn("shortcutSettings", main[settings:settings + 3000], "「检查设置」里不再放呼出快捷键")

    def test_build_entry_points_compile_plugin_directory(self):
        expectations = {
            "installer/安装.command": '"$REPO/app/plugins/"*.swift',
            "scripts/package-macos.sh": '"$ROOT/app/plugins/"*.swift',
            "scripts/dev-macos.sh": '"$ROOT/app/plugins/"*.swift',
            ".github/workflows/checks.yml": "app/plugins/*.swift",
        }
        for relative, needle in expectations.items():
            text = (PROJECT / relative).read_text(encoding="utf-8")
            self.assertIn(needle, text, f"{relative} 必须编译插件目录")

    def test_checksum_manifest_covers_every_plugin_source(self):
        script = (PROJECT / "scripts/gen-sums.sh").read_text(encoding="utf-8")
        sums = (PROJECT / "SHA256SUMS").read_text(encoding="utf-8")
        for path in sorted((PROJECT / "app/plugins").glob("*.swift")):
            relative = path.relative_to(PROJECT).as_posix()
            self.assertIn(relative, script, f"gen-sums.sh 缺少 {relative}")
            self.assertIn(relative, sums, f"SHA256SUMS 缺少 {relative}")


if __name__ == "__main__":
    unittest.main()
