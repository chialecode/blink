"""Two-tier quality gate, CI/release helpers, and pinned Flutter installers for BLINK.

Usage:
    python -B scripts/check.py --quick [--changed] [--base <ref>] [--docs-only]
    python -B scripts/check.py --ci [--docs-only]
    python -B scripts/check.py
    python -B scripts/check.py --ci-scope [--base <sha>]
    python -B scripts/check.py --release-gate
    python -B scripts/check.py --install-linux-flutter <dest_dir>
    python -B scripts/check.py --install-windows-flutter <dest_dir>

Uses Python 3.12 standard library only. Runs quietly with zero popups.
"""

from __future__ import annotations

import argparse
from collections.abc import Callable, Mapping
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path, PurePosixPath, PureWindowsPath
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import time
import urllib.error
import urllib.request
import zipfile

sys.dont_write_bytecode = True

OFFICIAL_FLUTTER_BASE_URL = "https://storage.googleapis.com/flutter_infra_release/releases"
FLUTTER_VERSION_TEXT_RE = re.compile(r"Flutter\s+([0-9]+\.[0-9]+\.[0-9]+(?:-[^\s\u2022]+)?)")
SHA64_RE = re.compile(r"^[0-9a-f]{64}$")
DOWNLOAD_CHUNK_BYTES = 1024 * 1024
USER_AGENT = "blink-quality-gate/1"

DART_DIRECTIVE_PKG_RE = re.compile(r"""^\s*(?:import|export)\s+['"]package:([A-Za-z0-9_]+)/""")
PUBSPEC_SDK_FLUTTER_RE = re.compile(r"^\s*sdk\s*:\s*flutter\b")
PUBSPEC_DEP_KEY_RE = re.compile(r"^(\s+)([A-Za-z0-9_]+)\s*:")

INV02_ALWAYS_FORBIDDEN_IN_PACKAGES = frozenset(
    {
        "flutter",
        "flutter_test",
        "flutter_localizations",
        "flutter_web_plugins",
        "material_ui",
        "cupertino_ui",
        "blink_client",
    }
)
INV02_UPWARD_FORBIDDEN: dict[str, frozenset[str]] = {
    "blink_sanitizer": frozenset({"blink_core", "blink_cli", "blink_skills"}),
    "blink_core": frozenset({"blink_cli", "blink_skills"}),
}
DART_SKIP_DIRS = frozenset({".dart_tool", "build", ".git"})

DOCS_ONLY_EXACT = frozenset({".github/PULL_REQUEST_TEMPLATE.md"})
DOCS_ONLY_PREFIXES = ("docs/", ".github/ISSUE_TEMPLATE/")

FULL_ESCALATION_EXACT = frozenset(
    {
        "pubspec.yaml",
        "pubspec.lock",
        ".flutter-version",
        "analysis_options.yaml",
        "scripts/check.py",
        "scripts/test_check.py",
    }
)
FULL_ESCALATION_PREFIXES = (".github/workflows/",)

P0_SENTINEL_PACKAGES = frozenset({"blink_sanitizer"})
P0_CORE_SENTINEL_TESTS: tuple[str, ...] = (
    "test/files/file_privacy_isolation_test.dart",
    "test/files/file_vault_open_test.dart",
    "test/sync/file_sync_relay_and_mobile_test.dart",
)

# Reverse-dependency closure within this Dart workspace:
# blink_sanitizer -> blink_core -> blink_cli + apps/blink_client
PACKAGE_REVERSE_DEPS: dict[str, tuple[str, ...]] = {
    "blink_sanitizer": ("blink_sanitizer", "blink_core", "blink_cli"),
    "blink_core": ("blink_core", "blink_cli"),
    "blink_cli": ("blink_cli",),
}
FLUTTER_DEPENDENT_PACKAGES = frozenset({"blink_sanitizer", "blink_core"})


@dataclass(frozen=True)
class ChangeScope:
    changed_files: tuple[str, ...]
    docs_only: bool
    scripts_changed: bool
    full_escalation: bool
    dart_packages: tuple[str, ...]
    run_dart_format: bool
    run_flutter: bool
    skip_real_toolchain_tests: bool
    reason: str = ""


def _normalize_rel_path(path: str) -> str:
    norm = path.strip().replace("\\", "/")
    while norm.startswith("./"):
        norm = norm[2:]
    return norm


def is_docs_only_path(rel_path: str) -> bool:
    """Return True strictly for documentation/template paths safe for docs-only fast path.

    Explicitly returns False for LICENSE, THIRD-PARTY-NOTICES.txt, workflows,
    actions policy, scripts, hooks, pubspec/lockfiles, and all source/test files.
    """
    norm = _normalize_rel_path(rel_path)
    if not norm:
        return False
    if norm in DOCS_ONLY_EXACT:
        return True
    if norm.startswith(DOCS_ONLY_PREFIXES):
        return True
    if "/" not in norm and norm.lower().endswith(".md"):
        return True
    return False


def detect_changed_files(
    root: Path,
    runner: RunnerFn,
    tool_finder: ToolFinderFn,
    *,
    base_ref: str | None = None,
    include_worktree: bool = True,
) -> list[str] | None:
    """Return sorted repo-relative changed file paths, or None on git failure (fail-open)."""
    git = tool_finder("git")
    if not git:
        return None
    env = build_tool_env(git)
    changed: set[str] = set()

    if base_ref:
        diff_res = runner([git, "diff", "--name-only", base_ref, "HEAD"], root, env)
        if diff_res.returncode != 0:
            diff_res = runner([git, "diff", "--name-only", f"{base_ref}...HEAD"], root, env)
            if diff_res.returncode != 0:
                return None
        for line in diff_res.stdout.splitlines():
            norm = _normalize_rel_path(line)
            if norm:
                changed.add(norm)
    else:
        resolved_base: str | None = None
        for candidate in ("origin/main", "main"):
            mb = runner([git, "merge-base", "HEAD", candidate], root, env)
            if mb.returncode == 0 and mb.stdout.strip():
                resolved_base = mb.stdout.strip().splitlines()[0].strip()
                break
        if resolved_base is None:
            parent = runner([git, "rev-parse", "--verify", "HEAD~1"], root, env)
            if parent.returncode == 0 and parent.stdout.strip():
                resolved_base = parent.stdout.strip().splitlines()[0].strip()
        if resolved_base is not None:
            commit_diff = runner([git, "diff", "--name-only", resolved_base, "HEAD"], root, env)
            if commit_diff.returncode != 0:
                return None
            for line in commit_diff.stdout.splitlines():
                norm = _normalize_rel_path(line)
                if norm:
                    changed.add(norm)

    if include_worktree:
        has_head = runner([git, "rev-parse", "--verify", "HEAD"], root, env).returncode == 0
        wt_cmd = [git, "diff", "--name-only", "HEAD"] if has_head else [git, "diff", "--name-only"]
        wt_res = runner(wt_cmd, root, env)
        if wt_res.returncode != 0:
            return None
        for line in wt_res.stdout.splitlines():
            norm = _normalize_rel_path(line)
            if norm:
                changed.add(norm)
        untracked = runner([git, "ls-files", "--others", "--exclude-standard"], root, env)
        if untracked.returncode != 0:
            return None
        for line in untracked.stdout.splitlines():
            norm = _normalize_rel_path(line)
            if norm:
                changed.add(norm)

    return sorted(changed)


