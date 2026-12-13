#!/usr/bin/env bash
# IOS-UWB-FIELD-INSTALL self-test: drive tools/ios/uwb_field_install.sh END TO END on a Linux box.
#
# Why this exists: the wrapper's job is git - merge two branches into a throwaway local branch, refuse a
# dirty tree, refuse to push, restore the checkout, stop on an unready phone - and none of that needs Xcode.
# So unlike the Mac kit, this script is not mostly a printer on Linux: `uname`, `xcodegen`, `xcodebuild` and
# `xcrun` are stubbed, but `git` is REAL. Every case below runs against real throwaway repositories built
# from this checkout, so the merges, the conflict abort, the branch cleanup and the push refusal are
# executed, not simulated. A `git` shim in front of the real binary logs every invocation, which is how the
# "never pushes" claim is checked rather than asserted.
#
# What it still cannot prove: that Xcode accepts the kit's flags, that signing works, that devicectl installs
# on hardware, and what `devicectl` really puts in `developerModeStatus`/`lockState` (the device fixture
# encodes this script's reading of those keys - docs/ops/IOS-UWB-SPIKE-BUILD.md §5.2 names it as unverified).
#
# Usage:
#   tools/ios/uwb_field_install_selftest.sh                      # test the wrapper in this checkout
#   tools/ios/uwb_field_install_selftest.sh --wrapper <path>     # test another revision of it
# Exits 0 only if every check passes; prints PASS/FAIL per check and a summary.
set -uo pipefail

script_name=$(basename "${BASH_SOURCE[0]}")
self_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$self_dir/../.." && pwd)
under_test=$repo_root/tools/ios/uwb_field_install.sh
kit_src=$repo_root/tools/ios/xcodebuild_uwb_spike.sh
project_spec=$repo_root/ios/project.yml

if [ "${1:-}" = "--wrapper" ]; then
    [ $# -ge 2 ] || {
        printf '%s: error: --wrapper needs a path\n' "$script_name" >&2
        exit 2
    }
    under_test=$2
fi

for needed in "$under_test" "$kit_src" "$project_spec"; do
    [ -f "$needed" ] || {
        printf '%s: error: missing input: %s\n' "$script_name" "$needed" >&2
        exit 2
    }
done

command -v git >/dev/null 2>&1 || {
    printf '%s: error: git is not on PATH: this self-test needs real git\n' "$script_name" >&2
    exit 2
}
real_git=$(command -v git)

work=${TMPDIR:-/tmp}/uwb-field-install-selftest-$$
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/home"
stub_bin=$work/bin
git_log=$work/git.log
install_log=$work/install.log
build_log=$work/build.log
out=$work/out.txt
subject=$under_test
mkdir -p "$stub_bin"

# ---------------------------------------------------------------------------- stubs
# `uname` - the wrapper refuses a real run off macOS; the stub is what lets the real path run here.
cat >"$stub_bin/uname" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
    -r) echo 23.6.0 ;;
    *) echo Darwin ;;
esac
STUB

# `git` - logs the invocation, then hands over to the real binary. This is what makes "it never pushes"
# checkable: every `push`, `--force`, `+refs` or `remote set-url` would appear in the log.
cat >"$stub_bin/git" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$git_log"
exec "$real_git" "\$@"
STUB

# `xcodegen generate` - the only thing wanted from it is LinkUp.xcodeproj existing.
cat >"$stub_bin/xcodegen" <<'STUB'
#!/usr/bin/env bash
set -eu
mkdir -p "$PWD/LinkUp.xcodeproj"
printf 'xcodegen stub: generated %s/LinkUp.xcodeproj\n' "$PWD"
STUB

# `xcodebuild` - answers -showBuildSettings -json in the real shape and creates the .app the install step
# asserts on. Every build action is logged, so "nothing was built" is checkable.
cat >"$stub_bin/xcodebuild" <<'STUB'
#!/usr/bin/env bash
set -eu
show=0
derived=$PWD/DerivedData
action=""
for arg in "$@"; do
    case "$arg" in
        -showBuildSettings) show=1 ;;
        build | build-for-testing | test) action=$arg ;;
    esac
done
prev=""
for arg in "$@"; do
    if [ "$prev" = "-derivedDataPath" ]; then derived=$arg; fi
    prev=$arg
