#!/usr/bin/env bash
# IOS-UWB-FIELD-INSTALL (task fe5914d2 follow-up): the ONE command that puts the UWB spike field build on
# every connected iPhone, with no chance of building the wrong tree.
#
#   DEVELOPMENT_TEAM=ABCDE12345 tools/ios/uwb_field_install.sh
#
# The field build is not a branch anybody can check out: it is `main` + `feat/uwb-spike-now` (a53d60c,
# 4d36a1a), plus OPTIONALLY `feat/uwb-spike-copy-results` (ffb98fa: the one-tap field sheet and the
# `uwb_sample` log event). Asking a human to merge two refs correctly while two phones are plugged in is how
# a phone ends up with a build nobody can name. So this wrapper does the merge into a THROWAWAY LOCAL
# branch, hands the result to tools/ios/xcodebuild_uwb_spike.sh (the Mac kit: Debug build + per-UDID
# install), and restores the checkout afterwards.
#
# The sheet branch is OPT-IN (`--with-field-sheet`) for a concrete reason, measured on 2026-12-13: `main`
# gained 4d4cc45 (`uwb_caps`) which edits ios/LinkUp/Logging/EventLogger.swift, and ffb98fa appended to the
# same enum and the same type in that file, so `main + feat/uwb-spike-copy-results` conflicts until ffb98fa
# is rebased (keep BOTH sides: the `uwb_caps` case and the `uwb_sample` case). The default is therefore the
# build that actually composes today; asking for the sheet when it cannot apply is exit 3 with the unmerged
# paths named, never a silently resolved conflict.
#
# What it refuses, and why:
#   * A dirty working tree - a local edit merged into the integration branch would make the phone build
#     unreproducible, and `git checkout` back to the operator's branch would either fail or carry the edit
#     into somebody else's work. Commit, stash or discard first. Untracked files are allowed and reported:
#     `ios/DerivedData-spike` and a local spike `project.yml` edit are both untracked by design.
#   * A zero-device or unready device BEFORE the build - a lock screen or an untrusted phone makes
#     `devicectl` fail, and finding that out after a multi-minute build (or in the room) is the failure mode
#     this exists to remove. Untrusted / Developer-Mode-off / locked is a named stop with the fix, per UDID.
#   * A merge conflict - it aborts the merge, deletes the temporary branch and puts the checkout back
#     where it found it, exit 3. It never leaves a half-merged tree behind for the next command to build.
#   * A non-Debug configuration - not offered at all here; the kit refuses it too, and every file that can
#     exchange a UWB token is inside `#if DEBUG`.
#
# What it cannot do: it never pushes (there is no `git push` in this script, because a throwaway
# integration branch must not reach origin - the self-test fails if one is ever added), it never touches
# `main` (it branches off `origin/main` and merges only remote-tracking refs into that new branch), it
# never merges into anything the operator already had, and it never deploys.
#
# Written to the macOS bash 3.2 subset like the kit it wraps: no associative arrays, no `${var,,}`, no
# `${var^^}`, no `mapfile`, no `[[ -v ]]`, no `&>>`, no `set -E`, and an array is only ever expanded as
# `${arr[@]+"${arr[@]}"}` so that an empty array cannot trip `set -u` (bash 3.2 aborts on a bare
# `"${empty[@]}"`).
#
# Verified on Linux: the self-test (tools/ios/uwb_field_install_selftest.sh) stubs uname/xcodegen/
# xcodebuild/xcrun and drives this script against real throwaway git repositories, so the merge logic, the
# refusals, the device table and the install loop execute for real here. Xcode, signing and a real
# devicectl install were NOT run - there is no Mac on this host (docs/ops/IOS-UWB-SPIKE-BUILD.md §5.2).
set -euo pipefail

script_name="uwb_field_install.sh"
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$script_dir/../.." && pwd)
ios_dir=$repo_root/ios
project_spec=$ios_dir/project.yml
kit=$script_dir/xcodebuild_uwb_spike.sh
derived_data=${SPIKE_DERIVED_DATA:-$ios_dir/DerivedData-spike}
app_bundle=$derived_data/Build/Products/Debug-iphoneos/LinkUp.app
work_dir=${TMPDIR:-/tmp}/uwb-field-install-$$
devices_json=$work_dir/devices.json
devices_py=$work_dir/uwb_field_devices.py