def classify_changed_paths(
    changed_files: list[str] | None,
    *,
    available_packages: list[str],
) -> ChangeScope:
    """Classify changed paths into docs-only, scoped packages, or full escalation."""
    avail_set = set(available_packages)
    all_pkgs = tuple(sorted(available_packages))

    if changed_files is None:
        return ChangeScope(
            changed_files=(),
            docs_only=False,
            scripts_changed=True,
            full_escalation=True,
            dart_packages=all_pkgs,
            run_dart_format=True,
            run_flutter=True,
            skip_real_toolchain_tests=False,
            reason="git diff unavailable (fail-open full gate)",
        )

    normalized = tuple(sorted({_normalize_rel_path(p) for p in changed_files if _normalize_rel_path(p)}))
    if not normalized:
        return ChangeScope(
            changed_files=(),
            docs_only=False,
            scripts_changed=False,
            full_escalation=False,
            dart_packages=tuple(sorted(P0_SENTINEL_PACKAGES & avail_set)),
            run_dart_format=False,
            run_flutter=False,
            skip_real_toolchain_tests=True,
            reason="no changed files vs base (running hygiene + P0 sentinels)",
        )

    if all(is_docs_only_path(p) for p in normalized):
        return ChangeScope(
            changed_files=normalized,
            docs_only=True,
            scripts_changed=False,
            full_escalation=False,
            dart_packages=(),
            run_dart_format=False,
            run_flutter=False,
            skip_real_toolchain_tests=True,
            reason=f"docs-only ({len(normalized)} file(s))",
        )

    scripts_changed = any(
        p.startswith(("scripts/", ".github/workflows/", ".githooks/")) or p == ".github/actions-policy.json"
        for p in normalized
    )
    check_scripts_changed = any(p in ("scripts/check.py", "scripts/test_check.py") for p in normalized)

    for p in normalized:
        if p in FULL_ESCALATION_EXACT or p.startswith(FULL_ESCALATION_PREFIXES):
            return ChangeScope(
                changed_files=normalized,
                docs_only=False,
                scripts_changed=scripts_changed,
                full_escalation=True,
                dart_packages=all_pkgs,
                run_dart_format=True,
                run_flutter=True,
                skip_real_toolchain_tests=not check_scripts_changed,
                reason=f"full escalation triggered by {p}",
            )

    selected_pkgs: set[str] = set()
    run_flutter = False
    run_dart_format = False

    for p in normalized:
        if p.endswith(".dart") or p.endswith("pubspec.yaml") or p.endswith("dart_test.yaml"):
            run_dart_format = True
        if p.startswith("packages/"):
            parts = p.split("/")
            if len(parts) >= 2:
                pkg = parts[1]
                if pkg in avail_set:
                    run_dart_format = True
                    for dep_pkg in PACKAGE_REVERSE_DEPS.get(pkg, (pkg,)):
                        if dep_pkg in avail_set:
                            selected_pkgs.add(dep_pkg)
                    if pkg in FLUTTER_DEPENDENT_PACKAGES:
                        run_flutter = True
        elif p.startswith("apps/blink_client/"):
            run_flutter = True
            run_dart_format = True

    return ChangeScope(
        changed_files=normalized,
        docs_only=False,
        scripts_changed=scripts_changed,
        full_escalation=False,
        dart_packages=tuple(sorted(selected_pkgs)),
        run_dart_format=run_dart_format,
        run_flutter=run_flutter,
        skip_real_toolchain_tests=not check_scripts_changed,
        reason=f"changed-scoped ({len(normalized)} file(s))",
    )


@dataclass(frozen=True)
class CommandResult:
    returncode: int
    stdout: str
    stderr: str


@dataclass(frozen=True)
class StepResult:
    name: str
    status: str  # "passed" | "failed" | "not-run"
    duration_seconds: float
    detail: str = ""
    output: str = ""


RunnerFn = Callable[[list[str], Path, dict[str, str]], CommandResult]
ToolFinderFn = Callable[[str], str | None]
DownloaderFn = Callable[[str, Path], None]


def find_tool(
    name: str,
    *,
    platform: str | None = None,
    env: Mapping[str, str] | None = None,
) -> str | None:
    """Locate a CLI executable via PATH, with Windows fallback for Flutter/Dart."""
    effective_env = env if env is not None else os.environ
    found = shutil.which(name, path=effective_env.get("PATH"))
    if found:
        return found

    effective_platform = platform if platform is not None else sys.platform
    if effective_platform == "win32" and name in ("flutter", "dart"):
        local_app_data = effective_env.get("LOCALAPPDATA", "").strip()
        if local_app_data:
            flutter_bin = Path(local_app_data) / "Programs" / "flutter" / "bin"
            for suffix in (".bat", ".exe"):
                candidate = flutter_bin / f"{name}{suffix}"
                if candidate.is_file():
                    return str(candidate)
    return None


GIT_HOOK_ENV_VARS = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_PREFIX",
)


def build_tool_env(
    tool_path: str | None = None,
    base_env: Mapping[str, str] | None = None,
) -> dict[str, str]:
    """Build quiet subprocess environment, ensuring Flutter bin dir is on PATH.

    Strips inherited git hook variables (e.g. GIT_DIR from pre-push) so child
    tools like `flutter --version` inspect their own SDK repo instead of ours.
    """
    env = dict(base_env if base_env is not None else os.environ)
    for var in GIT_HOOK_ENV_VARS:
        env.pop(var, None)
    env["BLINK_QUIET"] = "1"
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    env["FLUTTER_SUPPRESS_ANALYTICS"] = "true"
    if tool_path:
        parent = str(Path(tool_path).resolve().parent)
        current_path = env.get("PATH", "")
        parts = current_path.split(os.pathsep) if current_path else []
        if not any(os.path.normcase(p) == os.path.normcase(parent) for p in parts):
            env["PATH"] = f"{parent}{os.pathsep}{current_path}" if current_path else parent
    return env


def default_runner(cmd: list[str], cwd: Path, env: dict[str, str]) -> CommandResult:
    try:
        proc = subprocess.run(
            cmd,
            cwd=str(cwd),
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            stdin=subprocess.DEVNULL,
            creationflags=subprocess.CREATE_NO_WINDOW if sys.platform == "win32" else 0,
            check=False,
        )
        return CommandResult(proc.returncode, proc.stdout, proc.stderr)
    except OSError as exc:
        return CommandResult(127, "", str(exc))


def parse_flutter_version_output(output: str) -> str | None:
    """Extract Flutter version from JSON (`--version --machine`) or plain text output."""
    stripped = output.strip()
    if stripped.startswith("{"):
        try:
            data = json.loads(stripped)
            if isinstance(data, dict) and isinstance(data.get("frameworkVersion"), str):
                return data["frameworkVersion"].strip()
        except json.JSONDecodeError:
            pass
    match = FLUTTER_VERSION_TEXT_RE.search(output)
    if match:
        return match.group(1).strip()
    return None


def _summarize_failure(res: CommandResult) -> str:
    combined = (res.stderr.strip() or res.stdout.strip()).splitlines()
    if not combined:
        return f"exit code {res.returncode}"
    tail = " | ".join(line.strip() for line in combined[-6:] if line.strip())
    return f"exit code {res.returncode}: {tail[:400]}"