done
bundle=${FAKE_BUNDLE_ID:-org.linkup.app.spike}
target_dir=$derived/Build/Products/Debug-iphoneos
if [ "$show" -eq 1 ]; then
    # The widget and the test bundle come first on purpose: selecting the app target is the kit's job.
    cat <<JSON
[{"target":"LinkUpWidget","buildSettings":{"WRAPPER_NAME":"LinkUpWidget.appex","PRODUCT_BUNDLE_IDENTIFIER":"$bundle.widget","TARGET_BUILD_DIR":"$target_dir","PRODUCT_NAME":"LinkUpWidget"}},
 {"target":"LinkUp","buildSettings":{"WRAPPER_NAME":"LinkUp.app","PRODUCT_BUNDLE_IDENTIFIER":"$bundle","TARGET_BUILD_DIR":"$target_dir","PRODUCT_NAME":"LinkUp"}},
 {"target":"LinkUpTests","buildSettings":{"WRAPPER_NAME":"LinkUpTests.xctest","PRODUCT_BUNDLE_IDENTIFIER":"$bundle.tests","TARGET_BUILD_DIR":"$target_dir","PRODUCT_NAME":"LinkUpTests"}}]
JSON
    exit 0
fi
if [ -n "$action" ]; then
    printf 'BUILD %s\n' "$action" >>"${FAKE_BUILD_LOG:?}"
    mkdir -p "$target_dir/LinkUp.app"
    printf 'xcodebuild stub: %s -> %s/LinkUp.app\n' "$action" "$target_dir"
    exit 0
fi
printf 'xcodebuild stub: nothing to do for: %s\n' "$*"
STUB

# `xcrun` - `devicectl list devices` writes the FAKE_SCENARIO device set to --json-output; `devicectl device
# install app` logs UDID + app path. The state keys mirror what uwb_field_install.sh reads.
cat >"$stub_bin/xcrun" <<'STUB'
#!/usr/bin/env bash
set -eu

device_json() { # <udid> <name> <model> <state>
    case "$4" in
        locked) pairing=paired ; boot=booted ; devmode=enabled ; lock=locked ;;
        untrusted) pairing=unpaired ; boot=booted ; devmode=enabled ; lock=unlocked ;;
        devmode_off) pairing=paired ; boot=booted ; devmode=disabled ; lock=unlocked ;;
        *) pairing=paired ; boot=booted ; devmode=enabled ; lock=unlocked ;;
    esac
    printf '{"identifier":"SIM-%s","connectionProperties":{"pairingState":"%s","transportType":"wired"},"deviceProperties":{"name":"%s","bootState":"%s","osVersionNumber":"17.4","productType":"%s","developerModeStatus":"%s","lockState":"%s"},"hardwareProperties":{"udid":"%s","platform":"iOS","reality":"physical","deviceType":"iPhone"}}' \
        "$1" "$pairing" "$2" "$boot" "$3" "$devmode" "$lock" "$1"
}

if [ "${1:-}" = "devicectl" ] && [ "${2:-}" = "list" ]; then
    json_out=""
    prev=""
    for arg in "$@"; do
        if [ "$prev" = "--json-output" ]; then json_out=$arg; fi
        prev=$arg
    done
    [ -n "$json_out" ] || { echo "xcrun stub: no --json-output" >&2; exit 2; }
    case "${FAKE_SCENARIO:-three}" in
        zero) devices="" ;;
        one) devices=$(device_json FAKE-UDID-0001 "Only iPhone" iPhone16,1 ready) ;;
        three)
            devices=$(device_json FAKE-UDID-0001 "Phone A" iPhone16,1 ready),$(device_json FAKE-UDID-0002 "Phone B" iPhone15,2 ready),$(device_json FAKE-UDID-0003 "Phone C" iPhone14,3 ready)
            ;;
        locked-second)
            devices=$(device_json FAKE-UDID-0001 "Phone A" iPhone16,1 ready),$(device_json FAKE-UDID-0002 "Phone B" iPhone15,2 locked)
            ;;
        untrusted-first)
            devices=$(device_json FAKE-UDID-0001 "Phone A" iPhone16,1 untrusted),$(device_json FAKE-UDID-0002 "Phone B" iPhone15,2 ready)
            ;;
        devmode-off-first)
            devices=$(device_json FAKE-UDID-0001 "Phone A" iPhone16,1 devmode_off),$(device_json FAKE-UDID-0002 "Phone B" iPhone15,2 ready)
            ;;
        *) echo "xcrun stub: unknown FAKE_SCENARIO: ${FAKE_SCENARIO:-}" >&2; exit 2 ;;
    esac
    printf '{"result":{"devices":[%s]}}' "$devices" >"$json_out"
    exit 0
