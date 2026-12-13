#!/usr/bin/env bash
# IOS-UWB-SPIKE-MAC (task fe5914d2): build the UWB spike Debug build on a Mac and install it on every
# connected iPhone, one UDID at a time. The whole point is that the person holding the two phones runs
# ONE command and gets no chance to install the wrong configuration on the wrong phone.
#
#   tools/ios/xcodebuild_uwb_spike.sh --dry-run                     # print every step, touch nothing (Linux-safe)
#   DEVELOPMENT_TEAM=ABCDE12345 tools/ios/xcodebuild_uwb_spike.sh   # the real run, on the Mac
#
# What it refuses, and why:
#   * A Release configuration - every file that can exchange a UWB token is inside `#if DEBUG`, so a Release
#     build installs an app with no Settings > Developer > iPhone to iPhone UWB spike row at all.
#   * A missing DEVELOPMENT_TEAM - without a team `xcodebuild` fails deep in a signing error that reads
#     like a code problem; the check is here instead, before anything is generated.
#   * Zero connected devices - an "install 0 apps" exit would look like a green run.
#   * Installing over the main build without being told to - the spike's app bundle id is `org.linkup.app`,
#     the SAME as the main build, so an install replaces the app the phones use for the Compass/PIN test
#     (docs/ops/IOS-UWB-SPIKE.md §3.2). Give the spike its own identity, or pass --replace-main-build.
#
# Written to the bash 3.2 subset on purpose: macOS ships /bin/bash 3.2.57 and no `jq`. So: no associative
# arrays, no ${var,,}, no mapfile, no [[ -v ]], no `&>>`, and JSON is parsed by python3 (always present with
# the Xcode command line tools), not by jq.
#
# Verified on Linux: --dry-run and shellcheck (see docs/ops/IOS-UWB-SPIKE-BUILD.md §4). The build, the
# install and the device table were NOT run here - there is no Xcode on Fedora, so they are Mac-only.
set -euo pipefail

script_name="xcodebuild_uwb_spike.sh"
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$script_dir/../.." && pwd)
ios_dir=$repo_root/ios
project_path=$ios_dir/LinkUp.xcodeproj
derived_data=${SPIKE_DERIVED_DATA:-$ios_dir/DerivedData-spike}
work_dir=${TMPDIR:-/tmp}/uwb-spike-mac-$$
helper_py=$work_dir/uwb_spike_kit.py
devices_json=$work_dir/devices.json

dry_run=0
replace_main_build=0
configuration=Debug
requested_udids=()