def _format_failure_output(res: CommandResult, max_lines: int = 60) -> str:
    parts = [text.strip() for text in (res.stdout, res.stderr) if text.strip()]
    if not parts:
        return ""
    lines = "\n".join(parts).splitlines()
    if len(lines) > max_lines:
        lines = [f"... ({len(lines) - max_lines} earlier line(s) omitted) ...", *lines[-max_lines:]]
    return "\n".join(lines)


def _has_package_config(root: Path, app_dir: Path) -> bool:
    return (root / ".dart_tool" / "package_config.json").is_file() or (
        app_dir / ".dart_tool" / "package_config.json"
    ).is_file()


def check_docs_step(root: Path, runner: RunnerFn) -> StepResult:
    t0 = time.monotonic()
    script = root / "scripts" / "check_docs.py"
    if not script.is_file():
        return StepResult("docs", "failed", time.monotonic() - t0, "missing scripts/check_docs.py")
    res = runner([sys.executable, "-B", str(script), "--root", str(root)], root, build_tool_env())
    if res.returncode != 0:
        return StepResult("docs", "failed", time.monotonic() - t0, _summarize_failure(res), _format_failure_output(res))
    return StepResult("docs", "passed", time.monotonic() - t0)


def check_git_diff_step(root: Path, runner: RunnerFn, tool_finder: ToolFinderFn) -> StepResult:
    t0 = time.monotonic()
    git = tool_finder("git")
    if not git:
        return StepResult("git-diff", "failed", time.monotonic() - t0, "git executable not found")
    env = build_tool_env(git)
    has_head = runner([git, "rev-parse", "--verify", "HEAD"], root, env)
    cmd = [git, "diff", "--check", "HEAD"] if has_head.returncode == 0 else [git, "diff", "--check"]
    res = runner(cmd, root, env)
    if res.returncode != 0:
        return StepResult("git-diff", "failed", time.monotonic() - t0, _summarize_failure(res), _format_failure_output(res))
    return StepResult("git-diff", "passed", time.monotonic() - t0)


def check_flutter_version_step(root: Path, runner: RunnerFn, tool_finder: ToolFinderFn) -> StepResult:
    t0 = time.monotonic()
    version_file = root / ".flutter-version"
    if not version_file.is_file():
        return StepResult("flutter-version", "failed", time.monotonic() - t0, "missing .flutter-version")
    expected = version_file.read_text(encoding="utf-8").strip()
    if not expected:
        return StepResult("flutter-version", "failed", time.monotonic() - t0, ".flutter-version is empty")

    flutter = tool_finder("flutter")
    if not flutter:
        return StepResult("flutter-version", "failed", time.monotonic() - t0, "flutter executable not found")

    res = runner([flutter, "--suppress-analytics", "--version"], root, build_tool_env(flutter))
    if res.returncode != 0:
        return StepResult("flutter-version", "failed", time.monotonic() - t0, _summarize_failure(res))

    installed = parse_flutter_version_output(res.stdout) or parse_flutter_version_output(res.stderr)
    if not installed:
        return StepResult(
            "flutter-version",
            "failed",
            time.monotonic() - t0,
            f"unable to parse version from flutter --version output: {res.stdout.strip()[:200]}",
        )
    if installed != expected:
        return StepResult(
            "flutter-version",
            "failed",
            time.monotonic() - t0,
            f".flutter-version expects {expected}, but flutter reports {installed}",
        )
    return StepResult("flutter-version", "passed", time.monotonic() - t0, f"Flutter {installed}")