fi

if [ "${1:-}" = "devicectl" ] && [ "${2:-}" = "device" ] && [ "${3:-}" = "install" ]; then
    udid=""
    app=""
    prev=""
    for arg in "$@"; do
        if [ "$prev" = "--device" ]; then udid=$arg; fi
        case "$arg" in
            *.app) app=$arg ;;
        esac
        prev=$arg
    done
    [ -n "$udid" ] || { echo "xcrun stub: no --device" >&2; exit 2; }
    [ -n "$app" ] || { echo "xcrun stub: no .app path" >&2; exit 2; }
    printf 'INSTALL %s %s\n' "$udid" "$app" >>"${FAKE_INSTALL_LOG:?}"
    exit 0
fi

printf 'xcrun stub: unexpected call: %s\n' "$*" >&2
exit 2
STUB

chmod +x "$stub_bin/uname" "$stub_bin/git" "$stub_bin/xcodegen" "$stub_bin/xcodebuild" "$stub_bin/xcrun"

# ---------------------------------------------------------------------------- fixture repositories

# make_fixture <dir> [conflict]
#   A real git repo shaped like the field build: main has the kit and the wrapper, feat/uwb-spike-now adds a
#   file, feat/uwb-spike-copy-results (a child of it) adds another. `conflict` instead creates the last
#   branch off main with a file of the same name as the spike's, so the second merge cannot succeed.
make_fixture() {
    fixture=$1
    mode=${2:-clean}
    mkdir -p "$fixture/ios" "$fixture/tools/ios"
    git -C "$fixture" init -q -b main
    git -C "$fixture" config user.email "selftest@example.invalid"
    git -C "$fixture" config user.name "uwb field install selftest"
    cp "$project_spec" "$fixture/ios/project.yml"
    cp "$kit_src" "$fixture/tools/ios/xcodebuild_uwb_spike.sh"
    cp "$under_test" "$fixture/tools/ios/uwb_field_install.sh"
    chmod +x "$fixture/tools/ios/xcodebuild_uwb_spike.sh" "$fixture/tools/ios/uwb_field_install.sh"
    printf 'field build fixture\n' >"$fixture/README-field-build.txt"
    git -C "$fixture" add -A
    git -C "$fixture" commit -qm "fixture: main (kit + wrapper)"

    git -C "$fixture" checkout -q -b feat/uwb-spike-now
    printf '// UWB spike (feat/uwb-spike-now)\n' >"$fixture/ios/UWBSpikeNow.swift"
    if [ "$mode" = "conflict" ]; then
        # Both branches rewrite the same line of the same file: with the sheet branch built OFF MAIN (a
        # sibling, not a child) the second merge cannot be a clean fast-forward, which is the point.
        printf 'the spike branch rewrote this line\n' >>"$fixture/README-field-build.txt"
    fi
    git -C "$fixture" add -A
    git -C "$fixture" commit -qm "fixture: feat/uwb-spike-now"

    if [ "$mode" = "conflict" ]; then
        git -C "$fixture" checkout -q main
        git -C "$fixture" checkout -q -b feat/uwb-spike-copy-results
        printf 'the field sheet branch rewrote this line instead\n' >>"$fixture/README-field-build.txt"
        git -C "$fixture" add -A
        git -C "$fixture" commit -qm "fixture: feat/uwb-spike-copy-results (conflicting sibling)"
    else
        git -C "$fixture" checkout -q -b feat/uwb-spike-copy-results
        printf '// one-tap field sheet (feat/uwb-spike-copy-results)\n' >"$fixture/ios/UWBSpikeResultsSheet.swift"
        git -C "$fixture" add -A
        git -C "$fixture" commit -qm "fixture: feat/uwb-spike-copy-results"
    fi
    git -C "$fixture" checkout -q main
}

