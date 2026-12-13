# IOS-SCOPE-LINT — the Linux lane for `invalid redeclaration of 'X'`

Task `0c9926d0` · owner `teodor-mistral` · tools `tools/ios/swift_scope_lint.py`,
`tools/ios/swift_scope_gate.sh` · CI job `fixtures` (ubuntu-latest)

## 1. The defect this exists for

`feat/field-build-all` lost three Mac round trips to one error:

```
RadarUWBCoordinator.swift:422 error: invalid redeclaration of 'sigma'
```

It was a merge-only defect. `feat/uwb-measured-pitch` (`af75edab`) alone had one `let sigma` in
`bearingFix`; `feat/find-distance-truth` (`3957ad6`) alone had one `let sigma` in the same
function. Each branch was clean, the merge of the two was not (`b8996d3`), and `9dcb257` fixed it
by hand. No Linux lane could see it before this tool:

| check | sees it? | why |
|---|---|---|
| `swiftc -parse` | no | a name-binding error is not a syntax error |
| `swiftc -typecheck` | no | `import UIKit` fails before the body is reached |
| `grep` | no | `let sigma` is legal in every one of those files on its own |
| full Xcode build | yes | and that is the round trip this replaces |

## 2. What it does

`swift_scope_lint.py` masks comments and string literals, walks braces, and reports two plain
`let`/`var` statements that bind the same name in the same brace scope — the diagnostic Swift
emits as `invalid redeclaration`. It prints the same shape as the compiler, and on the historical
defect it prints the **same line number** the compiler did (`:422`, previous at `:403`).

It is deliberately conservative. A missed duplicate costs a Mac round trip; a false positive
costs the gate its credibility, so every suppression below wins ties against recall.

## 3. One command

```bash
tools/ios/swift_scope_gate.sh            # self-test + negative control + full ios/ scan
tools/ios/swift_scope_gate.sh --quiet    # same, only the phase-3 summary on stdout
```

Three phases, because a gate nobody has seen go red is decoration:

1. `--self-test` — 14 fixtures: the true positive, every deliberate suppression, and two that pin
   the reported line numbers.
2. negative control — a real product file with one binding duplicated **must** come back red
   (exit 1). If it comes back green the gate fails itself.
3. the real tree — every `.swift` under `ios/`, which must be clean.

Exit status: `0` clean, `1` duplicates found (or the negative control did not fire), `2` no
`python3` / no sources.

Needs `python3` only: no Swift toolchain, no Xcode, no network.

## 4. Proof it catches the historical defect

```bash
git show b8996d3:ios/LinkUp/Radar/RadarUWBCoordinator.swift > /tmp/red/b8996d3.swift
git show 9dcb257:ios/LinkUp/Radar/RadarUWBCoordinator.swift > /tmp/red/9dcb257.swift
python3 tools/ios/swift_scope_lint.py /tmp/red/b8996d3.swift   # RED
python3 tools/ios/swift_scope_lint.py /tmp/red/9dcb257.swift   # clean
```

Observed:

```text
$ python3 tools/ios/swift_scope_lint.py .../RadarUWBCoordinator.b8996d3.swift
.../RadarUWBCoordinator.b8996d3.swift:422: error: invalid redeclaration of 'sigma'
    note: 'sigma' previously declared here at line 403
swift_scope_lint: 1 file(s) scanned, FAIL          # exit 1

$ python3 tools/ios/swift_scope_lint.py .../RadarUWBCoordinator.9dcb257.swift
swift_scope_lint: 1 file(s) scanned, clean         # exit 0
```

## 5. Proof it does not cry wolf

Run against the trees that matter, with the file counts the tool actually reports:

```text
origin/feat/field-build-all 052cd7f : 214 file(s) scanned, clean
origin/feat/field-build-all b58495a : 214 file(s) scanned, clean   (tip, the build Ania is running)
origin/main                        : 164 file(s) scanned, clean
```

Zero findings. The task that requested this gate said "124 files" for `052cd7f`; the tree holds
214 `.swift` files under `ios/` (87 of them in `ios/LinkUpTests`), so that number was stale — the
scan covers all of them.

## 6. What it does not model

These are known misses, not bugs. Each one is a Mac round trip this gate will not save.

| Case | Reported? | Reason |
|---|---|---|
| Two `extension Foo { }` blocks each declaring `let x` | no | each `{` is its own brace scope; the collision is in the *type* scope, which needs a compiler |
| `let a = 1, a = 2` on one line | no | only the first identifier of a multi-binding statement is read |
| Duplicate `func f(x:)`, `struct Foo`, `typealias T` | no | type- and function-level redeclaration is out of scope; this tool only reads `let`/`var` |
| Same name in two live `#if` branches | no | suppressed on purpose: the common `#if DEBUG` / release pair is legal and far more frequent than the real collision |
| Duplicates introduced through closures, `for` bindings, `case let`, tuple destructuring | no | those scopes are not modelled at all |
| Same name in nested scopes (`if x { let a }` inside `func { let a }`) | no, correctly | legal in Swift, and reporting it would be a false positive |

`switch` case bodies *are* modelled: `case`/`default` each advance a scope id, so two
`case "Point": let coords` arms do not collide while two `let coords` in one arm do.

## 7. When it goes red

```text
ios/LinkUp/Radar/RadarUWBCoordinator.swift:422: error: invalid redeclaration of 'sigma'
    note: 'sigma' previously declared here at line 403
```

Read it exactly as the compiler's message: one of the two bindings has to go, or be renamed. This
usually means a merge brought in a second copy of a value another branch had already computed — take
the merge's intent from the surrounding code, not from the lint. Do not add an allowlist entry to
silence it; if the finding is genuinely wrong, the lint has a bug and the fixture list is where the
fix belongs.

## 8. CI wiring

`.github/workflows/ci.yml`, job `fixtures`, one step: `tools/ios/swift_scope_gate.sh`. It runs on
ubuntu-latest on every push and on every pull request to `main`, and the `changes` job already marks
`fixtures` true when `ios/`, `tools/` or the workflow itself changes. It is deliberately **not** in
the `ios` job: the whole point is to catch this before the Mac lane is spent on it.
