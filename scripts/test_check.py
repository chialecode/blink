"""Regression and negative-case tests for scripts/check.py (zero third-party dependencies).

Covers M2-K09 isolated negative cases:
- Dart formatting error -> non-zero
- Flutter analyzer warning/info -> non-zero
- Failing Flutter test -> non-zero
- .flutter-version mismatch -> non-zero
- Linux Flutter archive SHA-256 mismatch -> non-zero

Run from any directory:
    python -B scripts/test_check.py
"""

from __future__ import annotations

import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest import mock
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.dont_write_bytecode = True

import check  # noqa: E402


def _make_fake_flutter_tar_xz(archive_path: Path, body: bytes = b"#!/bin/sh\necho flutter\n") -> str:
    with tarfile.open(archive_path, mode="w:xz") as tf:
        info = tarfile.TarInfo(name="flutter/bin/flutter")
        info.size = len(body)
        info.mode = 0o755
        tf.addfile(info, io.BytesIO(body))
    return hashlib.sha256(archive_path.read_bytes()).hexdigest()


def _make_fake_flutter_zip(
    archive_path: Path,
    entries: dict[str, bytes] | None = None,
    *,
    symlink_entries: dict[str, str] | None = None,
) -> str:
    payload = entries if entries is not None else {"flutter/bin/flutter.bat": b"@echo off\r\necho flutter\r\n"}
    with zipfile.ZipFile(archive_path, mode="w", compression=zipfile.ZIP_DEFLATED) as zf:
        for name, data in payload.items():
            zf.writestr(name, data)
        for link_name, link_target in (symlink_entries or {}).items():
            info = zipfile.ZipInfo(link_name)
            info.external_attr = (stat.S_IFLNK | 0o777) << 16
            zf.writestr(info, link_target.encode("utf-8"))
    return hashlib.sha256(archive_path.read_bytes()).hexdigest()


class ToolAndParserUnitTests(unittest.TestCase):
    def test_parse_flutter_version_output_text_and_json(self) -> None:
        self.assertEqual(
            check.parse_flutter_version_output("Flutter 3.50.0 \u2022 channel stable\nTools \u2022 Dart 3.14.0\n"),
            "3.50.0",
        )
        self.assertEqual(
            check.parse_flutter_version_output('{"frameworkVersion": "3.50.0", "channel": "stable"}'),
            "3.50.0",
        )
        self.assertIsNone(check.parse_flutter_version_output("unrelated output"))

    def test_find_tool_windows_localappdata_fallback(self) -> None:
        with tempfile.TemporaryDirectory(prefix="blink-tool-fallback-") as tmp:
            base = Path(tmp)
            fl_bin = base / "Programs" / "flutter" / "bin"
            fl_bin.mkdir(parents=True)
            fl_bat = fl_bin / "flutter.bat"
            dt_bat = fl_bin / "dart.bat"
            fl_bat.write_text("@echo off\n", encoding="utf-8")
            dt_bat.write_text("@echo off\n", encoding="utf-8")

            env = {"PATH": "", "LOCALAPPDATA": str(base)}
            self.assertEqual(check.find_tool("flutter", platform="win32", env=env), str(fl_bat))
            self.assertEqual(check.find_tool("dart", platform="win32", env=env), str(dt_bat))
            self.assertIsNone(check.find_tool("flutter", platform="linux", env=env))

    def test_build_tool_env_strips_git_hook_variables(self) -> None:
        env = check.build_tool_env(
            base_env={
                "PATH": "/usr/bin",
                "GIT_DIR": "/some/repo/.git",
                "GIT_WORK_TREE": "/some/repo",
                "GIT_INDEX_FILE": "/some/repo/.git/index",
                "KEEP_ME": "yes",
            }
        )
        self.assertNotIn("GIT_DIR", env)
        self.assertNotIn("GIT_WORK_TREE", env)
        self.assertNotIn("GIT_INDEX_FILE", env)
        self.assertEqual(env["KEEP_ME"], "yes")
        self.assertEqual(env["BLINK_QUIET"], "1")


class LinuxFlutterArchiveTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="blink-linux-archive-")
        self.base = Path(self._tmp.name)
        self.root = self.base / "repo"
        self.dest = self.base / "runner-temp"
        self.root.mkdir()
        (self.root / "scripts").mkdir()
        (self.root / ".flutter-version").write_text("3.50.0\n", encoding="utf-8", newline="\n")
        self.archive_src = self.base / "flutter_linux_3.50.0-stable.tar.xz"
        self.valid_sha = _make_fake_flutter_tar_xz(self.archive_src)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _write_checksums(self, *, version: str = "3.50.0", linux_sha: str | None = None) -> None:
        payload = {
            "schemaVersion": 1,
            "baseUrl": check.OFFICIAL_FLUTTER_BASE_URL,
            "channel": "stable",
            "version": version,
            "archives": {
                "windows": {
                    "arch": "x64",
                    "archive": "stable/windows/flutter_windows_3.50.0-stable.zip",
                    "sha256": "a" * 64,
                },
                "linux": {
                    "arch": "x64",
                    "archive": "stable/linux/flutter_linux_3.50.0-stable.tar.xz",
                    "sha256": linux_sha if linux_sha is not None else self.valid_sha,
                },
            },
        }
        (self.root / "scripts" / "flutter-checksums.json").write_text(
            json.dumps(payload, indent=2) + "\n", encoding="utf-8", newline="\n"
        )

    def test_linux_flutter_archive_sha256_mismatch_fails_without_extracting(self) -> None:
        self._write_checksums(linux_sha="0" * 64)
        downloaded_urls: list[str] = []

        def fake_download(url: str, target: Path) -> None:
            downloaded_urls.append(url)
            shutil.copyfile(self.archive_src, target)

        stderr_buf = io.StringIO()
        with mock.patch("sys.stderr", stderr_buf):
            rc = check.install_linux_flutter(self.root, self.dest, downloader=fake_download)

        self.assertEqual(rc, 1)
        self.assertIn("SHA-256 mismatch", stderr_buf.getvalue())
        self.assertEqual(
            downloaded_urls,
            [f"{check.OFFICIAL_FLUTTER_BASE_URL}/stable/linux/flutter_linux_3.50.0-stable.tar.xz"],
        )
        self.assertFalse((self.dest / "flutter").exists())
        self.assertEqual(list(self.dest.glob("*.part")), [])

    def test_linux_flutter_archive_sha256_match_extracts_cleanly(self) -> None:
        self._write_checksums(linux_sha=self.valid_sha)

        def fake_download(url: str, target: Path) -> None:
            shutil.copyfile(self.archive_src, target)

        stdout_buf = io.StringIO()
        with mock.patch("sys.stdout", stdout_buf):
            rc = check.install_linux_flutter(self.root, self.dest, downloader=fake_download)

        self.assertEqual(rc, 0)
        self.assertTrue((self.dest / "flutter" / "bin" / "flutter").is_file())
        self.assertEqual(list(self.dest.glob("*.part")), [])

    def test_linux_flutter_version_mismatch_in_checksums_rejected(self) -> None:
        self._write_checksums(version="3.50.1", linux_sha=self.valid_sha)
        stderr_buf = io.StringIO()
        with mock.patch("sys.stderr", stderr_buf):
            rc = check.install_linux_flutter(self.root, self.dest, downloader=lambda _u, _t: None)
        self.assertEqual(rc, 1)
        self.assertIn("flutter-checksums.json version", stderr_buf.getvalue())


class WindowsFlutterArchiveTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="blink-windows-archive-")
        self.base = Path(self._tmp.name)
        self.root = self.base / "repo"
        self.dest = self.base / "runner-temp"
        self.root.mkdir()
        (self.root / "scripts").mkdir()
        (self.root / ".flutter-version").write_text("3.50.0\n", encoding="utf-8", newline="\n")
        self.archive_src = self.base / "flutter_windows_3.50.0-stable.zip"
        self.valid_sha = _make_fake_flutter_zip(
            self.archive_src,
            {
                "flutter/bin/": b"",
                "flutter/bin/flutter.bat": b"@echo off\r\necho flutter\r\n",
                "flutter/version": b"3.50.0\n",
            },
        )

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _write_checksums(self, *, version: str = "3.50.0", windows_sha: str | None = None) -> None:
        payload = {
            "schemaVersion": 1,
            "baseUrl": check.OFFICIAL_FLUTTER_BASE_URL,
            "channel": "stable",
            "version": version,
            "archives": {
                "windows": {
                    "arch": "x64",
                    "archive": "stable/windows/flutter_windows_3.50.0-stable.zip",
                    "sha256": windows_sha if windows_sha is not None else self.valid_sha,
                },
                "linux": {
                    "arch": "x64",
                    "archive": "stable/linux/flutter_linux_3.50.0-stable.tar.xz",
                    "sha256": "b" * 64,
                },
            },
        }
        (self.root / "scripts" / "flutter-checksums.json").write_text(
            json.dumps(payload, indent=2) + "\n", encoding="utf-8", newline="\n"
        )

    def test_windows_flutter_archive_sha256_match_extracts_cleanly(self) -> None:
        self._write_checksums(windows_sha=self.valid_sha)
        downloaded_urls: list[str] = []

        def fake_download(url: str, target: Path) -> None:
            downloaded_urls.append(url)
            shutil.copyfile(self.archive_src, target)

        stdout_buf = io.StringIO()
        with mock.patch("sys.stdout", stdout_buf):
            rc = check.install_windows_flutter(self.root, self.dest, downloader=fake_download)

        self.assertEqual(rc, 0)
        self.assertEqual(
            downloaded_urls,
            [f"{check.OFFICIAL_FLUTTER_BASE_URL}/stable/windows/flutter_windows_3.50.0-stable.zip"],
        )
        flutter_bat = self.dest / "flutter" / "bin" / "flutter.bat"
        self.assertTrue(flutter_bat.is_file())
        self.assertIn(b"echo flutter", flutter_bat.read_bytes())
        self.assertEqual(list(self.dest.glob("*.part")), [])

    def test_windows_flutter_archive_sha256_mismatch_fails_without_extracting(self) -> None:
        self._write_checksums(windows_sha="0" * 64)

        def fake_download(url: str, target: Path) -> None:
            shutil.copyfile(self.archive_src, target)

        stderr_buf = io.StringIO()
        with mock.patch("sys.stderr", stderr_buf):
            rc = check.install_windows_flutter(self.root, self.dest, downloader=fake_download)

        self.assertEqual(rc, 1)
        self.assertIn("SHA-256 mismatch", stderr_buf.getvalue())
        self.assertFalse((self.dest / "flutter").exists())
        self.assertEqual(list(self.dest.glob("*.part")), [])

    def test_windows_flutter_archive_zip_slip_rejected(self) -> None:
        bad_cases = [
            ("dotdot-posix", {"../escape.txt": b"pwned", "flutter/bin/flutter.bat": b"@echo off\r\n"}, None),
            (
                "nested-dotdot",
                {"flutter/../../escape.txt": b"pwned", "flutter/bin/flutter.bat": b"@echo off\r\n"},
                None,
            ),
            ("dotdot-backslash", {"..\\escape.txt": b"pwned", "flutter/bin/flutter.bat": b"@echo off\r\n"}, None),
            (
                "drive-letter",
                {"Q:" + "/escape.txt": b"pwned", "flutter/bin/flutter.bat": b"@echo off\r\n"},
                None,
            ),
            ("abs-posix", {"/etc/escape.txt": b"pwned", "flutter/bin/flutter.bat": b"@echo off\r\n"}, None),
            (
                "zip-symlink",
                {"flutter/bin/flutter.bat": b"@echo off\r\n"},
                {"flutter/bin/evil-link": "../outside"},
            ),
        ]
        for label, entries, symlinks in bad_cases:
            with self.subTest(case=label):
                bad_zip = self.base / f"bad-{label}.zip"
                bad_sha = _make_fake_flutter_zip(bad_zip, entries, symlink_entries=symlinks)
                self._write_checksums(windows_sha=bad_sha)
                case_dest = self.base / f"dest-{label}"

                def fake_download(url: str, target: Path, src: Path = bad_zip) -> None:
                    shutil.copyfile(src, target)

                stderr_buf = io.StringIO()
                with mock.patch("sys.stderr", stderr_buf):
                    rc = check.install_windows_flutter(self.root, case_dest, downloader=fake_download)

                self.assertEqual(rc, 1)
                self.assertIn("Windows Flutter installation error", stderr_buf.getvalue())
                self.assertFalse((self.base / "escape.txt").exists())
                self.assertFalse((case_dest / "flutter").exists())
                self.assertEqual(list(case_dest.glob("*.part")), [])

    def test_windows_flutter_archive_missing_flutter_bat_fails(self) -> None:
        incomplete_zip = self.base / "incomplete.zip"
        incomplete_sha = _make_fake_flutter_zip(incomplete_zip, {"flutter/README.md": b"missing bat\n"})
        self._write_checksums(windows_sha=incomplete_sha)

        def fake_download(url: str, target: Path) -> None:
            shutil.copyfile(incomplete_zip, target)

        stderr_buf = io.StringIO()
        with mock.patch("sys.stderr", stderr_buf):
            rc = check.install_windows_flutter(self.root, self.dest, downloader=fake_download)

        self.assertEqual(rc, 1)
        self.assertIn("flutter/bin/flutter.bat", stderr_buf.getvalue())
        self.assertEqual(list(self.dest.glob("*.part")), [])

    def test_windows_flutter_version_mismatch_in_checksums_rejected(self) -> None:
        self._write_checksums(version="3.50.1", windows_sha=self.valid_sha)
        stderr_buf = io.StringIO()
        with mock.patch("sys.stderr", stderr_buf):
            rc = check.install_windows_flutter(self.root, self.dest, downloader=lambda _u, _t: None)
        self.assertEqual(rc, 1)
        self.assertIn("flutter-checksums.json version", stderr_buf.getvalue())

    def test_cli_dispatches_install_windows_flutter(self) -> None:
        with mock.patch.object(check, "install_windows_flutter", return_value=0) as mocked:
            rc = check.main(["--root", str(self.root), "--install-windows-flutter", str(self.dest)])
        self.assertEqual(rc, 0)
        mocked.assert_called_once_with(self.root, self.dest)


class GateOrchestrationTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="blink-gate-orch-")
        self.root = Path(self._tmp.name) / "repo"
        (self.root / "scripts").mkdir(parents=True)
        (self.root / "apps" / "blink_client").mkdir(parents=True)
        (self.root / ".flutter-version").write_text("3.50.0\n", encoding="utf-8", newline="\n")
        for script_name in ("check_docs.py", "deps.py", "package.py", "test_sample.py"):
            (self.root / "scripts" / script_name).write_text("# stub\n", encoding="utf-8", newline="\n")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _make_fake_runner(self, *, fail_contains: str | None = None):
        calls: list[list[str]] = []

        def runner(cmd: list[str], cwd: Path, env: dict[str, str]) -> check.CommandResult:
            calls.append(cmd)
            joined = " ".join(cmd)
            if fail_contains and fail_contains in joined:
                return check.CommandResult(1, "", f"forced failure on {fail_contains}")
            if "--version" in cmd:
                return check.CommandResult(0, "Flutter 3.50.0 \u2022 channel stable\n", "")
            return check.CommandResult(0, "ok\n", "")

        return calls, runner

    def test_quick_and_ci_modes_run_ten_steps(self) -> None:
        pkg_dir = self.root / "packages" / "blink_sanitizer"
        (pkg_dir / "lib").mkdir(parents=True)
        (pkg_dir / "pubspec.yaml").write_text(
            "name: blink_sanitizer\nenvironment:\n  sdk: ^3.14.0\n",
            encoding="utf-8",
            newline="\n",
        )
        (pkg_dir / "lib" / "blink_sanitizer.dart").write_text(
            "int ok() => 1;\n",
            encoding="utf-8",
            newline="\n",
        )

        for mode in ("quick", "ci"):
            with self.subTest(mode=mode):
                calls, runner = self._make_fake_runner()
                rc, results = check.run_gate(
                    self.root,
                    mode=mode,
                    platform="linux",
                    runner=runner,
                    tool_finder=lambda name: f"/mock/bin/{name}",
                )
                self.assertEqual(rc, 0)
                self.assertEqual(
                    [r.name for r in results],
                    [
                        "docs",
                        "git-diff",
                        "flutter-version",
                        "python-tests",
                        "inv02-deps",
                        "dart-format",
                        "dart-analyze",
                        "dart-test",
                        "flutter-analyze",
                        "flutter-test",
                    ],
                )
                self.assertTrue(all(r.status == "passed" for r in results))
                self.assertTrue(any("format" in c and "--set-exit-if-changed" in c for c in calls))
                self.assertTrue(any(c[0].endswith("dart") and "analyze" in c and "--fatal-infos" in c for c in calls))
                self.assertTrue(any(c[0].endswith("dart") and "test" in c for c in calls))
                self.assertTrue(any(c[0].endswith("flutter") and "analyze" in c and "--fatal-infos" in c for c in calls))

    def test_inv02_rejects_flutter_import_in_packages(self) -> None:
        pkg_dir = self.root / "packages" / "blink_sanitizer"
        (pkg_dir / "lib").mkdir(parents=True)
        (pkg_dir / "pubspec.yaml").write_text(
            "name: blink_sanitizer\nenvironment:\n  sdk: ^3.14.0\n",
            encoding="utf-8",
            newline="\n",
        )
        (pkg_dir / "lib" / "bad.dart").write_text(
            "import 'package:flutter/widgets.dart';\n"
            "import 'package:material_ui/material_ui.dart';\n",
            encoding="utf-8",
            newline="\n",
        )
        res = check.check_inv02_dependencies_step(self.root)
        self.assertEqual(res.status, "failed")
        self.assertIn("package:flutter/", res.output)
        self.assertIn("package:material_ui/", res.output)

    def test_inv02_rejects_blink_sanitizer_importing_or_depending_on_blink_core(self) -> None:
        pkg_dir = self.root / "packages" / "blink_sanitizer"
        (pkg_dir / "lib").mkdir(parents=True)
        (pkg_dir / "pubspec.yaml").write_text(
            "name: blink_sanitizer\ndependencies:\n  blink_core: any\n",
            encoding="utf-8",
            newline="\n",
        )
        (pkg_dir / "lib" / "bad.dart").write_text(
            "import 'package:blink_core/blink_core.dart';\n",
            encoding="utf-8",
            newline="\n",
        )
        res = check.check_inv02_dependencies_step(self.root)
        self.assertEqual(res.status, "failed")
        self.assertIn("blink_core", res.output)

    def test_inv02_allows_downward_dependency_and_ignores_comments(self) -> None:
        san_dir = self.root / "packages" / "blink_sanitizer"
        core_dir = self.root / "packages" / "blink_core"
        (san_dir / "lib").mkdir(parents=True)
        (core_dir / "lib").mkdir(parents=True)
        (san_dir / "pubspec.yaml").write_text(
            "name: blink_sanitizer\ndependencies:\n  html: 0.15.7\n",
            encoding="utf-8",
            newline="\n",
        )
        (san_dir / "lib" / "ok.dart").write_text(
            "// Never import 'package:flutter/material.dart';\n"
            "/* export 'package:blink_core/blink_core.dart'; */\n"
            "const int x = 1;\n",
            encoding="utf-8",
            newline="\n",
        )
        (core_dir / "pubspec.yaml").write_text(
            "name: blink_core\ndependencies:\n  blink_sanitizer: any\n",
            encoding="utf-8",
            newline="\n",
        )
        (core_dir / "lib" / "ok.dart").write_text(
            "import 'package:blink_sanitizer/blink_sanitizer.dart';\n",
            encoding="utf-8",
            newline="\n",
        )
        res = check.check_inv02_dependencies_step(self.root)
        self.assertEqual(res.status, "passed")

    def test_full_gate_windows_runs_packaging_without_install(self) -> None:
        calls, runner = self._make_fake_runner()
        rc, results = check.run_gate(
            self.root,
            mode="full",
            platform="win32",
            runner=runner,
            tool_finder=lambda name: f"mock_{name}",
        )
        self.assertEqual(rc, 0)
        names = [r.name for r in results]
        self.assertEqual(
            names[-4:],
            ["deps-audit", "package-dev", "package-release", "package-rehearsal"],
        )
        self.assertTrue(all(r.status == "passed" for r in results))
        pkg_calls = [c for c in calls if any("package.py" in arg for arg in c)]
        self.assertEqual(len(pkg_calls), 3)
        for cmd in pkg_calls:
            self.assertNotIn("--install", cmd)
        self.assertTrue(any("--channel" in c and "blink" in c and "--version" in c for c in pkg_calls))
        self.assertTrue(any("--rehearsal" in c for c in pkg_calls))

    def test_full_gate_non_windows_marks_packaging_not_run(self) -> None:
        calls, runner = self._make_fake_runner()
        rc, results = check.run_gate(
            self.root,
            mode="full",
            platform="linux",
            runner=runner,
            tool_finder=lambda name: f"/mock/bin/{name}",
        )
        self.assertEqual(rc, 0)
        by_name = {r.name: r for r in results}
        self.assertEqual(by_name["deps-audit"].status, "passed")
        for step_name in ("package-dev", "package-release", "package-rehearsal"):
            self.assertEqual(by_name[step_name].status, "not-run")
        self.assertFalse(any(any("package.py" in arg for arg in c) for c in calls))

    def test_full_gate_skips_windows_packaging_when_deps_audit_fails(self) -> None:
        calls, runner = self._make_fake_runner(fail_contains="deps.py")
        rc, results = check.run_gate(
            self.root,
            mode="full",
            platform="win32",
            runner=runner,
            tool_finder=lambda name: f"mock_{name}",
        )
        self.assertEqual(rc, 1)
        by_name = {r.name: r for r in results}
        self.assertEqual(by_name["deps-audit"].status, "failed")
        for step_name in ("package-dev", "package-release", "package-rehearsal"):
            self.assertEqual(by_name[step_name].status, "not-run")
        self.assertFalse(any(any("package.py" in arg for arg in c) for c in calls))


