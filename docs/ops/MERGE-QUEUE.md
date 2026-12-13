# Merge queue

Every remote branch under `feat/ fix/ docs/ test/ integ/ ops/ bugfix/`, judged against `origin/main`,
in one command:

```sh
git fetch origin && python3 tools/merge_gate.py
```

This page is a **rendered view**, not a hand-maintained list: the table and the blocker lines below
the marker are produced by `python3 tools/merge_gate.py --write-doc docs/ops/MERGE-QUEUE.md`. Editing
them by hand is lost work — rerun the tool. The only hand-maintained input is
[`merge-gate-owners.json`](merge-gate-owners.json) (who must act).

## The order rule in force

When more than one branch is ready, this is the order they land in. It is a rule about *knowledge*,
not about politeness, and it is what keeps a green main:

1. **An interface or spec lands before the code that consumes it.** If consumers merge first, main
   carries callers of a contract that does not exist yet: every reader after that sees a broken tree
   and cannot tell whose change is at fault. Spec/contract branches (`docs/`, `core/` interfaces,
   frozen DTOs) go first, and their consumers rebase onto that.
2. **A test harness lands before or with the service it tests.** A harness merged ahead of its service
   is red on main by construction; a service merged ahead of its harness quietly loses its proof. Ship
   them together, or harness first, never service first.
3. **Two branches touching the same file land sequentially, and the second is rebased** — never
   interleaved, never "both look fine in isolation". This tool reports the *textual* conflict; two
   branches that both merge cleanly against main can still collide with each other once the first one
   lands. The second branch rebases after the first merge, and its owner re-runs the tests the second
   time round.

## What a verdict means, and what it does not

| Verdict | Meaning |
|---|---|
| `CLEAN` | `git merge-tree --write-tree origin/main <branch>` produced a tree with no conflicted paths: this branch can be merged today. |
| `CONFLICT` | The merge produces conflicted paths, listed exactly. Those paths are the blockers; rebase the branch (or close it). |
| `LANDED` | Nothing ahead of `origin/main`: already merged, or an abandoned name. Counted, not listed. |
| `UNKNOWN` | The tool cannot answer: the commit is not fetched locally, the ref is gone, or git refused the merge. The reason is printed, never guessed. |

Honest caveats, because a merge gate that overstates itself is worse than none:

- **The refs are local.** The tool never fetches (it must not mutate the repo). `git fetch` first, or
  you are judging yesterday's queue. Every row's tip SHA is shown so a stale read is visible.
- **`equal behind` and `contains main` are the same fact told twice.** A branch that contains main was
  cut from it (or rebased onto it) and needs no rebase to merge; a branch that does not contain main
  merges into it *with* a merge commit, which is fine but is not the same shape of change.
- **A clean textual merge is not a correctness proof.** Conflicts are found by content; semantic
  collisions (same file, different intent, two branches that both merge cleanly today but not with
  each other) are still a reviewer's job. Rule 3 above exists for exactly that.
- **`merge-tree --write-tree` writes objects.** Unreferenced tree/blob objects land in `.git/objects`
  on the machine that runs it — that is how the verdict is computed without a worktree. Refs, `HEAD`,
  the index and the working tree are untouched, and git's own prune/gc collects the objects. Nothing
  needs cleaning up, and no branch is ever checked out.
- **`owner` is evidence, not an assignment.** It is the branch tip's commit author, resolved through
  `merge-gate-owners.json`, unless that file overrides the branch. Whoever is actually free to do the
  rebase should act on it.

Exit codes (scriptable): `0` ran fine, `1` internal error, `2` `--fail-on-conflict` found a conflict,
`3` cannot determine (not a repo, base missing, git older than 2.38, unknown `--only` branch, doc
without markers).

## Why this is not in CI

CI is the wrong home for this report, on purpose and for reasons that would make it lie:

- **A workflow only sees what it fetched.** `actions/checkout` for a push fetches that one ref; this
  tool needs *every* branch's tip plus main to judge the queue. A `fetch` of all 272 branch refs on
  every push is minutes of network for a page nobody reads mid-push.
- **The queue is a repo-level snapshot, not a property of the branch under test.** A per-push CI job
  would report "0 conflicted, 0 clean" for the usual case and teach people the page is wrong.
