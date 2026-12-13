#!/usr/bin/env bash
# LINKUP-EVENT-TRIAGE (deliverable 2): pull `linkup-events.jsonl` off one or more iPhones and triage it, in one
# command, on the Mac that has the phones plugged in.
#
#   tools/ios/pull_and_triage.sh <udid> [<udid> ...]
#   tools/ios/pull_and_triage.sh --build 3369b81 <udid> <udid>
#   tools/ios/pull_and_triage.sh --out ~/field/0812 <udid>
#
# What it does, per device: copy the app container's `Documents/linkup-events.jsonl` out with `xcrun devicectl
# device copy from` (the command `docs/ops/IOS-UWB-SPIKE.md` §7 documents), save it as `<udid>-<UTC stamp>.jsonl` so
# two runs never overwrite each other, then run `tools/ios/triage_events.mjs` over ALL the pulled files at once, so
# the cross-phone PAIR TRACE ("written on this phone, read on that one") is printed too.
#
# It fails loudly, never silently: no `xcrun`/devicectl, no device with that UDID, a copy that produced an empty
# file, or a triage that found no pairing trace at all, each ends this script non-zero with a message that says what
# to do next. A "successful" run that pulled nothing is the failure mode this script exists to prevent.
#
# The triage half runs anywhere Node runs (Linux included): `node tools/ios/triage_events.mjs <file.jsonl> ...`.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
triage="$repo_root/tools/ios/triage_events.mjs"
bundle_id="org.linkup.app"
out_dir="$repo_root/uwb-logs"
build_label=""
udids=()
truth_args=()

