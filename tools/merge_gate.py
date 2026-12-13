#!/usr/bin/env python3
"""Merge gate: can each open branch merge into origin/main today, and if not, why?

One command answers the question this repo has been answering by hand, one
branch at a time:

    python3 tools/merge_gate.py

For every remote branch under feat/ fix/ docs/ test/ integ/ ops/ bugfix/ it
prints the tip SHA, how far ahead/behind origin/main it is, whether it already
contains main, the tip commit date and author, and the merge verdict computed
with `git merge-tree --write-tree` (CLEAN, or the exact paths that conflict).

Why merge-tree and not a trial merge: `git merge-tree --write-tree <base> <ours>`
computes the merged tree in the object database and *tells you the conflicted
paths on stdout* (exit 1) without a worktree, a checkout, an index, or a ref
update, so it is safe to run against every branch on a live checkout and it can
never leave a half-merged tree behind. The only thing it writes is unreferenced
tree/blob objects inside .git/objects; refs, HEAD, the index and the working
tree are untouched (git's own prune/gc collects those objects, and no reviewer
needs to clean anything up).

Exit codes (stable, safe to script against):
    0  ran fine; nothing in the report conflicts (or --fail-on-conflict was not given)
    1  unexpected error inside the tool
    2  --fail-on-conflict was given and at least one reported branch conflicts
    3  cannot determine: not a git repo, base ref missing, git too old for
       --write-tree, a --only branch that does not exist, or a doc with no
       generated-section markers

Read-only rules this file keeps: it never runs fetch, checkout, worktree,
switch, reset, commit, merge, update-ref or anything else that writes a ref or a
file in the working tree. It does not talk to the network. Run `git fetch` first
yourself if you want today's remote tips; without it the local
refs/remotes/origin/* refs are what it judges, and it says so.

Regenerate the queue doc (docs/ops/MERGE-QUEUE.md) with:

    python3 tools/merge_gate.py --write-doc docs/ops/MERGE-QUEUE.md

Python 3 standard library + git only. No dependencies, no builds.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Sequence, Tuple

DEFAULT_PREFIXES: Tuple[str, ...] = ("feat/", "fix/", "docs/", "test/", "integ/", "ops/", "bugfix/")
DEFAULT_BASE = "origin/main"
DEFAULT_REMOTE = "origin"

EXIT_OK = 0
EXIT_ERROR = 1
EXIT_CONFLICT = 2
EXIT_CANNOT = 3

#: merge-tree grew --write-tree in git 2.38; older git cannot answer this question.
MIN_MERGE_TREE_VERSION = (2, 38)

BEGIN_MARKER = "<!-- BEGIN GENERATED:merge-gate -->"
END_MARKER = "<!-- END GENERATED:merge-gate -->"

VERDICT_ORDER = {"CONFLICT": 0, "UNKNOWN": 1, "CLEAN": 2, "LANDED": 3}
CONFLICTED_PATH_RE = re.compile(r"^\d{6,7} [0-9a-f]+ [1-3]\t(.+)$")


class GateError(RuntimeError):
    """Anything that means "cannot answer", mapped to EXIT_CANNOT."""


# --------------------------------------------------------------------------
# git plumbing (read-only by construction)
# --------------------------------------------------------------------------


def git(args: Sequence[str], repo: Path) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        # Never let a pager or a terminal prompt turn a read into a wait.
        env={**os.environ, "GIT_PAGER": "cat", "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C"},
    )


def git_out(args: Sequence[str], repo: Path) -> str:
    proc = git(args, repo)
    if proc.returncode != 0:
        raise GateError(f"git {' '.join(args)} failed: {proc.stderr.strip() or proc.stdout.strip()}")
    return proc.stdout


def repo_root(path: Path) -> Path:
    proc = git(["rev-parse", "--show-toplevel"], path)
    if proc.returncode != 0:
        raise GateError(f"{path} is not inside a git repository")
    return Path(proc.stdout.strip())


def check_git_capability(repo: Path) -> None:
    raw = git_out(["version"], repo)
    match = re.search(r"(\d+)\.(\d+)", raw)
    if not match:
        raise GateError(f"cannot parse git version from {raw!r}")
    version = (int(match.group(1)), int(match.group(2)))
    if version < MIN_MERGE_TREE_VERSION:
        raise GateError(
            f"git {version[0]}.{version[1]} is too old: git merge-tree --write-tree needs "
            f"{MIN_MERGE_TREE_VERSION[0]}.{MIN_MERGE_TREE_VERSION[1]}+"
        )


def resolve_base(repo: Path, base: str) -> str:
    proc = git(["rev-parse", "--verify", "--quiet", f"{base}^{{commit}}"], repo)
    sha = proc.stdout.strip()
    if proc.returncode != 0 or not sha:
        raise GateError(f"base ref {base!r} does not exist locally (git fetch first?)")
    return sha


def list_branches(repo: Path, remote: str, prefixes: Iterable[str]) -> List[str]:
    """Remote branch names (without the remote prefix) under the given prefixes."""
    fmt = "%(refname)"
    out = git_out(["for-each-ref", "--format=" + fmt, f"refs/remotes/{remote}"], repo)
    wanted = tuple(prefixes)
    names: List[str] = []
    head = f"refs/remotes/{remote}/"
    for line in out.splitlines():
        ref = line.strip()
        if not ref.startswith(head) or ref.endswith("/HEAD"):
            continue
        name = ref[len(head):]
        if name.startswith(wanted):
            names.append(name)
    return sorted(names)


def commit_exists(repo: Path, sha: str) -> bool:
    return git(["cat-file", "-e", f"{sha}^{{commit}}"], repo).returncode == 0


def ahead_behind(repo: Path, base_sha: str, ref: str) -> Tuple[int, int]:
    """(ahead, behind) of `ref` relative to the base commit."""
    out = git_out(["rev-list", "--left-right", "--count", f"{base_sha}...{ref}"], repo).split()
    if len(out) != 2:
        raise GateError(f"unexpected rev-list output for {ref}: {out!r}")
    behind, ahead = int(out[0]), int(out[1])
    return ahead, behind


def contains(repo: Path, ancestor_sha: str, ref: str) -> bool:
    return git(["merge-base", "--is-ancestor", ancestor_sha, ref], repo).returncode == 0


def merge_tree(repo: Path, base_sha: str, ref: str) -> Tuple[str, List[str], str]:
    """Run `git merge-tree --write-tree`; return (verdict, conflicted paths, reason)."""
    proc = git(["merge-tree", "--write-tree", base_sha, ref], repo)
    text = proc.stdout
    if proc.returncode == 0:
        return "CLEAN", [], ""
    paths: List[str] = []
    for line in text.splitlines():
        match = CONFLICTED_PATH_RE.match(line)
        if match:
            path = match.group(1)
            if path not in paths:
                paths.append(path)
    if paths:
        return "CONFLICT", paths, ""
    # Exit 1 with no conflicted-file block, or any other exit code: say so instead
    # of guessing a verdict.
    reason = (proc.stderr or text).strip().splitlines()
    detail = reason[0] if reason else f"merge-tree exited {proc.returncode}"
    return "UNKNOWN", [], detail


# --------------------------------------------------------------------------
# Report model
# --------------------------------------------------------------------------


@dataclass
class BranchReport:
    branch: str
    ref: str
    tip: Optional[str] = None
    short_tip: Optional[str] = None
    ahead: Optional[int] = None
    behind: Optional[int] = None
    contains_main: Optional[bool] = None
    last_commit: Optional[str] = None
    author: Optional[str] = None
    author_email: Optional[str] = None
    verdict: str = "UNKNOWN"
    conflicts: List[str] = field(default_factory=list)
    reason: Optional[str] = None
    owner: Optional[str] = None
    owner_source: Optional[str] = None

    def to_json(self) -> Dict[str, Any]:
        return {
            "branch": self.branch,
            "ref": self.ref,
            "tip": self.tip,
            "short_tip": self.short_tip,
            "ahead": self.ahead,
            "behind": self.behind,
            "contains_main": self.contains_main,
            "last_commit": self.last_commit,
            "author": self.author,
            "author_email": self.author_email,
            "verdict": self.verdict,
            "conflicts": self.conflicts,
            "reason": self.reason,
            "owner": self.owner,
            "owner_source": self.owner_source,
        }


def inspect_branch(repo: Path, remote: str, branch: str, base_sha: str) -> BranchReport:
    ref = f"refs/remotes/{remote}/{branch}"
    report = BranchReport(branch=branch, ref=ref)
    proc = git(["rev-parse", "--verify", "--quiet", ref], repo)
    sha = proc.stdout.strip()
    if proc.returncode != 0 or not sha:
        report.verdict = "UNKNOWN"
        report.reason = "remote-tracking ref missing (git fetch first?)"
        return report
    report.tip = sha
    report.short_tip = sha[:12]
    if not commit_exists(repo, sha):
        report.verdict = "UNKNOWN"
        report.reason = "commit not present locally (git fetch first?)"
        return report

    log = git_out(["log", "-1", "--format=%H%x00%an%x00%ae%x00%cI", sha], repo).rstrip("\n").split("\x00")
    if len(log) == 4:
        report.author, report.author_email, report.last_commit = log[1], log[2], log[3]

    try:
        report.ahead, report.behind = ahead_behind(repo, base_sha, sha)
        report.contains_main = contains(repo, base_sha, sha)
    except GateError as exc:
        report.verdict = "UNKNOWN"
        report.reason = str(exc)
        return report

    if report.ahead == 0:
        # Nothing to land: the branch is already an ancestor of main (or equal to
        # it). Saying "CLEAN" here would invite a pointless merge, so it gets its
        # own verdict.
        report.verdict = "LANDED"
        return report

    verdict, paths, reason = merge_tree(repo, base_sha, sha)
    report.verdict = verdict
    report.conflicts = paths
    report.reason = reason or None
    return report


def normalise_only(values: Iterable[str], remote: str) -> List[str]:
    out: List[str] = []
    for raw in values:
        name = raw.strip()
        for prefix in (f"refs/remotes/{remote}/", f"{remote}/"):
            if name.startswith(prefix):
                name = name[len(prefix):]
        if name not in out:
            out.append(name)
    return out


def load_owners(path: Optional[Path]) -> Dict[str, Any]:
    """Owner map: {"authors": {email: owner}, "branches": {branch: owner}}."""
    data: Dict[str, Any] = {"authors": {}, "branches": {}}
    if path is None or not path.is_file():
        return data
    try:
        loaded = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise GateError(f"cannot read owners file {path}: {exc}")
    if isinstance(loaded.get("authors"), dict):
        data["authors"] = {str(k).lower(): str(v) for k, v in loaded["authors"].items()}
    if isinstance(loaded.get("branches"), dict):
        data["branches"] = {str(k): str(v) for k, v in loaded["branches"].items()}
    return data


def assign_owner(report: BranchReport, owners: Dict[str, Any]) -> None:
    override = owners["branches"].get(report.branch)
    if override:
        report.owner, report.owner_source = override, "branch override"
        return
    email = (report.author_email or "").lower()
    if email and email in owners["authors"]:
        report.owner, report.owner_source = owners["authors"][email], "tip author"
        return
    if email:
        report.owner, report.owner_source = email, "tip author (unmapped)"


# --------------------------------------------------------------------------
# Rendering
# --------------------------------------------------------------------------


def human_table(reports: Sequence[BranchReport], show_landed: bool = False) -> str:
    rows = [r for r in reports if show_landed or r.verdict != "LANDED"]
    if not rows:
        return "(no branches with commits ahead of the base)"
    width = max(len(r.branch) for r in rows)
    width = min(max(width, 12), 52)
    header = f"{'branch':<{width}}  {'tip':<12}  {'ahead':>5}  {'behind':>6}  {'has main':<8}  {'last commit':<20}  verdict"
    lines = [header, "-" * len(header)]
    for r in sorted(rows, key=lambda r: (VERDICT_ORDER.get(r.verdict, 9), r.branch)):
        tip = r.short_tip or "-"
        ahead = "-" if r.ahead is None else str(r.ahead)
        behind = "-" if r.behind is None else str(r.behind)
        has_main = "-" if r.contains_main is None else ("yes" if r.contains_main else "no")
        when = (r.last_commit or "-")[:19].replace("T", " ")
        verdict = r.verdict
        if r.verdict == "CONFLICT" and r.conflicts:
            verdict = f"CONFLICT ({len(r.conflicts)} path{'s' if len(r.conflicts) != 1 else ''})"
        lines.append(
            f"{r.branch:<{width}}  {tip:<12}  {ahead:>5}  {behind:>6}  {has_main:<8}  {when:<20}  {verdict}"
        )
        if r.verdict == "CONFLICT":
            for path in r.conflicts:
                lines.append(f"{'':<{width}}  {'':<12}  {'':>5}  {'':>6}  {'':<8}  {'':<20}    {path}")
        elif r.verdict == "UNKNOWN" and r.reason:
            lines.append(f"{'':<{width}}  {'':<12}  {'':>5}  {'':>6}  {'':<8}  {'':<20}    {r.reason}")
    return "\n".join(lines)


def summarise(reports: Sequence[BranchReport]) -> Dict[str, int]:
    summary = {"total": len(reports), "conflict": 0, "clean": 0, "landed": 0, "unknown": 0}
    for r in reports:
        key = {"CONFLICT": "conflict", "CLEAN": "clean", "LANDED": "landed"}.get(r.verdict, "unknown")
        summary[key] += 1
    return summary


def md_escape(text: str) -> str:
    return text.replace("|", "\\|")


def generated_section(
    reports: Sequence[BranchReport],
    base: str,
    base_sha: str,
    generated_at: str,
    include_landed: bool,
) -> str:
    summary = summarise(reports)
    rows = [r for r in reports if include_landed or r.verdict != "LANDED"]
    rows.sort(key=lambda r: (VERDICT_ORDER.get(r.verdict, 9), r.branch))
    out: List[str] = []
    out.append(BEGIN_MARKER)
    out.append("")
    out.append(
        f"Generated by `python3 tools/merge_gate.py --write-doc docs/ops/MERGE-QUEUE.md` at "
        f"{generated_at} against `{base}` @ `{base_sha[:12]}`. Do not edit below this marker by hand: "
        "rerun the tool."
    )
    out.append("")
    out.append(
        f"**{summary['conflict']} conflicted · {summary['clean']} clean · "
        f"{summary['landed']} already landed · {summary['unknown']} unknown** "
        f"(of {summary['total']} branches under the watched prefixes)"
    )
    if summary["landed"] and not include_landed:
        out.append("")
        out.append(
            "Branches with nothing ahead of main (already landed, or an abandoned name) are counted "
            "above and not listed; add `--include-landed` to see them."
        )
    out.append("")
    out.append("| branch | tip | ahead | behind | has main | last commit | verdict |")
    out.append("|---|---|---:|---:|---|---|---|")
    for r in rows:
        has_main = "-" if r.contains_main is None else ("yes" if r.contains_main else "no")
        verdict = r.verdict
        if r.verdict == "CONFLICT":
            verdict = "**CONFLICT**"
        elif r.verdict == "UNKNOWN":
            verdict = "UNKNOWN"
        out.append(
            "| `{branch}` | `{tip}` | {ahead} | {behind} | {has_main} | {when} | {verdict} |".format(
                branch=md_escape(r.branch),
                tip=(r.short_tip or "-"),
                ahead="-" if r.ahead is None else r.ahead,
                behind="-" if r.behind is None else r.behind,
                has_main=has_main,
                when=(r.last_commit or "-")[:10],
                verdict=verdict,
            )
        )
    out.append("")
    out.append("### Conflicted paths, branch by branch")
    out.append("")
    conflicted = [r for r in rows if r.verdict == "CONFLICT"]
    if not conflicted:
        out.append("Nothing conflicts with the base right now.")
    for r in conflicted:
        out.append(f"- `{r.branch}` — " + ", ".join(f"`{md_escape(p)}`" for p in r.conflicts))
    out.append("")
    out.append("### Blockers: who must act")
    out.append("")
    if not conflicted:
        out.append("No blocker: every branch with commits ahead of main merges cleanly today.")
    for r in conflicted:
        owner = r.owner or "unassigned"
        basis = f" ({r.owner_source})" if r.owner and r.owner_source else ""
        paths = ", ".join(f"`{md_escape(p)}`" for p in r.conflicts) or "conflict"
        out.append(
            f"- `{md_escape(r.branch)}` — {paths}; {r.ahead} commit(s) ahead, {r.behind} behind. "
            f"Owner to act: **{owner}**{basis}: rebase onto `{base}` and force-push the branch, "
            "or close it if the work has moved."
        )
    out.append("")
    out.append(END_MARKER)
    return "\n".join(out)


def write_doc(path: Path, section: str) -> None:
    if not path.is_file():
        raise GateError(
            f"{path} does not exist; create it with the {BEGIN_MARKER} and {END_MARKER} markers first"
        )
    text = path.read_text(encoding="utf-8")
    begin = text.find(BEGIN_MARKER)
    end = text.find(END_MARKER)
    if begin < 0 or end < 0 or end < begin:
        raise GateError(f"{path} has no {BEGIN_MARKER} … {END_MARKER} block to replace")
    new_text = text[:begin] + section + text[end + len(END_MARKER):]
    if new_text != text:
        path.write_text(new_text, encoding="utf-8")


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------


def parse_args(argv: Optional[Sequence[str]] = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Merge readiness for every remote branch under feat/ fix/ docs/ test/ integ/ ops/ bugfix/.",
        epilog="Exit codes: 0 ok, 1 internal error, 2 --fail-on-conflict found a conflict, 3 cannot determine.",
    )
    parser.add_argument("--repo", default=".", help="path inside the repository (default: current directory)")
    parser.add_argument("--base", default=DEFAULT_BASE, help=f"base ref to merge into (default {DEFAULT_BASE})")
    parser.add_argument("--remote", default=DEFAULT_REMOTE, help=f"remote whose branches are judged (default {DEFAULT_REMOTE})")
    parser.add_argument("--prefix", action="append", default=None,
                        help="branch prefix to include (repeatable; replaces the default set)")
    parser.add_argument("--only", action="append", default=[], metavar="BRANCH",
                        help="judge only this branch (repeatable; accepts feat/x, origin/feat/x or a full ref)")
    parser.add_argument("--json", action="store_true", help="machine-readable report on stdout")
    parser.add_argument("--fail-on-conflict", action="store_true",
                        help="exit 2 when any reported branch conflicts")
    parser.add_argument("--include-landed", action="store_true",
                        help="also list branches with nothing ahead of the base")
    parser.add_argument("--owners", default=None,
                        help="owner map JSON (default: docs/ops/merge-gate-owners.json when present)")
    parser.add_argument("--write-doc", default=None, metavar="PATH",
                        help=f"replace the {BEGIN_MARKER} block in this markdown file")
    return parser.parse_args(argv)


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = parse_args(argv)
    try:
        repo = repo_root(Path(args.repo).resolve())
        check_git_capability(repo)
        base_sha = resolve_base(repo, args.base)
        prefixes = tuple(args.prefix) if args.prefix else DEFAULT_PREFIXES
        only = normalise_only(args.only, args.remote)

        if only:
            branches = only
        else:
            branches = list_branches(repo, args.remote, prefixes)
            if not branches:
                raise GateError(
                    f"no branches under {', '.join(prefixes)} on remote {args.remote!r} "
                    "(git fetch first?)"
                )

        owners_path = Path(args.owners) if args.owners else (repo / "docs/ops/merge-gate-owners.json")
        owners = load_owners(owners_path)

        reports = [inspect_branch(repo, args.remote, branch, base_sha) for branch in branches]
        for report in reports:
            assign_owner(report, owners)

        missing = [r.branch for r in reports if r.verdict == "UNKNOWN" and r.reason and "missing" in (r.reason or "")]
        if only and missing:
            raise GateError(
                "named branch(es) not present on the remote: " + ", ".join(missing)
                + " (git fetch first?)"
            )

        summary = summarise(reports)
        generated_at = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M UTC")

        if args.write_doc:
            section = generated_section(reports, args.base, base_sha, generated_at, args.include_landed)
            write_doc(Path(args.write_doc), section)
            if not args.json:
                print(f"wrote {args.write_doc} ({summary['conflict']} conflicted, {summary['clean']} clean, "
                      f"{summary['landed']} landed, {summary['unknown']} unknown)")

        if args.json:
            payload = {
                "tool": "merge_gate",
                "schema": 1,
                "generated_at": generated_at,
                "repo": str(repo),
                "base": args.base,
                "base_sha": base_sha,
                "remote": args.remote,
                "prefixes": list(prefixes),
                "summary": summary,
                "branches": [r.to_json() for r in sorted(
                    reports, key=lambda r: (VERDICT_ORDER.get(r.verdict, 9), r.branch))],
            }
            print(json.dumps(payload, indent=2))
        elif not args.write_doc:
            print(f"base {args.base} @ {base_sha[:12]}  ({generated_at})")
            print(human_table(reports, show_landed=args.include_landed))
            print()
            print(
                f"{summary['conflict']} conflicted, {summary['clean']} clean, "
                f"{summary['landed']} already landed, {summary['unknown']} unknown "
                f"of {summary['total']} branches"
            )

        if args.fail_on_conflict and summary["conflict"]:
            if not args.json and not args.write_doc:
                print("fail-on-conflict: at least one branch conflicts with the base", file=sys.stderr)
            return EXIT_CONFLICT
        return EXIT_OK
    except GateError as exc:
        print(f"merge_gate: {exc}", file=sys.stderr)
        return EXIT_CANNOT


if __name__ == "__main__":
    sys.exit(main())
