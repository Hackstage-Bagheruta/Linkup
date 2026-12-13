#!/usr/bin/env bash
# IOS-UWB-SPIKE-MAC self-test (task fe5914d2): exercise tools/ios/xcodebuild_uwb_spike.sh END TO END on a
# Linux box, with `uname`, `xcodegen`, `xcodebuild` and `xcrun` stubbed.
#
# Why this exists: `--dry-run` prints the plan but never enters the code paths that only run on a Mac. A
# defect that lives there (a python helper invoked with the wrong argv, a build-settings key read under the
# wrong name, an install path assembled wrong) is invisible to a Linux dry run and to shellcheck, and it
# shows up only when the person holding two iPhones types the one command. The stubs below return the real
# shapes of `xcodebuild -showBuildSettings -json` and `xcrun devicectl list devices --json-output`, so the
# script's own logic - guard, build-settings resolution, UDID table, per-UDID install, refusals - runs for
# real here. What this does NOT prove: that Xcode accepts these arguments, that signing works, that a device
# installs. Those are Mac-and-two-phones only (docs/ops/IOS-UWB-SPIKE-BUILD.md §4).
#
# Usage:
#   tools/ios/uwb_spike_mac_kit_selftest.sh                       # test the script in this checkout
#   tools/ios/uwb_spike_mac_kit_selftest.sh --script <path>       # test another revision of it
# Exits 0 only if every case passes; prints a PASS/FAIL line per case and a summary.
set -uo pipefail

script_name=$(basename "${BASH_SOURCE[0]}")
self_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$self_dir/../.." && pwd)
under_test=$repo_root/tools/ios/xcodebuild_uwb_spike.sh
project_spec=$repo_root/ios/project.yml

if [ "${1:-}" = "--script" ]; then
    [ $# -ge 2 ] || {
        printf '%s: error: --script needs a path\n' "$script_name" >&2
        exit 2
    }
    under_test=$2
fi

[ -f "$under_test" ] || {
    printf '%s: error: script under test not found: %s\n' "$script_name" "$under_test" >&2
    exit 2
}
[ -f "$project_spec" ] || {
    printf '%s: error: no ios/project.yml in this repo: cannot build the fixture tree\n' "$script_name" >&2
    exit 2
}

work=${TMPDIR:-/tmp}/uwb-kit-selftest-$$
trap 'rm -rf "$work"' EXIT
fake_repo=$work/repo
stub_bin=$work/bin
install_log=$work/install.log
mkdir -p "$fake_repo/ios" "$fake_repo/tools/ios" "$stub_bin"

cp "$project_spec" "$fake_repo/ios/project.yml"
cp "$under_test" "$fake_repo/tools/ios/xcodebuild_uwb_spike.sh"
chmod +x "$fake_repo/tools/ios/xcodebuild_uwb_spike.sh"
subject=$fake_repo/tools/ios/xcodebuild_uwb_spike.sh

# ---------------------------------------------------------------------------- stubs
# `uname` - the script refuses a real (non-dry) run off macOS, which is the point of that check.
cat >"$stub_bin/uname" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
    -s) echo Darwin ;;
    -r) echo 23.6.0 ;;
    *) echo Darwin ;;
esac
STUB

# `xcodegen generate` - the only thing the script needs from it is LinkUp.xcodeproj existing.
cat >"$stub_bin/xcodegen" <<'STUB'
#!/usr/bin/env bash
set -eu
mkdir -p "$PWD/LinkUp.xcodeproj"
printf 'xcodegen stub: generated %s/LinkUp.xcodeproj\n' "$PWD"
STUB

# `xcodebuild` - answers -showBuildSettings -json in the real shape (an array of {target, buildSettings}),
# and creates the .app directory the install step asserts on. FAKE_BUNDLE_ID drives the main-build guard.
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
    # Deliberately lists the widget and the test bundle first: selecting the app target is the script's job,
    # and picking the widget's .appex instead would install an extension, not an app.
    cat <<JSON