clean_fixture=$work/fixture-clean
conflict_fixture=$work/fixture-conflict
make_fixture "$clean_fixture" clean
make_fixture "$conflict_fixture" conflict

# The two fixtures stand in for origin. Snapshot them now, before any case runs: a push anywhere in the run
# (in any case) then shows up as a changed ref, which a per-case snapshot would miss after the first push.
fixture_refs_at_start() {
    git -C "$1" for-each-ref --format='%(refname) %(objectname)' | sort
}
clean_refs_start=$(fixture_refs_at_start "$clean_fixture")
clean_main_start=$(git -C "$clean_fixture" rev-parse main)
conflict_refs_start=$(fixture_refs_at_start "$conflict_fixture")
conflict_main_start=$(git -C "$conflict_fixture" rev-parse main)

# fresh <case-name> [conflict] -> a clone of the fixture at $clone, on main, with an empty log set.
fresh() {
    clone=$work/clone-$1
    rm -rf "$clone"
    if [ "${2:-clean}" = "conflict" ]; then
        git clone -q "$conflict_fixture" "$clone"
        fixture_used=$conflict_fixture
    else
        git clone -q "$clean_fixture" "$clone"
        fixture_used=$clean_fixture
    fi
    : >"$git_log"
    : >"$install_log"
    : >"$build_log"
    : >"$out"
    subject=$clone/tools/ios/uwb_field_install.sh
    got_exit=0
    if [ "$fixture_used" = "$conflict_fixture" ]; then
        origin_refs_before=$conflict_refs_start
        origin_main_before=$conflict_main_start
    else
        origin_refs_before=$clean_refs_start
        origin_main_before=$clean_main_start
    fi
}

# invoke [wrapper args...] - runs the wrapper inside $clone with the stubbed toolchain, logging everything.
# Env: SCENARIO (device set), WRAPPER_ENV (extra env assignments are passed by the caller through CASE_*).
invoke() {
    ( cd "$clone" && env \
        PATH="$stub_bin:$PATH" \
        HOME="$work/home" \
        GIT_AUTHOR_NAME="uwb field install selftest" GIT_AUTHOR_EMAIL="selftest@example.invalid" \
        GIT_COMMITTER_NAME="uwb field install selftest" GIT_COMMITTER_EMAIL="selftest@example.invalid" \
        FAKE_SCENARIO="${SCENARIO:-three}" \
        FAKE_INSTALL_LOG="$install_log" \
        FAKE_BUILD_LOG="$build_log" \
        FAKE_BUNDLE_ID="${CASE_BUNDLE_ID:-org.linkup.app.spike}" \
        DEVELOPMENT_TEAM="${CASE_TEAM-ABCDE12345}" \
        "$subject" "$@" ) >"$out" 2>&1
    got_exit=$?
}

# ---------------------------------------------------------------------------- harness
pass=0
fail=0
failures=""

record() {
    if [ "$1" = "PASS" ]; then
        pass=$((pass + 1))
        printf 'PASS  %s\n' "$2"
    else
        fail=$((fail + 1))
        failures="$failures
  - $2"
        printf 'FAIL  %s\n' "$2"
        if [ -n "${3:-}" ]; then
            printf '      %s\n' "$3"
        fi
    fi
}

tail_out() {
    tail -4 "$out" | tr '\n' ' '
}

expect_exit() { # <name> <want>
    if [ "$got_exit" = "$2" ]; then
        record PASS "$1"
    else
        record FAIL "$1" "exit=$got_exit (wanted $2); last output: $(tail_out)"
    fi
}

expect_installs() { # <name> <want>
    got=$(wc -l <"$install_log" | tr -d ' ')
    if [ "$got" = "$2" ]; then
        record PASS "$1"
    else
        record FAIL "$1" "installs=$got (wanted $2); last output: $(tail_out)"
    fi
}

expect_no_build() { # <name>
    if [ -s "$build_log" ]; then
        record FAIL "$1" "xcodebuild was called: $(tr '\n' ' ' <"$build_log")"
    else
        record PASS "$1"
    fi
}

expect_output() { # <name> <extended-grep pattern>
    if grep -qE -e "$2" "$out"; then
        record PASS "$1"
    else
        record FAIL "$1" "no line matching /$2/; last output: $(tail_out)"
    fi
}