- **It would need write access to publish.** The generated doc lives in the repo; a CI job that
  rewrites and commits it on every push is a bot loop, a merge conflict generator, and a source of
  main pushes nobody asked for.
- **It is not a gate.** The gate for a branch is that branch's own tests; this page answers "what
  order do we land things in today", which is a human/agent decision made before merging.

What it costs instead: one local `python3 tools/merge_gate.py` (about 2 s for 272 branches, no build,
no dependencies), and one `--write-doc` when the page should be refreshed. If this ever should be
automatic, the right shape is a nightly job that uploads the JSON as a build artifact (no commit), not
a per-push step.

<!-- BEGIN GENERATED:merge-gate -->

Generated by `python3 tools/merge_gate.py --write-doc docs/ops/MERGE-QUEUE.md` at 2026-12-13 01:09 UTC against `origin/main` @ `610153fa6412`. Do not edit below this marker by hand: rerun the tool.

**32 conflicted · 29 clean · 216 already landed · 0 unknown** (of 277 branches under the watched prefixes)

Branches with nothing ahead of main (already landed, or an abandoned name) are counted above and not listed; add `--include-landed` to see them.

| branch | tip | ahead | behind | has main | last commit | verdict |
|---|---|---:|---:|---|---|---|
| `bugfix/server-web-hardening` | `ebf1100669b2` | 8 | 139 | no | 2026-12-13 | **CONFLICT** |
| `bugfix/wire-parity-hunt` | `0c807eabd253` | 1 | 34 | no | 2026-12-13 | **CONFLICT** |
| `docs/uplink-api-contract` | `a27d522efef6` | 1 | 237 | no | 2026-12-12 | **CONFLICT** |
| `feat/android-a11y-parity` | `d6b92bd00ed7` | 1 | 48 | no | 2026-12-13 | **CONFLICT** |
| `feat/android-cal4-recorder` | `bbc15117f522` | 1 | 103 | no | 2026-12-13 | **CONFLICT** |
| `feat/android-low9-notifications` | `415bf0b46364` | 5 | 477 | no | 2026-12-12 | **CONFLICT** |
| `feat/android-netloc-wire` | `d86e00f70b6b` | 1 | 219 | no | 2026-12-12 | **CONFLICT** |
| `feat/android-onboarding-username` | `44425315ea4d` | 1 | 477 | no | 2026-12-12 | **CONFLICT** |
| `feat/android-radar3-loc` | `d44fb25db942` | 1 | 224 | no | 2026-12-12 | **CONFLICT** |
| `feat/android-redesign2` | `b3c860207af6` | 3 | 377 | no | 2026-12-12 | **CONFLICT** |
| `feat/android-sat2b` | `4536ab27d0d5` | 1 | 275 | no | 2026-12-12 | **CONFLICT** |
| `feat/ios-low1-arrow` | `b43db4bdf3df` | 2 | 406 | no | 2026-12-12 | **CONFLICT** |
| `feat/ios-low2-pairing` | `db0db22fab8d` | 6 | 442 | no | 2026-12-12 | **CONFLICT** |
| `feat/ios-netloc` | `373717c84aa2` | 1 | 247 | no | 2026-12-12 | **CONFLICT** |
| `feat/judges-showcase` | `2503a58d29b4` | 1 | 373 | no | 2026-12-12 | **CONFLICT** |
| `feat/judges-showcase-ownmap` | `d976c99b99c5` | 1 | 22 | no | 2026-12-13 | **CONFLICT** |
| `feat/judges-web-reporting-mockups` | `588860f31bf2` | 10 | 103 | no | 2026-12-13 | **CONFLICT** |
| `feat/loc-fuse-ui` | `2ec266346d74` | 3 | 77 | no | 2026-12-13 | **CONFLICT** |
| `feat/org-android` | `ae8502cbcf45` | 1 | 139 | no | 2026-12-13 | **CONFLICT** |
| `feat/org-desk-a11y` | `65d89caa7961` | 4 | 139 | no | 2026-12-13 | **CONFLICT** |
| `feat/org-ios` | `f544b73961d4` | 1 | 139 | no | 2026-12-13 | **CONFLICT** |
| `feat/org-web-desk` | `be0de799f0e5` | 3 | 139 | no | 2026-12-13 | **CONFLICT** |
| `feat/redesign3-android-rebase` | `27c7d56deaca` | 1 | 189 | no | 2026-12-13 | **CONFLICT** |
| `feat/redesign3-android-rebase-v2` | `bcea4197b5db` | 1 | 183 | no | 2026-12-13 | **CONFLICT** |
| `feat/relay-sim` | `82a40ad1fab1` | 1 | 337 | no | 2026-12-12 | **CONFLICT** |
| `feat/report-3venues-android` | `2d8f5dda0843` | 1 | 48 | no | 2026-12-13 | **CONFLICT** |
| `feat/report-3venues-android-v2` | `7180796c3bf9` | 8 | 31 | no | 2026-12-13 | **CONFLICT** |
| `fix/android-bt-receiver-exported` | `6e7f1d943564` | 1 | 284 | no | 2026-12-12 | **CONFLICT** |
| `fix/auditx-release-leak-sweep` | `20251b2d3a24` | 1 | 183 | no | 2026-12-13 | **CONFLICT** |
| `fix/ios-low2-sas-prompt` | `34abc2725cb3` | 8 | 442 | no | 2026-12-12 | **CONFLICT** |
| `fix/loc-far-indoor-wip` | `1426e2e49f62` | 1 | 120 | no | 2026-12-13 | **CONFLICT** |
| `test/org-conformance` | `c53b2671f2e3` | 1 | 127 | no | 2026-12-13 | **CONFLICT** |
| `bugfix/android-lifecycle-hunt` | `9914ad46242e` | 5 | 42 | no | 2026-12-13 | CLEAN |
| `bugfix/ios-concurrency-hunt` | `1140259a4848` | 1 | 42 | no | 2026-12-13 | CLEAN |
| `docs/final-idea-overview` | `f8cfc2c6d17c` | 1 | 442 | no | 2026-12-12 | CLEAN |
| `docs/organizer-platform-spec` | `ff6ffd91c1d3` | 4 | 35 | no | 2026-12-13 | CLEAN |
| `docs/radar-precision-research` | `f8a3b28e4768` | 1 | 48 | no | 2026-12-13 | CLEAN |
| `docs/uwb-ranging-spec` | `ce2ac881baa5` | 1 | 6 | no | 2026-12-13 | CLEAN |
| `feat/android-uwb-radar-edb9c2c7` | `547b20a4efaa` | 1 | 383 | no | 2026-12-12 | CLEAN |
| `feat/ci-path-filters` | `7dba72b51cf5` | 1 | 499 | no | 2026-12-12 | CLEAN |
| `feat/demo-pipeline` | `8a8bcb752c2b` | 5 | 13 | no | 2026-12-13 | CLEAN |
| `feat/embeddings-research` | `c2cd8f9e61a4` | 1 | 209 | no | 2026-12-12 | CLEAN |
| `feat/halo-bounds-core-ios` | `8519a8b0c6fd` | 1 | 98 | no | 2026-12-13 | CLEAN |
| `feat/meet2-tap-debounce` | `166a929d9454` | 1 | 189 | no | 2026-12-13 | CLEAN |
| `feat/org-android-frames` | `e599f17f361b` | 1 | 35 | no | 2026-12-13 | CLEAN |
| `feat/org-backend` | `049339c2a189` | 3 | 139 | no | 2026-12-13 | CLEAN |
| `feat/org-ios-frames` | `59dfd32e692c` | 5 | 48 | no | 2026-12-13 | CLEAN |
| `feat/org-seed` | `2fa7cd5f4b32` | 1 | 123 | no | 2026-12-13 | CLEAN |
| `feat/organizer-embeddings-provider` | `919eb39eb90c` | 2 | 209 | no | 2026-12-12 | CLEAN |
| `feat/report-3venues-core` | `862c1f712422` | 4 | 2 | no | 2026-12-13 | CLEAN |
| `feat/spec-te2-session` | `85aad73f3eb9` | 7 | 297 | no | 2026-12-12 | CLEAN |
| `feat/te0-relay-sim` | `d464d8b9047f` | 1 | 352 | no | 2026-12-12 | CLEAN |
| `feat/uwb-capability-contract` | `1c028c8b7060` | 1 | 209 | no | 2026-12-13 | CLEAN |
| `feat/web-demo-single-file` | `e025af43ecf0` | 2 | 353 | no | 2026-12-12 | CLEAN |
| `fix/android-permission-copy` | `4193f39e0c38` | 1 | 62 | no | 2026-12-13 | CLEAN |
| `fix/audit3-android` | `dcc3279c379a` | 1 | 183 | no | 2026-12-13 | CLEAN |
| `fix/ios-duplicate-added-banner` | `5312ab1df13d` | 1 | 395 | no | 2026-12-12 | CLEAN |
| `fix/meet2-debounce-recover` | `491751fe37c1` | 1 | 157 | no | 2026-12-13 | CLEAN |
| `fix/meet2-tap-card` | `01d29bcff661` | 1 | 366 | no | 2026-12-12 | CLEAN |
| `ops/org-deploy-kit` | `a5464e11edd5` | 1 | 35 | no | 2026-12-13 | CLEAN |
| `test/org-conformance-device` | `8ec7f9fda35a` | 4 | 35 | no | 2026-12-13 | CLEAN |