branch_main=main
branch_spike=feat/uwb-spike-now
branch_sheet=feat/uwb-spike-copy-results

dry_run=0
no_build=0
field_sheet=0
team_given=0
team=${DEVELOPMENT_TEAM:-}
if [ -n "$team" ]; then
    team_given=1
fi
requested_udids=()

integration_branch=""
integration_created=0
start_ref=""
start_sha=""
git_dir=""

usage() {
    cat <<'USAGE'
uwb_field_install.sh - build the UWB spike field build and install it on every connected iPhone.

Usage:
  DEVELOPMENT_TEAM=ABCDE12345 tools/ios/uwb_field_install.sh [options]

What it does, in order:
  1. preflight       Debug only; refuses a non-macOS host (unless --dry-run), a dirty tree, a missing tool.
  2. devices         lists the connected iPhones and STOPS before the build on an untrusted, locked or
                     Developer-Mode-off phone, naming the UDID and the fix.
  3. integration     fetches origin, creates a throwaway branch off origin/main and merges
                     feat/uwb-spike-now and feat/uwb-spike-copy-results into it. Local only. No push.
  4. build           hands the merged tree to tools/ios/xcodebuild_uwb_spike.sh (Debug build, main-build
                     guard, one install per UDID).
  5. install         prints one line per UDID and installs; then restores your branch and deletes the
                     throwaway branch, whatever happened.

Options:
  --team <ID>        Apple Developer team id. Same as DEVELOPMENT_TEAM=<ID>, which also works.
  --udid <UDID>      Install only on this phone. Repeatable. Default: every iOS device devicectl lists.
  --device <UDID>    Alias of --udid.
  --dry-run          Print the whole plan - the git commands, the device table, every build and install
                     command - and change nothing. The only mode that works off macOS.
  --no-build         Reuse the app bundle already built in ios/DerivedData-spike (or SPIKE_DERIVED_DATA)
                     and only install. Skips the fetch, the integration branch and the build.
  --with-field-sheet  Also merge feat/uwb-spike-copy-results (ffb98fa): the one-tap field sheet and the
                     uwb_sample log event. This is OPT-IN because that branch does not merge into main
                     today (ffb98fa and main's 4d4cc45 both edit ios/LinkUp/Logging/EventLogger.swift);
                     asking for it when it cannot apply stops with exit 3 and names the unmerged paths.
  --no-field-sheet   The default, stated explicitly: main + feat/uwb-spike-now only.
  -h, --help         This text.

Environment:
  DEVELOPMENT_TEAM     Apple Developer team id (Xcode > Settings > Accounts). Required for a real run.
  SPIKE_DERIVED_DATA   Optional. Default: ios/DerivedData-spike.

Exit codes: 0 ok | 2 preflight/usage refusal | 3 merge conflict (nothing built, checkout restored)
            4 device problem (none connected, untrusted, locked, Developer Mode off)
            1 build/install failure from the kit (the checkout is still restored).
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

warn() {
    printf '    WARNING: %s\n' "$*"
}

# show: print the exact command, quoted the way it would be typed.
show() {
    printf '    $ '
    printf '%q ' "$@"
    printf '\n'
}

# run: show the exact command, then run it. In --dry-run, only show.
run() {
    if [ "$dry_run" -eq 1 ]; then
        printf '    [dry-run] '
        printf '%q ' "$@"
        printf '\n'
        return 0
    fi
    show "$@"
    "$@"
}

have() {
    command -v "$1" >/dev/null 2>&1
}

# cleanup: restore the operator's checkout and delete the throwaway branch, on every exit path including a
# build failure. Never pushes, never deletes anything it did not create.
cleanup() {
    status=$?
    if [ "$integration_created" -eq 1 ]; then
        cd "$repo_root" 2>/dev/null || true
        if [ -n "$git_dir" ] && [ -f "$git_dir/MERGE_HEAD" ]; then
            git merge --abort >/dev/null 2>&1 || git reset --hard >/dev/null 2>&1 || true
        fi
        if [ -n "$start_ref" ]; then
            git checkout "$start_ref" >/dev/null 2>&1 || true
        elif [ -n "$start_sha" ]; then
            git checkout --detach "$start_sha" >/dev/null 2>&1 || true
        fi
        git branch -D "$integration_branch" >/dev/null 2>&1 || true
        if [ "$status" -ne 0 ]; then
            printf '\n%s: the checkout is back on %s and %s is deleted (nothing was pushed).\n' \
                "$script_name" "${start_ref:-$start_sha}" "$integration_branch" >&2
        fi
    fi
    rm -rf "$work_dir" 2>/dev/null || true
    return "$status"
}
trap cleanup EXIT

branches_label="main + $branch_spike"
if [ "$field_sheet" -eq 1 ]; then
    branches_label=$branches_label" + $branch_sheet"
fi
# --with-field-sheet re-renders it during the parse loop below.

# ---------------------------------------------------------------------------- arguments

while [ $# -gt 0 ]; do
    case "$1" in
        --team)
            [ $# -ge 2 ] || die "--team needs an Apple Developer team id" 2
            team=$2
            team_given=1
            shift
            ;;
        --team=*)
            team=${1#*=}
            team_given=1
            ;;
        --udid | --device)
            [ $# -ge 2 ] || die "$1 needs a UDID value" 2
            requested_udids+=("$2")
            shift
            ;;
        --udid=* | --device=*)
            requested_udids+=("${1#*=}")
            ;;
        --dry-run)
            dry_run=1
            ;;
        --no-build)
            no_build=1
            ;;
        --with-field-sheet)
            field_sheet=1
            branches_label="main + $branch_spike + $branch_sheet"
            ;;
        --no-field-sheet)
            field_sheet=0
            branches_label="main + $branch_spike"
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