expect_clean_checkout() { # <name>
    left_behind=$(
        {
            git -C "$clone" status --porcelain --untracked-files=no
            git -C "$clone" branch --list 'uwb-field-install/*'
            printf 'HEAD %s\n' "$(git -C "$clone" rev-parse --abbrev-ref HEAD)"
        } 2>&1
    )
    if [ "$left_behind" = "HEAD main" ]; then
        record PASS "$1"
    else
        record FAIL "$1" "checkout not restored: $(printf '%s' "$left_behind" | tr '\n' ' ')"
    fi
}

expect_no_branch() { # <name>
    leftover=$(git -C "$clone" branch --list 'uwb-field-install/*')
    if [ -z "$leftover" ]; then
        record PASS "$1"
    else
        record FAIL "$1" "a throwaway branch exists: $leftover"
    fi
}

# The two push checks: no `push`-shaped git invocation anywhere, and the repository it fetched FROM (which
# stands in for origin) has the same refs and the same main afterwards.
expect_no_push() { # <name>
    offending=$(grep -E '(^| )(push|--force|force-with-lease|--mirror|set-url)' "$git_log" || true)
    if [ -z "$offending" ]; then
        record PASS "$1"
    else
        record FAIL "$1" "the wrapper ran: $offending"
    fi
    origin_refs_after=$(git -C "$fixture_used" for-each-ref --format='%(refname) %(objectname)' | sort)
    origin_main_after=$(git -C "$fixture_used" rev-parse main)
    if [ "$origin_refs_before" = "$origin_refs_after" ] && [ "$origin_main_before" = "$origin_main_after" ]; then
        record PASS "$1: origin gained no ref and main did not move"
    else
        record FAIL "$1: origin gained no ref and main did not move" "the remote changed"
    fi
}

printf 'wrapper: %s\n' "$subject"
printf 'stubs:   %s (uname, git -> real git + log, xcodegen, xcodebuild, xcrun)\n' "$stub_bin"
printf 'fixtures: %s (clean), %s (conflict)\n\n' "$clean_fixture" "$conflict_fixture"

# ---------------------------------------------------------------------------- cases

# F1: a dirty tracked tree is refused before anything else happens.
fresh f1
printf '\ndirty edit\n' >>"$clone/README-field-build.txt"
invoke
expect_exit "F1 dirty tree -> exit 2" 2
expect_output "F1b dirty tree says what to do about it" "uncommitted changes to tracked files"
expect_no_build "F1c dirty tree built nothing"
expect_installs "F1d dirty tree installed nothing" 0
expect_no_branch "F1e dirty tree created no branch"
if [ "$(git -C "$clone" rev-parse --abbrev-ref HEAD)" = "main" ] && [ -n "$(git -C "$clone" status --porcelain)" ]; then
    record PASS "F1f dirty tree left the edit in place and stayed on main"
else
    record FAIL "F1f dirty tree left the edit in place and stayed on main" \
        "HEAD=$(git -C "$clone" rev-parse --abbrev-ref HEAD), status=$(git -C "$clone" status --porcelain | tr '\n' ' ')"
fi

# F2: untracked files are NOT a reason to stop (ios/DerivedData-spike is untracked by design).
fresh f2
mkdir -p "$clone/ios/DerivedData-spike/Build/Products/Debug-iphoneos"
printf 'untracked build output\n' >"$clone/ios/DerivedData-spike/marker.txt"
invoke
expect_exit "F2 untracked files do not stop the run -> exit 0" 0
expect_installs "F2b all three phones installed from one build" 3
expect_output "F2c untracked paths are reported, not refused" "ignoring [0-9]+ untracked path"

# F3: the happy path - main + spike-now + copy-results, three phones, one install per UDID.
fresh f3
invoke
expect_exit "F3 three phones -> exit 0" 0
expect_installs "F3b one install per UDID (3)" 3
if [ "$(awk '{print $2}' "$install_log" | tr '\n' ' ')" = "FAKE-UDID-0001 FAKE-UDID-0002 FAKE-UDID-0003 " ]; then
    record PASS "F3c the installs name the three fixture UDIDs"
else
    record FAIL "F3c the installs name the three fixture UDIDs" "got: $(awk '{print $2}' "$install_log" | tr '\n' ' ')"
