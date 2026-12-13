#!/usr/bin/env bash
# IOS-SCOPE-LINT (task 0c9926d0): the Linux lane for `error: invalid redeclaration of 'X'`.
#
# Why this exists: `feat/field-build-all` took three Mac round trips on a defect no Linux lane could
# see. Two branches each added their own `let sigma` to the same function in
# `ios/LinkUp/Radar/RadarUWBCoordinator.swift`; each branch alone was clean, the merge was not.
# `swiftc -parse` passes it (a name-binding error is not a syntax error) and `swiftc -typecheck` on
# this host cannot reach the body because `import UIKit` fails first. A full Xcode build was the only
# thing that caught it. This script catches the same class in seconds, on any host with python3.
#
# It is deliberately conservative - `swift_scope_lint.py` reports only plain `let`/`var` statements
# that begin a statement in the same brace scope, and skips `guard let`, `if let`, `for ... in`,
# closure parameters and `#if`/`#else` pairs. A duplicate it misses costs a Mac round trip; a false
# positive would cost the gate its credibility, so the suppressions win ties. docs/ops/IOS-SCOPE-LINT.md
# lists exactly what is and is not modelled.
#
# Three phases, because a gate nobody has seen go red is decoration:
#   1. --self-test        14 fixtures: the true positive, every suppression, and the line numbers.
#   2. negative control   a real product file with one binding duplicated MUST come back red.
#   3. the real tree      every .swift under ios/, must be clean (exit 1 if not).
#
# Usage:  tools/ios/swift_scope_gate.sh            # the whole gate
#         tools/ios/swift_scope_gate.sh --quiet    # phase 3 summary only
# Needs:  python3 (3.8+). No swift, no Xcode, no network.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
lint="$repo_root/tools/ios/swift_scope_lint.py"
quiet=false
[[ "${1:-}" == "--quiet" ]] && quiet=true

if ! command -v python3 >/dev/null 2>&1; then
    echo "FAIL no python3 on PATH" >&2
    exit 2
fi

work=${TMPDIR:-/tmp}/swift-scope-gate-$$
trap 'rm -rf "$work"' EXIT
mkdir -p "$work"

if [[ "$quiet" == false ]]; then
    echo "== 1/3 self-test (14 fixtures)"
    python3 "$lint" --self-test
else
    python3 "$lint" --self-test >/dev/null
fi

# Phase 2: a duplicate must be reported. The subject is a real product file, byte-identical apart
# from the two lines appended at file scope, so this exercises the same masking/scope code the real
# scan does rather than a hand-written fixture.
subject=$(cd "$repo_root" && find ios/LinkUp -name '*.swift' | sort | head -1)
if [[ -z "$subject" ]]; then
    echo "FAIL no Swift sources under ios/LinkUp in $repo_root" >&2
    exit 2
fi
probe="$work/$(basename "$subject")"
cp "$repo_root/$subject" "$probe"
printf '\nlet linkupScopeLintProbe = 1\nlet linkupScopeLintProbe = 2\n' >> "$probe"
status=0
python3 "$lint" "$probe" > "$work/control.out" 2>&1 || status=$?
if [[ $status -ne 1 ]] || ! grep -q "invalid redeclaration of 'linkupScopeLintProbe'" "$work/control.out"; then
    echo "FAIL negative control: a duplicated binding in $subject was not reported (exit $status)" >&2
    sed 's/^/  /' "$work/control.out" >&2
    exit 1
fi
if [[ "$quiet" == false ]]; then
    echo "== 2/3 negative control: a duplicated binding in $subject is reported"
    sed -n '1,2p' "$work/control.out" | sed 's/^/  /'
fi

echo "== 3/3 scan ios/"
python3 "$lint" "$repo_root/ios"