usage() {
    cat <<'USAGE'
xcodebuild_uwb_spike.sh - build the UWB spike Debug build and install it on every connected iPhone.

Usage:
  tools/ios/xcodebuild_uwb_spike.sh [options]

Options:
  --dry-run               Print every step that would run, resolve what can be resolved, touch nothing.
                          This is the only mode that works off macOS (it exits 0 on Linux).
  --udid <UDID>           Install only on this device. Repeatable. Default: every iOS device devicectl lists.
  --device <UDID>         Alias of --udid.
  --configuration <NAME>  Only `Debug` is accepted; anything else is refused (see below).
  --replace-main-build    Allow installing over `org.linkup.app`, the bundle id of the main build. Without
                          this flag the script stops and prints the one-line `sed` that gives the spike its
                          own identity (docs/ops/IOS-UWB-SPIKE.md §3.2). Default: refuse.
  -h, --help              This text.

Environment:
  DEVELOPMENT_TEAM     Required for a real run. Apple Developer team id (Xcode > Settings > Accounts).
  SPIKE_DERIVED_DATA   Optional. Default: ios/DerivedData-spike (kept out of Xcode's own DerivedData, so a
                       spike build never evicts the main build's products).

Why Release is refused: the spike screen and the session are inside #if DEBUG. A Release build compiles them
out, so the phone shows no Settings > Developer > iPhone to iPhone UWB spike row and the field log cannot be
filled in at all.
USAGE
}

die() {
    printf '\n%s: error: %s\n' "$script_name" "$1" >&2
    exit "${2:-1}"
}

note() {
    printf '%s\n' "$*"
}

step() {
    printf '\n==> %s\n' "$*"
}

# run: print the exact command, then run it. In --dry-run, only print.
run() {
    if [ "$dry_run" -eq 1 ]; then
        printf '    [dry-run] '
        printf '%q ' "$@"
        printf '\n'
        return 0
    fi
    printf '    $ '
    printf '%q ' "$@"
    printf '\n'
    "$@"
}

# run_in: same, with a working directory (xcodegen resolves its spec relative to the cwd).
run_in() {
    run_dir=$1
    shift
    if [ "$dry_run" -eq 1 ]; then
        printf '    [dry-run] (cd %q && ' "$run_dir"
        printf '%q ' "$@"
        printf ')\n'
        return 0
    fi
    printf '    $ (cd %q && ' "$run_dir"
    printf '%q ' "$@"
    printf ')\n'
    ( cd "$run_dir" && "$@" )
}

have() {
    command -v "$1" >/dev/null 2>&1
}

# ---------------------------------------------------------------------------- arguments

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)
            dry_run=1
            ;;
        --replace-main-build)
            replace_main_build=1
            ;;
        --configuration)
            [ $# -ge 2 ] || die "--configuration needs a value (Debug)" 2
            configuration=$2
            shift
            ;;
        --configuration=*)
            configuration=${1#*=}
            ;;
        --udid | --device)
            [ $# -ge 2 ] || die "$1 needs a UDID value" 2
            requested_udids+=("$2")
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            die "unknown argument: $1 (try --help)" 2
            ;;
    esac
    shift
done

configuration_lc=$(printf '%s' "$configuration" | tr '[:upper:]' '[:lower:]')

# ---------------------------------------------------------------------------- preflight

step "preflight"

if [ "$configuration_lc" != "debug" ]; then
    die "refusing -configuration $configuration: the spike screen and session are inside #if DEBUG, so a non-Debug build installs an app with no Settings > Developer > iPhone to iPhone UWB spike row" 2
fi
note "    configuration: Debug (the #if DEBUG gate is what makes the spike screen exist)"

team=${DEVELOPMENT_TEAM:-}
if [ -z "$team" ]; then
    if [ "$dry_run" -eq 1 ]; then
        # A placeholder, not an empty value: an empty DEVELOPMENT_TEAM= in a printed command reads like a
        # real (broken) invocation, and this is the one line the operator has to substitute on the Mac.
        team=YOUR_TEAM_ID
        note "    DEVELOPMENT_TEAM: unset -> a real run stops here with exit 2; every step below shows YOUR_TEAM_ID"
    else
        die "DEVELOPMENT_TEAM is unset: export your Apple Developer team id first, e.g. DEVELOPMENT_TEAM=ABCDE12345 $script_name  (find it in Xcode > Settings > Accounts > Team ID)" 2
    fi
else
    note "    DEVELOPMENT_TEAM: $team"
fi

host_os=$(uname -s)
if [ "$host_os" != "Darwin" ]; then
    if [ "$dry_run" -ne 1 ]; then
        die "this script builds with Xcode, which is macOS-only; on $host_os only --dry-run is available" 2
    fi
    note "    host: $host_os (not macOS - only --dry-run is possible here; every real step below is printed, not run)"
else
    note "    host: Darwin $(uname -r)"
fi

[ -f "$ios_dir/project.yml" ] || die "no $ios_dir/project.yml: run this from a LinkUp checkout" 2
note "    repo: $repo_root"

for tool in xcodegen xcodebuild xcrun python3; do
    if have "$tool"; then
        note "    tool: $tool -> $(command -v "$tool")"
    else
        if [ "$dry_run" -eq 1 ]; then
            note "    tool: $tool -> MISSING here (a real run needs it)"
        else
            die "missing required tool: $tool (xcodegen: brew install xcodegen; xcodebuild/xcrun: install Xcode; python3: xcode-select --install)" 2
        fi
    fi
done

trap 'rm -rf "$work_dir"' EXIT

# ---------------------------------------------------------------------------- the python3 helper
# One helper, two subcommands, no jq:
#   settings  <- -showBuildSettings -json  -> PRODUCT_BUNDLE_IDENTIFIER/TARGET_BUILD_DIR/WRAPPER_NAME lines
#   devices   < devicectl.json>       -> the UDID+name table, or with --udids, one UDID per line

write_helper() {
    mkdir -p "$work_dir"
    cat >"$helper_py" <<'PY'
"""IOS-UWB-SPIKE-MAC: JSON helpers the Mac build kit needs (no jq on macOS by default).

  settings                         -showBuildSettings -json on STDIN -> one KEY=value line per setting
  devices  < devicectl.json        UDID + name table; --udids prints one installable device id per line

`devicectl`'s schema has moved fields between releases (Xcode 27 dropped hardwareProperties.reality and
moved some hardware keys), so every lookup here is tolerant: the documented path first, then a recursive
search for the same key name. A field that is genuinely absent prints as `?` instead of breaking the table.
"""

import json
import sys

APP_TARGET = "LinkUp"
APP_WRAPPER_SUFFIX = ".app"


def load(path):
    with open(path, "r", encoding="utf-8") as handle:
        return json.load(handle)


def dig(node, *keys):
    """Walk nested dicts; return None as soon as a level is missing or not a dict."""
    current = node
    for key in keys:
        if not isinstance(current, dict) or key not in current:
            return None
        current = current[key]
    return current


def first_value(node, key):
    """Recursive fallback lookup: the first non-empty scalar stored under `key` anywhere in the tree."""
    if isinstance(node, dict):
        if key in node:
            value = node[key]
            if isinstance(value, (str, int, float)) and str(value).strip():
                return str(value).strip()
        for value in node.values():
            found = first_value(value, key)
            if found is not None:
                return found
    elif isinstance(node, list):
        for value in node:
            found = first_value(value, key)
            if found is not None:
                return found
    return None


def cmd_settings():
    try:
        entries = json.load(sys.stdin)
    except ValueError as error:
        sys.stderr.write("the build settings on stdin are not JSON: %s\n" % error)
        return 4
    if isinstance(entries, dict):
        entries = [entries]
    candidates = []
    for entry in entries:
        settings = dig(entry, "buildSettings") or {}
        wrapper = settings.get("WRAPPER_NAME") or ""
        if not wrapper.endswith(APP_WRAPPER_SUFFIX):
            continue
        target = dig(entry, "target") or settings.get("TARGET_NAME") or ""
        candidates.append((target, settings, wrapper))
    if not candidates:
        sys.stderr.write("no application target in the build settings (no WRAPPER_NAME ending in .app)\n")
        return 4
    chosen = None
    for target, settings, _wrapper in candidates:
        if target == APP_TARGET:
            chosen = settings
            break
    if chosen is None:
        chosen = candidates[0][1]
    for key in ("PRODUCT_BUNDLE_IDENTIFIER", "TARGET_BUILD_DIR", "WRAPPER_NAME", "PRODUCT_NAME"):
        value = chosen.get(key) or ""
        sys.stdout.write("%s=%s\n" % (key, value))
    return 0


def device_rows(doc):
    devices = dig(doc, "result", "devices")
    if devices is None:
        devices = dig(doc, "devices")
    if not isinstance(devices, list):
        devices = first_value(doc, "devices")
    if not isinstance(devices, list):
        devices = []
    rows = []
    for device in devices:
        platform = dig(device, "hardwareProperties", "platform") or first_value(device, "platform")
        if platform is not None and str(platform).lower() != "ios":
            continue
        reality = dig(device, "hardwareProperties", "reality") or first_value(device, "reality")
        if reality is not None and str(reality).lower() != "physical":
            continue
        udid = dig(device, "hardwareProperties", "udid")
        if not udid:
            udid = first_value(device, "udid")
        if not udid:
            udid = first_value(device, "identifier")
        if not udid:
            continue
        name = dig(device, "deviceProperties", "name") or first_value(device, "name") or "?"
        model = (
            dig(device, "hardwareProperties", "marketingName")
            or dig(device, "deviceProperties", "productType")
            or first_value(device, "productType")
            or "?"
        )
        os_version = dig(device, "deviceProperties", "osVersionNumber") or first_value(device, "osVersionNumber") or "?"
        pairing = dig(device, "connectionProperties", "pairingState") or first_value(device, "pairingState") or "?"
        transport = dig(device, "connectionProperties", "transportType") or first_value(device, "transportType") or "?"
        boot = dig(device, "deviceProperties", "bootState") or first_value(device, "bootState") or "?"
        rows.append(
            {
                "udid": str(udid).strip(),
                "name": str(name),
                "model": str(model),
                "os": str(os_version),
                "pairing": str(pairing),
                "transport": str(transport),
                "boot": str(boot),
            }
        )
    return rows


def cmd_devices(path, udids_only):
    try:
        doc = load(path)
    except (OSError, ValueError) as error:
        sys.stderr.write("cannot read devicectl JSON at %s: %s\n" % (path, error))
        return 4
    rows = device_rows(doc)
    if not rows:
        sys.stderr.write(
            "no iOS device in %s: nothing is connected, or the phone has not been trusted yet\n" % path
        )
        return 3
    if udids_only:
        for row in rows:
            sys.stdout.write("%s\n" % row["udid"])
        return 0
    headers = ("UDID", "NAME", "MODEL", "iOS", "PAIRING", "LINK", "BOOT")
    keys = ("udid", "name", "model", "os", "pairing", "transport", "boot")
    widths = []
    for header, key in zip(headers, keys):
        widths.append(max(len(header), max(len(row[key]) for row in rows)))
    line = "  ".join(header.ljust(width) for header, width in zip(headers, widths))
    sys.stdout.write(line.rstrip() + "\n")
    sys.stdout.write("-" * len(line.rstrip()) + "\n")
    for row in rows:
        sys.stdout.write(
            "  ".join(row[key].ljust(width) for key, width in zip(keys, widths)).rstrip() + "\n"
        )
    return 0


def main(argv):
    # `settings` reads the -showBuildSettings JSON on stdin and takes no path; `devices` needs the path
    # devicectl wrote. Requiring both arguments unconditionally made `settings` print usage instead of
    # resolving anything - caught by the local harness, fixed here.
    if len(argv) < 2:
        sys.stderr.write("usage: uwb_spike_kit.py settings|devices <json> [--udids]\n")
        return 2
    command = argv[1]
    if command == "settings":
        return cmd_settings()
    if command == "devices":
        if len(argv) < 3:
            sys.stderr.write("usage: uwb_spike_kit.py devices <devicectl.json> [--udids]\n")
            return 2
        return cmd_devices(argv[2], "--udids" in argv[3:])
    sys.stderr.write("unknown subcommand: %s\n" % command)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
PY
}

# ---------------------------------------------------------------------------- 1. generate

step "1/5 xcodegen generate (project.yml -> LinkUp.xcodeproj)"
run_in "$ios_dir" xcodegen generate

if [ "$dry_run" -eq 0 ]; then
    [ -d "$project_path" ] || die "xcodegen did not produce $project_path" 1
fi

# ---------------------------------------------------------------------------- 2. resolve settings

step "2/5 resolve the app bundle from the build settings (not hardcoded)"
note "    xcodebuild -project $project_path -scheme LinkUp -configuration $configuration \\"
note "               -destination 'generic/platform=iOS' -derivedDataPath $derived_data -showBuildSettings -json"

app_bundle_id=""
app_path=""
settings_json=""
settings_resolved=0

if [ "$dry_run" -eq 1 ] && ! have xcodebuild; then
    app_bundle_id="<resolved on the Mac: PRODUCT_BUNDLE_IDENTIFIER>"
    app_path="<resolved on the Mac: TARGET_BUILD_DIR/WRAPPER_NAME .app>"
    note "    [dry-run] no xcodebuild here, so the two values this step resolves are printed as placeholders:"
    note "              PRODUCT_BUNDLE_IDENTIFIER (drives the org.linkup.app guard)"
    note "              TARGET_BUILD_DIR/WRAPPER_NAME (drives the install path)"
elif [ "$dry_run" -eq 1 ] && [ ! -d "$project_path" ]; then
    app_bundle_id="<resolved on the Mac: PRODUCT_BUNDLE_IDENTIFIER>"
    app_path="<resolved on the Mac: TARGET_BUILD_DIR/WRAPPER_NAME .app>"
    note "    [dry-run] $project_path does not exist yet (step 1 would create it); values printed as placeholders"
else
    write_helper
    if ! settings_json=$(xcodebuild -project "$project_path" -scheme LinkUp \
        -configuration "$configuration" -destination 'generic/platform=iOS' \
        -derivedDataPath "$derived_data" -showBuildSettings -json 2>/dev/null); then
        die "xcodebuild -showBuildSettings failed: the project could not be resolved (is LinkUp.xcodeproj generated and the scheme LinkUp present?)" 1
    fi
    resolved=$(printf '%s' "$settings_json" | python3 "$helper_py" settings) || die "could not select the app target from -showBuildSettings -json" 1
    app_bundle_id=$(printf '%s\n' "$resolved" | sed -n 's/^PRODUCT_BUNDLE_IDENTIFIER=//p')
    resolved_target_dir=$(printf '%s\n' "$resolved" | sed -n 's/^TARGET_BUILD_DIR=//p')
    resolved_wrapper=$(printf '%s\n' "$resolved" | sed -n 's/^WRAPPER_NAME=//p')
    [ -n "$app_bundle_id" ] || die "PRODUCT_BUNDLE_IDENTIFIER came back empty from -showBuildSettings" 1
    [ -n "$resolved_target_dir" ] || die "TARGET_BUILD_DIR came back empty from -showBuildSettings" 1
    [ -n "$resolved_wrapper" ] || die "WRAPPER_NAME came back empty from -showBuildSettings" 1
    app_path=$resolved_target_dir/$resolved_wrapper
    settings_resolved=1
    note "    PRODUCT_BUNDLE_IDENTIFIER: $app_bundle_id"
    note "    TARGET_BUILD_DIR/WRAPPER_NAME: $app_path"
fi

# ---------------------------------------------------------------------------- 3. main-build guard

step "3/5 main-build guard (org.linkup.app is the main build's bundle id)"
if [ "$settings_resolved" -eq 0 ]; then
    note "    NOT EVALUATED in this dry run: the bundle id is resolved in step 2, which needs xcodebuild."
    note "    On the Mac the resolved id picks one of two outcomes, and this is the branch that decides:"
    note "      org.linkup.app  -> stop with exit 3 and print the one-line sed for a separate spike identity"
    note "                         (unless --replace-main-build was passed)"
    note "      anything else   -> the main build stays installed alongside the spike build"
elif [ "$app_bundle_id" = "org.linkup.app" ] && [ "$replace_main_build" -ne 1 ]; then
    cat >&2 <<'GUARD'

STOPPING: this build's bundle identifier is org.linkup.app, the same as the main build, so installing it
REPLACES the app those phones use for the Compass/PIN test (docs/ops/IOS-UWB-SPIKE.md §3.2). Pick one:

  (a) Coexist - one local edit, never merged, then re-run this script:
        sed -i '' -e 's/org\.linkup\.app\.tests/org.linkup.app.spike.tests/' \
                  -e 's/org\.linkup\.app\.uitests/org.linkup.app.spike.uitests/' \
                  -e 's/org\.linkup\.app\.widget/org.linkup.app.spike.widget/' \
                  -e 's/org\.linkup\.app/org.linkup.app.spike/' ios/project.yml
        # then change CFBundleDisplayName to "LinkUp SPIKE" in the same file, and re-run this script
  (b) Replace - accept that main has to be reinstalled on both phones afterwards:
        re-run with --replace-main-build

GUARD
    exit 3
fi
if [ "$settings_resolved" -eq 1 ]; then
    if [ "$app_bundle_id" = "org.linkup.app" ]; then
        note "    --replace-main-build given: this install replaces org.linkup.app on every target phone"
        note "    after the UWB run: git switch main && cd ios && xcodegen generate && xcodebuild ... build, on both phones"
    else
        note "    bundle id is not org.linkup.app ($app_bundle_id): the main build stays installed alongside"
    fi
fi

# ---------------------------------------------------------------------------- 4. build

step "4/5 build-for-testing, then the Debug device build"
run xcodebuild -project "$project_path" -scheme LinkUp \
    -configuration "$configuration" -destination 'generic/platform=iOS' \
    -derivedDataPath "$derived_data" \
    -allowProvisioningUpdates DEVELOPMENT_TEAM="$team" build-for-testing

run xcodebuild -project "$project_path" -scheme LinkUp \
    -configuration "$configuration" -destination 'generic/platform=iOS' \
    -derivedDataPath "$derived_data" \
    -allowProvisioningUpdates DEVELOPMENT_TEAM="$team" build

if [ "$dry_run" -eq 0 ]; then
    [ -d "$app_path" ] || die "the build finished but $app_path does not exist: nothing to install" 1
    note "    built: $app_path"
fi

# ---------------------------------------------------------------------------- 5. devices + install

step "5/5 discover the connected iPhones, then install on each UDID"
run xcrun devicectl list devices --json-output "$devices_json"

if [ "$dry_run" -eq 1 ]; then
    note "    [dry-run] then python3 $helper_py devices $devices_json"
    note "              prints this table (no jq on macOS) and exits 3 if it has no row, which stops the run:"
    note "              UDID  NAME  MODEL  iOS  PAIRING  LINK  BOOT"
    note "    [dry-run] then, once per UDID from that table:"
    note "              xcrun devicectl device install app --device <UDID> $app_path"
    for one in ${requested_udids[@]+"${requested_udids[@]}"}; do
        note "    [dry-run] --udid given, so only this device: $one"
    done
    step "dry run complete: nothing was generated, built or installed"
    note "On the Mac the same command with DEVELOPMENT_TEAM set runs the five steps above for real."
    exit 0
fi

udids=()

if ! device_table=$(python3 "$helper_py" devices "$devices_json"); then
    die "no device to install on. Plug in both iPhones, unlock them, tap Trust on 'Trust This Computer?', and check Settings > Privacy & Security > Developer Mode is on (it needs a restart the first time)." 1
fi
printf '\n%s\n\n' "$device_table"

all_udids=$(python3 "$helper_py" devices "$devices_json" --udids) || die "could not re-read the device table" 1
while IFS= read -r one_udid; do
    [ -n "$one_udid" ] || continue
    udids+=("$one_udid")
done <<EOF
$all_udids
EOF

count=${#udids[@]}
if [ "$count" -eq 0 ]; then
    die "devicectl listed a table but no installable UDID: nothing was installed" 1
fi
note "devices found: $count"

targets=()
if [ ${#requested_udids[@]} -eq 0 ]; then
    targets=("${udids[@]}")
else
    for wanted in "${requested_udids[@]}"; do
        found=0
        for listed in "${udids[@]}"; do
            if [ "$listed" = "$wanted" ]; then
                found=1
            fi
        done
        if [ "$found" -ne 1 ]; then
            die "--udid $wanted is not in the devicectl table above: it is not connected, or not paired" 1
        fi
        targets+=("$wanted")
    done
fi

if [ ${#targets[@]} -eq 0 ]; then
    die "no target UDID selected: nothing was installed" 1
fi

installed=0
for one_udid in "${targets[@]}"; do
    step "install on $one_udid"
    run xcrun devicectl device install app --device "$one_udid" "$app_path"
    installed=$((installed + 1))
done

step "done: $installed device(s) installed from one build"
note "    app:          $app_path"
note "    bundle id:    $app_bundle_id"
note "    configuration: Debug (the spike screen is #if DEBUG - a Release install would show no Developer row)"
note ""
note "    On EACH phone now: Settings > Developer > \"iPhone to iPhone UWB spike\" must be listed."
note "    If that row is missing, the phone got a Release build or the install did not take - do not run the"
note "    field log against it. Two-phone steps: docs/ops/IOS-UWB-SPIKE.md §4."
note "    Field log to fill in: docs/ops/IOS-UWB-SPIKE-BUILD.md §2."