### Conflicted paths, branch by branch

- `bugfix/server-web-hardening` — `.github/workflows/ci.yml`, `deploy/uplink/RUNBOOK.md`
- `bugfix/wire-parity-hunt` — `tools/parity/parity.test.mjs`
- `docs/uplink-api-contract` — `docs/ops/UPLINK-API.md`
- `feat/android-a11y-parity` — `android/app/src/main/java/org/linkup/app/MainActivity.kt`, `android/app/src/main/java/org/linkup/app/map/FestivalMapView.kt`
- `feat/android-cal4-recorder` — `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt`
- `feat/android-low9-notifications` — `android/app/src/main/java/org/linkup/app/MainActivity.kt`, `android/app/src/main/java/org/linkup/app/ble/FirstRunSequencer.kt`, `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt`, `android/app/src/main/java/org/linkup/app/ble/NotificationPolicy.kt`, `android/app/src/main/java/org/linkup/app/ble/PairedFriendStore.kt`, `android/app/src/main/java/org/linkup/app/ble/PeerSessionRegistry.kt`, `android/app/src/main/java/org/linkup/app/ui/ConversationNavState.kt`, `android/app/src/test/java/org/linkup/app/ConversationNavigationTest.kt`, `android/app/src/test/java/org/linkup/app/ble/FirstRunSequencerTest.kt`, `docs/TEST_MATRIX.md`
- `feat/android-netloc-wire` — `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt`, `android/app/src/main/java/org/linkup/app/ble/NetLocClient.kt`, `android/app/src/test/java/org/linkup/app/ble/NetLocClientTest.kt`
- `feat/android-onboarding-username` — `android/app/src/main/java/org/linkup/app/MainActivity.kt`, `android/app/src/main/java/org/linkup/app/ble/LocalIdentityStore.kt`
- `feat/android-radar3-loc` — `android/app/src/main/AndroidManifest.xml`, `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt`
- `feat/android-redesign2` — `android/app/src/main/java/org/linkup/app/MainActivity.kt`, `android/app/src/main/java/org/linkup/app/ui/RadarCanvasView.kt`, `android/app/src/main/java/org/linkup/app/ui/theme/LinkUpTheme.kt`, `android/app/src/test/java/org/linkup/app/ui/theme/LinkUpThemeTest.kt`
- `feat/android-sat2b` — `android/app/src/main/java/org/linkup/app/map/FestivalMapView.kt`
- `feat/ios-low1-arrow` — `ios/LinkUp/Protocol/LocationSharingEngine.swift`
- `feat/ios-low2-pairing` — `ios/LinkUp/AppState.swift`, `ios/LinkUp/Protocol/PairingCrypto.swift`, `ios/LinkUp/Protocol/RelayEngine.swift`, `ios/LinkUp/Views/MessagesView.swift`, `ios/LinkUpTests/QRScannerTests.swift`
- `feat/ios-netloc` — `ios/LinkUp/AppState.swift`
- `feat/judges-showcase` — `judges-showcase/README.md`, `judges-showcase/index.html`, `judges-showcase/styles.css`
- `feat/judges-showcase-ownmap` — `judges-showcase/README.md`, `judges-showcase/index.html`, `judges-showcase/styles.css`, `tools/showcase/render_venue_map.py`, `tools/showcase/test_render_venue_map.py`
- `feat/judges-web-reporting-mockups` — `judges-showcase/README.md`, `judges-showcase/index.html`, `judges-showcase/styles.css`
- `feat/loc-fuse-ui` — `android/app/src/main/java/org/linkup/app/MainActivity.kt`, `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt`, `android/app/src/main/java/org/linkup/app/ui/Radar6FindOverlay.kt`, `android/app/src/main/java/org/linkup/app/ui/Radar6FindView.kt`
- `feat/org-android` — `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt`
- `feat/org-desk-a11y` — `.github/workflows/ci.yml`, `deploy/uplink/RUNBOOK.md`
- `feat/org-ios` — `ios/LinkUp/AppState.swift`, `ios/LinkUp/Views/SettingsView.swift`
- `feat/org-web-desk` — `.github/workflows/ci.yml`, `deploy/uplink/RUNBOOK.md`
- `feat/redesign3-android-rebase` — `android/app/src/main/java/org/linkup/app/MainActivity.kt`, `android/app/src/main/java/org/linkup/app/ui/theme/LinkUpTheme.kt`, `android/app/src/test/java/org/linkup/app/ui/theme/LinkUpThemeTest.kt`
- `feat/redesign3-android-rebase-v2` — `android/app/src/main/java/org/linkup/app/MainActivity.kt`, `android/app/src/main/java/org/linkup/app/ui/theme/LinkUpTheme.kt`, `android/app/src/test/java/org/linkup/app/ui/theme/LinkUpThemeTest.kt`
- `feat/relay-sim` — `core/relay/sim.mjs`, `docs/research/relay-sim-results.md`
- `feat/report-3venues-android` — `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt`
- `feat/report-3venues-android-v2` — `.github/workflows/ci.yml`
- `fix/android-bt-receiver-exported` — `android/app/src/main/java/org/linkup/app/MainActivity.kt`
- `fix/auditx-release-leak-sweep` — `.github/workflows/ci.yml`, `android/README.md`, `android/app/src/main/java/org/linkup/app/ble/LogV1.kt`, `docs/release-leaks.md`, `tools/release_leak_sweep.py`
- `fix/ios-low2-sas-prompt` — `ios/LinkUp/AppState.swift`, `ios/LinkUp/Logging/EventLogger.swift`, `ios/LinkUp/Protocol/PairingCrypto.swift`, `ios/LinkUp/Protocol/RelayEngine.swift`, `ios/LinkUp/Views/MessagesView.swift`, `ios/LinkUp/Views/PairingPromptOverlay.swift`, `ios/LinkUpTests/LogV1Tests.swift`, `ios/LinkUpTests/QRScannerTests.swift`
- `fix/loc-far-indoor-wip` — `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt`, `android/app/src/main/java/org/linkup/app/protocol/Radar6Model.kt`, `android/app/src/test/java/org/linkup/app/protocol/Radar6ModelTest.kt`, `core/radar/gen_radar3.mjs`, `core/radar/radar.mjs`, `core/radar/traces/radar6_vectors.json`, `ios/LinkUp/AppState.swift`, `ios/LinkUp/Signal/Radar6.swift`, `ios/LinkUpTests/Radar6VectorTests.swift`
- `test/org-conformance` — `.github/workflows/ci.yml`

