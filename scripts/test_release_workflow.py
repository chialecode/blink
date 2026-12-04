"""Offline static contract tests for .github/workflows/release.yml (zero third-party deps).

Run from any directory:
    python -B scripts/test_release_workflow.py
"""

from __future__ import annotations

import fnmatch
import json
from pathlib import Path
import re
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.dont_write_bytecode = True

import deps  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parents[1]
RELEASE_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "release.yml"
ACTIONS_POLICY = REPO_ROOT / ".github" / "actions-policy.json"
FLUTTER_CHECKSUMS = REPO_ROOT / "scripts" / "flutter-checksums.json"
FLUTTER_VERSION = REPO_ROOT / ".flutter-version"


def _strip_comment(line: str) -> str:
    in_single = False
    in_double = False
    for idx, ch in enumerate(line):
        if ch == "'" and not in_double:
            in_single = not in_single
        elif ch == '"' and not in_single:
            in_double = not in_double
        elif ch == "#" and not in_single and not in_double:
            return line[:idx]
    return line


def _unquote(value: str) -> str:
    cleaned = value.strip()
    if len(cleaned) >= 2 and cleaned[0] == cleaned[-1] and cleaned[0] in ("'", '"'):
        return cleaned[1:-1]
    return cleaned


def _extract_top_level_blocks(lines: list[str]) -> dict[str, list[str]]:
    """Split a YAML file into top-level key -> block lines (excluding comments/blanks)."""
    blocks: dict[str, list[str]] = {}
    current_key: str | None = None
    for raw in lines:
        cleaned = _strip_comment(raw).rstrip()
        if not cleaned.strip():
            continue
        indent = len(cleaned) - len(cleaned.lstrip(" "))
        if indent == 0 and ":" in cleaned:
            key, _, rest = cleaned.partition(":")
            current_key = key.strip()
            blocks[current_key] = [rest.strip()]
        elif current_key is not None:
            blocks[current_key].append(cleaned)
    return blocks


def _extract_jobs(jobs_block: list[str]) -> dict[str, list[str]]:
    """Parse 2-space-indented job definitions under top-level `jobs:`."""
    jobs: dict[str, list[str]] = {}
    current_job: str | None = None
    for line in jobs_block[1:]:
        indent = len(line) - len(line.lstrip(" "))
        stripped = line.strip()
        if indent == 2 and stripped.endswith(":"):
            current_job = stripped[:-1].strip()
            jobs[current_job] = []
        elif current_job is not None:
            jobs[current_job].append(line)
    return jobs


def _parse_job_fields_and_steps(job_lines: list[str]) -> tuple[dict[str, object], list[dict[str, object]]]:
    """Extract key scalar/mapping fields and step dicts from a 4-space-indented job block."""
    fields: dict[str, object] = {}
    steps: list[dict[str, object]] = []
    idx = 0
    n = len(job_lines)

    while idx < n:
        line = job_lines[idx]
        indent = len(line) - len(line.lstrip(" "))
        stripped = line.strip()
        if indent == 4 and ":" in stripped:
            key, _, rest = stripped.partition(":")
            key = key.strip()
            val = rest.strip()
            if key in ("permissions", "env"):
                submap: dict[str, str] = {}
                if val == "{}":
                    fields[key] = submap
                    idx += 1
                    continue
                idx += 1
                while idx < n:
                    sub = job_lines[idx]
                    sub_indent = len(sub) - len(sub.lstrip(" "))
                    if sub_indent <= 4:
                        break
                    sk, _, sv = sub.strip().partition(":")
                    submap[sk.strip()] = _unquote(sv)
                    idx += 1
                fields[key] = submap
                continue
            if key == "steps":
                idx += 1
                current_step: dict[str, object] | None = None
                while idx < n:
                    sline = job_lines[idx]
                    s_indent = len(sline) - len(sline.lstrip(" "))
                    if s_indent <= 4:
                        break
                    s_strip = sline.strip()
                    if s_indent == 6 and s_strip.startswith("- "):
                        if current_step is not None:
                            steps.append(current_step)
                        current_step = {"with": {}, "run": ""}
                        rem = s_strip[2:].strip()
                        if ":" in rem:
                            fk, _, fv = rem.partition(":")
                            current_step[fk.strip()] = _unquote(fv)
                        idx += 1
                        continue
                    if current_step is not None and s_indent == 8 and ":" in s_strip:
                        fk, _, fv = s_strip.partition(":")
                        fk = fk.strip()
                        fv_str = fv.strip()
                        if fk == "with":
                            with_map: dict[str, str] = {}
                            idx += 1
                            while idx < n:
                                wline = job_lines[idx]
                                w_indent = len(wline) - len(wline.lstrip(" "))
                                if w_indent <= 8:
                                    break
                                wk, _, wv = wline.strip().partition(":")
                                with_map[wk.strip()] = _unquote(wv)
                                idx += 1
                            current_step["with"] = with_map
                            continue
                        if fk == "run" and fv_str in ("|", "|-", ">", ">-"):
                            run_lines: list[str] = []
                            idx += 1
                            while idx < n:
                                rline = job_lines[idx]
                                r_indent = len(rline) - len(rline.lstrip(" "))
                                if r_indent <= 8:
                                    break
                                run_lines.append(rline[10:] if len(rline) >= 10 else rline.lstrip())
                                idx += 1
                            current_step["run"] = "\n".join(run_lines)
                            continue
                        current_step[fk] = _unquote(fv_str)
                    idx += 1
                if current_step is not None:
                    steps.append(current_step)
                continue
            fields[key] = _unquote(val)
        idx += 1

    return fields, steps


class ReleaseWorkflowContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.raw_bytes = RELEASE_WORKFLOW.read_bytes()
        cls.raw_text = cls.raw_bytes.decode("utf-8")
        cls.lines = cls.raw_text.splitlines()
        cls.blocks = _extract_top_level_blocks(cls.lines)
        cls.jobs_raw = _extract_jobs(cls.blocks.get("jobs", []))
        cls.jobs = {name: _parse_job_fields_and_steps(jlines) for name, jlines in cls.jobs_raw.items()}

    def test_file_encoding_and_line_endings(self) -> None:
        self.assertFalse(self.raw_bytes.startswith(b"\xef\xbb\xbf"), "UTF-8 BOM is forbidden")
        self.assertNotIn(b"\r\n", self.raw_bytes, "CRLF line endings are forbidden")

    def test_workflow_name_permissions_and_concurrency(self) -> None:
        self.assertEqual(_unquote(self.blocks["name"][0]), "Release Build Check")
        self.assertEqual(self.blocks["permissions"], ["{}"])

        conc_lines = self.blocks["concurrency"][1:]
        conc_map: dict[str, str] = {}
        for line in conc_lines:
            k, _, v = line.strip().partition(":")
            conc_map[k.strip()] = _unquote(v)
        self.assertEqual(conc_map.get("group"), "release-build-check")
        self.assertEqual(conc_map.get("cancel-in-progress"), "false")

    def test_triggers_only_weekly_monday_schedule_and_bare_workflow_dispatch(self) -> None:
        on_lines = self.blocks["on"][1:]
        trigger_blocks: dict[str, list[str]] = {}
        current_trigger: str | None = None
        for line in on_lines:
            indent = len(line) - len(line.lstrip(" "))
            stripped = line.strip()
            if indent == 2 and ":" in stripped:
                key, _, rest = stripped.partition(":")
                current_trigger = key.strip()
                trigger_blocks[current_trigger] = [rest.strip()]
            elif current_trigger is not None:
                trigger_blocks[current_trigger].append(line)

        self.assertEqual(set(trigger_blocks.keys()), {"schedule", "workflow_dispatch"})
        for forbidden in ("push", "pull_request", "pull_request_target", "release", "workflow_call", "workflow_run"):
            self.assertNotIn(forbidden, trigger_blocks)

        # workflow_dispatch must be completely bare (no inputs or subkeys).
        self.assertEqual(trigger_blocks["workflow_dispatch"], [""])
        self.assertNotIn("inputs:", "\n".join(on_lines))

        # schedule must have Monday 00:00 UTC cron.
        sched_lines = trigger_blocks["schedule"][1:]
        crons: list[str] = []
        for sline in sched_lines:
            match = re.match(r"^\s*-\s*cron:\s*(.+)$", sline)
            if match:
                crons.append(_unquote(match.group(1)))
        self.assertEqual(crons, ["0 0 * * 1"])

    def test_jobs_topology_permissions_and_main_branch_guards(self) -> None:
        self.assertEqual(set(self.jobs.keys()), {"check", "build"})
        self.assertNotIn("publish", self.jobs)

        for job_name, (fields, _steps) in self.jobs.items():
            with self.subTest(job=job_name):
                self.assertEqual(fields.get("permissions"), {"contents": "read"})
                self.assertEqual(fields.get("if"), "github.ref == 'refs/heads/main'")

        check_fields, _ = self.jobs["check"]
        self.assertEqual(check_fields.get("runs-on"), "ubuntu-24.04")
        self.assertEqual(check_fields.get("timeout-minutes"), "15")

        build_fields, _ = self.jobs["build"]
        self.assertEqual(build_fields.get("runs-on"), "windows-2025")
        self.assertEqual(build_fields.get("needs"), "[check]")
        self.assertEqual(build_fields.get("timeout-minutes"), "60")
        self.assertEqual(
            build_fields.get("env"),
            {
                "CI": "true",
                "PYTHONDONTWRITEBYTECODE": "1",
                "PYTHONUTF8": "1",
                "PYTHONIOENCODING": "utf-8",
                "BLINK_QUIET": "1",
            },
        )

    def test_check_job_steps(self) -> None:
        _, steps = self.jobs["check"]
        runs = "\n".join(str(s.get("run", "")) for s in steps)
        self.assertIn("libgtk-3-dev", runs)
        self.assertIn("libx11-dev", runs)
        self.assertIn("libxi-dev", runs)
        self.assertIn("scripts/check.py --install-linux-flutter", runs)
        self.assertIn("flutter --suppress-analytics pub get", runs)
        self.assertIn("python -B scripts/check.py --ci", runs)

    def test_build_job_steps_and_artifact_upload(self) -> None:
        _, steps = self.jobs["build"]
        pwsh_steps = [s for s in steps if "run" in s and s["run"]]
        self.assertTrue(pwsh_steps)
        for step in pwsh_steps:
            self.assertEqual(step.get("shell"), "pwsh", f"step {step.get('name')!r} must use shell: pwsh")
            run_text = str(step["run"])
            self.assertIn('$ErrorActionPreference = "Stop"', run_text)
            self.assertIn("$LASTEXITCODE", run_text)

        all_runs = "\n".join(str(s.get("run", "")) for s in pwsh_steps)
        self.assertIn('scripts/check.py --install-windows-flutter "$env:RUNNER_TEMP"', all_runs)
        self.assertIn("GITHUB_PATH", all_runs)
        self.assertIn("flutter --suppress-analytics --disable-analytics", all_runs)
        self.assertIn("flutter --suppress-analytics config --no-cli-animations", all_runs)
        self.assertIn("flutter --suppress-analytics config --enable-windows-desktop", all_runs)
        self.assertIn("flutter --suppress-analytics --version", all_runs)
        self.assertIn("flutter --suppress-analytics pub get", all_runs)
        self.assertIn("python -B scripts/package.py --channel blink --version 0.1.1", all_runs)
        self.assertIn("python -B scripts/package.py --rehearsal", all_runs)
        self.assertNotIn("--install\n", all_runs + "\n")
        self.assertNotRegex(all_runs, r"package\.py[^\n]*--install\b")

        upload_steps = [
            s for s in steps if str(s.get("uses", "")).startswith("actions/upload-artifact@")
        ]
        self.assertEqual(len(upload_steps), 1)
        upload_with = upload_steps[0]["with"]
        self.assertEqual(
            upload_with,
            {
                "name": "blink-release-0.1.1",
                "path": "dist/blink/*",
                "retention-days": "7",
                "if-no-files-found": "error",
                "overwrite": "true",
            },
        )

    def test_forbidden_publish_and_permission_patterns_absent(self) -> None:
        non_comment = "\n".join(_strip_comment(line) for line in self.lines)
        self.assertNotRegex(non_comment, r"\bcontents\s*:\s*write\b")
        self.assertNotIn("download-artifact", self.raw_text)
        self.assertNotIn("gh release", self.raw_text)
        self.assertNotIn("RELEASE_PUBLISH", self.raw_text)
        self.assertNotIn("UPDATE_SIGNING_KEY_PEM", self.raw_text)

    def test_all_actions_sha_pinned_allowlisted_and_checkout_credentials_disabled(self) -> None:
        policy_data = json.loads(ACTIONS_POLICY.read_text(encoding="utf-8"))
        self.assertTrue(policy_data["permissions"]["sha_pinning_required"])
        self.assertFalse(policy_data["selectedActions"]["github_owned_allowed"])
        self.assertFalse(policy_data["selectedActions"]["verified_allowed"])
        allowed_patterns, sha_required = deps.load_actions_policy(ACTIONS_POLICY)
        self.assertTrue(sha_required)
        self.assertIsNotNone(allowed_patterns)
        assert allowed_patterns is not None
        self.assertIn("actions/checkout@*", allowed_patterns)
        self.assertIn("actions/setup-python@*", allowed_patterns)
        self.assertIn("actions/upload-artifact@*", allowed_patterns)

        refs = deps.parse_workflow_actions(RELEASE_WORKFLOW, ".github/workflows/release.yml")
        self.assertTrue(refs)
        for ref in refs:
            self.assertRegex(ref.pinned_ref, deps.SHA40_RE, f"{ref.action}@{ref.pinned_ref} must be 40-char SHA")
            self.assertTrue(ref.comment_tag, f"{ref.action}@{ref.pinned_ref} must carry a version tag comment")
            full_ref = f"{ref.action}@{ref.pinned_ref}"
            self.assertTrue(
                any(fnmatch.fnmatch(full_ref, pat) for pat in allowed_patterns),
                f"{full_ref} is not permitted by .github/actions-policy.json",
            )

        checkout_count = 0
        for job_name, (_fields, steps) in self.jobs.items():
            for step in steps:
                if str(step.get("uses", "")).startswith("actions/checkout@"):
                    checkout_count += 1
                    self.assertEqual(
                        step.get("with", {}).get("persist-credentials"),
                        "false",
                        f"{job_name}: actions/checkout must set persist-credentials: false",
                    )
        self.assertEqual(checkout_count, 2)

    def test_pinned_flutter_checksums_cover_windows_and_linux(self) -> None:
        pinned = FLUTTER_VERSION.read_text(encoding="utf-8").strip()
        data = json.loads(FLUTTER_CHECKSUMS.read_text(encoding="utf-8"))
        self.assertEqual(data["version"], pinned)
        for plat in ("windows", "linux"):
            entry = data["archives"][plat]
            self.assertRegex(entry["sha256"], deps.SHA64_RE)
            self.assertIn(pinned, entry["archive"])


if __name__ == "__main__":
    unittest.main(verbosity=1)
