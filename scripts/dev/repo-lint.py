#!/usr/bin/env python3
"""Executable repository invariant checks replacing prose rules."""

from __future__ import annotations

import argparse
import hashlib
import pathlib
import re
import sys

CJK_RE = re.compile(r"[\u4e00-\u9fff]")
L_CALL_RE = re.compile(r'\bL\("((?:[^"\\]|\\.)*)"\)')
ENG_ENTRY_RE = re.compile(r'^\s*"((?:[^"\\]|\\.)*)"\s*:\s*"((?:[^"\\]|\\.)*)"', re.M)
BANNED_BYPASS_RE = re.compile(
    r"\btccutil\b|spctl\s+--master-disable|TCC\.db|sqlite3[^\n]*TCC|\bxattr\s+-[cdrw]*[dr]"
)
SIGNING_RE = re.compile(r"\bcodesign\b[^\n]*(?:--sign\b|\s-s\b|--force\b)")
V1_PATH_RE = re.compile(r"Traylet/v1\b|Application Support/Traylet/(?!v2\b)")
SECRET_FIELD_RE = re.compile(
    r"^\s*(?:private\s+|fileprivate\s+|internal\s+)?(?:var|let)\s+([A-Za-z_][A-Za-z0-9_]*)",
    re.M,
)
SECRET_NAME_RE = re.compile(r"(apiKey|credential|deeplKey|secret|password|token)", re.I)
VERSION_RE = re.compile(r"^\d+\.\d+\.\d+(-beta\.\d+)?$")
BUILD_NUM_RE = re.compile(r"^\d+$")
HARDCODED_BETA_RE = re.compile(r"\b\d+\.\d+\.\d+-beta\.\d+\b")
MD_LINK_RE = re.compile(r"\[[^\]]+\]\(([^)]+)\)")
UNWRAPPED_UI_CJK_RE = re.compile(
    r'\b(?:Text|Toggle|Button|Section|LabeledContent|Picker|Label|Menu)\(\s*"([^"\n]*[\u4e00-\u9fff][^"\n]*)"'
)
UNWRAPPED_UI_ALLOWLIST = {"简体中文"}
FOOTER_CLOSURE_RE = re.compile(r"\}\s*footer:\s*\{")
SETTINGS_GROUP_FOOTER_RE = re.compile(r"\bSettingsGroup\s*\(\s*footer:\s*")
STRICT_BOOL_DECODE_RE = re.compile(r"\.decode\(\s*Bool\.self\b")


def _strip_comments(text: str, suffix: str) -> str:
    if suffix in (".sh", ".py"):
        lines = [line for line in text.splitlines() if not line.lstrip().startswith("#")]
        return "\n".join(lines)
    if suffix == ".swift":
        text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
        lines = [re.sub(r"//.*", "", line) for line in text.splitlines()]
        return "\n".join(lines)
    return text


def _extract_brace_block(text: str, open_brace_idx: int) -> str | None:
    if open_brace_idx < 0 or open_brace_idx >= len(text) or text[open_brace_idx] != "{":
        return None
    depth = 0
    in_string = False
    escape = False
    for idx in range(open_brace_idx, len(text)):
        ch = text[idx]
        if in_string:
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == '"':
                in_string = False
            continue
        if ch == '"':
            in_string = True
        elif ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return text[open_brace_idx + 1 : idx]
    return None


def _swift_files(root: pathlib.Path, rel_dir: str) -> list[pathlib.Path]:
    base = root / rel_dir
    if not base.exists():
        return []
    return sorted(p for p in base.rglob("*.swift") if p.is_file())


def check_required_root_files(root: pathlib.Path) -> list[str]:
    errors: list[str] = []
    for name in ("AGENTS.md", "THIRD_PARTY_NOTICES.md", "VERSION", "BUILD_NUMBER", "Package.swift"):
        path = root / name
        if not path.is_file() or path.stat().st_size == 0:
            errors.append(f"Missing or empty required root file: {name}")
    return errors


