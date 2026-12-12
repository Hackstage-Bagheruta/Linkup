#!/usr/bin/env python3
"""Safe, dependency-audited path classifier for .github/workflows/ci.yml.

Determines which CI jobs (fixtures, android, ios) must run for a given GitHub
Actions event without third-party filter actions. Fails SAFE (runs all 3 jobs)
whenever the event is a push to main or git diff cannot determine changed files.
"""

from __future__ import annotations

import os
import subprocess
import sys
from typing import Dict, Iterable, List, Optional

# Files/prefixes that are shared contracts, canonical vectors, or CI control
# inputs consumed across fixtures + Android + iOS -> trigger ALL THREE jobs.
SHARED_PREFIXES = (
    "fixtures/",
    "core/signal/",
    "contracts/",
)
SHARED_EXACT = frozenset(
    {
        "docs/SPEC.md",
        "docs/spec_examples.py",
        ".github/workflows/ci.yml",
        "tools/ci_path_filter.py",
    }
)

# Job-specific prefixes/files derived from actual build & test inputs:
# - fixtures: docs/spec_examples.py, fixtures/**, core/signal/**, tools/**, docs/TEST_MATRIX.md
# - android:  android/** + shared (fixtures/map/nibiru.geojson, fixtures/*.json, core/signal/traces/*)
# - ios:      ios/** + shared (fixtures/map/nibiru.geojson, fixtures/*.json, core/signal/*)
FIXTURES_PREFIXES = ("tools/",)
FIXTURES_EXACT = frozenset({"docs/TEST_MATRIX.md"})
ANDROID_PREFIXES = ("android/",)
IOS_PREFIXES = ("ios/",)


def _norm(path: str) -> str:
    p = path.replace("\\", "/")
    while p.startswith("./"):
        p = p[2:]
    return p.lstrip("/")


def classify_paths(paths: Iterable[str]) -> Dict[str, bool]:
    """Return {fixtures, android, ios} booleans for a list of repo-relative paths."""
    run = {"fixtures": False, "android": False, "ios": False}
    for raw in paths:
        p = _norm(raw.strip())
        if not p:
            continue
        if p in SHARED_EXACT or p.startswith(SHARED_PREFIXES):
            return {"fixtures": True, "android": True, "ios": True}
        if p in FIXTURES_EXACT or p.startswith(FIXTURES_PREFIXES):
            run["fixtures"] = True
        if p.startswith(ANDROID_PREFIXES):
            run["android"] = True
        if p.startswith(IOS_PREFIXES):
            run["ios"] = True
    return run


def compute_git_changed_files(
    event_name: str,
    ref: str,
    base_ref: str = "main",
    cwd: Optional[str] = None,
) -> Optional[List[str]]:
    """Compute changed files vs merge-base. Returns None to signal fail-safe run-all."""
    if event_name == "push" and ref == "refs/heads/main":
        return None

    target_branch = base_ref.strip() if event_name == "pull_request" and base_ref.strip() else "main"
    base_spec = f"origin/{target_branch}"

    # Verify target ref exists; if missing (e.g. shallow clone) or git unavailable, fail-safe -> run all.
    try:
        verify = subprocess.run(
            ["git", "rev-parse", "--verify", "--quiet", base_spec],
            cwd=cwd,
            capture_output=True,
            text=True,
        )
    except OSError:
        return None
    if verify.returncode != 0:
        return None

    # Three-dot diff (merge-base..HEAD) catches every file modified on a feature
    # branch or PR across multi-commit pushes, new branches, and force-pushes.
    try:
        diff = subprocess.run(
            ["git", "diff", "--name-only", f"{base_spec}...HEAD"],
            cwd=cwd,
            capture_output=True,
            text=True,
        )
    except OSError:
        return None
    if diff.returncode != 0:
        return None
    return [line.strip() for line in diff.stdout.splitlines() if line.strip()]


def evaluate_event(
    event_name: str,
    ref: str,
    base_ref: str = "main",
    changed_files: Optional[Iterable[str]] = None,
    cwd: Optional[str] = None,
) -> Dict[str, bool]:
    """Evaluate which CI jobs must run for a GitHub Actions event."""
    if event_name == "push" and ref == "refs/heads/main":
        return {"fixtures": True, "android": True, "ios": True}

    files = list(changed_files) if changed_files is not None else compute_git_changed_files(
        event_name=event_name,
        ref=ref,
        base_ref=base_ref,
        cwd=cwd,
    )
    if files is None:
        # Fail-safe: never silently drop checks if diff base is unavailable.
        return {"fixtures": True, "android": True, "ios": True}
    return classify_paths(files)


def main() -> int:
    event_name = os.environ.get("GITHUB_EVENT_NAME", "")
    ref = os.environ.get("GITHUB_REF", "")
    base_ref = os.environ.get("GITHUB_BASE_REF", "main")

    result = evaluate_event(event_name=event_name, ref=ref, base_ref=base_ref)
    lines = [f"{k}={'true' if v else 'false'}" for k, v in result.items()]
    for line in lines:
        print(line)

    gh_out = os.environ.get("GITHUB_OUTPUT")
    if gh_out:
        with open(gh_out, "a", encoding="utf-8") as fh:
            for line in lines:
                fh.write(line + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