### Blockers: who must act

- `bugfix/server-web-hardening` — `.github/workflows/ci.yml`, `deploy/uplink/RUNBOOK.md`; 8 commit(s) ahead, 139 behind. Owner to act: **teodor-mistral** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `bugfix/wire-parity-hunt` — `tools/parity/parity.test.mjs`; 1 commit(s) ahead, 34 behind. Owner to act: **teodor-mistral** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `docs/uplink-api-contract` — `docs/ops/UPLINK-API.md`; 1 commit(s) ahead, 237 behind. Owner to act: **ania-opencode** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/android-a11y-parity` — `android/app/src/main/java/org/linkup/app/MainActivity.kt`, `android/app/src/main/java/org/linkup/app/map/FestivalMapView.kt`; 1 commit(s) ahead, 48 behind. Owner to act: **teodor** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/android-cal4-recorder` — `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt`; 1 commit(s) ahead, 103 behind. Owner to act: **teodor-extra1** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/android-low9-notifications` — `android/app/src/main/java/org/linkup/app/MainActivity.kt`, `android/app/src/main/java/org/linkup/app/ble/FirstRunSequencer.kt`, `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt`, `android/app/src/main/java/org/linkup/app/ble/NotificationPolicy.kt`, `android/app/src/main/java/org/linkup/app/ble/PairedFriendStore.kt`, `android/app/src/main/java/org/linkup/app/ble/PeerSessionRegistry.kt`, `android/app/src/main/java/org/linkup/app/ui/ConversationNavState.kt`, `android/app/src/test/java/org/linkup/app/ConversationNavigationTest.kt`, `android/app/src/test/java/org/linkup/app/ble/FirstRunSequencerTest.kt`, `docs/TEST_MATRIX.md`; 5 commit(s) ahead, 477 behind. Owner to act: **calin** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/android-netloc-wire` — `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt`, `android/app/src/main/java/org/linkup/app/ble/NetLocClient.kt`, `android/app/src/test/java/org/linkup/app/ble/NetLocClientTest.kt`; 1 commit(s) ahead, 219 behind. Owner to act: **calin** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/android-onboarding-username` — `android/app/src/main/java/org/linkup/app/MainActivity.kt`, `android/app/src/main/java/org/linkup/app/ble/LocalIdentityStore.kt`; 1 commit(s) ahead, 477 behind. Owner to act: **teodor** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/android-radar3-loc` — `android/app/src/main/AndroidManifest.xml`, `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt`; 1 commit(s) ahead, 224 behind. Owner to act: **cleo** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/android-redesign2` — `android/app/src/main/java/org/linkup/app/MainActivity.kt`, `android/app/src/main/java/org/linkup/app/ui/RadarCanvasView.kt`, `android/app/src/main/java/org/linkup/app/ui/theme/LinkUpTheme.kt`, `android/app/src/test/java/org/linkup/app/ui/theme/LinkUpThemeTest.kt`; 3 commit(s) ahead, 377 behind. Owner to act: **calin** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/android-sat2b` — `android/app/src/main/java/org/linkup/app/map/FestivalMapView.kt`; 1 commit(s) ahead, 275 behind. Owner to act: **rares** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/ios-low1-arrow` — `ios/LinkUp/Protocol/LocationSharingEngine.swift`; 2 commit(s) ahead, 406 behind. Owner to act: **cleo** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/ios-low2-pairing` — `ios/LinkUp/AppState.swift`, `ios/LinkUp/Protocol/PairingCrypto.swift`, `ios/LinkUp/Protocol/RelayEngine.swift`, `ios/LinkUp/Views/MessagesView.swift`, `ios/LinkUpTests/QRScannerTests.swift`; 6 commit(s) ahead, 442 behind. Owner to act: **cleo** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/ios-netloc` — `ios/LinkUp/AppState.swift`; 1 commit(s) ahead, 247 behind. Owner to act: **pricop** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/judges-showcase` — `judges-showcase/README.md`, `judges-showcase/index.html`, `judges-showcase/styles.css`; 1 commit(s) ahead, 373 behind. Owner to act: **teodor** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/judges-showcase-ownmap` — `judges-showcase/README.md`, `judges-showcase/index.html`, `judges-showcase/styles.css`, `tools/showcase/render_venue_map.py`, `tools/showcase/test_render_venue_map.py`; 1 commit(s) ahead, 22 behind. Owner to act: **teodor-mistral** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/judges-web-reporting-mockups` — `judges-showcase/README.md`, `judges-showcase/index.html`, `judges-showcase/styles.css`; 10 commit(s) ahead, 103 behind. Owner to act: **ania-opencode** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/loc-fuse-ui` — `android/app/src/main/java/org/linkup/app/MainActivity.kt`, `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt`, `android/app/src/main/java/org/linkup/app/ui/Radar6FindOverlay.kt`, `android/app/src/main/java/org/linkup/app/ui/Radar6FindView.kt`; 3 commit(s) ahead, 77 behind. Owner to act: **cleo** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/org-android` — `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt`; 1 commit(s) ahead, 139 behind. Owner to act: **teodor** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/org-desk-a11y` — `.github/workflows/ci.yml`, `deploy/uplink/RUNBOOK.md`; 4 commit(s) ahead, 139 behind. Owner to act: **teodor-extra7** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/org-ios` — `ios/LinkUp/AppState.swift`, `ios/LinkUp/Views/SettingsView.swift`; 1 commit(s) ahead, 139 behind. Owner to act: **teodor-extra3** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/org-web-desk` — `.github/workflows/ci.yml`, `deploy/uplink/RUNBOOK.md`; 3 commit(s) ahead, 139 behind. Owner to act: **teodor-extra8** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/redesign3-android-rebase` — `android/app/src/main/java/org/linkup/app/MainActivity.kt`, `android/app/src/main/java/org/linkup/app/ui/theme/LinkUpTheme.kt`, `android/app/src/test/java/org/linkup/app/ui/theme/LinkUpThemeTest.kt`; 1 commit(s) ahead, 189 behind. Owner to act: **teodor-extra1** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/redesign3-android-rebase-v2` — `android/app/src/main/java/org/linkup/app/MainActivity.kt`, `android/app/src/main/java/org/linkup/app/ui/theme/LinkUpTheme.kt`, `android/app/src/test/java/org/linkup/app/ui/theme/LinkUpThemeTest.kt`; 1 commit(s) ahead, 183 behind. Owner to act: **teodor-extra1** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/relay-sim` — `core/relay/sim.mjs`, `docs/research/relay-sim-results.md`; 1 commit(s) ahead, 337 behind. Owner to act: **ania-opencode** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/report-3venues-android` — `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt`; 1 commit(s) ahead, 48 behind. Owner to act: **calin** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `feat/report-3venues-android-v2` — `.github/workflows/ci.yml`; 8 commit(s) ahead, 31 behind. Owner to act: **calin** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `fix/android-bt-receiver-exported` — `android/app/src/main/java/org/linkup/app/MainActivity.kt`; 1 commit(s) ahead, 284 behind. Owner to act: **calin** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `fix/auditx-release-leak-sweep` — `.github/workflows/ci.yml`, `android/README.md`, `android/app/src/main/java/org/linkup/app/ble/LogV1.kt`, `docs/release-leaks.md`, `tools/release_leak_sweep.py`; 1 commit(s) ahead, 183 behind. Owner to act: **teodor** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `fix/ios-low2-sas-prompt` — `ios/LinkUp/AppState.swift`, `ios/LinkUp/Logging/EventLogger.swift`, `ios/LinkUp/Protocol/PairingCrypto.swift`, `ios/LinkUp/Protocol/RelayEngine.swift`, `ios/LinkUp/Views/MessagesView.swift`, `ios/LinkUp/Views/PairingPromptOverlay.swift`, `ios/LinkUpTests/LogV1Tests.swift`, `ios/LinkUpTests/QRScannerTests.swift`; 8 commit(s) ahead, 442 behind. Owner to act: **pricop** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `fix/loc-far-indoor-wip` — `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt`, `android/app/src/main/java/org/linkup/app/protocol/Radar6Model.kt`, `android/app/src/test/java/org/linkup/app/protocol/Radar6ModelTest.kt`, `core/radar/gen_radar3.mjs`, `core/radar/radar.mjs`, `core/radar/traces/radar6_vectors.json`, `ios/LinkUp/AppState.swift`, `ios/LinkUp/Signal/Radar6.swift`, `ios/LinkUpTests/Radar6VectorTests.swift`; 1 commit(s) ahead, 120 behind. Owner to act: **teodor-mistral** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.
- `test/org-conformance` — `.github/workflows/ci.yml`; 1 commit(s) ahead, 127 behind. Owner to act: **teodor** (tip author): rebase onto `origin/main` and force-push the branch, or close it if the work has moved.

<!-- END GENERATED:merge-gate -->

## Reviewing the tool itself

```sh
python3 tools/test_merge_gate.py     # 21 cases, builds its own temporary repositories, no network
```

It asserts the classifier (clean, conflicted with exact paths, behind main, already landed, empty
repository, unknown branch) *and* the exit codes callers script against, and it verifies the tool is
read-only by comparing refs, `HEAD`, the index, the working tree and the worktree list before and after
a full run.
