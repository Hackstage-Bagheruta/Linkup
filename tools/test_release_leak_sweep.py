#!/usr/bin/env python3
"""Tests for tools/release_leak_sweep.py (AUDIT-X).

Run: python3 -m unittest tools/test_release_leak_sweep.py

The point of this file is the same as the tool's --negative-control: a leak sweep that cannot be
shown to fail is decoration. Every test below is therefore paired: a clean input that must stay
green and a dirty input that must go red (AUDIT-X deliverable 2).
"""

import io
import os
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import release_leak_sweep as sweep  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent


def _write_apk(path: Path, dex_entries: dict[str, bytes]) -> Path:
    """A minimal APK: a zip whose `classes.dex` entries carry the given raw bytes."""
    with zipfile.ZipFile(path, "w") as archive:
        for name, body in dex_entries.items():
            archive.writestr(name, body)
        archive.writestr("assets/org_keys.json", "[]")
    return path


class CleanTreeTests(unittest.TestCase):
    def test_repo_source_tree_is_clean(self):
        report = sweep.run_sweep(str(REPO_ROOT), [], strict=False)
        failures = [(rule, detail) for rule, status, detail in report.rows if status == "FAIL"]
        self.assertEqual([], failures, f"the sweep found release leaks on this tree: {failures}")

    def test_artifact_rule_skips_without_a_build(self):
        report = sweep.run_sweep(str(REPO_ROOT), [], strict=False)
        row = {rule: status for rule, status, _ in report.rows}["A7 android-artifact"]
        # A SKIP without an artifact is honest; --strict turns it into a FAIL, see the tool.
        self.assertIn(row, ("PASS", "SKIP"))

    def test_live_tool_exits_zero_on_this_tree(self):
        self.assertEqual(0, sweep.main(["--root", str(REPO_ROOT)]))


class SourceNegativeControlTests(unittest.TestCase):
    def test_injected_source_leaks_make_the_sweep_fail(self):
        # Copies the tree, injects the AUDIT-1 / AUDIT-5 / X1 class leaks, requires FAIL per rule.
        self.assertEqual(0, sweep.run_negative_control(str(REPO_ROOT)))

    def test_every_injection_targets_a_known_rule(self):
        known = {rule for rule in (
            "A1 android-src-demo-material",
            "A3 android-logv1-gated",
            "I1 ios-demo-material-outside-debug",
            "X1 no-demo-identity-literals",
            "I4 ios-assets-clean",
        )}
        for _rel_path, _content, rule in sweep.NEGATIVE_CONTROL_INJECTIONS:
            self.assertIn(rule, known, f"injection points at an unknown rule: {rule}")


class ArtifactTests(unittest.TestCase):
    def test_clean_artifact_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            apk = _write_apk(Path(tmp) / "app-release.apk", {"classes.dex": b"benign dex payload"})
            self.assertEqual([], sweep._scan_archive(str(apk)))

    def test_demo_key_in_dex_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            apk = _write_apk(Path(tmp) / "app-release.apk",
                             {"classes.dex": b"xx" + sweep.DEMO_SEED_HEX.encode() + b"yy"})
            hits = sweep._scan_archive(str(apk))
            self.assertTrue(any("demo organizer seed" in hit for hit in hits), hits)

    def test_demo_public_key_in_resources_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            apk = _write_apk(Path(tmp) / "app-release.apk", {"classes.dex": b"benign"})
            with zipfile.ZipFile(apk, "a") as archive:
                archive.writestr("resources.arsc", sweep.DEMO_PK_HEX.upper().encode())
            hits = sweep._scan_archive(str(apk))
            self.assertTrue(any("public key" in hit for hit in hits), hits)

    def test_debug_hook_symbol_in_dex_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            apk = _write_apk(Path(tmp) / "app-release.apk",
                             {"classes.dex": b"\x00setDemoBlockedPeer\x00sendTestOrganizerAlert\x00"})
            hits = sweep._scan_archive(str(apk))
            self.assertTrue(any("obstacle filter" in hit for hit in hits), hits)
            self.assertTrue(any("demo alert broadcaster" in hit for hit in hits), hits)

    def test_bundled_organizer_keys_fail(self):
        with tempfile.TemporaryDirectory() as tmp:
            apk = Path(tmp) / "app-release.apk"
            with zipfile.ZipFile(apk, "w") as archive:
                archive.writestr("classes.dex", b"benign")
                archive.writestr("assets/org_keys.json", '[{"key_id": 1}]')
            hits = sweep._scan_archive(str(apk))
            self.assertTrue(any("bundled organizer keys" in hit for hit in hits), hits)

    def test_strict_mode_fails_without_an_artifact(self):
        with tempfile.TemporaryDirectory() as tmp:
            empty = Path(tmp) / "repo"
            (empty / "android").mkdir(parents=True)
            report = sweep.run_sweep(str(empty), [], strict=True)
            row = {rule: status for rule, status, _ in report.rows}["A7 android-artifact"]
            self.assertEqual("FAIL", row)


class ArtifactNegativeControlTests(unittest.TestCase):
    def test_dirty_artifact_control_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            apk = _write_apk(Path(tmp) / "app-debug.apk",
                             {"classes.dex": sweep.DEMO_SEED_HEX.encode()})
            self.assertEqual(0, sweep.run_artifact_negative_control([str(apk)]))

    def test_control_reports_the_blind_checker(self):
        with tempfile.TemporaryDirectory() as tmp:
            apk = _write_apk(Path(tmp) / "app-release.apk", {"classes.dex": b"benign dex"})
            self.assertEqual(1, sweep.run_artifact_negative_control([str(apk)]))

    def test_missing_artifact_is_an_error_not_a_pass(self):
        self.assertEqual(2, sweep.run_artifact_negative_control(["/nonexistent/app-debug.apk"]))


class DebugRegionTests(unittest.TestCase):
    def test_lines_inside_if_debug_are_marked(self):
        text = "\n".join([
            "let a = 1",          # 1 outside
            "#if DEBUG",          # 2 outside (the directive itself)
            'let seed = "x"',     # 3 inside
            "#else",              # 4 outside
            "let release = 2",    # 5 outside
            "#endif",             # 6 outside
            "let tail = 3",       # 7 outside
        ])
        rows = dict(sweep.debug_regions(text))
        self.assertFalse(rows[1])
        self.assertTrue(rows[3])
        self.assertFalse(rows[5])
        self.assertFalse(rows[7])

    def test_nested_debug_branch_stays_inside(self):
        text = "\n".join(["#if os(iOS)", "#if DEBUG", "let x = 1", "#endif", "#endif"])
        rows = dict(sweep.debug_regions(text))
        self.assertTrue(rows[3])

    def test_demo_token_outside_debug_is_found(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "Leak.swift"
            with io.open(path, "w", encoding="utf-8") as handle:
                handle.write(
                    f'let a = "{sweep.DEMO_SEED_HEX}"\n'
                    f'#if DEBUG\nlet b = "{sweep.DEMO_SEED_HEX}"\n#endif\n'
                )
            hits = sweep.find_unconditional(str(path), sweep.DEMO_TOKENS)
            self.assertEqual(1, len(hits), hits)
            self.assertIn(":1:", hits[0])


if __name__ == "__main__":
    unittest.main()