fi
if [ "$(grep -c 'merge --no-ff' "$git_log")" = "1" ]; then
    record PASS "F3d the default merges exactly one branch (feat/uwb-spike-now)"
else
    record FAIL "F3d the default merges exactly one branch (feat/uwb-spike-now)" \
        "merges: $(grep -c 'merge --no-ff' "$git_log")"
fi
if ! grep -q 'feat/uwb-spike-copy-results' "$git_log"; then
    record PASS "F3d2 the default never fetches feat/uwb-spike-copy-results"
else
    record FAIL "F3d2 the default never fetches feat/uwb-spike-copy-results" "the sheet branch is in the git log"
fi
# The throwaway branch is deleted afterwards, so the evidence is the commit it printed: it must be a merge
# whose tree contains the field sheet file, i.e. both branches really are in what xcodebuild was handed.
integration_sha=$(sed -n 's/.*integration branch: uwb-field-install\/[^ ]* (\([0-9a-f]*\)).*/\1/p' "$out" | tail -1)
if [ -z "$integration_sha" ]; then
    record FAIL "F3e the build ran on the merged tree" "no integration branch SHA in the output"
elif ! git -C "$clone" rev-parse --verify --quiet "${integration_sha}^{commit}" >/dev/null; then
    record FAIL "F3e the build ran on the merged tree" "SHA $integration_sha is not a commit in the repo"
elif [ "$(git -C "$clone" log -1 --format='%P' "$integration_sha" | wc -w | tr -d ' ')" -lt 2 ]; then
    record FAIL "F3e the build ran on the merged tree" "$integration_sha is not a merge commit"
else
    sheet=$(git -C "$clone" ls-tree -r --name-only "$integration_sha" | grep -c 'UWBSpikeResultsSheet.swift' || true)
    spike=$(git -C "$clone" ls-tree -r --name-only "$integration_sha" | grep -c 'UWBSpikeNow.swift' || true)
    if [ "$spike" -ge 1 ] && [ "$sheet" = "0" ]; then
        record PASS "F3e the built commit is a merge with the spike branch in it and the sheet branch out"
    else
        record FAIL "F3e the built commit is a merge with the spike branch in it and the sheet branch out" \
            "sheet=$sheet spike=$spike in $integration_sha"
    fi
fi
expect_output "F3f the pairs are named, with their SHA, before the build" "origin/feat/uwb-spike-now -> "
expect_clean_checkout "F3g the throwaway branch is deleted and main is back, clean"
expect_no_push "F3h never pushes"
expect_output "F3i one '==> install on <UDID>' step per phone" "==> install on FAKE-UDID-0002"
expect_output "F3j ends with the Settings > Developer sanity check" 'iPhone to iPhone UWB spike'
expect_output "F3k says plainly that this build has no one-tap sheet" "no field sheet"
if ! grep -q 'Record 0.5 m and copy the sheet' "$out"; then
    record PASS "F3l does not promise the four-mark sheet when it is not in the build"
else
    record FAIL "F3l does not promise the four-mark sheet when it is not in the build" \
        "the sheet text appears in a build without the sheet"
fi

# F4: a merge conflict is exit 3, restores the checkout, and builds nothing.
fresh f4 conflict
invoke --with-field-sheet
expect_exit "F4 merge conflict -> exit 3" 3
expect_output "F4b the conflict says the merge did not apply" "does not merge cleanly"
expect_output "F4b2 it names the unmerged path(s)" "Unmerged path"
expect_output "F4b3 it says the script will not resolve them for you" "will not resolve a Swift conflict"
expect_output "F4c it points at the recovery commands" "never force-push"
expect_no_build "F4d conflict built nothing"
expect_installs "F4e conflict installed nothing" 0
expect_clean_checkout "F4f conflict left no half-merged tree and no branch behind"
if [ ! -f "$clone/.git/MERGE_HEAD" ]; then
    record PASS "F4g the conflict state was aborted, not left in .git"
else
    record FAIL "F4g the conflict state was aborted, not left in .git" "MERGE_HEAD still exists"
fi
expect_no_push "F4h a conflict never pushes the resolution"

