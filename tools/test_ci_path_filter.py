import unittest
from unittest import mock

from ci_path_filter import classify_paths, evaluate_event


class CiPathFilterTests(unittest.TestCase):
    def test_android_only_runs_only_android_skips_ios_and_fixtures(self) -> None:
        res = classify_paths([
            "android/app/src/main/java/org/linkup/app/MainActivity.kt",
            "android/app/src/test/java/org/linkup/app/ble/ConversationSortingTest.kt",
        ])
        self.assertEqual(res, {"fixtures": False, "android": True, "ios": False})

    def test_ios_only_runs_only_ios_skips_android_and_fixtures(self) -> None:
        res = classify_paths([
            "ios/LinkUp/AppState.swift",
            "ios/LinkUpTests/ConversationSortingTests.swift",
        ])
        self.assertEqual(res, {"fixtures": False, "android": False, "ios": True})

    def test_tools_only_runs_only_fixtures(self) -> None:
        res = classify_paths([
            "tools/gate2_check.py",
            "tools/test_gate2_check.py",
            "tools/samples/fail_f1_08_loop_hop_trace.jsonl",
        ])
        self.assertEqual(res, {"fixtures": True, "android": False, "ios": False})

    def test_docs_research_and_notes_skip_all_heavy_jobs(self) -> None:
        res = classify_paths([
            "docs/research/uwb-android.md",
            "docs/notes/friend-location-sharing.md",
            "docs/ui-ref/ios/radar.png",
            "README.md",
        ])
        self.assertEqual(res, {"fixtures": False, "android": False, "ios": False})

    def test_shared_fixtures_and_map_trigger_all_three(self) -> None:
        for shared in (
            "fixtures/ble-v1.json",
            "fixtures/widget-seed.json",
            "fixtures/map/nibiru.geojson",
            "core/signal/hll.mjs",
            "core/signal/traces/parity_vectors.json",
            "docs/SPEC.md",
            "docs/spec_examples.py",
            "contracts/MAP_V1.md",
            ".github/workflows/ci.yml",
            "tools/ci_path_filter.py",
        ):
            with self.subTest(path=shared):
                self.assertEqual(
                    classify_paths([shared]),
                    {"fixtures": True, "android": True, "ios": True},
                )

    def test_docs_test_matrix_triggers_fixtures(self) -> None:
        res = classify_paths(["docs/TEST_MATRIX.md"])
        self.assertEqual(res, {"fixtures": True, "android": False, "ios": False})

    def test_push_to_main_always_runs_all_three_jobs(self) -> None:
        res = evaluate_event(
            event_name="push",
            ref="refs/heads/main",
            changed_files=["docs/research/uwb-android.md"],
        )
        self.assertEqual(res, {"fixtures": True, "android": True, "ios": True})

    def test_feature_branch_and_pr_respect_path_filters(self) -> None:
        pr_android = evaluate_event(
            event_name="pull_request",
            ref="refs/pull/42/merge",
            base_ref="main",
            changed_files=["android/app/build.gradle.kts"],
        )
        self.assertEqual(pr_android, {"fixtures": False, "android": True, "ios": False})

        branch_mixed = evaluate_event(
            event_name="push",
            ref="refs/heads/feat/android-and-tools",
            changed_files=["android/app/src/main/AndroidManifest.xml", "tools/map/build_map.py"],
        )
        self.assertEqual(branch_mixed, {"fixtures": True, "android": True, "ios": False})

    def test_missing_base_ref_fails_safe_to_all_three_jobs(self) -> None:
        res = evaluate_event(
            event_name="pull_request",
            ref="refs/pull/99/merge",
            base_ref="nonexistent-branch-for-test-9999",
            changed_files=None,
        )
        self.assertEqual(res, {"fixtures": True, "android": True, "ios": True})

    def test_git_oserror_fails_open_to_all_three_jobs(self) -> None:
        with mock.patch("ci_path_filter.subprocess.run", side_effect=FileNotFoundError("git missing")):
            res = evaluate_event(
                event_name="pull_request",
                ref="refs/pull/100/merge",
                base_ref="main",
                changed_files=None,
            )
        self.assertEqual(res, {"fixtures": True, "android": True, "ios": True})


if __name__ == "__main__":
    unittest.main()