# ---------------------------------------------------------------------------- 1/5 preflight

step "1/5 preflight"

host_os=$(uname -s)
if [ "$host_os" != "Darwin" ]; then
    if [ "$dry_run" -ne 1 ]; then
        die "this script builds with Xcode and installs with devicectl, both macOS-only; on $host_os only --dry-run is available" 2
    fi
    note "    host: $host_os (not macOS - only --dry-run is possible here; every real step below is printed, not run)"
else
    note "    host: Darwin $(uname -r)"
fi

[ -f "$project_spec" ] || die "no $project_spec: run this from a LinkUp checkout" 2
have git || die "git is not on PATH" 2
git -C "$repo_root" rev-parse --git-dir >/dev/null 2>&1 || die "$repo_root is not a git checkout" 2
git_dir=$(cd "$repo_root" && git rev-parse --absolute-git-dir 2>/dev/null || true)
if [ -z "$git_dir" ]; then
    git_dir=$(cd "$repo_root" && git rev-parse --git-dir)
    case "$git_dir" in
        /*) ;;
        *) git_dir=$repo_root/$git_dir ;;
    esac
fi
[ -f "$kit" ] || die "the Mac kit is missing: $kit" 2
if [ "$no_build" -eq 0 ] && [ "$dry_run" -eq 0 ] && [ ! -x "$kit" ]; then
    die "the Mac kit is not executable: chmod +x $kit" 2
fi

note "    repo: $repo_root"
note "    configuration: Debug (the #if DEBUG gate is what makes the spike screen exist)"
if [ "$team_given" -eq 1 ]; then
    note "    DEVELOPMENT_TEAM: $team"
elif [ "$dry_run" -eq 1 ]; then
    note "    DEVELOPMENT_TEAM: unset -> a real run stops here with exit 2; the plan below shows YOUR_TEAM_ID"
else
    die "no Apple Developer team id: pass --team ABCDE12345 or export DEVELOPMENT_TEAM=ABCDE12345 (Xcode > Settings > Accounts > Team ID)" 2
fi

if [ "$no_build" -eq 1 ]; then
    note "    --no-build: reusing the app bundle in $derived_data, skipping fetch/integration/build"
else
    for tool in xcodegen xcodebuild xcrun python3; do
        if have "$tool"; then
            note "    tool: $tool -> $(command -v "$tool")"
        elif [ "$dry_run" -eq 1 ]; then
            note "    tool: $tool -> MISSING here (a real run needs it)"
        else
            die "missing required tool: $tool (xcodegen: brew install xcodegen; xcodebuild/xcrun: install Xcode; python3: xcode-select --install)" 2
        fi
    done
fi

# A dirty tree is a hard stop: the build must be a commit somebody can name.
if [ "$no_build" -eq 0 ]; then
    dirty=$(git -C "$repo_root" status --porcelain --untracked-files=no 2>/dev/null || true)
    if [ -n "$dirty" ]; then
        printf '\nSTOPPING: the working tree has uncommitted changes to tracked files:\n\n' >&2
        printf '%s\n' "$dirty" | sed 's/^/  /' >&2
        cat >&2 <<'DIRTY'

The phones must get a build of a named commit, and switching to the integration branch would either fail or
carry your edit into it. Pick one, then re-run:

  git stash push -u          # keep the edit, come back to it
  git commit -am 'wip'       # or commit it on your own branch
  git checkout -- .          # or discard it

Untracked files (ios/DerivedData-spike, a local ios/project.yml copy) are fine and do not stop this script.
DIRTY
        exit 2
    fi
    untracked=$(git -C "$repo_root" status --porcelain --untracked-files=normal 2>/dev/null | grep -c '^??' || true)
    if [ "$untracked" != "0" ]; then
        warn "ignoring $untracked untracked path(s) - the integration branch is built from committed content only"
    fi
fi

note "    start: $(git -C "$repo_root" rev-parse --abbrev-ref HEAD) @ $(git -C "$repo_root" rev-parse --short HEAD)"

# ---------------------------------------------------------------------------- 2/5 devices, before the build

step "2/5 devices: is every phone we are about to install on actually ready?"

devices_readable=0
if have xcrun && have python3; then
    devices_readable=1
fi

write_devices_py() {
    mkdir -p "$work_dir"
    cat >"$devices_py" <<'PY'
"""IOS-UWB-FIELD-INSTALL: turn `devicectl list devices --json-output` into lines the wrapper can read.

One line per iOS device, pipe-separated:

    udid|name|model|ios|pairing|boot|devmode|lock|state

`state` is the readiness verdict this wrapper acts on: ready | untrusted | devmode_off | locked.

`devicectl`'s schema has moved fields between Xcode releases (the Mac kit's helper says the same and looks
the documented path up first, then falls back to a recursive search by key name), so every lookup here is
tolerant: a key that is genuinely absent prints as `?` and does NOT make the device unready. That is
deliberate - refusing to install because a field name was renamed would be a worse failure than the one this
check exists to prevent. The keys it does act on are named in docs/ops/IOS-UWB-SPIKE-BUILD.md §5.2.
"""

import json
import sys

UNREADY_PAIRING = ("unpaired", "notpaired", "not_paired", "pending", "unsupported", "rejected")
DEVMODE_OFF = ("disabled", "notenabled", "not_enabled", "off", "false")
LOCKED = ("locked", "lock", "true")
NOT_BOOTED = ("shutdown", "off", "notbooted", "not_booted", "booting")


def dig(node, *keys):
    current = node
    for key in keys:
        if not isinstance(current, dict) or key not in current:
            return None
        current = current[key]
    return current


def first_value(node, key):
    if isinstance(node, dict):
        if key in node:
            value = node[key]
            if isinstance(value, (str, int, float, bool)) and str(value).strip():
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


def text(node, *path):
    """Documented path first, then a recursive search for the key; `?` when genuinely absent."""
    value = dig(node, *path)
    if value is None or (isinstance(value, str) and not value.strip()):
        value = first_value(node, path[-1])
    if value is None or (isinstance(value, str) and not value.strip()):
        return "?"
    return str(value).strip()


def state_of(pairing, boot, devmode, lock):
    if pairing != "?" and pairing.lower() in UNREADY_PAIRING:
        return "untrusted"
    if devmode != "?" and devmode.lower() in DEVMODE_OFF:
        return "devmode_off"
    if lock != "?" and lock.lower() in LOCKED:
        return "locked"
    if boot != "?" and boot.lower() in NOT_BOOTED:
        return "locked"
    return "ready"


def main(argv):
    if len(argv) < 2:
        sys.stderr.write("usage: uwb_field_devices.py <devicectl.json>\n")
        return 2
    try:
        with open(argv[1], "r", encoding="utf-8") as handle:
            doc = json.load(handle)
    except (OSError, ValueError) as error:
        sys.stderr.write("cannot read devicectl JSON at %s: %s\n" % (argv[1], error))
        return 4
    devices = dig(doc, "result", "devices")
    if devices is None:
        devices = dig(doc, "devices")
    if not isinstance(devices, list):
        devices = first_value(doc, "devices")
    if not isinstance(devices, list):
        devices = []
    rows = []
    for device in devices:
        platform = text(device, "hardwareProperties", "platform")
        if platform != "?" and platform.lower() != "ios":
            continue
        reality = text(device, "hardwareProperties", "reality")
        if reality != "?" and reality.lower() != "physical":
            continue
        udid = text(device, "hardwareProperties", "udid")
        if udid == "?":
            udid = text(device, "identifier")
        if udid == "?":
            continue
        name = text(device, "deviceProperties", "name")
        model = text(device, "hardwareProperties", "marketingName")
        if model == "?":
            model = text(device, "deviceProperties", "productType")
        os_version = text(device, "deviceProperties", "osVersionNumber")
        pairing = text(device, "connectionProperties", "pairingState")
        boot = text(device, "deviceProperties", "bootState")
        devmode = text(device, "deviceProperties", "developerModeStatus")
        lock = text(device, "deviceProperties", "lockState")
        rows.append(
            [
                udid,
                name,
                model,
                os_version,
                pairing,
                boot,
                devmode,
                lock,
                state_of(pairing, boot, devmode, lock),
            ]
        )
    if not rows:
        sys.stderr.write(
            "no iOS device in %s: nothing is connected, or the phone has not been trusted yet\n" % argv[1]
        )
        return 3
    for row in rows:
        sys.stdout.write("|".join(row) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
PY
}

target_udids=()
target_names=()
target_states=()

# select_targets <table>: print one line per phone, collect the target UDIDs, mark the unready ones.
select_targets() {
    while IFS='|' read -r one_udid one_name one_model one_os one_pairing one_boot one_devmode one_lock one_state; do
        [ -n "$one_udid" ] || continue
        selected=1
        if [ "${#requested_udids[@]}" -gt 0 ]; then
            selected=0
            for want in ${requested_udids[@]+"${requested_udids[@]}"}; do
                if [ "$want" = "$one_udid" ]; then
                    selected=1
                fi
            done
        fi
        if [ "$selected" -eq 1 ]; then
            target_udids+=("$one_udid")
            target_names+=("$one_name")
            target_states+=("$one_state")
            marker=""
            if [ "$one_state" != "ready" ]; then
                marker="  <-- $one_state (devmode=$one_devmode lock=$one_lock)"
            fi
            printf '    target %-44s %-14s %-11s iOS %-6s %s/%s%s\n' \
                "$one_udid" "$one_name" "$one_model" "$one_os" "$one_pairing" "$one_boot" "$marker"
        else
            printf '    skip   %-44s %-14s %-11s iOS %-6s (not selected by --udid)\n' \
                "$one_udid" "$one_name" "$one_model" "$one_os"
        fi
    done <<SELECTED
$1
SELECTED
}

# refuse_unready_targets: an untrusted, locked or Developer-Mode-off phone is a named stop, and it happens
# BEFORE the build. A phone that locks or unpairs later fails the install itself; this stops the run early.
refuse_unready_targets() {
    index=0
    while [ "$index" -lt "${#target_states[@]}" ]; do
        if [ "${target_states[$index]}" != "ready" ]; then
            printf '\nSTOPPING before the build: %s (%s) is not installable.\n\n' \
                "${target_udids[$index]}" "${target_names[$index]}" >&2
            case "${target_states[$index]}" in
                untrusted)
                    cat >&2 <<'UNTRUSTED'
devicectl reports this iPhone as NOT PAIRED - this Mac has never been trusted by it, so an install would
fail. On the phone: unlock it, plug it in, tap Trust on "Trust This Computer?" and enter the passcode. If the
prompt never appears: Settings > General > Transfer or Reset iPhone > Reset > Reset Location & Privacy, then
replug. Re-run this command afterwards.
UNTRUSTED
                    ;;
                devmode_off)
                    cat >&2 <<'DEVMODE'
devicectl reports Developer Mode OFF on this iPhone, and iOS refuses a devicectl install without it.
On the phone: Settings > Privacy & Security > Developer Mode > On, then restart the phone. Re-run afterwards.
DEVMODE
                    ;;
                *)
                    cat >&2 <<'LOCKED'
devicectl reports this iPhone as LOCKED (or not booted). Unlock it with the passcode, leave it on the Home
screen, and re-run. A phone that locks between this check and the install fails the install, not the check.
LOCKED
                    ;;
            esac
            exit 4
        fi
        index=$((index + 1))
    done
}

if [ "$devices_readable" -eq 0 ]; then
    if [ "$dry_run" -eq 1 ]; then
        note "    [dry-run] xcrun is not on PATH on this host, so the device table cannot be read here."
        note "              On the Mac this step runs: xcrun devicectl list devices --json-output <json>,"
        note "              then one line per iPhone, and STOPS before the build on an unready phone:"
        note "                untrusted   -> unlock, tap Trust on 'Trust This Computer?', re-run"
        note "                locked      -> unlock the phone, leave it on the Home screen"
        note "                devmode_off -> Settings > Privacy & Security > Developer Mode on, restart"
    else
        note "    skipped: xcrun or python3 is not on PATH here; the Mac kit still checks devices before installing"
    fi
else
    mkdir -p "$work_dir"
    write_devices_py
    table=""
    if [ "$dry_run" -eq 1 ]; then
        # Read-only on purpose: a plan that names the real phones is worth far more than one that says
        # "<UDID>", and `devicectl list` touches nothing.
        note "    [dry-run] read-only, so the plan can name the real phones:"
        note "              xcrun devicectl list devices --json-output $devices_json"
        if xcrun devicectl list devices --json-output "$devices_json" >/dev/null 2>&1; then
            table=$(python3 "$devices_py" "$devices_json" 2>/dev/null) || table=""
        fi
        if [ -z "$table" ]; then
            note "    [dry-run] devicectl gave no table here (no phone plugged in, or not trusted yet);"
            note "              the real run stops at this point with the plug-in / Trust / Developer Mode list"
        fi
    else
        run xcrun devicectl list devices --json-output "$devices_json"
        if ! table=$(python3 "$devices_py" "$devices_json"); then
            printf '\nSTOPPING before the build: no installable iPhone.\n\n' >&2
            cat >&2 <<'NODEV'
Nothing was built and nothing was installed. In this order:

  1. plug the iPhones in with a cable (a hub, or a charge-only cable, is the usual culprit),
  2. unlock each phone and leave it on the Home screen,
  3. tap Trust on "Trust This Computer?" and enter the passcode,
  4. Settings > Privacy & Security > Developer Mode > On (the first time it needs a restart),
  5. re-run this command.
NODEV
            exit 4
        fi
    fi

    if [ -n "$table" ]; then
        select_targets "$table"
        # An --udid that matched nothing gets its own message first: "no target phone selected" would be
        # true but useless to the person who typed a stale UDID.
        for want in ${requested_udids[@]+"${requested_udids[@]}"}; do
            found=0
            for one_udid in ${target_udids[@]+"${target_udids[@]}"}; do
                if [ "$one_udid" = "$want" ]; then
                    found=1
                fi
            done
            if [ "$found" -eq 0 ]; then
                die "--udid $want is not connected (or not paired): the table above is what devicectl sees" 4
            fi
        done
        if [ "${#target_udids[@]}" -eq 0 ]; then
            die "no target phone selected: nothing was installed" 4
        fi
        refuse_unready_targets
        note "    phones ready: ${#target_udids[@]}"
    fi
fi

if [ "${#requested_udids[@]}" -gt 0 ]; then
    for want in ${requested_udids[@]+"${requested_udids[@]}"}; do
        note "    --udid given: only $want is installed on"
    done
fi

# ---------------------------------------------------------------------------- 3/5 integration branch

kit_args=()
for one in ${requested_udids[@]+"${requested_udids[@]}"}; do
    kit_args+=(--udid "$one")
done
if [ "$dry_run" -eq 1 ]; then
    kit_args+=(--dry-run)
fi

if [ "$no_build" -eq 1 ]; then
    step "3/5 integration branch: skipped (--no-build)"
    note "    --no-build installs the bundle already in $derived_data, so no branch is created."
    warn "the app being installed is whatever was built last; it is not re-verified against these branches"
else
    step "3/5 integration branch: origin/$branches_label"
    start_ref=$(git -C "$repo_root" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
    if [ -z "$start_ref" ]; then
        start_sha=$(git -C "$repo_root" rev-parse HEAD)
        note "    start: detached HEAD at $start_sha (restored as a detached HEAD afterwards)"
    fi

    fetch_branches=("$branch_main" "$branch_spike")
    if [ "$field_sheet" -eq 1 ]; then
        fetch_branches+=("$branch_sheet")
    fi

    if [ "$dry_run" -eq 1 ]; then
        integration_branch="uwb-field-install/<utc-timestamp>-<pid>"
        run git -C "$repo_root" fetch origin --prune ${fetch_branches[@]+"${fetch_branches[@]}"}
        run git -C "$repo_root" checkout -b "$integration_branch" "origin/$branch_main"
        run git -C "$repo_root" merge --no-ff --no-edit \
            -m "uwb-field-install: merge origin/$branch_spike" "origin/$branch_spike"
        if [ "$field_sheet" -eq 1 ]; then
            run git -C "$repo_root" merge --no-ff --no-edit \
                -m "uwb-field-install: merge origin/$branch_sheet" "origin/$branch_sheet"
        fi
        note "    [dry-run] then, after the build: git checkout <your branch> && git branch -D $integration_branch"
        note "    [dry-run] and never git push: that branch is throwaway and must not reach origin"
    else
        run git -C "$repo_root" fetch origin --prune ${fetch_branches[@]+"${fetch_branches[@]}"}

        for needed in ${fetch_branches[@]+"${fetch_branches[@]}"}; do
            if ! git -C "$repo_root" rev-parse --verify --quiet "refs/remotes/origin/$needed" >/dev/null; then
                if [ "$needed" = "$branch_sheet" ]; then
                    die "origin/$branch_sheet does not exist: the one-tap field sheet is not on the remote. Re-run with --no-field-sheet for the minimum spike (main + feat/uwb-spike-now)." 2
                fi
                die "origin/$needed does not exist after the fetch: is the remote reachable? (git fetch origin)" 2
            fi
        done

        integration_branch="uwb-field-install/$(date -u +%Y%m%dT%H%M%SZ)-$$"
        integration_created=1
        run git -C "$repo_root" checkout -b "$integration_branch" "origin/$branch_main"

        merge_into_integration() {
            one_branch=$1
            note "    origin/$one_branch -> $(git -C "$repo_root" rev-parse --short "origin/$one_branch") ($(git -C "$repo_root" log -1 --format='%s' "origin/$one_branch"))"
            if ! git -C "$repo_root" merge --no-ff --no-edit \
                -m "uwb-field-install: merge origin/$one_branch into $integration_branch" \
                "origin/$one_branch"; then
                printf '\nSTOPPING: origin/%s does not merge cleanly into %s.\n\n' \
                    "$one_branch" "$integration_branch" >&2
                unmerged=$(git -C "$repo_root" diff --name-only --diff-filter=U 2>/dev/null || true)
                if [ -n "$unmerged" ]; then
                    printf 'Unmerged path(s):\n' >&2
                    printf '%s\n' "$unmerged" | sed 's/^/  /' >&2
                    printf '\n' >&2
                fi
                cat >&2 <<'CONFLICT'
Nothing was built and nothing was installed. This wrapper aborts the merge, deletes the throwaway branch and
puts your checkout back where it was, because a half-merged tree must never be the thing that gets built.
This script will not resolve a Swift conflict on your behalf.

The usual cause is that main moved: `git log --oneline origin/main..origin/<branch>` lists what the branch
does not have, and `git log --oneline origin/<branch>..origin/main -- <the path above>` shows the commit on
main it collides with (on 2026-12-13 that was 4d4cc45 `uwb_caps`, colliding with ffb98fa's `uwb_sample` in
ios/LinkUp/Logging/EventLogger.swift; the fix there is to keep BOTH enum cases and BOTH methods).

To see it on a branch of your own, without this script:

  git fetch origin
  git switch -c look-at-the-conflict origin/main
  git merge --no-commit --no-ff origin/<branch>      # the paths above, with conflict markers

Then rebase the branch onto origin/main and push it as a NEW branch (never force-push an existing one), and
report the conflict to its owner. Re-run this script with --no-field-sheet to get main + feat/uwb-spike-now,
which merges cleanly today.
CONFLICT
                exit 3
            fi
        }
        merge_into_integration "$branch_spike"
        if [ "$field_sheet" -eq 1 ]; then
            merge_into_integration "$branch_sheet"
        fi
        note "    integration branch: $integration_branch ($(git -C "$repo_root" rev-parse --short HEAD))"
    fi
fi

# ---------------------------------------------------------------------------- 4/5 build + 5/5 install

if [ "$no_build" -eq 1 ]; then
    step "4/5 build: skipped (--no-build)"
    if [ "$dry_run" -eq 0 ] && [ ! -d "$app_bundle" ]; then
        other=""
        for candidate in "$derived_data/Build/Products/Debug-iphoneos"/*.app; do
            if [ -d "$candidate" ]; then
                other=$candidate
                break
            fi
        done
        if [ -n "$other" ]; then
            app_bundle=$other
            note "    no LinkUp.app at the default path; using $app_bundle"
        else
            die "--no-build but there is no .app in $derived_data/Build/Products/Debug-iphoneos. Run once without --no-build to produce it." 1
        fi
    fi
    note "    app: $app_bundle"
else
    step "4/5 build: Debug device build through the Mac kit (xcodebuild_uwb_spike.sh)"
    note "    kit: $kit"
    note "    derived data: $derived_data"
    if [ "$team_given" -eq 1 ] && [ "$dry_run" -eq 0 ]; then
        show env DEVELOPMENT_TEAM="$team" "$kit" ${kit_args[@]+"${kit_args[@]}"}
    else
        show "$kit" ${kit_args[@]+"${kit_args[@]}"}
    fi
    # The kit is its own printer in --dry-run: it builds and installs nothing there, so it is executed in
    # both modes and its five-step plan appears inside this one. In a real run it is the build.
    if [ "$team_given" -eq 1 ] && [ "$dry_run" -eq 0 ]; then
        DEVELOPMENT_TEAM="$team" "$kit" ${kit_args[@]+"${kit_args[@]}"} ||
            die "the Mac kit failed (exit $?). It printed the exact failing command above; the checkout has been restored and nothing was pushed." 1
    else
        "$kit" ${kit_args[@]+"${kit_args[@]}"} ||
            die "the Mac kit failed (exit $?). It printed the exact failing command above; the checkout has been restored and nothing was pushed." 1
    fi

    if [ "$dry_run" -eq 0 ]; then
        [ -d "$app_bundle" ] || die "the kit reported success but $app_bundle does not exist: nothing to install" 1
        note "    app: $app_bundle"
    fi
fi

step "5/5 install: one line per UDID"

if [ "$no_build" -eq 0 ]; then
    note "    installs are performed by the kit above, one '==> install on <UDID>' step per phone."
    for one in ${target_udids[@]+"${target_udids[@]}"}; do
        note "    target: $one"
    done
else
    install_count=0
    for one in ${target_udids[@]+"${target_udids[@]}"}; do
        step "install on $one"
        run xcrun devicectl device install app --device "$one" "$app_bundle"
        install_count=$((install_count + 1))
    done
    note "installed from one build: $install_count device(s)"
fi

if [ "$dry_run" -eq 1 ]; then
    step "dry run complete: nothing was fetched, merged, built or installed"
    note "On the Mac the same command with --team (or DEVELOPMENT_TEAM) set runs every step above for real."
    exit 0
fi

step "done: the field build is on every listed iPhone"
note "    integration:  origin/$branches_label"
note "    app:          $app_bundle"
note "    configuration: Debug (the spike screen is #if DEBUG - a Release install would show no Developer row)"
note ""
note "    On EACH phone now: Settings > Developer > \"iPhone to iPhone UWB spike\" must be listed."
note "    If that row is missing the phone got a Release build or the install did not take - do not run the"
note "    field log against it."
if [ "$field_sheet" -eq 1 ]; then
    note "    Four-mark sheet: open that row, then tap 'Record 0.5 m and copy the sheet' at each of the four"
    note "    tape marks (0.5 / 1 / 3 / 5 m). Four taps, one paste. The rows land in the log as uwb_sample too."
else
    note "    This build is main + $branch_spike (no field sheet): the screen prints the six rows and you"
    note "    write them down, and no uwb_sample event is written. For the one-tap sheet re-run with"
    note "    --with-field-sheet once origin/$branch_sheet merges into main."
fi
note "    Two-phone steps: docs/ops/IOS-UWB-SPIKE.md §4. Log template: docs/ops/IOS-UWB-SPIKE-BUILD.md §3."