# F5: zero devices is a stop BEFORE the build, with the plug-in/Trust/Developer Mode checklist.
fresh f5
SCENARIO=zero invoke
expect_exit "F5 zero devices -> exit 4" 4
expect_no_build "F5b zero devices built nothing (the stop is before the build)"
expect_installs "F5c zero devices installed nothing" 0
expect_output "F5d zero devices names the cable/Trust/Developer Mode causes" 'tap Trust on "Trust This Computer\?"'

# F6: one locked phone stops the run by UDID, before the build.
fresh f6
SCENARIO=locked-second invoke
expect_exit "F6 one locked phone -> exit 4" 4
expect_output "F6b the stop names the locked UDID" "STOPPING before the build: FAKE-UDID-0002 \(Phone B\)"
expect_output "F6c the stop explains the lock and the fix" "LOCKED \(or not booted\)"
expect_no_build "F6d a locked phone built nothing"
expect_installs "F6e a locked phone installed nothing" 0
expect_output "F6f the locked phone is flagged in the table" "FAKE-UDID-0002.*<-- locked"

# F7: an untrusted phone is the same kind of named stop, with its own fix.
fresh f7
SCENARIO=untrusted-first invoke
expect_exit "F7 untrusted phone -> exit 4" 4
expect_output "F7b the stop names the untrusted UDID" "STOPPING before the build: FAKE-UDID-0001 \(Phone A\)"
expect_output "F7c the stop says NOT PAIRED and how to trust" "NOT PAIRED"
expect_no_build "F7d an untrusted phone built nothing"
expect_clean_checkout "F7e the checkout is restored after a device stop"

# F8: Developer Mode off is a distinct stop with a distinct fix.
fresh f8
SCENARIO=devmode-off-first invoke
expect_exit "F8 Developer Mode off -> exit 4" 4
expect_output "F8b the stop says Developer Mode OFF" "Developer Mode OFF on this iPhone"
expect_no_build "F8c Developer Mode off built nothing"

# F9: --dry-run prints the whole plan and touches nothing at all.
fresh f9
SCENARIO=three invoke --dry-run
expect_exit "F9 --dry-run -> exit 0" 0
expect_output "F9b the plan shows the integration branch creation" "checkout -b uwb-field-install/"
expect_output "F9c the plan shows both merges" "merge --no-ff --no-edit"
expect_output "F9d the plan includes the kit's own five steps" "1/5 xcodegen generate"
expect_output "F9e the plan names the real phones" "target +FAKE-UDID-0001"
expect_output "F9f the plan ends by saying nothing happened" "nothing was fetched, merged, built or installed"
expect_no_build "F9g --dry-run built nothing"
expect_installs "F9h --dry-run installed nothing" 0
expect_no_branch "F9i --dry-run created no branch"
if ! grep -qE ' (checkout|merge|fetch) ' "$git_log"; then
    record PASS "F9j --dry-run ran no git mutation at all"
else
    record FAIL "F9j --dry-run ran no git mutation at all" "git calls: $(tr '\n' ' ' <"$git_log")"
fi

# F10: --udid restricts the install to one phone.
fresh f10
invoke --udid FAKE-UDID-0003
expect_exit "F10 --udid -> exit 0" 0
expect_installs "F10b --udid installed once" 1
if [ "$(awk 'NR==1 {print $2}' "$install_log")" = "FAKE-UDID-0003" ]; then
    record PASS "F10c --udid installed the phone that was asked for"
else
    record FAIL "F10c --udid installed the phone that was asked for" "got: $(awk 'NR==1 {print $2}' "$install_log")"
fi
expect_output "F10d the phones not selected are listed as skipped" "not selected by --udid"

# F11: --udid of a phone that is not connected is a hard error.
fresh f11
invoke --udid NOT-A-PHONE
expect_exit "F11 --udid of an absent phone -> exit 4" 4
expect_output "F11b it says the phone is not connected" "is not connected \(or not paired\)"
expect_no_build "F11c an absent phone built nothing"

# F12: --with-field-sheet adds the third branch, and names the four-mark sheet in the summary.
fresh f12
invoke --with-field-sheet
expect_exit "F12 --with-field-sheet -> exit 0" 0
expect_installs "F12b --with-field-sheet installs on every phone" 3
if [ "$(grep -c 'merge --no-ff' "$git_log")" = "2" ]; then
    record PASS "F12c --with-field-sheet merged both spike branches"
