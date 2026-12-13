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
            "A2 android-flavor-pairing",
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


class FlavorPairingScopeTests(unittest.TestCase):
    """A2 matches a src/debug type only when src/main really names *that* type.

    The regression this pins: a stub-less `src/debug` file whose nested type shares a simple name
    with a `src/main` nested type (`SpikeDecode.SpikeDecodeResult.DecodeResult` vs
    `org.linkup.app.protocol.HeatGrid.DecodeResult`) used to fail A2, because the rule grepped for
    the bare word `DecodeResult`. Every case below is a matched pair: the name collision must stay
    green while the three real reference forms stay red.
    """

    # src/main: a nested type named DecodeResult, declared by object HeatGrid and used both bare
    # inside its own object (resolves locally) and package-qualified from the BLE service.
    HEAT_GRID = (
        "package org.linkup.app.protocol\n\n"
        "object HeatGrid {\n"
        "    sealed class DecodeResult {\n"
        "        data class Ok(val cells: Int) : DecodeResult()\n"
        "    }\n\n"
        "    fun decode(n: Int): DecodeResult = DecodeResult.Ok(n)\n"
        "}\n"
    )
    SERVICE_QUALIFIED = (
        "package org.linkup.app.ble\n\n"
        "internal fun readGrid(grid: Any): Boolean =\n"
        "    grid is org.linkup.app.protocol.HeatGrid.DecodeResult.Ok\n"
    )
    # src/main declared `DecodeResult` nested in another file, so this bare use can only mean a
    # type that src/main does not declare itself.
    SERVICE_UNQUALIFIED = (
        "package org.linkup.app.ble\n\n"
        "internal fun readGrid(grid: Any): Boolean =\n"
        "    grid is DecodeResult.Ok\n"
    )
    # src/debug, no src/release stub: the spike's own decode result, nested in SpikeDecodeResult.
    SPIKE_DEBUG = (
        "package org.linkup.app.uwbspike\n\n"
        "/** Debug-only spike codec: src/debug only, no src/release stub. */\n"
        "internal object SpikeDecode {\n"
        "    sealed class SpikeDecodeResult {\n"
        "        data class DecodeResult(val payload: ByteArray) : SpikeDecodeResult()\n"
        "    }\n"
        "}\n"
    )
    SPIKE_REL = "org/linkup/app/uwbspike/SpikeDecode.kt"
    # A stub-less src/debug type with a plain, un-nested name.
    CACHE_DEBUG = (
        "package org.linkup.app.uwbspike\n\n"
        "/** Debug-only cache: src/debug only, no src/release stub. */\n"
        "internal object SpikeCache {\n"
        "    fun get(key: String): String? = null\n"
        "}\n"
    )
    CACHE_REL = "org/linkup/app/uwbspike/SpikeCache.kt"
    CACHE_MAIN = "org/linkup/app/ble/CacheProbe.kt"

    def _a2_row(self, main_files: dict[str, str], debug_files: dict[str, str],
                release_files: dict[str, str] | None = None) -> tuple[str, str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for base, files in (
                (sweep.ANDROID_DEBUG, debug_files),
                (sweep.ANDROID_MAIN, main_files),
                (sweep.ANDROID_RELEASE, release_files or {}),
            ):
                for rel, text in files.items():
                    path = root / base / rel
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_text(text, encoding="utf-8")
            report = sweep.Report()
            sweep.rule_a2_android_flavor_pairing(str(root), report)
            rule, status, detail = report.rows[0]
            self.assertEqual("A2 android-flavor-pairing", rule)
            return status, detail

    def test_nested_type_name_collision_passes(self):
        # The exact false positive: `HeatGrid.DecodeResult` in src/main against the spike's own
        # `SpikeDecodeResult.DecodeResult` in src/debug, with no release stub for the spike.
        status, detail = self._a2_row(
            {
                "org/linkup/app/protocol/HeatGrid.kt": self.HEAT_GRID,
                "org/linkup/app/ble/LinkUpBleService.kt": self.SERVICE_QUALIFIED,
            },
            {self.SPIKE_REL: self.SPIKE_DEBUG},
        )
        self.assertEqual("PASS", status, detail)
        self.assertIn(self.SPIKE_REL, detail)  # reported as self-contained, not silently dropped
        self.assertIn("self-contained debug-only", detail)

    def test_unqualified_same_simple_name_in_main_fails(self):
        # Same src/debug file, same name: the only difference is that src/main names it with no
        # receiver, so it can only be the src/debug type. This must stay red.
        status, detail = self._a2_row(
            {
                "org/linkup/app/protocol/HeatGrid.kt": self.HEAT_GRID,
                "org/linkup/app/ble/LinkUpBleService.kt": self.SERVICE_UNQUALIFIED,
            },
            {self.SPIKE_REL: self.SPIKE_DEBUG},
        )
        self.assertEqual("FAIL", status, detail)
        self.assertIn("DecodeResult is used by", detail)
        self.assertIn("LinkUpBleService.kt", detail)

    def test_real_reference_by_simple_qualified_and_imported_name_fails(self):
        references = {
            "simple": 'internal fun probe(): String? = SpikeCache.get("k")\n',
            "qualified": 'internal fun probe(): String? = org.linkup.app.uwbspike.SpikeCache.get("k")\n',
            "imported": 'import org.linkup.app.uwbspike.SpikeCache\n\n'
                        'internal fun probe(): String? = SpikeCache.get("k")\n',
            "wildcard-imported": 'import org.linkup.app.uwbspike.*\n\n'
                                 'internal fun probe(): String? = SpikeCache.get("k")\n',
            "qualified-nested": 'internal fun probe(): Any? = org.linkup.app.uwbspike.'
                                'SpikeDecode.SpikeDecodeResult.DecodeResult(ByteArray(0))\n',
            "inner-qualified-nested": 'internal fun probe(): Any? = '
                                      'SpikeDecodeResult.DecodeResult(ByteArray(0))\n',
        }
        for label, body in references.items():
            with self.subTest(reference=label):
                nested = "nested" in label
                # A qualified nested spelling also names the outer types it is reached through, so
                # any of SpikeDecode / SpikeDecodeResult / DecodeResult is a correct accusation.
                symbols = ("SpikeDecode", "SpikeDecodeResult", "DecodeResult") if nested else ("SpikeCache",)
                status, detail = self._a2_row(
                    {self.CACHE_MAIN: "package org.linkup.app.ble\n\n" + body},
                    {(self.SPIKE_REL if nested else self.CACHE_REL): (self.SPIKE_DEBUG if nested else self.CACHE_DEBUG)},
                )
                self.assertEqual("FAIL", status, f"{label}: {detail}")
                self.assertIn(self.CACHE_MAIN.split("/")[-1], detail)
                self.assertTrue(
                    any(f"{symbol} is used by" in detail for symbol in symbols),
                    f"{label}: expected one of {symbols} in {detail}",
                )

    def test_never_referenced_debug_type_is_ignored(self):
        status, detail = self._a2_row(
            {"org/linkup/app/protocol/HeatGrid.kt": self.HEAT_GRID},
            {self.CACHE_REL: self.CACHE_DEBUG, self.SPIKE_REL: self.SPIKE_DEBUG},
        )
        self.assertEqual("PASS", status, detail)
        self.assertIn(self.CACHE_REL, detail)
        self.assertIn(self.SPIKE_REL, detail)

    def test_name_resolved_by_a_library_import_is_not_a_reference(self):
        # src/main imports android.os.Bundle, so its bare `Bundle` is the platform class, not a
        # src/debug type that happens to share the name.
        status, detail = self._a2_row(
            {
                "org/linkup/app/ble/BundleProbe.kt": (
                    "package org.linkup.app.ble\n\n"
                    "import android.os.Bundle\n\n"
                    "internal fun probe(bundle: Bundle?): String? = bundle?.getString(\"k\")\n"
                )
            },
            {
                "org/linkup/app/uwbspike/Bundle.kt": (
                    "package org.linkup.app.uwbspike\n\n"
                    "internal class Bundle(val raw: ByteArray)\n"
                )
            },
        )
        self.assertEqual("PASS", status, detail)

    def test_reference_inside_a_comment_or_string_does_not_count(self):
        status, detail = self._a2_row(
            {
                "org/linkup/app/ble/CommentProbe.kt": (
                    "package org.linkup.app.ble\n\n"
                    "// SpikeCache is debug-only and must not be used here\n"
                    "internal fun probe(): String = \"SpikeCache\"\n"
                )
            },
            {self.CACHE_REL: self.CACHE_DEBUG},
        )
        self.assertEqual("PASS", status, detail)


    def test_release_stub_branch_is_unchanged(self):
        # A src/debug file WITH a stub is judged on the stub alone: it must stay inert.
        stub = ("package org.linkup.app.debug\n\n"
                "internal object DeveloperTools {\n"
                "    fun showGate2(): Unit = log.d(\"Gate2\", \"event log\")\n}\n")
        status, detail = self._a2_row(
            {"org/linkup/app/protocol/HeatGrid.kt": self.HEAT_GRID},
            {"org/linkup/app/debug/DeveloperTools.kt": stub},
            {"org/linkup/app/debug/DeveloperTools.kt": stub},
        )
        self.assertEqual("FAIL", status, detail)
        self.assertIn("release stub logs", detail)


class FlavorPairingRepoTreeTests(unittest.TestCase):
    def test_this_repo_is_green_for_a2(self):
        report = sweep.run_sweep(str(REPO_ROOT), [], strict=False)
        row = {rule: (status, detail) for rule, status, detail in report.rows}["A2 android-flavor-pairing"]
        self.assertEqual("PASS", row[0], row[1])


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