def check_python_tests_step(
    root: Path,
    runner: RunnerFn,
    *,
    skip_live_repo_doc_test: bool = True,
    extra_env: Mapping[str, str] | None = None,
) -> StepResult:
    t0 = time.monotonic()
    scripts_dir = root / "scripts"
    test_files = sorted(scripts_dir.glob("test_*.py")) if scripts_dir.is_dir() else []
    if not test_files:
        return StepResult("python-tests", "failed", time.monotonic() - t0, "no scripts/test_*.py files found")

    env = build_tool_env()
    if skip_live_repo_doc_test:
        env["BLINK_SKIP_LIVE_REPO_DOC_TEST"] = "1"
    if extra_env:
        env.update(extra_env)

    def _run_one(test_file: Path) -> tuple[Path, CommandResult]:
        return test_file, runner([sys.executable, "-B", str(test_file)], root, env)

    if len(test_files) > 1:
        max_workers = min(len(test_files), max(2, min((os.cpu_count() or 4) // 2, 4)))
        with ThreadPoolExecutor(max_workers=max_workers) as pool:
            suite_results = list(pool.map(_run_one, test_files))
    else:
        suite_results = [_run_one(test_files[0])]

    for test_file, res in suite_results:
        if res.returncode != 0:
            return StepResult(
                "python-tests",
                "failed",
                time.monotonic() - t0,
                f"{test_file.name}: {_summarize_failure(res)}",
                _format_failure_output(res),
            )
    names = ", ".join(p.name for p in test_files)
    return StepResult("python-tests", "passed", time.monotonic() - t0, f"{len(test_files)} suite(s): {names}")


def discover_dart_packages(root: Path) -> list[Path]:
    """Return sorted pure-Dart package directories under packages/* containing pubspec.yaml."""
    packages_dir = root / "packages"
    if not packages_dir.is_dir():
        return []
    found: list[Path] = []
    for child in sorted(packages_dir.iterdir()):
        if child.is_dir() and not child.name.startswith(".") and (child / "pubspec.yaml").is_file():
            found.append(child)
    return found


def _strip_dart_comments_preserving_lines(text: str) -> str:
    """Strip // and /* */ comments outside string literals while keeping line numbers intact."""
    out: list[str] = []
    i = 0
    n = len(text)
    in_single = False
    in_double = False
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if in_single:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(nxt)
                i += 2
                continue
            if ch == "'" or ch == "\n":
                in_single = False
            i += 1
            continue
        if in_double:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(nxt)
                i += 2
                continue
            if ch == '"' or ch == "\n":
                in_double = False
            i += 1
            continue
        if ch == "/" and nxt == "/":
            i += 2
            while i < n and text[i] != "\n":
                i += 1
            continue
        if ch == "/" and nxt == "*":
            i += 2
            while i < n:
                if text[i] == "*" and i + 1 < n and text[i + 1] == "/":
                    i += 2
                    break
                if text[i] == "\n":
                    out.append("\n")
                i += 1
            continue
        if ch == "'":
            in_single = True
        elif ch == '"':
            in_double = True
        out.append(ch)
        i += 1
    return "".join(out)


def _check_pubspec_inv02(pkg_dir: Path, root: Path, forbidden: frozenset[str]) -> list[str]:
    violations: list[str] = []
    pubspec = pkg_dir / "pubspec.yaml"
    rel = pubspec.relative_to(root).as_posix()
    section: str | None = None
    dep_indent: int | None = None
    for line_no, raw_line in enumerate(pubspec.read_text(encoding="utf-8").splitlines(), start=1):
        code = raw_line.split("#", 1)[0].rstrip()
        if not code.strip():
            continue
        indent = len(code) - len(code.lstrip(" "))
        stripped = code.strip()
        if indent == 0:
            section = stripped[:-1].strip() if stripped.endswith(":") else None
            dep_indent = None
            continue
        if section not in ("dependencies", "dev_dependencies", "dependency_overrides"):
            continue
        if PUBSPEC_SDK_FLUTTER_RE.match(code):
            violations.append(f"{rel}:{line_no}: INV-02 forbids Flutter SDK dependency in packages/*")
            continue
        if dep_indent is None:
            dep_indent = indent
        if indent == dep_indent:
            m = PUBSPEC_DEP_KEY_RE.match(code)
            if m and m.group(2) in forbidden:
                violations.append(
                    f"{rel}:{line_no}: INV-02 forbids {pkg_dir.name} depending on '{m.group(2)}'"
                )
    return violations


def check_inv02_dependencies_step(root: Path) -> StepResult:
    """Enforce INV-02 downward-only dependency boundaries across packages/*."""
    t0 = time.monotonic()
    packages = discover_dart_packages(root)
    if not packages:
        return StepResult("inv02-deps", "passed", time.monotonic() - t0, "no packages/* found")

    violations: list[str] = []
    for pkg_dir in packages:
        pkg_name = pkg_dir.name
        forbidden = INV02_ALWAYS_FORBIDDEN_IN_PACKAGES | INV02_UPWARD_FORBIDDEN.get(
            pkg_name, frozenset()
        )
        violations.extend(_check_pubspec_inv02(pkg_dir, root, forbidden))

        for dirpath, dirnames, filenames in os.walk(pkg_dir):
            dirnames[:] = sorted(d for d in dirnames if d not in DART_SKIP_DIRS)
            for filename in sorted(filenames):
                if not filename.endswith(".dart"):
                    continue
                dart_file = Path(dirpath) / filename
                rel = dart_file.relative_to(root).as_posix()
                try:
                    raw_text = dart_file.read_text(encoding="utf-8")
                except (OSError, UnicodeDecodeError) as exc:
                    violations.append(f"{rel}: unreadable Dart source: {exc}")
                    continue
                stripped = _strip_dart_comments_preserving_lines(raw_text)
                for line_no, line in enumerate(stripped.splitlines(), start=1):
                    m = DART_DIRECTIVE_PKG_RE.match(line)
                    if not m:
                        continue
                    imported_pkg = m.group(1)
                    if imported_pkg in forbidden:
                        violations.append(
                            f"{rel}:{line_no}: INV-02 forbids {pkg_name} importing package:{imported_pkg}/"
                        )

    if violations:
        return StepResult(
            "inv02-deps",
            "failed",
            time.monotonic() - t0,
            f"{len(violations)} INV-02 dependency violation(s)",
            "\n".join(violations),
        )
    names = ", ".join(p.name for p in packages)
    return StepResult(
        "inv02-deps",
        "passed",
        time.monotonic() - t0,
        f"{len(packages)} package(s): {names}",
    )


def check_dart_format_step(root: Path, runner: RunnerFn, tool_finder: ToolFinderFn) -> StepResult:
    t0 = time.monotonic()
    dart = tool_finder("dart")
    if not dart:
        return StepResult("dart-format", "failed", time.monotonic() - t0, "dart executable not found")
    res = runner(
        [dart, "format", "--output=none", "--set-exit-if-changed", "."],
        root,
        build_tool_env(dart),
    )
    if res.returncode != 0:
        return StepResult("dart-format", "failed", time.monotonic() - t0, _summarize_failure(res), _format_failure_output(res))
    return StepResult("dart-format", "passed", time.monotonic() - t0)


def check_dart_packages_analyze_step(
    root: Path,
    runner: RunnerFn,
    tool_finder: ToolFinderFn,
    *,
    selected_packages: set[str] | None = None,
) -> StepResult:
    t0 = time.monotonic()
    packages = discover_dart_packages(root)
    if selected_packages is not None:
        packages = [p for p in packages if p.name in selected_packages]
    if not packages:
        if selected_packages is not None:
            return StepResult("dart-analyze", "not-run", 0.0, "no packages/* affected by changed files")
        return StepResult("dart-analyze", "passed", time.monotonic() - t0, "no packages/* found")
    dart = tool_finder("dart")
    if not dart:
        return StepResult("dart-analyze", "failed", time.monotonic() - t0, "dart executable not found")

    env = build_tool_env(dart)

    def _analyze_pkg(pkg_dir: Path) -> tuple[Path, CommandResult]:
        return pkg_dir, runner([dart, "analyze", "--fatal-infos"], pkg_dir, env)

    if len(packages) > 1:
        max_workers = min(len(packages), max(2, min((os.cpu_count() or 4) // 2, 4)))
        with ThreadPoolExecutor(max_workers=max_workers) as pool:
            pkg_results = list(pool.map(_analyze_pkg, packages))
    else:
        pkg_results = [_analyze_pkg(packages[0])]

    for pkg_dir, res in pkg_results:
        if res.returncode != 0:
            return StepResult(
                "dart-analyze",
                "failed",
                time.monotonic() - t0,
                f"{pkg_dir.name}: {_summarize_failure(res)}",
                _format_failure_output(res),
            )
    names = ", ".join(p.name for p in packages)
    return StepResult(
        "dart-analyze",
        "passed",
        time.monotonic() - t0,
        f"{len(packages)} package(s): {names}",
    )


def check_dart_packages_test_step(
    root: Path,
    runner: RunnerFn,
    tool_finder: ToolFinderFn,
    *,
    selected_packages: set[str] | None = None,
    sentinel_targets: Mapping[str, tuple[str, ...]] | None = None,
) -> StepResult:
    t0 = time.monotonic()
    all_packages = discover_dart_packages(root)
    if not all_packages:
        return StepResult("dart-test", "passed", time.monotonic() - t0, "no packages/* found")
    dart = tool_finder("dart")
    if not dart:
        return StepResult("dart-test", "failed", time.monotonic() - t0, "dart executable not found")

    env = build_tool_env(dart)
    ran_labels: list[str] = []
    for pkg_dir in all_packages:
        pkg_name = pkg_dir.name
        if selected_packages is None or pkg_name in selected_packages:
            cmd = [dart, "test"]
            label = pkg_name
        elif sentinel_targets and pkg_name in sentinel_targets:
            existing = [rel for rel in sentinel_targets[pkg_name] if (pkg_dir / rel).is_file()]
            if not existing:
                continue
            cmd = [dart, "test", *existing]
            label = f"{pkg_name}(P0:{len(existing)})"
        else:
            continue

        res = runner(cmd, pkg_dir, env)
        if res.returncode != 0:
            return StepResult(
                "dart-test",
                "failed",
                time.monotonic() - t0,
                f"{label}: {_summarize_failure(res)}",
                _format_failure_output(res),
            )
        ran_labels.append(label)

    if not ran_labels:
        return StepResult("dart-test", "not-run", 0.0, "no packages/* selected")
    return StepResult(
        "dart-test",
        "passed",
        time.monotonic() - t0,
        f"{len(ran_labels)} package(s): {', '.join(ran_labels)}",
    )


def check_flutter_analyze_step(root: Path, runner: RunnerFn, tool_finder: ToolFinderFn) -> StepResult:
    t0 = time.monotonic()
    app_dir = root / "apps" / "blink_client"
    if not app_dir.is_dir():
        return StepResult("flutter-analyze", "failed", time.monotonic() - t0, "missing apps/blink_client")
    flutter = tool_finder("flutter")
    if not flutter:
        return StepResult("flutter-analyze", "failed", time.monotonic() - t0, "flutter executable not found")

    cmd = [flutter, "--suppress-analytics", "analyze"]
    if _has_package_config(root, app_dir):
        cmd.append("--no-pub")
    cmd.append("--fatal-infos")
    res = runner(cmd, app_dir, build_tool_env(flutter))
    if res.returncode != 0:
        return StepResult(
            "flutter-analyze",
            "failed",
            time.monotonic() - t0,
            _summarize_failure(res),
            _format_failure_output(res),
        )
    return StepResult("flutter-analyze", "passed", time.monotonic() - t0)


def check_flutter_test_step(root: Path, runner: RunnerFn, tool_finder: ToolFinderFn) -> StepResult:
    t0 = time.monotonic()
    app_dir = root / "apps" / "blink_client"
    if not app_dir.is_dir():
        return StepResult("flutter-test", "failed", time.monotonic() - t0, "missing apps/blink_client")
    flutter = tool_finder("flutter")
    if not flutter:
        return StepResult("flutter-test", "failed", time.monotonic() - t0, "flutter executable not found")

    cmd = [flutter, "--suppress-analytics", "test"]
    if _has_package_config(root, app_dir):
        cmd.append("--no-pub")
    res = runner(cmd, app_dir, build_tool_env(flutter))
    if res.returncode != 0:
        return StepResult(
            "flutter-test",
            "failed",
            time.monotonic() - t0,
            _summarize_failure(res),
            _format_failure_output(res),
        )
    return StepResult("flutter-test", "passed", time.monotonic() - t0)


def _run_python_script_step(name: str, script_rel: str, args: list[str], root: Path, runner: RunnerFn) -> StepResult:
    t0 = time.monotonic()
    script = root / script_rel
    if not script.is_file():
        return StepResult(name, "failed", time.monotonic() - t0, f"missing {script_rel}")
    res = runner([sys.executable, "-B", str(script), *args], root, build_tool_env())
    if res.returncode != 0:
        return StepResult(name, "failed", time.monotonic() - t0, _summarize_failure(res), _format_failure_output(res))
    return StepResult(name, "passed", time.monotonic() - t0)


def run_gate(
    root: Path,
    *,
    mode: str = "full",
    platform: str | None = None,
    runner: RunnerFn | None = None,
    tool_finder: ToolFinderFn | None = None,
    docs_only: bool = False,
    changed: bool = False,
    base_ref: str | None = None,
    skip_real_toolchain_tests: bool | None = None,
) -> tuple[int, list[StepResult]]:
    """Run quick, ci, or full quality gate and return (exit_code, step_results)."""
    root = root.resolve()
    effective_platform = platform if platform is not None else sys.platform
    exec_cmd = runner if runner is not None else default_runner
    locate = tool_finder if tool_finder is not None else (lambda name: find_tool(name, platform=effective_platform))

    scope: ChangeScope | None = None
    if changed and not docs_only and mode in ("quick", "ci"):
        available_pkgs = [p.name for p in discover_dart_packages(root)]
        changed_files = detect_changed_files(root, exec_cmd, locate, base_ref=base_ref, include_worktree=True)
        scope = classify_changed_paths(changed_files, available_packages=available_pkgs)
        if scope.docs_only:
            docs_only = True

    if docs_only:
        with ThreadPoolExecutor(max_workers=2) as pool:
            docs_fut = pool.submit(check_docs_step, root, exec_cmd)
            diff_fut = pool.submit(check_git_diff_step, root, exec_cmd, locate)
            docs_res = docs_fut.result()
            diff_res = diff_fut.result()
        skip_reason = scope.reason if scope is not None else "docs-only fast path"
        results = [
            docs_res,
            diff_res,
            StepResult("flutter-version", "not-run", 0.0, skip_reason),
            StepResult("python-tests", "not-run", 0.0, skip_reason),
            StepResult("inv02-deps", "not-run", 0.0, skip_reason),
            StepResult("dart-format", "not-run", 0.0, skip_reason),
            StepResult("dart-analyze", "not-run", 0.0, skip_reason),
            StepResult("dart-test", "not-run", 0.0, skip_reason),
            StepResult("flutter-analyze", "not-run", 0.0, skip_reason),
            StepResult("flutter-test", "not-run", 0.0, skip_reason),
        ]
        any_failed = any(step.status == "failed" for step in results)
        return (1 if any_failed else 0), results

    # Determine effective real-toolchain test skip setting.
    if skip_real_toolchain_tests is not None:
        effective_skip_real = skip_real_toolchain_tests
    elif scope is not None:
        effective_skip_real = scope.skip_real_toolchain_tests
    else:
        effective_skip_real = os.environ.get("BLINK_SKIP_REAL_TOOLCHAIN_TESTS") == "1"

    py_extra_env = {"BLINK_SKIP_REAL_TOOLCHAIN_TESTS": "1"} if effective_skip_real else None

    selected_analyze_pkgs: set[str] | None = None
    selected_test_pkgs: set[str] | None = None
    sentinel_targets: dict[str, tuple[str, ...]] | None = None
    run_dart_format = True
    run_flutter = True
    skip_note = ""

    if scope is not None and not scope.full_escalation:
        selected_analyze_pkgs = set(scope.dart_packages)
        selected_test_pkgs = set(scope.dart_packages) | set(P0_SENTINEL_PACKAGES)
        sentinel_targets = {"blink_core": P0_CORE_SENTINEL_TESTS}
        run_dart_format = scope.run_dart_format
        run_flutter = scope.run_flutter
        skip_note = scope.reason or "not affected by changed files"

    # Phase 1: independent read-only / non-hook checks run in parallel.
    # Phase 2 (`dart-test` then `flutter-test`) runs strictly serially to avoid
    # build-hook contention on shared `.dart_tool/hooks_runner/` and
    # `apps/blink_client/build/native_assets/windows/sqlite3.dll` (LESSONS.md #77).
    phase1_tasks: dict[str, Callable[[], StepResult]] = {
        "docs": lambda: check_docs_step(root, exec_cmd),
        "git-diff": lambda: check_git_diff_step(root, exec_cmd, locate),
        "flutter-version": lambda: check_flutter_version_step(root, exec_cmd, locate),
        "python-tests": lambda: check_python_tests_step(root, exec_cmd, extra_env=py_extra_env),
        "inv02-deps": lambda: check_inv02_dependencies_step(root),
        "dart-format": (
            (lambda: check_dart_format_step(root, exec_cmd, locate))
            if run_dart_format
            else (lambda: StepResult("dart-format", "not-run", 0.0, skip_note))
        ),
        "dart-analyze": lambda: check_dart_packages_analyze_step(
            root, exec_cmd, locate, selected_packages=selected_analyze_pkgs
        ),
        "flutter-analyze": (
            (lambda: check_flutter_analyze_step(root, exec_cmd, locate))
            if run_flutter
            else (lambda: StepResult("flutter-analyze", "not-run", 0.0, skip_note))
        ),
    }
    phase1_results: dict[str, StepResult] = {}
    phase1_workers = min(len(phase1_tasks), max(2, min(os.cpu_count() or 4, 6)))
    with ThreadPoolExecutor(max_workers=phase1_workers) as pool:
        futures = {name: pool.submit(fn) for name, fn in phase1_tasks.items()}
        for name, fut in futures.items():
            phase1_results[name] = fut.result()

    dart_test_res = check_dart_packages_test_step(
        root,
        exec_cmd,
        locate,
        selected_packages=selected_test_pkgs,
        sentinel_targets=sentinel_targets,
    )
    flutter_test_res = (
        check_flutter_test_step(root, exec_cmd, locate)
        if run_flutter
        else StepResult("flutter-test", "not-run", 0.0, skip_note)
    )

    results = [
        phase1_results["docs"],
        phase1_results["git-diff"],
        phase1_results["flutter-version"],
        phase1_results["python-tests"],
        phase1_results["inv02-deps"],
        phase1_results["dart-format"],
        phase1_results["dart-analyze"],
        dart_test_res,
        phase1_results["flutter-analyze"],
        flutter_test_res,
    ]

    if mode == "full":
        results.append(
            _run_python_script_step(
                "deps-audit",
                "scripts/deps.py",
                ["--audit", "--root", str(root)],
                root,
                exec_cmd,
            )
        )
        win_steps = (
            ("package-dev", ["--channel", "blink-dev"]),
            ("package-release", ["--channel", "blink", "--version", "0.1.0"]),
            ("package-rehearsal", ["--rehearsal"]),
        )
        if effective_platform != "win32":
            for step_name, _ in win_steps:
                results.append(
                    StepResult(
                        step_name,
                        "not-run",
                        0.0,
                        f"Windows-only packaging/rehearsal step skipped on {effective_platform}",
                    )
                )
        else:
            earlier_failed = any(step.status == "failed" for step in results)
            for step_name, pkg_args in win_steps:
                if earlier_failed:
                    results.append(
                        StepResult(step_name, "not-run", 0.0, "skipped after earlier gate failure")
                    )
                    continue
                step_res = _run_python_script_step(
                    step_name, "scripts/package.py", pkg_args, root, exec_cmd
                )
                results.append(step_res)
                if step_res.status == "failed":
                    earlier_failed = True

    any_failed = any(step.status == "failed" for step in results)
    return (1 if any_failed else 0), results


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while True:
            chunk = handle.read(DOWNLOAD_CHUNK_BYTES)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest().lower()


def verify_archive_sha256(archive_path: Path, expected_sha256: str) -> tuple[bool, str]:
    actual = sha256_file(archive_path)
    return actual == expected_sha256.strip().lower(), actual


def load_flutter_archive_spec(root: Path, platform_key: str) -> tuple[str, str, str]:
    """Read and validate pinned Flutter archive URL and SHA-256 for linux or windows."""
    if platform_key not in ("linux", "windows"):
        raise ValueError(f"unsupported Flutter archive platform: {platform_key!r}")
    label = "Linux" if platform_key == "linux" else "Windows"

    version_file = root / ".flutter-version"
    checksums_file = root / "scripts" / "flutter-checksums.json"
    if not version_file.is_file():
        raise ValueError("missing .flutter-version")
    if not checksums_file.is_file():
        raise ValueError("missing scripts/flutter-checksums.json")

    pinned_version = version_file.read_text(encoding="utf-8").strip()
    if not pinned_version:
        raise ValueError(".flutter-version is empty")

    data = json.loads(checksums_file.read_text(encoding="utf-8"))
    checksum_version = str(data.get("version", "")).strip()
    if checksum_version != pinned_version:
        raise ValueError(
            f"flutter-checksums.json version ({checksum_version!r}) != .flutter-version ({pinned_version!r})"
        )

    base_url = str(data.get("baseUrl", "")).strip().rstrip("/")
    if base_url != OFFICIAL_FLUTTER_BASE_URL:
        raise ValueError(
            f"flutter-checksums.json baseUrl ({base_url!r}) must equal {OFFICIAL_FLUTTER_BASE_URL!r}"
        )

    entry = data.get("archives", {}).get(platform_key)
    if not isinstance(entry, dict):
        raise ValueError(f"flutter-checksums.json missing archives.{platform_key} entry")

    archive_rel = str(entry.get("archive", "")).strip().lstrip("/")
    expected_sha = str(entry.get("sha256", "")).strip().lower()
    if (
        not archive_rel
        or "\\" in archive_rel
        or any(part in ("..", "") or ":" in part for part in PurePosixPath(archive_rel).parts)
    ):
        raise ValueError(f"invalid {label} Flutter archive path: {archive_rel!r}")
    if not SHA64_RE.fullmatch(expected_sha):
        raise ValueError(f"invalid {label} Flutter SHA-256 digest: {expected_sha!r}")

    download_url = f"{base_url}/{archive_rel}"
    return pinned_version, download_url, expected_sha


def load_linux_flutter_spec(root: Path) -> tuple[str, str, str]:
    """Read and validate pinned Linux Flutter archive URL and SHA-256 from repo metadata."""
    return load_flutter_archive_spec(root, "linux")


def load_windows_flutter_spec(root: Path) -> tuple[str, str, str]:
    """Read and validate pinned Windows Flutter archive URL and SHA-256 from repo metadata."""
    return load_flutter_archive_spec(root, "windows")


def default_download_file(url: str, dest_path: Path) -> None:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    max_attempts = 3
    for attempt in range(1, max_attempts + 1):
        try:
            with urllib.request.urlopen(req, timeout=300) as resp, dest_path.open("wb") as out:
                while True:
                    chunk = resp.read(DOWNLOAD_CHUNK_BYTES)
                    if not chunk:
                        break
                    out.write(chunk)
            return
        except (urllib.error.URLError, TimeoutError, OSError):
            if attempt >= max_attempts:
                raise
            time.sleep(1.0 * attempt)


def _extract_tar_xz(archive_path: Path, dest_dir: Path) -> None:
    if sys.platform != "win32" and shutil.which("tar"):
        proc = subprocess.run(
            ["tar", "-xJf", str(archive_path), "-C", str(dest_dir)],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            stdin=subprocess.DEVNULL,
            check=False,
        )
        if proc.returncode != 0:
            raise RuntimeError(f"tar extraction failed: {proc.stderr.strip() or proc.stdout.strip()}")
        return
    with tarfile.open(archive_path, mode="r:xz") as tf:
        tf.extractall(dest_dir, filter="tar")


def _validate_zip_member(info: zipfile.ZipInfo, dest_root: Path) -> tuple[Path | None, bool]:
    """Validate a zip entry against path traversal, drive/absolute paths, and symlinks."""
    raw_name = info.filename
    if "\x00" in raw_name:
        raise ValueError(f"unsafe NUL byte in zip archive entry: {raw_name!r}")

    unix_mode = info.external_attr >> 16
    if stat.S_ISLNK(unix_mode):
        raise ValueError(f"symlink entry is not allowed in zip archive: {raw_name!r}")

    if raw_name.startswith(("/", "\\")):
        raise ValueError(f"unsafe absolute path in zip archive: {raw_name!r}")

    win_path = PureWindowsPath(raw_name)
    if win_path.is_absolute() or win_path.drive:
        raise ValueError(f"unsafe Windows drive/absolute path in zip archive: {raw_name!r}")

    norm_name = raw_name.replace("\\", "/")
    posix_path = PurePosixPath(norm_name)
    if posix_path.is_absolute():
        raise ValueError(f"unsafe absolute path in zip archive: {raw_name!r}")

    parts = [part for part in posix_path.parts if part not in ("", ".")]
    if any(part == ".." or ":" in part for part in parts):
        raise ValueError(f"unsafe path traversal in zip archive: {raw_name!r}")

    is_dir = info.is_dir() or raw_name.endswith("\\")
    if not parts:
        return None, True

    target = dest_root.joinpath(*parts).resolve()
    if target == dest_root or not target.is_relative_to(dest_root):
        raise ValueError(f"zip archive entry escapes destination directory: {raw_name!r}")
    return target, is_dir


def _extract_zip_safe(
    archive_path: Path,
    dest_dir: Path,
    *,
    clean_subdir: Path | None = None,
) -> None:
    """Validate all entries in a zip archive for zip-slip before extracting into dest_dir."""
    dest_root = dest_dir.resolve()
    with zipfile.ZipFile(archive_path, mode="r") as zf:
        validated: list[tuple[zipfile.ZipInfo, Path | None, bool]] = []
        for info in zf.infolist():
            target, is_dir = _validate_zip_member(info, dest_root)
            validated.append((info, target, is_dir))

        if clean_subdir is not None and clean_subdir.exists():
            shutil.rmtree(clean_subdir)

        for info, target, is_dir in validated:
            if target is None:
                continue
            if is_dir:
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            with zf.open(info, mode="r") as src, target.open("wb") as dst:
                shutil.copyfileobj(src, dst, DOWNLOAD_CHUNK_BYTES)


def install_linux_flutter(
    root: Path,
    dest_dir: Path,
    *,
    downloader: DownloaderFn | None = None,
    extract: bool = True,
) -> int:
    """Download pinned Linux Flutter archive, verify SHA-256 strictly, and extract."""
    root = root.resolve()
    dest_dir = dest_dir.resolve()
    try:
        pinned_version, download_url, expected_sha = load_linux_flutter_spec(root)
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        print(f"FAIL: invalid Flutter checksum metadata: {exc}", file=sys.stderr)
        return 1

    dest_dir.mkdir(parents=True, exist_ok=True)
    tmp_archive = dest_dir / f".flutter-linux-{pinned_version}.tar.xz.part"
    fetch = downloader if downloader is not None else default_download_file

    try:
        fetch(download_url, tmp_archive)
        ok, actual_sha = verify_archive_sha256(tmp_archive, expected_sha)
        if not ok:
            print(
                f"FAIL: Linux Flutter archive SHA-256 mismatch for {pinned_version}: "
                f"expected {expected_sha}, got {actual_sha}",
                file=sys.stderr,
            )
            return 1

        if extract:
            flutter_dir = dest_dir / "flutter"
            if flutter_dir.exists():
                shutil.rmtree(flutter_dir)
            _extract_tar_xz(tmp_archive, dest_dir)
            flutter_bin = flutter_dir / "bin" / "flutter"
            if not flutter_bin.is_file():
                print(
                    "FAIL: extracted Linux Flutter archive did not contain flutter/bin/flutter",
                    file=sys.stderr,
                )
                return 1
    except (urllib.error.URLError, OSError, RuntimeError, tarfile.TarError) as exc:
        print(f"FAIL: Linux Flutter installation error: {exc}", file=sys.stderr)
        return 1
    finally:
        if tmp_archive.exists():
            try:
                tmp_archive.unlink()
            except OSError:
                pass

    print(f"PASS: verified Linux Flutter {pinned_version} archive (SHA-256 {expected_sha})")
    return 0


def install_windows_flutter(
    root: Path,
    dest_dir: Path,
    *,
    downloader: DownloaderFn | None = None,
    extract: bool = True,
) -> int:
    """Download pinned Windows Flutter zip, verify SHA-256 strictly, and extract safely."""
    root = root.resolve()
    dest_dir = dest_dir.resolve()
    try:
        pinned_version, download_url, expected_sha = load_windows_flutter_spec(root)
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        print(f"FAIL: invalid Flutter checksum metadata: {exc}", file=sys.stderr)
        return 1

    dest_dir.mkdir(parents=True, exist_ok=True)
    tmp_archive = dest_dir / f".flutter-windows-{pinned_version}.zip.part"
    fetch = downloader if downloader is not None else default_download_file

    try:
        fetch(download_url, tmp_archive)
        ok, actual_sha = verify_archive_sha256(tmp_archive, expected_sha)
        if not ok:
            print(
                f"FAIL: Windows Flutter archive SHA-256 mismatch for {pinned_version}: "
                f"expected {expected_sha}, got {actual_sha}",
                file=sys.stderr,
            )
            return 1

        if extract:
            flutter_dir = dest_dir / "flutter"
            _extract_zip_safe(tmp_archive, dest_dir, clean_subdir=flutter_dir)
            flutter_bat = flutter_dir / "bin" / "flutter.bat"
            if not flutter_bat.is_file():
                print(
                    "FAIL: extracted Windows Flutter archive did not contain flutter/bin/flutter.bat",
                    file=sys.stderr,
                )
                return 1
    except (urllib.error.URLError, OSError, RuntimeError, ValueError, zipfile.BadZipFile) as exc:
        print(f"FAIL: Windows Flutter installation error: {exc}", file=sys.stderr)
        return 1
    finally:
        if tmp_archive.exists():
            try:
                tmp_archive.unlink()
            except OSError:
                pass

    print(f"PASS: verified Windows Flutter {pinned_version} archive (SHA-256 {expected_sha})")
    return 0


def _write_github_outputs(outputs: Mapping[str, str], output_path: Path | None) -> None:
    if output_path is None:
        return
    with output_path.open("a", encoding="utf-8", newline="\n") as handle:
        for key, value in outputs.items():
            handle.write(f"{key}={value}\n")


def detect_ci_scope(
    root: Path,
    *,
    event_name: str,
    base_sha: str | None,
    runner: RunnerFn | None = None,
    tool_finder: ToolFinderFn | None = None,
) -> tuple[bool, bool, str]:
    """Return (docs_only, scripts_changed, reason) for GitHub Actions CI.

    Fails open to (False, True) on workflow_dispatch, missing base SHA, or any
    git error so code/toolchain checks are never silently skipped.
    """
    if event_name != "pull_request":
        return False, True, f"event {event_name!r} is not pull_request (fail-open full CI)"
    cleaned_base = (base_sha or "").strip()
    if not cleaned_base:
        return False, True, "missing pull_request base SHA (fail-open full CI)"

    exec_cmd = runner if runner is not None else default_runner
    locate = tool_finder if tool_finder is not None else find_tool
    changed = detect_changed_files(root.resolve(), exec_cmd, locate, base_ref=cleaned_base, include_worktree=False)
    if not changed:
        return False, True, "git diff returned empty/unavailable file list (fail-open full CI)"

    docs_only = all(is_docs_only_path(p) for p in changed)
    scripts_changed = any(
        p.startswith(("scripts/", ".github/workflows/", ".githooks/")) or p == ".github/actions-policy.json"
        for p in changed
    )
    if docs_only:
        return True, False, f"docs-only PR ({len(changed)} file(s))"
    return False, scripts_changed, f"code/config PR ({len(changed)} file(s), scripts_changed={scripts_changed})"


def _default_github_json_fetch(url: str, token: str | None) -> dict[str, object]:
    headers = {
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": USER_AGENT,
    }
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=30) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    if not isinstance(data, dict):
        raise ValueError("GitHub API response was not a JSON object")
    return data


def decide_release_heavy_run(
    *,
    event_name: str,
    repo: str,
    head_sha: str,
    run_id: str,
    token: str | None,
    fetcher: Callable[[str, str | None], dict[str, object]] | None = None,
) -> tuple[bool, str]:
    """Decide whether weekly Release Build Check must run heavy Linux/Windows build+tests.

    - `workflow_dispatch`: ALWAYS returns True (never skips manual runs).
    - `schedule`: compares `head_sha` against the latest successful `release.yml`
      run on `main` (excluding `run_id`). If unchanged, returns False (idle week:
      fast Linux `deps.py --audit` still runs). Any API/data error fails open to True.
    """
    if event_name == "workflow_dispatch":
        return True, "manual workflow_dispatch always runs full check & Windows build"
    cleaned_repo = repo.strip()
    cleaned_sha = head_sha.strip()
    if not cleaned_repo or not cleaned_sha:
        return True, "missing repository or head SHA; failing open to full run"

    url = (
        f"https://api.github.com/repos/{cleaned_repo}/actions/workflows/"
        "release.yml/runs?branch=main&status=success&per_page=10"
    )
    fetch = fetcher if fetcher is not None else _default_github_json_fetch
    try:
        payload = fetch(url, token)
        runs = payload.get("workflow_runs")
        if not isinstance(runs, list):
            return True, "unexpected GitHub API payload (missing workflow_runs); failing open to full run"
        prior = [
            r
            for r in runs
            if isinstance(r, dict)
            and r.get("conclusion") == "success"
            and str(r.get("id", "")) != str(run_id).strip()
        ]
        if not prior:
            return True, "no prior successful release.yml run on main; running full check & build"
        last_run = prior[0]
        last_sha = str(last_run.get("head_sha", "")).strip()
        last_id = last_run.get("id")
        if last_sha and last_sha == cleaned_sha:
            return (
                False,
                f"main HEAD {cleaned_sha[:12]} matches last successful release.yml run {last_id}; "
                "skipping heavy check & Windows build (deps audit still runs)",
            )
        return (
            True,
            f"main HEAD {cleaned_sha[:12]} changed since last successful run {last_id} ({last_sha[:12]}); "
            "running full check & Windows build",
        )
    except (urllib.error.URLError, OSError, TimeoutError, json.JSONDecodeError, ValueError, TypeError) as exc:
        return True, f"GitHub API query failed ({exc}); failing open to full run"


def print_gate_summary(mode: str, results: list[StepResult]) -> None:
    print(f"BLINK quality gate ({mode}):")
    for step in results:
        suffix = f" - {step.detail}" if step.detail else ""
        print(f"  [{step.status.upper():7s}] {step.name:18s} ({step.duration_seconds:.2f}s){suffix}")
    failed = [s for s in results if s.status == "failed"]
    not_run = [s for s in results if s.status == "not-run"]
    if failed:
        for step in failed:
            if step.output:
                print(f"--- {step.name} output ---\n{step.output}", file=sys.stderr)
        print(
            f"FAIL: {len(failed)} step(s) failed ({', '.join(s.name for s in failed)}).",
            file=sys.stderr,
        )
    else:
        note = f" ({len(not_run)} not-run)" if not_run else ""
        print(f"PASS: quality gate ({mode}) passed{note}.")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode_group = parser.add_mutually_exclusive_group()
    mode_group.add_argument(
        "--quick",
        action="store_true",
        help=(
            "Run quick gate (docs, git diff, flutter version, Python tests, "
            "INV-02 deps, format, packages/* dart analyze & test, flutter analyze & test)."
        ),
    )
    mode_group.add_argument(
        "--ci",
        action="store_true",
        help="Run Linux CI gate subset.",
    )
    mode_group.add_argument(
        "--ci-scope",
        action="store_true",
        help="Detect PR docs-only / script-change scope and write outputs to GITHUB_OUTPUT.",
    )
    mode_group.add_argument(
        "--release-gate",
        action="store_true",
        help="Decide whether weekly Release Build Check needs heavy Linux/Windows build & test.",
    )
    mode_group.add_argument(
        "--install-linux-flutter",
        type=Path,
        default=None,
        metavar="DEST_DIR",
        help="Download and SHA-256 verify the pinned official Linux Flutter archive into DEST_DIR.",
    )
    mode_group.add_argument(
        "--install-windows-flutter",
        type=Path,
        default=None,
        metavar="DEST_DIR",
        help="Download and SHA-256 verify the pinned official Windows Flutter zip into DEST_DIR.",
    )
    parser.add_argument(
        "--changed",
        action="store_true",
        help=(
            "Scope --quick / --ci checks to changed files + reverse-dependent packages "
            "(always keeping check_docs.py, git-diff, and P0 security/privacy sentinels mandatory)."
        ),
    )
    parser.add_argument(
        "--docs-only",
        action="store_true",
        help="Run docs & git-diff checks only and mark code/toolchain steps as not-run.",
    )
    parser.add_argument(
        "--base",
        type=str,
        default=None,
        metavar="REF",
        help="Optional git base ref/SHA for --changed or --ci-scope.",
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parents[1],
        help="Repository root directory.",
    )
    args = parser.parse_args(argv)

    if args.install_linux_flutter is not None:
        return install_linux_flutter(args.root, args.install_linux_flutter)
    if args.install_windows_flutter is not None:
        return install_windows_flutter(args.root, args.install_windows_flutter)
    if args.ci_scope:
        event_name = os.environ.get("GITHUB_EVENT_NAME", "")
        base_sha = args.base if args.base is not None else os.environ.get("GITHUB_BASE_SHA", "")
        docs_only, scripts_changed, reason = detect_ci_scope(
            args.root, event_name=event_name, base_sha=base_sha
        )
        gh_out = os.environ.get("GITHUB_OUTPUT", "").strip()
        _write_github_outputs(
            {
                "docs_only": "true" if docs_only else "false",
                "scripts_changed": "true" if scripts_changed else "false",
            },
            Path(gh_out) if gh_out else None,
        )
        print(f"ci-scope: docs_only={docs_only} scripts_changed={scripts_changed} ({reason})")
        return 0
    if args.release_gate:
        run_heavy, reason = decide_release_heavy_run(
            event_name=os.environ.get("GITHUB_EVENT_NAME", ""),
            repo=os.environ.get("GITHUB_REPOSITORY", ""),
            head_sha=os.environ.get("GITHUB_SHA", ""),
            run_id=os.environ.get("GITHUB_RUN_ID", ""),
            token=os.environ.get("GITHUB_TOKEN", ""),
        )
        gh_out = os.environ.get("GITHUB_OUTPUT", "").strip()
        _write_github_outputs({"run_heavy": "true" if run_heavy else "false"}, Path(gh_out) if gh_out else None)
        print(f"release-gate: run_heavy={run_heavy} ({reason})")
        return 0

    mode = "quick" if args.quick else ("ci" if args.ci else "full")
    exit_code, results = run_gate(
        args.root,
        mode=mode,
        docs_only=args.docs_only,
        changed=args.changed,
        base_ref=args.base,
    )
    label = f"{mode}+docs-only" if args.docs_only else (f"{mode}+changed" if args.changed else mode)
    print_gate_summary(label, results)
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