else
    record FAIL "F12c --with-field-sheet merged both spike branches" \
        "merges: $(grep -c 'merge --no-ff' "$git_log")"
fi
if grep -q 'feat/uwb-spike-copy-results' "$git_log"; then
    record PASS "F12d --with-field-sheet fetched feat/uwb-spike-copy-results"
else
    record FAIL "F12d --with-field-sheet fetched feat/uwb-spike-copy-results" "the sheet branch is never fetched"
fi
expect_output "F12e it names the four-mark sheet when the sheet is in the build" "Record 0.5 m and copy the sheet"
integration_sha=$(sed -n 's/.*integration branch: uwb-field-install\/[^ ]* (\([0-9a-f]*\)).*/\1/p' "$out" | tail -1)
if [ -n "$integration_sha" ] && git -C "$clone" ls-tree -r --name-only "$integration_sha" 2>/dev/null | grep -q 'UWBSpikeResultsSheet.swift'; then
    record PASS "F12f the built tree really contains the field sheet source"
else
    record FAIL "F12f the built tree really contains the field sheet source" "not in $integration_sha"
fi

# F12g: --no-field-sheet is still accepted, and means the default.
fresh f12g
invoke --no-field-sheet
expect_exit "F12g --no-field-sheet is still accepted as the explicit default -> exit 0" 0
if [ "$(grep -c 'merge --no-ff' "$git_log")" = "1" ]; then
    record PASS "F12h --no-field-sheet merged exactly one branch"
else
    record FAIL "F12h --no-field-sheet merged exactly one branch" "merges: $(grep -c 'merge --no-ff' "$git_log")"
fi

# F13: --no-build installs the existing bundle and creates no branch.
fresh f13
mkdir -p "$clone/ios/DerivedData-spike/Build/Products/Debug-iphoneos/LinkUp.app"
invoke --no-build
expect_exit "F13 --no-build -> exit 0" 0
expect_installs "F13b --no-build installed on every phone" 3
expect_no_build "F13c --no-build built nothing"
expect_no_branch "F13d --no-build created no branch"
expect_output "F13e --no-build warns that the bundle is not re-verified" "not re-verified against these branches"

# F14: --no-build with no bundle in the derived data is a clear error, not a silent install of nothing.
fresh f14
invoke --no-build
expect_exit "F14 --no-build with no built app -> exit 1" 1
expect_output "F14b it says to run once without --no-build" "Run once without --no-build"
expect_installs "F14c nothing was installed" 0

# F15: the main-build guard still fires through the wrapper (the kit owns that decision).
fresh f15
CASE_BUNDLE_ID=org.linkup.app invoke
expect_exit "F15 org.linkup.app without --replace-main-build -> exit 1 through the wrapper" 1
expect_output "F15b the kit's own guard explains itself" "the same as the main build"
expect_output "F15c the wrapper reports the kit's exit code" "the Mac kit failed \(exit 3\)"
expect_installs "F15d the guard installed nothing" 0
expect_clean_checkout "F15e even a failing build restores the checkout"

# F16: --help is a side-effect-free exit that documents the four required flags.
fresh f16
invoke --help
expect_exit "F16 --help -> exit 0" 0
expect_output "F16b --help documents --team" "--team <ID>"
expect_output "F16c --help documents --udid" "--udid <UDID>"
expect_output "F16d --help documents --dry-run" "--dry-run"
expect_output "F16e --help documents --no-build" "--no-build"
expect_output "F16e2 --help documents --with-field-sheet" "--with-field-sheet"
expect_no_build "F16f --help built nothing"
if [ ! -s "$git_log" ]; then
    record PASS "F16g --help ran no git command"
else
    record FAIL "F16g --help ran no git command" "git was called: $(tr '\n' ' ' <"$git_log")"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
    printf 'failures:%s\n' "$failures" >&2
    exit 1
fi
printf 'Still Mac-only and not covered here: Xcode accepting the kit flags, signing/provisioning, a real\n'
printf 'devicectl install, and the exact devicectl keys for Developer Mode / lock state. Those are listed as\n'
printf 'unverified in docs/ops/IOS-UWB-SPIKE-BUILD.md §5.2.\n'
exit 0
