"""macOS plugin framework and plugin (Jira, TinyPNG, OCR, JSON editor) regression tests.

Only in-memory fakes from tests/PluginFixtures.swift are used: no Keychain access,
no network, no real credentials and no core script. TinyPNG scenarios work on
synthetic files inside an isolated temporary directory.
"""
from pathlib import Path
import platform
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
    "jira_filters_and_badge", "jira_search_visible", "jira_lookup_by_key",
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
        for name in ("JiraPlugin", "TinyPNGPlugin", "TinyClient", "OCRPlugin", "VisionOCRRecognizer",
                     "JSONEditorPlugin", "FileJSONHistoryStore"):
            self.assertNotIn(name, main, f"宿主界面不得直接依赖具体插件：{name}")
        self.assertIn("plugins: PluginHost = .none()", main, "测试与隔离入口默认不带插件")

    def test_tinypng_only_talks_to_the_official_api(self):
        source = (PROJECT / "app/plugins/TinyPNGPlugin.swift").read_text(encoding="utf-8")
        self.assertIn('static let host = "api.tinify.com"', source)
        for forbidden in ("X-Forwarded-For", "/backend/opt/shrink", "tinyjpg.com", "tinify.cn"):
            self.assertNotIn(forbidden, source, f"TinyPNG 插件不得使用非官方通道：{forbidden}")

    def test_local_plugins_have_no_network_or_script_engine(self):
        for name in ("OCRPlugin.swift", "JSONEditorPlugin.swift"):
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
