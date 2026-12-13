#!/usr/bin/env python3
"""Self-test for tools/merge_gate.py — builds its own git repositories, no network.

    python3 tools/test_merge_gate.py

Each case runs the real tool as a subprocess against a throwaway fixture repo
(one bare "origin" plus one clone) built in a temp directory, so the assertions
cover the classifier *and* the exit codes a caller scripts against:

    clean branch        -> CLEAN,    exit 0 (even with --fail-on-conflict)
    conflicted branch   -> CONFLICT with the exact paths, exit 2 under --fail-on-conflict
    branch behind main  -> CLEAN, behind count reported, not a blocker
    already landed      -> LANDED (nothing ahead), never reported as clean
    empty repository    -> exit 3 with a readable message, no traceback
    --only              -> judges only what the caller names (and fails loudly on a
                           name that does not exist)
    --json              -> the schema a script can rely on
    read-only           -> refs, HEAD, index, working tree and worktree list are
                           byte-identical before and after a full run
    --write-doc         -> replaces only the generated block, keeps the preamble,
                           idempotent, and refuses a file with no markers
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

TOOL = Path(__file__).resolve().with_name("merge_gate.py")
sys.path.insert(0, str(TOOL.parent))

import merge_gate  # noqa: E402  (import after sys.path so the unit tests can patch it)

FIXED_DATE = "2026-12-13T10:00:00+00:00"
ENV = {
    **os.environ,
    "GIT_AUTHOR_NAME": "Self Test",
    "GIT_AUTHOR_EMAIL": "selftest@example.invalid",
    "GIT_COMMITTER_NAME": "Self Test",
    "GIT_COMMITTER_EMAIL": "selftest@example.invalid",
    "GIT_AUTHOR_DATE": FIXED_DATE,
    "GIT_COMMITTER_DATE": FIXED_DATE,
    "GIT_CONFIG_NOSYSTEM": "1",
    "HOME": tempfile.gettempdir(),
}


def git(repo: Path, *args: str) -> str:
    proc = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, env=ENV)
    if proc.returncode != 0:
        raise AssertionError(f"git {' '.join(args)} failed in {repo}: {proc.stderr}")
    return proc.stdout


def write(repo: Path, name: str, text: str) -> None:
    path = repo / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def commit(repo: Path, message: str) -> str:
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", message)
    return git(repo, "rev-parse", "HEAD").strip()


class Fixture:
    """A bare origin and a work clone with one branch per interesting verdict."""

    def __init__(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.origin = self.root / "origin.git"
        self.work = self.root / "work"

        subprocess.run(["git", "init", "-q", "--bare", str(self.origin)], check=True, env=ENV)
        subprocess.run(["git", "init", "-q", str(self.work)], check=True, env=ENV)
        git(self.work, "config", "user.name", "Self Test")
        git(self.work, "config", "user.email", "selftest@example.invalid")
        git(self.work, "config", "commit.gpgsign", "false")
        git(self.work, "checkout", "-q", "-b", "main")
        git(self.work, "remote", "add", "origin", str(self.origin))

        write(self.work, "shared.txt", "line one\nline two\n")
        write(self.work, "README.md", "fixture\n")
        base = commit(self.work, "base")
        self.base_sha = base
        git(self.work, "push", "-q", "origin", "main")

        # behind main: branched from base, then main moves on below.
        git(self.work, "checkout", "-q", "-b", "feat/behind", base)
        write(self.work, "behind.txt", "work that is one commit ahead\n")
        commit(self.work, "behind: one commit ahead of the base")
        git(self.work, "push", "-q", "origin", "feat/behind")

        # main moves: this is what makes feat/behind behind, and what gives
        # feat/conflict something to fight with.
        git(self.work, "checkout", "-q", "main")
        write(self.work, "shared.txt", "line one, changed on main\nline two\n")
        main_tip = commit(self.work, "main: change shared.txt")
        git(self.work, "push", "-q", "origin", "main")
        self.main_sha = main_tip

        # clean: branches from main, adds a file nothing else touches.
        git(self.work, "checkout", "-q", "-b", "feat/clean", main_tip)
        write(self.work, "clean.txt", "clean\n")
        commit(self.work, "clean: add clean.txt")
        git(self.work, "push", "-q", "origin", "feat/clean")

        # docs prefix, also clean: proves the prefix list is really applied.
        git(self.work, "checkout", "-q", "-b", "docs/spec", main_tip)
        write(self.work, "docs/spec.md", "# spec\n")
        commit(self.work, "docs: add spec.md")
        git(self.work, "push", "-q", "origin", "docs/spec")

        # conflicted: cut from the base (before main moved) and edits the same line
        # main edited since, so the two sides really diverge.
        git(self.work, "checkout", "-q", "-b", "feat/conflict", base)
        write(self.work, "shared.txt", "line one, changed on the branch\nline two\n")
        commit(self.work, "conflict: change the same line")
        git(self.work, "push", "-q", "origin", "feat/conflict")

        # landed: a real branch name pointing at main's tip, i.e. nothing to merge.
        git(self.work, "checkout", "-q", "-b", "feat/landed", main_tip)
        git(self.work, "push", "-q", "origin", "feat/landed")

        # a branch outside the watched prefixes must stay out of the report.
        git(self.work, "checkout", "-q", "-b", "scratch/ignore-me", main_tip)
        write(self.work, "scratch.txt", "x\n")
        commit(self.work, "scratch: not a watched prefix")
        git(self.work, "push", "-q", "origin", "scratch/ignore-me")

        git(self.work, "checkout", "-q", "main")

    def close(self) -> None:
        self.tmp.cleanup()


def run_tool(*args: str, repo: Path) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, str(TOOL), "--repo", str(repo), *args],
        capture_output=True,
        text=True,
        env={**ENV, "TMPDIR": tempfile.gettempdir()},
    )


class MergeGateFixtureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.fx = Fixture()
        cls.work = cls.fx.work

    @classmethod
    def tearDownClass(cls) -> None:
        cls.fx.close()

    # -- the classifier --------------------------------------------------

    def report(self, *args: str) -> dict:
        proc = run_tool("--json", *args, repo=self.work)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return json.loads(proc.stdout)

    def by_branch(self, payload: dict) -> dict:
        return {entry["branch"]: entry for entry in payload["branches"]}

    def test_prefixes_are_applied_and_the_report_is_complete(self):
        payload = self.report()
        branches = self.by_branch(payload)
        self.assertEqual(
            sorted(branches),
            ["docs/spec", "feat/behind", "feat/clean", "feat/conflict", "feat/landed"],
        )
        self.assertNotIn("scratch/ignore-me", branches, "prefixes outside the set must not be judged")

        expected_summary = {"total": 5, "conflict": 1, "clean": 3, "landed": 1, "unknown": 0}
        self.assertEqual(payload["summary"], expected_summary)
        self.assertEqual(payload["base"], "origin/main")
        self.assertEqual(payload["base_sha"], self.fx.main_sha)

    def test_clean_branch_is_clean_and_ahead(self):
        entry = self.by_branch(self.report())["feat/clean"]
        self.assertEqual(entry["verdict"], "CLEAN")
        self.assertEqual(entry["conflicts"], [])
        self.assertEqual(entry["ahead"], 1)
        self.assertEqual(entry["behind"], 0)
        # Cut from main's tip, so it already has every main commit: behind 0 and
        # "contains main" are two names for the same fact, and the tool reports both.
        self.assertTrue(entry["contains_main"])
        self.assertEqual(entry["short_tip"], entry["tip"][:12])
        self.assertTrue(entry["last_commit"].startswith("2026-12-13"))

    def test_conflicted_branch_names_the_exact_paths(self):
        entry = self.by_branch(self.report())["feat/conflict"]
        self.assertEqual(entry["verdict"], "CONFLICT")
        self.assertEqual(entry["conflicts"], ["shared.txt"])

    def test_branch_behind_main_is_reported_as_clean_but_behind(self):
        entry = self.by_branch(self.report())["feat/behind"]
        self.assertEqual(entry["verdict"], "CLEAN")
        self.assertEqual(entry["ahead"], 1)
        self.assertEqual(entry["behind"], 1, "one main commit it does not have")
        self.assertFalse(entry["contains_main"])

    def test_branch_with_nothing_ahead_is_landed_not_clean(self):
        entry = self.by_branch(self.report())["feat/landed"]
        self.assertEqual(entry["verdict"], "LANDED")
        self.assertEqual(entry["ahead"], 0)
        self.assertEqual(entry["conflicts"], [])

    def test_contains_main_is_true_only_when_the_branch_has_every_main_commit(self):
        payload = self.report("--base", "main")
        branches = self.by_branch(payload)
        self.assertTrue(branches["feat/clean"]["contains_main"], "feat/clean is cut from main's tip")
        self.assertFalse(branches["feat/conflict"]["contains_main"], "feat/conflict predates main's change")
        self.assertEqual(branches["feat/conflict"]["verdict"], "CONFLICT",
                         "the same conflict shows up whatever ref names the base")

    # -- exit codes ------------------------------------------------------

    def test_exit_zero_without_fail_on_conflict(self):
        proc = run_tool(repo=self.work)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("feat/conflict", proc.stdout)
        self.assertIn("1 conflicted, 3 clean, 1 already landed", proc.stdout)

    def test_fail_on_conflict_exits_two(self):
        proc = run_tool("--fail-on-conflict", repo=self.work)
        self.assertEqual(proc.returncode, 2, proc.stderr)
        self.assertIn("shared.txt", proc.stdout, "the conflicting path stays visible in the report")

    def test_fail_on_conflict_with_only_a_clean_branch_exits_zero(self):
        proc = run_tool("--fail-on-conflict", "--only", "feat/clean", repo=self.work)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("feat/clean", proc.stdout)
        self.assertNotIn("feat/conflict", proc.stdout, "--only must not report the rest")

    def test_only_accepts_short_and_remote_qualified_names(self):
        for name in ("feat/conflict", "origin/feat/conflict", "refs/remotes/origin/feat/conflict"):
            with self.subTest(name=name):
                payload = self.report("--only", name)
                self.assertEqual([b["branch"] for b in payload["branches"]], ["feat/conflict"])
                self.assertEqual(payload["branches"][0]["verdict"], "CONFLICT")

    def test_only_with_an_unknown_branch_exits_three(self):
        proc = run_tool("--only", "feat/does-not-exist", repo=self.work)
        self.assertEqual(proc.returncode, 3, proc.stdout + proc.stderr)
        self.assertIn("feat/does-not-exist", proc.stderr)

    # -- read-only -------------------------------------------------------

    def test_full_run_does_not_mutate_the_repository(self):
        def snapshot() -> tuple:
            return (
                git(self.work, "for-each-ref", "--format=%(refname) %(objectname)").strip(),
                git(self.work, "rev-parse", "HEAD").strip(),
                git(self.work, "symbolic-ref", "HEAD").strip(),
                git(self.work, "status", "--porcelain").strip(),
                git(self.work, "worktree", "list", "--porcelain").strip(),
                git(self.work, "diff", "--cached", "--name-only").strip(),
            )

        before = snapshot()
        proc = run_tool("--fail-on-conflict", repo=self.work)
        self.assertEqual(proc.returncode, 2, proc.stderr)
        self.assertEqual(before, snapshot(), "refs, HEAD, index, worktree and status must not change")

    # -- the doc ---------------------------------------------------------

    def test_write_doc_replaces_only_the_generated_block(self):
        doc = Path(self.fx.root) / "MERGE-QUEUE.md"
        doc.write_text(
            "# hand-written preamble\n\nOrder rule: spec before consumers.\n\n"
            f"{merge_gate.BEGIN_MARKER}\nstale content\n{merge_gate.END_MARKER}\n\n"
            "hand-written tail\n",
            encoding="utf-8",
        )
        proc = run_tool("--write-doc", str(doc), repo=self.work)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        first = doc.read_text(encoding="utf-8")

        self.assertIn("hand-written preamble", first)
        self.assertIn("Order rule: spec before consumers.", first)
        self.assertIn("hand-written tail", first)
        self.assertNotIn("stale content", first)
        self.assertIn("| branch | tip | ahead | behind | has main | last commit | verdict |", first)
        self.assertIn("| `feat/conflict` |", first)
        self.assertIn("**CONFLICT**", first)
        self.assertIn("`shared.txt`", first)
        self.assertIn("Owner to act:", first)
        self.assertNotIn("| `feat/landed` |", first, "landed branches are counted, not listed")

        proc = run_tool("--write-doc", str(doc), repo=self.work)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        regenerated = doc.read_text(encoding="utf-8")
        # Only the generation stamp may differ between two runs.
        strip = lambda text: [l for l in text.splitlines() if "Generated by" not in l]
        self.assertEqual(strip(first), strip(regenerated), "the doc must be idempotent")

    def test_write_doc_without_markers_exits_three(self):
        doc = Path(self.fx.root) / "NO-MARKERS.md"
        doc.write_text("# no generated block here\n", encoding="utf-8")
        proc = run_tool("--write-doc", str(doc), repo=self.work)
        self.assertEqual(proc.returncode, 3, proc.stdout + proc.stderr)
        self.assertIn("has no <!-- BEGIN GENERATED:merge-gate -->", proc.stderr)

    def test_owners_file_attributes_the_owner(self):
        owners = Path(self.fx.root) / "owners.json"
        owners.write_text(json.dumps({"authors": {"selftest@example.invalid": "someone"},
                                      "branches": {"feat/conflict": "branch-owner"}}), encoding="utf-8")
        payload = self.report("--owners", str(owners))
        branches = self.by_branch(payload)
        self.assertEqual(branches["feat/conflict"]["owner"], "branch-owner")
        self.assertEqual(branches["feat/conflict"]["owner_source"], "branch override")
        self.assertEqual(branches["feat/clean"]["owner"], "someone")
        self.assertEqual(branches["feat/clean"]["owner_source"], "tip author")


class EmptyRepositoryTests(unittest.TestCase):
    def test_empty_repository_exits_three_with_a_readable_message(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "empty"
            subprocess.run(["git", "init", "-q", str(repo)], check=True, env=ENV)
            proc = run_tool(repo=repo)
            self.assertEqual(proc.returncode, 3, proc.stdout + proc.stderr)
            self.assertIn("origin/main", proc.stderr)
            self.assertNotIn("Traceback", proc.stderr)

    def test_no_branches_under_the_prefixes_exits_three(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "barefoot"
            subprocess.run(["git", "init", "-q", str(repo)], check=True, env=ENV)
            git(repo, "config", "user.name", "Self Test")
            git(repo, "config", "user.email", "selftest@example.invalid")
            write(repo, "a.txt", "a\n")
            commit(repo, "only main")
            git(repo, "update-ref", "refs/remotes/origin/main", "HEAD")
            proc = run_tool(repo=repo)
            self.assertEqual(proc.returncode, 3, proc.stdout + proc.stderr)
            self.assertIn("no branches under", proc.stderr)

    def test_not_a_repository_exits_three(self):
        with tempfile.TemporaryDirectory() as tmp:
            proc = run_tool(repo=Path(tmp))
            self.assertEqual(proc.returncode, 3, proc.stdout + proc.stderr)
            self.assertIn("not inside a git repository", proc.stderr)


class UnitTests(unittest.TestCase):
    """Pure checks that do not need a repository."""

    def test_old_git_is_refused_with_a_clear_reason(self):
        original = merge_gate.git_out
        merge_gate.git_out = lambda args, repo: "git version 2.30.0\n"  # type: ignore[assignment]
        try:
            with self.assertRaises(merge_gate.GateError) as caught:
                merge_gate.check_git_capability(Path("."))
            self.assertIn("too old", str(caught.exception))
            self.assertIn("merge-tree --write-tree", str(caught.exception))
        finally:
            merge_gate.git_out = original  # type: ignore[assignment]

    def test_conflict_parser_reads_the_conflicted_file_block(self):
        sample = (
            "53f67189411b3cd68d314d883c4365001ee59aee\n"
            "100644 4df3ee8cfee72f4db4c88954e5e4b17e27f7de2d 2\tdocs/ops/UPLINK-API.md\n"
            "100644 69b75dc71b34685f7beb52bad4e186cac5c0c659 3\tdocs/ops/UPLINK-API.md\n"
            "100644 aaaa0000bbbb1111cccc2222dddd3333eeee4444 1\tios/LinkUp/AppState.swift\n"
            "\n"
            "Auto-merging docs/ops/UPLINK-API.md\n"
            "CONFLICT (add/add): Merge conflict in docs/ops/UPLINK-API.md\n"
        )
        paths = [m.group(1) for m in map(merge_gate.CONFLICTED_PATH_RE.match, sample.splitlines()) if m]
        self.assertEqual(paths, ["docs/ops/UPLINK-API.md", "docs/ops/UPLINK-API.md",
                                 "ios/LinkUp/AppState.swift"])
        # The tool dedupes while keeping order; the same path at stages 2 and 3 is one conflict.
        self.assertEqual(list(dict.fromkeys(paths)), ["docs/ops/UPLINK-API.md", "ios/LinkUp/AppState.swift"])

    def test_only_normalisation(self):
        self.assertEqual(
            merge_gate.normalise_only(["origin/feat/x", "refs/remotes/origin/feat/y", "feat/x"], "origin"),
            ["feat/x", "feat/y"],
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