class RealToolchainNegativeTests(unittest.TestCase):
    """Isolated temp-directory M2-K09 negative cases run against real Dart/Flutter tools."""

    @classmethod
    def setUpClass(cls) -> None:
        if os.environ.get("BLINK_SKIP_REAL_TOOLCHAIN_TESTS") == "1":
            raise unittest.SkipTest("skipped via BLINK_SKIP_REAL_TOOLCHAIN_TESTS=1")
        cls.flutter_bin = check.find_tool("flutter")
        cls.dart_bin = check.find_tool("dart")
        if not cls.flutter_bin or not cls.dart_bin:
            raise unittest.SkipTest("Flutter/Dart SDK not available on host")

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="blink-real-k09-")
        self.root = Path(self._tmp.name) / "fixture"
        self.app_dir = self.root / "apps" / "blink_client"
        (self.app_dir / "lib").mkdir(parents=True)
        (self.app_dir / "test").mkdir(parents=True)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _write_minimal_dart_package(self, *, with_flutter_sdk: bool = False) -> None:
        if with_flutter_sdk:
            pubspec = (
                "name: blink_client\n"
                "environment:\n"
                "  sdk: ^3.14.0\n"
                "dependencies:\n"
                "  flutter:\n"
                "    sdk: flutter\n"
                "dev_dependencies:\n"
                "  flutter_test:\n"
                "    sdk: flutter\n"
            )
        else:
            pubspec = "name: blink_client\nenvironment:\n  sdk: ^3.14.0\n"
        (self.app_dir / "pubspec.yaml").write_text(pubspec, encoding="utf-8", newline="\n")
        if with_flutter_sdk:
            env = check.build_tool_env(self.flutter_bin)
            proc = subprocess.run(
                [self.flutter_bin, "--suppress-analytics", "pub", "get", "--offline"],
                cwd=str(self.app_dir),
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                stdin=subprocess.DEVNULL,
                creationflags=subprocess.CREATE_NO_WINDOW if sys.platform == "win32" else 0,
                check=False,
            )
            if proc.returncode != 0:
                self.skipTest(f"offline flutter pub get unavailable: {proc.stderr.strip()[:160]}")
        else:
            pkg_cfg = self.app_dir / ".dart_tool" / "package_config.json"
            pkg_cfg.parent.mkdir(parents=True, exist_ok=True)
            pkg_cfg.write_text(
                json.dumps(
                    {
                        "configVersion": 2,
                        "packages": [
                            {
                                "name": "blink_client",
                                "rootUri": "../",
                                "packageUri": "lib/",
                                "languageVersion": "3.14",
                            }
                        ],
                    },
                    indent=2,
                )
                + "\n",
                encoding="utf-8",
                newline="\n",
            )

    def test_dart_format_error_returns_failed(self) -> None:
        self._write_minimal_dart_package(with_flutter_sdk=False)
        target = self.app_dir / "lib" / "sample.dart"
        target.write_text("int   unformatted = 1;\n", encoding="utf-8", newline="\n")
        res_bad = check.check_dart_format_step(self.root, check.default_runner, check.find_tool)
        self.assertEqual(res_bad.status, "failed")

        target.write_text("int formatted = 1;\n", encoding="utf-8", newline="\n")
        res_ok = check.check_dart_format_step(self.root, check.default_runner, check.find_tool)
        self.assertEqual(res_ok.status, "passed")

    def test_flutter_analyze_warning_or_info_returns_failed(self) -> None:
        self._write_minimal_dart_package(with_flutter_sdk=False)
        target = self.app_dir / "lib" / "sample.dart"
        target.write_text(
            "int compute() {\n  final unused = 1;\n  return 2;\n}\n",
            encoding="utf-8",
            newline="\n",
        )
        res_bad = check.check_flutter_analyze_step(self.root, check.default_runner, check.find_tool)
        self.assertEqual(res_bad.status, "failed")

        target.write_text("int compute() => 2;\n", encoding="utf-8", newline="\n")
        res_ok = check.check_flutter_analyze_step(self.root, check.default_runner, check.find_tool)
        self.assertEqual(res_ok.status, "passed")

    def test_flutter_test_failure_returns_failed(self) -> None:
        self._write_minimal_dart_package(with_flutter_sdk=True)
        test_file = self.app_dir / "test" / "sample_test.dart"
        test_file.write_text(
            "import 'package:flutter_test/flutter_test.dart';\n\n"
            "void main() {\n"
            "  test('fails on mismatch', () {\n"
            "    expect(1, 2);\n"
            "  });\n"
            "}\n",
            encoding="utf-8",
            newline="\n",
        )
        res_bad = check.check_flutter_test_step(self.root, check.default_runner, check.find_tool)
        self.assertEqual(res_bad.status, "failed")

        test_file.write_text(
            "import 'package:flutter_test/flutter_test.dart';\n\n"
            "void main() {\n"
            "  test('passes on match', () {\n"
            "    expect(1, 1);\n"
            "  });\n"
            "}\n",
            encoding="utf-8",
            newline="\n",
        )
        res_ok = check.check_flutter_test_step(self.root, check.default_runner, check.find_tool)
        self.assertEqual(res_ok.status, "passed")

    def test_flutter_version_mismatch_returns_failed(self) -> None:
        (self.root / ".flutter-version").write_text("0.0.0-mismatch\n", encoding="utf-8", newline="\n")
        res = check.check_flutter_version_step(self.root, check.default_runner, check.find_tool)
        self.assertEqual(res.status, "failed")
        self.assertIn("0.0.0-mismatch", res.detail)


class ChangeScopeAndTieringTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="blink-scope-")
        self.root = Path(self._tmp.name) / "repo"
        (self.root / "scripts").mkdir(parents=True)
        (self.root / "apps" / "blink_client").mkdir(parents=True)
        (self.root / ".flutter-version").write_text("3.50.0\n", encoding="utf-8", newline="\n")
        for script_name in ("check_docs.py", "deps.py", "package.py", "test_sample.py"):
            (self.root / "scripts" / script_name).write_text("# stub\n", encoding="utf-8", newline="\n")
        for pkg in ("blink_sanitizer", "blink_core", "blink_cli"):
            pkg_dir = self.root / "packages" / pkg
            (pkg_dir / "lib").mkdir(parents=True)
            (pkg_dir / "pubspec.yaml").write_text(f"name: {pkg}\n", encoding="utf-8", newline="\n")
            (pkg_dir / "lib" / f"{pkg}.dart").write_text("int ok() => 1;\n", encoding="utf-8", newline="\n")
        core_test = self.root / "packages" / "blink_core" / "test"
        (core_test / "files").mkdir(parents=True)
        (core_test / "sync").mkdir(parents=True)
        (core_test / "files" / "file_privacy_isolation_test.dart").write_text("// p0\n", encoding="utf-8", newline="\n")
        (core_test / "files" / "file_vault_open_test.dart").write_text("// p0\n", encoding="utf-8", newline="\n")
        (core_test / "sync" / "file_sync_relay_and_mobile_test.dart").write_text("// p0\n", encoding="utf-8", newline="\n")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_is_docs_only_path_strict_allowlist(self) -> None:
        for allowed in (
            "README.md",
            "AGENTS.md",
            "CHANGELOG.md",
            "docs/dev-rules/workflow.md",
            "docs/design/architecture.md",
            ".github/PULL_REQUEST_TEMPLATE.md",
            ".github/ISSUE_TEMPLATE/bug.yml",
        ):
            with self.subTest(allowed=allowed):
                self.assertTrue(check.is_docs_only_path(allowed))

        for disallowed in (
            "LICENSE",
            "THIRD-PARTY-NOTICES.txt",
            ".flutter-version",
            "pubspec.yaml",
            "pubspec.lock",
            ".githooks/pre-push",
            ".github/workflows/ci.yml",
            ".github/actions-policy.json",
            "scripts/check.py",
            "packages/blink_core/README.md",
            "apps/blink_client/lib/main.dart",
        ):
            with self.subTest(disallowed=disallowed):
                self.assertFalse(check.is_docs_only_path(disallowed))

    def test_classify_changed_paths_reverse_deps_and_escalation(self) -> None:
        avail = ["blink_cli", "blink_core", "blink_sanitizer"]

        docs_scope = check.classify_changed_paths(["docs/ui.md", "README.md"], available_packages=avail)
        self.assertTrue(docs_scope.docs_only)
        self.assertFalse(docs_scope.run_flutter)
        self.assertEqual(docs_scope.dart_packages, ())

        san_scope = check.classify_changed_paths(["packages/blink_sanitizer/lib/a.dart"], available_packages=avail)
        self.assertFalse(san_scope.docs_only)
        self.assertEqual(san_scope.dart_packages, ("blink_cli", "blink_core", "blink_sanitizer"))
        self.assertTrue(san_scope.run_flutter)
        self.assertTrue(san_scope.skip_real_toolchain_tests)

        cli_scope = check.classify_changed_paths(["packages/blink_cli/bin/blink.dart"], available_packages=avail)
        self.assertEqual(cli_scope.dart_packages, ("blink_cli",))
        self.assertFalse(cli_scope.run_flutter)

        client_scope = check.classify_changed_paths(["apps/blink_client/lib/main.dart"], available_packages=avail)
        self.assertEqual(client_scope.dart_packages, ())
        self.assertTrue(client_scope.run_flutter)
        self.assertTrue(client_scope.skip_real_toolchain_tests)

        esc_scope = check.classify_changed_paths(["pubspec.lock"], available_packages=avail)
        self.assertTrue(esc_scope.full_escalation)
        self.assertEqual(esc_scope.dart_packages, ("blink_cli", "blink_core", "blink_sanitizer"))
        self.assertTrue(esc_scope.run_flutter)

        check_py_scope = check.classify_changed_paths(["scripts/check.py"], available_packages=avail)
        self.assertTrue(check_py_scope.full_escalation)
        self.assertFalse(check_py_scope.skip_real_toolchain_tests)

        fail_open = check.classify_changed_paths(None, available_packages=avail)
        self.assertTrue(fail_open.full_escalation)
        self.assertFalse(fail_open.skip_real_toolchain_tests)

    def test_docs_only_gate_runs_docs_and_git_diff_only(self) -> None:
        calls: list[list[str]] = []

        def runner(cmd: list[str], cwd: Path, env: dict[str, str]) -> check.CommandResult:
            calls.append(cmd)
            return check.CommandResult(0, "ok\n", "")

        rc, results = check.run_gate(
            self.root,
            mode="ci",
            docs_only=True,
            platform="linux",
            runner=runner,
            tool_finder=lambda name: f"/mock/bin/{name}",
        )
        self.assertEqual(rc, 0)
        by_name = {r.name: r for r in results}
        self.assertEqual(by_name["docs"].status, "passed")
        self.assertEqual(by_name["git-diff"].status, "passed")
        for skipped in (
            "flutter-version",
            "python-tests",
            "inv02-deps",
            "dart-format",
            "dart-analyze",
            "dart-test",
            "flutter-analyze",
            "flutter-test",
        ):
            self.assertEqual(by_name[skipped].status, "not-run")
        self.assertFalse(any("flutter" in c[0] or "dart" in c[0] for c in calls))

    def test_changed_client_gate_keeps_p0_sentinels_and_skips_unrelated_packages(self) -> None:
        calls: list[tuple[list[str], Path, dict[str, str]]] = []

        def runner(cmd: list[str], cwd: Path, env: dict[str, str]) -> check.CommandResult:
            calls.append((cmd, cwd, dict(env)))
            if "merge-base" in cmd:
                return check.CommandResult(0, "abc1234\n", "")
            if "diff" in cmd and "--name-only" in cmd and "abc1234" in cmd:
                return check.CommandResult(0, "apps/blink_client/lib/main.dart\n", "")
            if "--version" in cmd:
                return check.CommandResult(0, "Flutter 3.50.0 \u2022 channel stable\n", "")
            return check.CommandResult(0, "ok\n", "")

        rc, results = check.run_gate(
            self.root,
            mode="quick",
            changed=True,
            platform="linux",
            runner=runner,
            tool_finder=lambda name: f"/mock/bin/{name}",
        )
        self.assertEqual(rc, 0)
        by_name = {r.name: r for r in results}
        self.assertEqual(by_name["dart-analyze"].status, "not-run")
        self.assertEqual(by_name["dart-test"].status, "passed")
        self.assertIn("blink_sanitizer", by_name["dart-test"].detail)
        self.assertIn("blink_core(P0:3)", by_name["dart-test"].detail)
        self.assertNotIn("blink_cli", by_name["dart-test"].detail)
        self.assertEqual(by_name["flutter-analyze"].status, "passed")
        self.assertEqual(by_name["flutter-test"].status, "passed")

        py_calls = [env for cmd, _cwd, env in calls if any("test_sample.py" in arg for arg in cmd)]
        self.assertEqual(len(py_calls), 1)
        self.assertEqual(py_calls[0].get("BLINK_SKIP_REAL_TOOLCHAIN_TESTS"), "1")

    def test_detect_ci_scope_and_fail_open_behavior(self) -> None:
        docs_only, scripts_changed, _ = check.detect_ci_scope(
            self.root,
            event_name="workflow_dispatch",
            base_sha="abc123",
        )
        self.assertFalse(docs_only)
        self.assertTrue(scripts_changed)

        docs_only, scripts_changed, _ = check.detect_ci_scope(
            self.root,
            event_name="pull_request",
            base_sha="",
        )
        self.assertFalse(docs_only)
        self.assertTrue(scripts_changed)

        def _make_git_runner(output: str, rc: int = 0):
            def runner(cmd: list[str], cwd: Path, env: dict[str, str]) -> check.CommandResult:
                return check.CommandResult(rc, output, "" if rc == 0 else "git err")

            return runner

        docs_only, scripts_changed, _ = check.detect_ci_scope(
            self.root,
            event_name="pull_request",
            base_sha="deadbeef",
            runner=_make_git_runner("docs/ui.md\n.github/PULL_REQUEST_TEMPLATE.md\n"),
            tool_finder=lambda name: f"/mock/{name}",
        )
        self.assertTrue(docs_only)
        self.assertFalse(scripts_changed)

        docs_only, scripts_changed, _ = check.detect_ci_scope(
            self.root,
            event_name="pull_request",
            base_sha="deadbeef",
            runner=_make_git_runner("LICENSE\ndocs/ui.md\n"),
            tool_finder=lambda name: f"/mock/{name}",
        )
        self.assertFalse(docs_only)
        self.assertFalse(scripts_changed)

        docs_only, scripts_changed, _ = check.detect_ci_scope(
            self.root,
            event_name="pull_request",
            base_sha="deadbeef",
            runner=_make_git_runner("scripts/package.py\n"),
            tool_finder=lambda name: f"/mock/{name}",
        )
        self.assertFalse(docs_only)
        self.assertTrue(scripts_changed)

        docs_only, scripts_changed, _ = check.detect_ci_scope(
            self.root,
            event_name="pull_request",
            base_sha="deadbeef",
            runner=_make_git_runner("", rc=128),
            tool_finder=lambda name: f"/mock/{name}",
        )
        self.assertFalse(docs_only)
        self.assertTrue(scripts_changed)

    def test_decide_release_heavy_run_all_cases(self) -> None:
        # 1. workflow_dispatch always runs heavy without API call.
        called = False

        def fail_if_called(url: str, token: str | None) -> dict[str, object]:
            nonlocal called
            called = True
            return {}

        run_heavy, _ = check.decide_release_heavy_run(
            event_name="workflow_dispatch",
            repo="chialecode/blink",
            head_sha="aaa111",
            run_id="99",
            token="tok",
            fetcher=fail_if_called,
        )
        self.assertTrue(run_heavy)
        self.assertFalse(called)

        # 2. schedule with unchanged HEAD skips heavy.
        run_heavy, _ = check.decide_release_heavy_run(
            event_name="schedule",
            repo="chialecode/blink",
            head_sha="aaa111",
            run_id="100",
            token="tok",
            fetcher=lambda _u, _t: {
                "workflow_runs": [
                    {"id": 100, "conclusion": "success", "head_sha": "aaa111"},
                    {"id": 98, "conclusion": "success", "head_sha": "aaa111"},
                ]
            },
        )
        self.assertFalse(run_heavy)

        # 3. schedule with changed HEAD runs heavy.
        run_heavy, _ = check.decide_release_heavy_run(
            event_name="schedule",
            repo="chialecode/blink",
            head_sha="bbb222",
            run_id="101",
            token="tok",
            fetcher=lambda _u, _t: {
                "workflow_runs": [
                    {"id": 98, "conclusion": "success", "head_sha": "aaa111"},
                ]
            },
        )
        self.assertTrue(run_heavy)

        # 4. schedule where only current run ID exists runs heavy.
        run_heavy, _ = check.decide_release_heavy_run(
            event_name="schedule",
            repo="chialecode/blink",
            head_sha="aaa111",
            run_id="100",
            token="tok",
            fetcher=lambda _u, _t: {
                "workflow_runs": [
                    {"id": 100, "conclusion": "success", "head_sha": "aaa111"},
                ]
            },
        )
        self.assertTrue(run_heavy)

        # 5. schedule with empty prior runs runs heavy.
        run_heavy, _ = check.decide_release_heavy_run(
            event_name="schedule",
            repo="chialecode/blink",
            head_sha="aaa111",
            run_id="100",
            token="tok",
            fetcher=lambda _u, _t: {"workflow_runs": []},
        )
        self.assertTrue(run_heavy)

        # 6. schedule with API error fails open to heavy.
        def raise_err(_u: str, _t: str | None) -> dict[str, object]:
            raise OSError("network down")

        run_heavy, _ = check.decide_release_heavy_run(
            event_name="schedule",
            repo="chialecode/blink",
            head_sha="aaa111",
            run_id="100",
            token="tok",
            fetcher=raise_err,
        )
        self.assertTrue(run_heavy)


if __name__ == "__main__":
    unittest.main(verbosity=1)