def check_localization_coverage(root: pathlib.Path) -> list[str]:
    eng_path = root / "Sources/TrayletApp/Localization/English.swift"
    if not eng_path.is_file():
        return ["Missing Sources/TrayletApp/Localization/English.swift"]
    eng_entries = {
        m.group(1): m.group(2)
        for m in ENG_ENTRY_RE.finditer(eng_path.read_text(encoding="utf-8"))
    }
    errors: list[str] = []
    for swift_file in _swift_files(root, "Sources/TrayletApp"):
        if swift_file.name in ("English.swift", "Localization.swift"):
            continue
        content = _strip_comments(swift_file.read_text(encoding="utf-8"), ".swift")
        for match in L_CALL_RE.finditer(content):
            key = match.group(1)
            if not CJK_RE.search(key):
                continue
            val = eng_entries.get(key)
            if not val:
                rel = swift_file.relative_to(root)
                errors.append(f'Missing English.swift translation for L("{key}") in {rel}')
    return errors


def check_brand_icon_parity(root: pathlib.Path) -> list[str]:
    src = root / "assets/brand/traylet-app-icon-1024.png"
    dst = root / "Sources/TrayletApp/Resources/TrayletAppIcon.png"
    if not src.is_file() or not dst.is_file():
        return ["Missing brand icon asset or bundled TrayletAppIcon.png"]
    if hashlib.sha256(src.read_bytes()).digest() != hashlib.sha256(dst.read_bytes()).digest():
        return ["Brand icon assets/brand/traylet-app-icon-1024.png differs from Sources/TrayletApp/Resources/TrayletAppIcon.png"]
    return []


def check_single_signing_authority(root: pathlib.Path) -> list[str]:
    errors: list[str] = []
    scripts_dir = root / "scripts"
    if not scripts_dir.is_dir():
        return ["Missing scripts/ directory"]
    for script in sorted(scripts_dir.rglob("*")):
        if not script.is_file() or script.suffix not in (".sh", ".py"):
            continue
        rel = script.relative_to(root).as_posix()
        if rel == "scripts/package/assemble-app.sh":
            continue
        stripped = _strip_comments(script.read_text(encoding="utf-8", errors="ignore"), script.suffix)
        for lineno, line in enumerate(stripped.splitlines(), 1):
            if SIGNING_RE.search(line):
                errors.append(f"Disallowed codesign signing outside assemble-app.sh at {rel}:{lineno}")
    for caller in ("build-from-source.sh", "package-ci.sh", "package-local.sh"):
        p = scripts_dir / "package" / caller
        if not p.is_file():
            errors.append(f"Missing packaging script: scripts/package/{caller}")
        elif "scripts/package/assemble-app.sh" not in p.read_text(encoding="utf-8"):
            errors.append(f"Packaging script scripts/package/{caller} must delegate to scripts/package/assemble-app.sh")
    return errors


def check_no_bypass_commands(root: pathlib.Path) -> list[str]:
    errors: list[str] = []
    skip_rels = {"scripts/dev/repo-lint.py", "Tests/TrayletToolingTests/test_repo_invariants.py"}
    for folder in ("Sources", "Tests", "scripts"):
        base = root / folder
        if not base.is_dir():
            continue
        for file_path in sorted(base.rglob("*")):
            if not file_path.is_file() or file_path.suffix not in (".swift", ".sh", ".py"):
                continue
            rel = file_path.relative_to(root).as_posix()
            if rel in skip_rels:
                continue
            stripped = _strip_comments(file_path.read_text(encoding="utf-8", errors="ignore"), file_path.suffix)
            for lineno, line in enumerate(stripped.splitlines(), 1):
                if BANNED_BYPASS_RE.search(line):
                    errors.append(f"Disallowed TCC/Gatekeeper bypass pattern at {rel}:{lineno}")
    return errors


def check_zero_third_party_dependencies(root: pathlib.Path) -> list[str]:
    pkg = root / "Package.swift"
    if not pkg.is_file():
        return ["Missing Package.swift"]
    stripped = _strip_comments(pkg.read_text(encoding="utf-8"), ".swift")
    if ".package(" in stripped:
        return ["Package.swift must not declare external SwiftPM .package(...) dependencies"]
    return []


def check_v2_namespace_isolation(root: pathlib.Path) -> list[str]:
    errors: list[str] = []
    for swift_file in _swift_files(root, "Sources/TrayletApp"):
        stripped = _strip_comments(swift_file.read_text(encoding="utf-8"), ".swift")
        if V1_PATH_RE.search(stripped):
            errors.append(f"Legacy v1 Application Support reference in {swift_file.relative_to(root)}")
    return errors