usage() {
    cat >&2 <<USAGE
usage: tools/ios/pull_and_triage.sh [--build <sha>] [--out <dir>] [--bundle <id>]
                                    [--truth <deg>|<walk>:<deg>] <udid> [<udid> ...]

  --build <sha>    label the run with the build it came from (LOG-v1 has no build field)
  --out <dir>      where to keep the pulled files (default: \$repo/uwb-logs)
  --bundle <id>    app bundle id (default: org.linkup.app)
  --truth <deg>    FIND-DIRECTION-TELEMETRY: the true bearing to the friend, read off a compass during the walk.
                   Plain degrees apply to every walk; \`3:210\` applies to walk 3 only; repeat per walk. This is
                   what turns the find_bearing table into an error distribution and can say the arrow pointed at
                   the MIRROR of the friend instead of the friend.
  <udid>           device UDID or name, exactly as \`xcrun devicectl list devices\` prints it

Get a UDID with:   xcrun devicectl list devices
Triage only, no Mac: node tools/ios/triage_events.mjs <file.jsonl> [...]
USAGE
    exit 2
}

need_value() {
    if [[ $# -lt 2 || -z "$2" ]]; then
        echo "pull_and_triage: $1 needs a value" >&2
        usage
    fi
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --build)
                need_value "$@"
                build_label="$2"
                shift 2
                ;;
            --out)
                need_value "$@"
                out_dir="$2"
                shift 2
                ;;
            --bundle)
                need_value "$@"
                bundle_id="$2"
                shift 2
                ;;
            --truth)
                need_value "$@"
                truth_args+=(--truth "$2")
                shift 2
                ;;
            -h | --help)
                usage
                ;;
            -*)
                echo "pull_and_triage: unknown flag $1" >&2
                usage
                ;;
            *)
                udids+=("$1")
                shift
                ;;
        esac
    done
    if [[ ${#udids[@]} -eq 0 ]]; then
        echo "pull_and_triage: name at least one device UDID" >&2
        usage
    fi
}

require_tools() {
    if ! command -v xcrun >/dev/null 2>&1; then
        echo "pull_and_triage: FAIL xcrun not found." >&2
        echo "  Pulling the app container needs Xcode's command line tools on a Mac: xcode-select --install, then" >&2
        echo "  \`xcrun devicectl list devices\` must answer. On Linux there is nothing to pull with — copy the file" >&2
        echo "  out by hand (Settings > Developer > Gate 2 Event Log > Export log) and run:" >&2
        echo "    node tools/ios/triage_events.mjs <file.jsonl> [<file.jsonl> ...]" >&2
        exit 2
    fi
    if ! xcrun devicectl list devices >/dev/null 2>&1; then
        echo "pull_and_triage: FAIL \`xcrun devicectl list devices\` did not work." >&2
        echo "  install/repair the Xcode command line tools, and accept the developer image prompt once." >&2
        exit 2
    fi
    if ! command -v node >/dev/null 2>&1; then
        echo "pull_and_triage: FAIL node not found — the triage step is Node with no dependencies (node --version)." >&2
        exit 2
    fi
}

device_listing() {
    # Printed verbatim in every failure path: guessing at a UDID is the usual cause.
    xcrun devicectl list devices 2>&1 | sed 's/^/  /'
}

pull_one() {
    local udid="$1"
    local stamp
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    local safe_udid
    safe_udid=$(printf '%s' "$udid" | tr -c 'A-Za-z0-9._-' '_')
    local dest="$out_dir/${safe_udid}-${stamp}.jsonl"

    if ! xcrun devicectl list devices 2>/dev/null | grep -Fq -- "$udid"; then
        echo "pull_and_triage: FAIL no connected device matches '$udid'." >&2
        echo "  devices devicectl can see right now:" >&2
        device_listing >&2
        echo "  (an iPhone that is locked, or has not been trusted on this Mac, does not appear as a copy target)" >&2
        return 1
    fi

    echo "pull: $udid -> $dest"
    if ! xcrun devicectl device copy from \
        --device "$udid" \
        --domain-type appDataContainer \
        --domain-identifier "$bundle_id" \
        --source Documents/linkup-events.jsonl \
        --destination "$dest" >"$out_dir/${safe_udid}-${stamp}.copy.log" 2>&1; then
        echo "pull_and_triage: FAIL devicectl could not copy the container file from $udid." >&2
        sed 's/^/  /' "$out_dir/${safe_udid}-${stamp}.copy.log" >&2
        echo "  If the flags above are wrong on this Xcode, devicectl prints the real ones:" >&2
        echo "    xcrun devicectl device copy from --help" >&2
        echo "  Or export by hand: the app's Settings > Developer > Gate 2 Event Log > Export log (.jsonl)." >&2
        return 1
    fi
    if [[ ! -s "$dest" ]]; then
        echo "pull_and_triage: FAIL the copy produced an empty file: $dest" >&2
        echo "  The container was reached but linkup-events.jsonl is empty or absent — the app has not logged yet" >&2
        echo "  (Settings > Developer > Gate 2 Event Log, then reproduce and pull again)." >&2
        return 1
    fi
    echo "pull: $(wc -l <"$dest" | tr -d ' ') lines, $(wc -c <"$dest" | tr -d ' ') bytes"
    printf '%s\n' "$dest"
}

main() {
    parse_args "$@"
    require_tools
    mkdir -p "$out_dir"

    local pulled=()
    local failed=0
    for udid in "${udids[@]}"; do
        local dest
        if dest=$(pull_one "$udid"); then
            # pull_one prints progress on stdout and the path on the last line.
            pulled+=("$(printf '%s\n' "$dest" | tail -n 1)")
        else
            failed=1
        fi
    done

    if [[ ${#pulled[@]} -eq 0 ]]; then
        echo "pull_and_triage: FAIL nothing was pulled, so there is nothing to triage." >&2
        exit 1
    fi

    echo
    echo "triage: ${#pulled[@]} file(s) in $out_dir"
    local triage_args=()
    if [[ -n "$build_label" ]]; then
        triage_args+=(--build "$build_label")
    fi
    triage_args+=("${truth_args[@]+"${truth_args[@]}"}")
    local status=0
    node "$triage" "${triage_args[@]+"${triage_args[@]}"}" "${pulled[@]}" || status=$?

    if [[ $status -eq 3 ]]; then
        echo >&2
        echo "pull_and_triage: triage says at least one pulled file has NO pairing trace." >&2
        echo "  That is a real result, not a tool failure: the run never reached pairing, or the pull caught an" >&2
        echo "  empty/rotated file. Keep the files in $out_dir and read the VERDICT before acting on the run." >&2
    elif [[ $status -ne 0 ]]; then
        echo "pull_and_triage: FAIL triage exited $status" >&2
    fi

    if [[ $failed -ne 0 && $status -eq 0 ]]; then
        echo "pull_and_triage: partial pull — at least one device failed above; the triage covers the rest." >&2
        exit 1
    fi
    exit $status
}

main "$@"
