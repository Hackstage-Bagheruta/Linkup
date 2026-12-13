#!/usr/bin/env bash
# CI-1 (692f5662): Pre-seed the Robolectric android-all-instrumented jars into ~/.m2/repository
# from Google's Maven Central mirror (with repo1.maven.org fallback) so HTTP 429 rate limits on
# shared CI/dev hosts do not fail :app:testDebugUnitTest / :app:testReleaseUnitTest.
#
# Usage:
#   ./android/scripts/seed-robolectric-jars.sh [--force]
#
# Environment overrides:
#   M2_REPO                Target Maven repository dir (default: "$HOME/.m2/repository")
#   ROBOLECTRIC_MIRROR_URL Primary Maven mirror (default: Google Maven Central mirror)
#   ROBOLECTRIC_FALLBACK_URL Fallback Maven repo (default: https://repo1.maven.org/maven2)

set -euo pipefail

FORCE=0
if [[ "${1:-}" == "--force" ]]; then
  FORCE=1
fi

M2_REPO="${M2_REPO:-$HOME/.m2/repository}"
PRIMARY_REPO="${ROBOLECTRIC_MIRROR_URL:-https://maven-central.storage-download.googleapis.com/maven2}"
FALLBACK_REPO="${ROBOLECTRIC_FALLBACK_URL:-https://repo1.maven.org/maven2}"

# Exact android-all-instrumented coordinates resolved by Robolectric 4.14.1 for LinkUp's test SDKs:
#   API 21 (Lollipop):                              Robolectric internal sandbox baseline
#   API 30 (Build.VERSION_CODES.R):                 BluetoothStateReceiverTest
#   API 34 (Build.VERSION_CODES.UPSIDE_DOWN_CAKE):  Audit4LocationPermissionAndGpsTest, BluetoothStateReceiverTest, UplinkOptInTest
#   API 35 (default targetSdk):                     MeetMapClickBinderTest, WidgetRemoteViewsTest
VERSIONS=(
  "5.0.2_r3-robolectric-r0-i7"
  "11-robolectric-6757853-i7"
  "14-robolectric-10818077-i7"
  "15-robolectric-12650502-i7"
)

fetch_file() {
  local rel_path="$1"
  local dest="$2"
  local tmp="${dest}.tmp.$$"

  mkdir -p "$(dirname "$dest")"
  if [[ "$FORCE" -eq 0 && -s "$dest" ]]; then
    echo "  [cached] $rel_path"
    return 0
  fi

  local repo
  for repo in "$PRIMARY_REPO" "$FALLBACK_REPO"; do
    local url="${repo%/}/${rel_path}"
    echo "  [fetch]  $url"
    if curl --fail --location --silent --show-error --retry 3 --retry-delay 2 --connect-timeout 15 -o "$tmp" "$url"; then
      mv -f "$tmp" "$dest"
      return 0
    fi
    rm -f "$tmp"
    echo "  [warn]   failed from $repo, trying next..." >&2
  done

  echo "  [error]  could not fetch $rel_path from any repository" >&2
  return 1
}

verify_sha512() {
  local file="$1"
  local sha_file="${file}.sha512"
  if [[ ! -s "$sha_file" ]]; then
    return 0
  fi
  local expected actual
  expected="$(tr -d '[:space:]' < "$sha_file")"
  if command -v sha512sum >/dev/null 2>&1; then
    actual="$(sha512sum "$file" | awk '{print $1}')"
  elif command -v shasum >/dev/null 2>&1; then
    actual="$(shasum -a 512 "$file" | awk '{print $1}')"
  else
    return 0
  fi
  if [[ "$actual" != "$expected" ]]; then
    echo "  [error]  SHA-512 mismatch for $file (expected $expected, got $actual)" >&2
    rm -f "$file"
    return 1
  fi
}

echo "Seeding Robolectric android-all-instrumented jars into: $M2_REPO"
echo "Primary mirror: $PRIMARY_REPO"

for ver in "${VERSIONS[@]}"; do
  base="org/robolectric/android-all-instrumented/${ver}/android-all-instrumented-${ver}"
  echo "-> $ver"
  for ext in ".pom" ".pom.sha512" ".jar" ".jar.sha512"; do
    fetch_file "${base}${ext}" "${M2_REPO}/${base}${ext}"
  done
  verify_sha512 "${M2_REPO}/${base}.pom"
  verify_sha512 "${M2_REPO}/${base}.jar"
done

echo "Done. Robolectric jars seeded and verified in $M2_REPO."