[{"target":"LinkUpWidget","buildSettings":{"WRAPPER_NAME":"LinkUpWidget.appex","PRODUCT_BUNDLE_IDENTIFIER":"$bundle.widget","TARGET_BUILD_DIR":"$target_dir","PRODUCT_NAME":"LinkUpWidget"}},
 {"target":"LinkUp","buildSettings":{"WRAPPER_NAME":"LinkUp.app","PRODUCT_BUNDLE_IDENTIFIER":"$bundle","TARGET_BUILD_DIR":"$target_dir","PRODUCT_NAME":"LinkUp"}},
 {"target":"LinkUpTests","buildSettings":{"WRAPPER_NAME":"LinkUpTests.xctest","PRODUCT_BUNDLE_IDENTIFIER":"$bundle.tests","TARGET_BUILD_DIR":"$target_dir","PRODUCT_NAME":"LinkUpTests"}}]
JSON
    exit 0
fi
if [ -n "$action" ]; then
    mkdir -p "$target_dir/LinkUp.app"
    printf 'xcodebuild stub: %s -> %s/LinkUp.app\n' "$action" "$target_dir"
    exit 0
fi
printf 'xcodebuild stub: nothing to do for: %s\n' "$*"
STUB

# `xcrun` - devicectl list devices writes FAKE_DEVICES_COUNT devices to --json-output; install app logs the
# UDID and the app path it was handed.
cat >"$stub_bin/xcrun" <<'STUB'
#!/usr/bin/env bash
set -eu
if [ "${1:-}" = "devicectl" ] && [ "${2:-}" = "list" ]; then
    out=""
    prev=""
    for arg in "$@"; do
        if [ "$prev" = "--json-output" ]; then out=$arg; fi
        prev=$arg
    done
    [ -n "$out" ] || { echo "xcrun stub: no --json-output" >&2; exit 2; }
    case "${FAKE_DEVICES_COUNT:-2}" in
        0) printf '{"result":{"devices":[]}}' >"$out" ;;
        1) printf '%s' '{"result":{"devices":[{"identifier":"AAAAAAAA-0000-0000-0000-000000000001","connectionProperties":{"pairingState":"paired","transportType":"wired"},"deviceProperties":{"name":"Only iPhone","bootState":"booted","osVersionNumber":"17.4","productType":"iPhone16,1"},"hardwareProperties":{"udid":"FAKE-UDID-0001","platform":"iOS","reality":"physical","deviceType":"iPhone"}}]}}' >"$out" ;;
        *) printf '%s' '{"result":{"devices":[{"identifier":"AAAAAAAA-0000-0000-0000-000000000001","connectionProperties":{"pairingState":"paired","transportType":"wired"},"deviceProperties":{"name":"Phone A","bootState":"booted","osVersionNumber":"17.4","productType":"iPhone16,1"},"hardwareProperties":{"udid":"FAKE-UDID-0001","platform":"iOS","reality":"physical","deviceType":"iPhone"}},{"identifier":"AAAAAAAA-0000-0000-0000-000000000002","connectionProperties":{"pairingState":"paired","transportType":"localNetwork"},"deviceProperties":{"name":"Phone B","bootState":"booted","osVersionNumber":"17.3","productType":"iPhone15,2"},"hardwareProperties":{"udid":"FAKE-UDID-0002","platform":"iOS","reality":"physical","deviceType":"iPhone"}}]}}' >"$out" ;;
    esac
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

chmod +x "$stub_bin/uname" "$stub_bin/xcodegen" "$stub_bin/xcodebuild" "$stub_bin/xcrun"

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

# run_case <name> <expected exit> <expected install count> [extra script args...]
# Env FAKE_* is read by the stubs; DEVELOPMENT_TEAM is always set - a real run checks it.
run_case() {
    case_name=$1
    want_exit=$2
    want_installs=$3
    shift 3
    : >"$install_log"
    PATH="$stub_bin:$PATH" \
        FAKE_INSTALL_LOG="$install_log" \
        FAKE_BUNDLE_ID="${CASE_BUNDLE_ID:-org.linkup.app.spike}" \
        FAKE_DEVICES_COUNT="${CASE_DEVICES:-2}" \
        DEVELOPMENT_TEAM="ABCDE12345" \
        "$subject" "$@" >"$work/out.txt" 2>&1
    got_exit=$?
    got_installs=$(wc -l <"$install_log" | tr -d ' ')
    detail="exit=$got_exit (wanted $want_exit), installs=$got_installs (wanted $want_installs)"
    if [ "$got_exit" = "$want_exit" ] && [ "$got_installs" = "$want_installs" ]; then
        record PASS "$case_name"
    else
        record FAIL "$case_name" "$detail; last output: $(tail -3 "$work/out.txt" | tr '\n' ' ')"
    fi
}