def check_no_plaintext_credential_fields(root: pathlib.Path) -> list[str]:
    targets = [
        ("Sources/TrayletApp/OCR/OCRConfiguration.swift", r"\bstruct\s+Saved\s*:\s*Codable\b"),
        ("Sources/TrayletApp/Translation/TranslationConfiguration.swift", r"\bstruct\s+Saved\s*:\s*Codable\b"),
        ("Sources/TrayletApp/Application/PreferencesStore.swift", r"\bstruct\s+UserPreferences\s*:\s*Codable\b"),
        ("Sources/TrayletApp/Clipboard/ClipboardDomain.swift", r"\bstruct\s+ClipboardSettings\s*:\s*Codable\b"),
    ]
    errors: list[str] = []
    for rel, struct_pat in targets:
        path = root / rel
        if not path.is_file():
            continue
        text = _strip_comments(path.read_text(encoding="utf-8"), ".swift")
        for match in re.finditer(struct_pat, text):
            brace = text.find("{", match.end())
            body = _extract_brace_block(text, brace)
            if body is None:
                continue
            for field_match in SECRET_FIELD_RE.finditer(body):
                name = field_match.group(1)
                if SECRET_NAME_RE.search(name):
                    errors.append(f"Potential plaintext credential field `{name}` in persisted Codable struct at {rel}")
    return errors


def check_version_metadata(root: pathlib.Path) -> list[str]:
    errors: list[str] = []
    ver_path = root / "VERSION"
    bld_path = root / "BUILD_NUMBER"
    agents_path = root / "AGENTS.md"
    if ver_path.is_file():
        ver = ver_path.read_text(encoding="utf-8").strip()
        if not VERSION_RE.match(ver):
            errors.append(f"Invalid VERSION format: {ver!r}")
    if bld_path.is_file():
        bld = bld_path.read_text(encoding="utf-8").strip()
        if not BUILD_NUM_RE.match(bld):
            errors.append(f"Invalid BUILD_NUMBER format: {bld!r}")
    if agents_path.is_file():
        agents = agents_path.read_text(encoding="utf-8")
        if HARDCODED_BETA_RE.search(agents):
            errors.append("AGENTS.md must not hardcode specific beta version strings")
    return errors


def check_window_drag_resize_safety(root: pathlib.Path) -> list[str]:
    errors: list[str] = []
    for swift_file in _swift_files(root, "Sources/TrayletApp"):
        text = _strip_comments(swift_file.read_text(encoding="utf-8"), ".swift")
        rel = swift_file.relative_to(root).as_posix()
        for kind, pat in (
            ("didMove", r"observe\(\s*NSWindow\.didMoveNotification\b"),
            ("windowDidMove", r"\bfunc\s+windowDidMove\b"),
            ("didResize", r"observe\(\s*NSWindow\.didResizeNotification\b"),
        ):
            for match in re.finditer(pat, text):
                brace = text.find("{", match.end())
                body = _extract_brace_block(text, brace)
                if body is None:
                    continue
                if re.search(r"\.rootView\s*=", body):
                    errors.append(f"{kind} handler assigns `.rootView =` in {rel}")
                if kind == "didResize" and "inLiveResize" not in body:
                    errors.append(f"NSWindow.didResizeNotification handler missing `inLiveResize` guard in {rel}")
    return errors


def check_markdown_links(root: pathlib.Path) -> list[str]:
    errors: list[str] = []
    skip_parts = {".git", ".build", "build", ".codegraph", ".swiftpm"}
    for md in sorted(root.rglob("*.md")):
        rel_parts = md.relative_to(root).parts
        if any(part in skip_parts for part in rel_parts):
            continue
        raw = md.read_text(encoding="utf-8")
        cleaned = re.sub(r"```.*?```", "", raw, flags=re.S)
        cleaned = re.sub(r"`[^`]+`", "", cleaned)
        for match in MD_LINK_RE.finditer(cleaned):
            target = match.group(1).strip()
            if not target or target.startswith(("http://", "https://", "mailto:", "#")):
                continue
            rel_target = target.split("#", 1)[0]
            if not rel_target:
                continue
            resolved = (md.parent / rel_target).resolve()
            if not resolved.exists() or not resolved.is_relative_to(root.resolve()):
                errors.append(f"Broken relative markdown link `{target}` in {md.relative_to(root)}")
    return errors


