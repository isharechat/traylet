import importlib.util
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
LINT_SCRIPT = ROOT / "scripts/dev/repo-lint.py"


def _load_linter():
    spec = importlib.util.spec_from_file_location("repo_lint", LINT_SCRIPT)
    module = importlib.util.module_from_spec(spec)
    assert spec and spec.loader
    spec.loader.exec_module(module)
    return module


repo_lint = _load_linter()


class RepoInvariantTests(unittest.TestCase):
    def _make_minimal_valid_repo(self, root: Path) -> None:
        (root / "Sources/TrayletApp/Localization").mkdir(parents=True)
        (root / "Sources/TrayletApp/Resources").mkdir(parents=True)
        (root / "Sources/TrayletApp/OCR").mkdir(parents=True)
        (root / "assets/brand").mkdir(parents=True)
        (root / "scripts/package").mkdir(parents=True)

        (root / "AGENTS.md").write_text("# Minimal\n", encoding="utf-8")
        (root / "THIRD_PARTY_NOTICES.md").write_text("# Notices\n", encoding="utf-8")
        (root / "VERSION").write_text("0.1.0\n", encoding="utf-8")
        (root / "BUILD_NUMBER").write_text("1\n", encoding="utf-8")
        (root / "Package.swift").write_text("// swift-tools-version: 6.0\nlet package = Package(name: \"T\")\n", encoding="utf-8")

        (root / "Sources/TrayletApp/Localization/English.swift").write_text(
            'enum English {\n    static let strings = ["设置": "Settings"]\n}\n',
            encoding="utf-8",
        )
        (root / "Sources/TrayletApp/Demo.swift").write_text('let title = L("设置")\n', encoding="utf-8")

        icon_bytes = b"PNGDATA"
        (root / "assets/brand/traylet-app-icon-1024.png").write_bytes(icon_bytes)
        (root / "Sources/TrayletApp/Resources/TrayletAppIcon.png").write_bytes(icon_bytes)

        (root / "scripts/package/assemble-app.sh").write_text("codesign --force --deep --sign - \"$app\"\n", encoding="utf-8")
        for name in ("build-from-source.sh", "package-ci.sh", "package-local.sh"):
            (root / "scripts/package" / name).write_text("scripts/package/assemble-app.sh\n", encoding="utf-8")

    def test_live_repository_passes_all_invariants(self):
        result = subprocess.run(
            ["python3", str(LINT_SCRIPT), "--root", str(ROOT)],
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertIn("repo-lint: OK", result.stdout)

    def test_catches_missing_cjk_localization_key(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_minimal_valid_repo(root)
            (root / "Sources/TrayletApp/Demo.swift").write_text('let s = L("未翻译的新文案")\n', encoding="utf-8")
            errors = repo_lint.run_all(root)
            self.assertTrue(any("未翻译的新文案" in e for e in errors), errors)

    def test_catches_rogue_codesign_outside_assemble_app(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_minimal_valid_repo(root)
            (root / "scripts/package/package-local.sh").write_text(
                "scripts/package/assemble-app.sh\ncodesign --force --sign - foo.app\n",
                encoding="utf-8",
            )
            errors = repo_lint.run_all(root)
            self.assertTrue(any("Disallowed codesign signing" in e for e in errors), errors)

    def test_catches_tcc_bypass_attempt(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_minimal_valid_repo(root)
            (root / "scripts/bypass.sh").write_text("tccutil reset ScreenCapture\n", encoding="utf-8")
            errors = repo_lint.run_all(root)
            self.assertTrue(any("TCC/Gatekeeper bypass" in e for e in errors), errors)

    def test_catches_plaintext_credential_field_in_saved_struct(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_minimal_valid_repo(root)
            (root / "Sources/TrayletApp/OCR/OCRConfiguration.swift").write_text(
                "private struct Saved: Codable {\n    let version: Int\n    var apiKey: String\n}\n",
                encoding="utf-8",
            )
            errors = repo_lint.run_all(root)
            self.assertTrue(any("apiKey" in e for e in errors), errors)

    def test_catches_broken_markdown_link(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_minimal_valid_repo(root)
            (root / "README.md").write_text("See [missing](docs/does-not-exist.md).\n", encoding="utf-8")
            errors = repo_lint.run_all(root)
            self.assertTrue(any("docs/does-not-exist.md" in e for e in errors), errors)

    def test_catches_unwrapped_ui_cjk_label(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_minimal_valid_repo(root)
            (root / "Sources/TrayletApp/RawView.swift").write_text(
                'import SwiftUI\nstruct RawView: View { var body: some View { Text("未包裹中文") } }\n',
                encoding="utf-8",
            )
            errors = repo_lint.run_all(root)
            self.assertTrue(any("Unwrapped CJK UI string" in e for e in errors), errors)

    def test_catches_unconditional_settings_footer_prose(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_minimal_valid_repo(root)
            (root / "Sources/TrayletApp/DemoSettingsView.swift").write_text(
                'import SwiftUI\nstruct DemoSettingsView: View {\n  var body: some View {\n    Form { Section { Toggle(L("设置"), isOn: .constant(true)) } header: { Text(L("设置")) } footer: { Text(L("解释文案")) } }\n  }\n}\n',
                encoding="utf-8",
            )
            errors = repo_lint.run_all(root)
            self.assertTrue(any("Unconditional explanatory footer prose" in e for e in errors), errors)

    def test_catches_strict_bool_decode_in_clipboard_settings(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_minimal_valid_repo(root)
            (root / "Sources/TrayletApp/Clipboard").mkdir(parents=True)
            (root / "Sources/TrayletApp/Clipboard/ClipboardDomain.swift").write_text(
                "struct ClipboardSettings: Codable {\n"
                "  init(from decoder: any Decoder) throws {\n"
                "    let v = try decoder.container(keyedBy: CodingKeys.self)\n"
                "    _ = try v.decode(Bool.self, forKey: .captureText)\n"
                "  }\n}\n",
                encoding="utf-8",
            )
            errors = repo_lint.run_all(root)
            self.assertTrue(any("strict `.decode(Bool.self`" in e for e in errors), errors)


if __name__ == "__main__":
    unittest.main()