printf 'subject: %s\n' "$subject"
printf 'stubs:   %s (uname, xcodegen, xcodebuild, xcrun)\n\n' "$stub_bin"

# C1: the happy path - two phones, a spike-specific bundle id: both get installed, from ONE build.
run_case "C1 two devices, spike bundle id -> 2 installs, exit 0" 0 2

# C2: the app path handed to devicectl must come from -showBuildSettings, not from a hardcoded path, and it
# must be the APP, never the widget .appex or the .xctest bundle.
expected_app=$fake_repo/ios/DerivedData-spike/Build/Products/Debug-iphoneos/LinkUp.app
if [ "$(awk 'NR==1 {print $3}' "$install_log")" = "$expected_app" ]; then
    record PASS "C2 install path resolved from build settings ($expected_app)"
else
    record FAIL "C2 install path resolved from build settings" "got: $(awk 'NR==1 {print $3}' "$install_log")"
fi

# C3: both devices, one line each, by UDID.
first_udid=$(awk 'NR==1 {print $2}' "$install_log")
second_udid=$(awk 'NR==2 {print $2}' "$install_log")
if [ "$first_udid" = "FAKE-UDID-0001" ] && [ "$second_udid" = "FAKE-UDID-0002" ]; then
    record PASS "C3 one install per UDID ($first_udid, $second_udid)"
else
    record FAIL "C3 one install per UDID" "got: $first_udid / $second_udid"
fi

# C4: the main-build guard - bundle id org.linkup.app must stop at exit 3 with nothing installed.
CASE_BUNDLE_ID=org.linkup.app run_case "C4 org.linkup.app without --replace-main-build -> exit 3, 0 installs" 3 0
if grep -q "STOPPING" "$work/out.txt"; then
    record PASS "C4b the guard explains itself (says STOPPING and prints the sed)"
else
    record FAIL "C4b the guard explains itself" "no STOPPING line"
fi

# C5: --replace-main-build is the deliberate opt-in and must carry on.
CASE_BUNDLE_ID=org.linkup.app run_case "C5 org.linkup.app with --replace-main-build -> 2 installs" 0 2 --replace-main-build

# C6: zero devices must not look like success, and must install nothing.
CASE_DEVICES=0 run_case "C6 zero devices -> non-zero exit, 0 installs" 1 0
if grep -qi "no device to install on" "$work/out.txt"; then
    record PASS "C6b zero devices names the likely causes (cable, Trust, Developer Mode)"
else
    record FAIL "C6b zero devices names the likely causes" "$(tail -2 "$work/out.txt" | tr '\n' ' ')"
fi

# C7: --udid restricts the install to the named phone.
run_case "C7 --udid restricts to one phone -> 1 install" 0 1 --udid FAKE-UDID-0002
if [ "$(awk 'NR==1 {print $2}' "$install_log")" = "FAKE-UDID-0002" ]; then
    record PASS "C7b --udid installed the phone that was asked for"
else
    record FAIL "C7b --udid installed the phone that was asked for" "got: $(awk 'NR==1 {print $2}' "$install_log")"
fi

# C8: an --udid that is not connected is a hard error, not a silent skip.
run_case "C8 --udid of an absent phone -> non-zero exit, 0 installs" 1 0 --udid NOT-A-PHONE

# C9: Release is refused outright (the spike screen is #if DEBUG), before anything is built.
run_case "C9 --configuration Release -> exit 2, 0 installs" 2 0 --configuration Release

# C10: a single connected phone still installs, once.
CASE_DEVICES=1 run_case "C10 one device -> 1 install" 0 1

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
    printf 'failures:%s\n' "$failures" >&2
    exit 1
fi
printf 'The Mac-only edges this still cannot cover: Xcode accepting these arguments, signing/provisioning,\n'
printf 'and a real devicectl install on hardware. Those are confirmed on the Mac (IOS-UWB-SPIKE-BUILD.md §4).\n'
exit 0