def check_unwrapped_ui_cjk_labels(root: pathlib.Path) -> list[str]:
    errors: list[str] = []
    for swift_file in _swift_files(root, "Sources/TrayletApp"):
        if swift_file.parent.name == "Localization":
            continue
        rel = swift_file.relative_to(root).as_posix()
        stripped = _strip_comments(swift_file.read_text(encoding="utf-8"), ".swift")
        for lineno, line in enumerate(stripped.splitlines(), 1):
            for match in UNWRAPPED_UI_CJK_RE.finditer(line):
                literal = match.group(1)
                if literal in UNWRAPPED_UI_ALLOWLIST:
                    continue
                errors.append(f'Unwrapped CJK UI string `"{literal}"` (wrap with L(...) or text(...)) at {rel}:{lineno}')
    return errors


def check_settings_zero_unconditional_footer_prose(root: pathlib.Path) -> list[str]:
    errors: list[str] = []
    for swift_file in _swift_files(root, "Sources/TrayletApp"):
        rel = swift_file.relative_to(root).as_posix()
        text = _strip_comments(swift_file.read_text(encoding="utf-8"), ".swift")
        for match in FOOTER_CLOSURE_RE.finditer(text):
            brace = text.find("{", match.start() + 1)
            body = _extract_brace_block(text, brace)
            if body is None:
                continue
            if re.search(r"\bText\s*\(", body) and not re.search(r"\bif\b", body):
                errors.append(f"Unconditional explanatory footer prose (`Text(...)` inside footer) at {rel}")
        for match in SETTINGS_GROUP_FOOTER_RE.finditer(text):
            tail = text[match.end() :].lstrip()
            if tail.startswith('"') or tail.startswith('L("'):
                errors.append(f"Unconditional SettingsGroup(footer:) prose at {rel}")
    return errors


def check_codable_bool_backward_compatibility(root: pathlib.Path) -> list[str]:
    targets = [
        ("Sources/TrayletApp/Clipboard/ClipboardDomain.swift", r"\b(?:struct|extension)\s+ClipboardSettings\b"),
        ("Sources/TrayletApp/Application/PreferencesStore.swift", r"\b(?:struct|extension)\s+UserPreferences\b"),
    ]
    errors: list[str] = []
    for rel, type_pat in targets:
        path = root / rel
        if not path.is_file():
            continue
        text = _strip_comments(path.read_text(encoding="utf-8"), ".swift")
        for tmatch in re.finditer(type_pat, text):
            tbrace = text.find("{", tmatch.end())
            tbody = _extract_brace_block(text, tbrace)
            if tbody is None:
                continue
            for imatch in re.finditer(r"\binit\s*\(\s*from\s+decoder\b", tbody):
                ibrace = tbody.find("{", imatch.end())
                ibody = _extract_brace_block(tbody, ibrace)
                if ibody is None:
                    continue
                if STRICT_BOOL_DECODE_RE.search(ibody):
                    errors.append(
                        f"Persisted settings uses strict `.decode(Bool.self` instead of `decodeIfPresent(Bool.self` at {rel}"
                    )
    return errors


CHECKS = [
    ("required_root_files", check_required_root_files),
    ("localization_coverage", check_localization_coverage),
    ("brand_icon_parity", check_brand_icon_parity),
    ("single_signing_authority", check_single_signing_authority),
    ("no_bypass_commands", check_no_bypass_commands),
    ("zero_third_party_dependencies", check_zero_third_party_dependencies),
    ("v2_namespace_isolation", check_v2_namespace_isolation),
    ("no_plaintext_credential_fields", check_no_plaintext_credential_fields),
    ("version_metadata", check_version_metadata),
    ("window_drag_resize_safety", check_window_drag_resize_safety),
    ("markdown_links", check_markdown_links),
    ("unwrapped_ui_cjk_labels", check_unwrapped_ui_cjk_labels),
    ("settings_zero_unconditional_footer_prose", check_settings_zero_unconditional_footer_prose),
    ("codable_bool_backward_compatibility", check_codable_bool_backward_compatibility),
]


def run_all(root: pathlib.Path) -> list[str]:
    errors: list[str] = []
    for _, check_fn in CHECKS:
        errors.extend(check_fn(root))
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Validate executable repository invariants.")
    parser.add_argument(
        "--root",
        type=pathlib.Path,
        default=pathlib.Path(__file__).resolve().parents[2],
        help="Repository root directory.",
    )
    args = parser.parse_args(argv)
    root = args.root.resolve()
    errors = run_all(root)
    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        print(f"repo-lint: {len(errors)} invariant violation(s) across {len(CHECKS)} checks.", file=sys.stderr)
        return 1
    print(f"repo-lint: OK ({len(CHECKS)} checks passed)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
