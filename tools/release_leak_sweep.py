#!/usr/bin/env python3
"""AUDIT-X: cross-cutting release-leak sweep for LinkUp (Android APK/AAB + iOS sources).

AUDIT-1..7 each closed one leak. This sweep proves the *class* stays closed: demo organizer
key material, the LogV1 peer log, developer/test hooks and debug-only flags must never reach a
release artifact.

Usage (repo root):
    python3 tools/release_leak_sweep.py                  # source + discovered artifact checks
    python3 tools/release_leak_sweep.py --apk path.apk   # explicit artifact (repeatable)
    python3 tools/release_leak_sweep.py --strict         # a missing release artifact is a FAIL
    python3 tools/release_leak_sweep.py --negative-control        # source self-test: leaks MUST fail
    python3 tools/release_leak_sweep.py --artifact-negative-control app-debug.apk   # A7 MUST fail

Exit codes: 0 = every rule PASS (SKIP is not a failure, see --strict), 1 = at least one FAIL.
With --strict, a missing release artifact is a FAIL instead of a SKIP (what CI uses).

Rules
  A1 android-src-demo-material     no RFC 8032 demo seed/public key in src/main or src/release
  A2 android-flavor-pairing        every src/debug file has a src/release stub, and the stub is inert;
                                   a stub-less debug file fails only when src/main really references
                                   a type it declares (qualified, imported, or unqualified and
                                   unresolvable in src/main), never on a shared simple name
  A3 android-logv1-gated           LogV1Logger is only built with enabled = BuildConfig.DEBUG,
                                   and its default is fail-closed (false)
  A4 android-debug-defaults        no `isDebug`/`enabled` parameter defaulting to true in src/main
  A5 android-assets-clean          bundled org_keys.json carries no organizer keys
  A6 android-test-hooks            sendTest*/demo*/inject* service methods carry no literal seed
  A7 android-artifact              release APK/AAB has no demo material in dex/assets/resources
                                   and no src/debug hook symbol (obstacle filter, demo
                                   broadcasters, Gate-2 UI, HLL reset) in the dex string pool
  I1 ios-demo-material-outside-debug  demo material in iOS target sources only inside #if DEBUG
  I2 ios-test-hooks-gated          demo/test-hook declarations only inside #if DEBUG
  I3 ios-release-config            Release build settings do not define DEBUG / -DDEBUG
  I4 ios-assets-clean              bundled ios/LinkUp/Resources/org_keys.json carries no keys
  X1 no-demo-identity-literals     no obvious placeholder user ids in production sources
"""
from __future__ import annotations

import argparse
import fnmatch
import io
import json
import os
import re
import shutil
import sys
import tempfile
import zipfile

DEMO_SEED_HEX = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"
DEMO_PK_HEX = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
DEMO_TOKENS = [
    (DEMO_SEED_HEX, "RFC 8032 demo organizer seed"),
    (DEMO_PK_HEX, "RFC 8032 demo organizer public key"),
    ("Demo Organizer Test Key", "demo organizer key label"),
]
PLACEHOLDER_IDS = [
    "0123456789abcdef",
    "deadbeefdeadbeef",
    "ffffffffffffffff",
    "b2b2b2b2b2b2b2b2",
]
ANDROID_MAIN = os.path.join("android", "app", "src", "main")
ANDROID_RELEASE = os.path.join("android", "app", "src", "release")
ANDROID_DEBUG = os.path.join("android", "app", "src", "debug")
IOS_APP = os.path.join("ios", "LinkUp")
APK_GLOBS = [
    os.path.join("android", "app", "build", "outputs", "apk", "release", "*.apk"),
    os.path.join("android", "app", "build", "outputs", "bundle", "release", "*.aab"),
]
# Debug-only sourceset symbols (AUDIT-7 moved the demo broadcasters, the obstacle filter and the
# map launcher into android/app/src/debug/). AGP does not enable R8/minify for the release build
# type, so Kotlin names and UI copy survive verbatim in the dex string pool: their presence in a
# release artifact means debug code was compiled into src/main, and absence is provable.
DEBUG_HOOK_TOKENS = [
    ("setDemoBlockedPeer", "obstacle filter (src/debug DemoBridge.kt)"),
    ("sendTestOrganizerAlert", "demo alert broadcaster (src/debug DemoBridge.kt)"),
    ("sendTestStageUpdate", "demo stage broadcaster (src/debug DemoBridge.kt)"),
    ("MapDebugActivity", "debug map launcher (src/debug)"),
    ("Gate 2 Event Log", "Gate-2 developer UI copy (src/debug DeveloperTools.kt)"),
    ("Reset Passive HLL Counter", "developer HLL reset button (src/debug DeveloperTools.kt)"),
    ("Obstacle filter", "developer obstacle filter UI (src/debug DeveloperTools.kt)"),
]


class Report:
    def __init__(self) -> None:
        self.rows: list[tuple[str, str, str]] = []

    def add(self, rule: str, status: str, detail: str) -> None:
        self.rows.append((rule, status, detail))

    def failed(self) -> bool:
        return any(status == "FAIL" for _, status, _ in self.rows)

    def print(self) -> None:
        width = max((len(r) for r, _, _ in self.rows), default=10)
        for rule, status, detail in self.rows:
            print(f"{status:<5} {rule:<{width}}  {detail}")
        counts = {s: sum(1 for _, st, _ in self.rows if st == s) for s in ("PASS", "FAIL", "SKIP")}
        print(f"\nsweep: {counts['PASS']} PASS, {counts['FAIL']} FAIL, {counts['SKIP']} SKIP")


def _iter_files(root: str, subdir: str, patterns: tuple[str, ...]) -> list[str]:
    out: list[str] = []
    base = os.path.join(root, subdir)
    for dirpath, _dirnames, filenames in os.walk(base):
        for name in filenames:
            if any(fnmatch.fnmatch(name, p) for p in patterns):
                out.append(os.path.join(dirpath, name))
    return sorted(out)


def _read(path: str) -> str:
    with io.open(path, "r", encoding="utf-8", errors="replace") as handle:
        return handle.read()


def _rel(root: str, path: str) -> str:
    return os.path.relpath(path, root)


# --- #if DEBUG region tracking (iOS) -------------------------------------------------------


def debug_regions(text: str) -> list[tuple[int, bool]]:
    """For every line, whether the line sits inside a `#if DEBUG` branch (line numbers are 1-based).

    Handles nested #if/#elseif/#else/#endif. A token on a line that closes the DEBUG branch is
    still counted as inside, so `#endif` itself never hides a leak on the same line as material.
    """
    rows: list[tuple[int, bool]] = []
    stack: list[bool] = []  # per level: is this branch a DEBUG branch
    for lineno, line in enumerate(text.splitlines(), start=1):
        stripped = line.strip()
        inside = any(stack)
        if stripped.startswith("#if"):
            cond = stripped[len("#if"):].strip()
            stack.append(cond == "DEBUG")
            rows.append((lineno, inside))
            continue
        if stripped.startswith("#elseif"):
            cond = stripped[len("#elseif"):].strip()
            if stack:
                stack[-1] = cond == "DEBUG"
            rows.append((lineno, inside))
            continue
        if stripped.startswith("#else"):
            if stack:
                stack[-1] = False
            rows.append((lineno, inside))
            continue
        if stripped.startswith("#endif"):
            rows.append((lineno, inside))
            if stack:
                stack.pop()
            continue
        rows.append((lineno, inside))
    return rows


def find_unconditional(path: str, tokens: list[tuple[str, str]]) -> list[str]:
    """Lines carrying a token outside any `#if DEBUG` branch."""
    text = _read(path)
    rows = debug_regions(text)
    hits: list[str] = []
    for lineno, line in enumerate(text.splitlines(), start=1):
        lowered = line.lower()
        for token, label in tokens:
            if token.lower() in lowered:
                inside = dict(rows).get(lineno, False)
                if not inside:
                    hits.append(f"{path}:{lineno}: {label} outside #if DEBUG: {line.strip()[:120]}")
    return hits


# --- Kotlin name resolution (A2) -----------------------------------------------------------
#
# A2 asks one question per stub-less src/debug file: does src/main really reference a type that
# only exists in src/debug? Answering it needs name resolution, not a bare-word match.
# `org.linkup.app.protocol.HeatGrid.DecodeResult` (a src/main nested type) and a spike's own
# `SpikeDecode.SpikeDecodeResult.DecodeResult` (src/debug, no stub) share the simple name
# `DecodeResult`, and a bare-word match cannot tell the two apart. The helpers below can:
# a type is referenced when src/main names it package-qualified, imports it, or uses its simple
# name unqualified *without* resolving that name to something of its own.

_KT_PACKAGE = re.compile(r"(?:^|\n)\s*package\s+([\w.]+)")
_KT_IMPORT = re.compile(r"(?:^|\n)\s*import\s+([\w.*]+)")
_KT_DECL = re.compile(r"\b(?:class|object|interface|enum\s+class)\s+(\w+)")


def _mask_kotlin(text: str) -> str:
    """Blank comments, strings and char literals, keeping offsets and newlines intact.

    A class name inside a comment or a log string is neither a declaration nor a reference, and
    blanking keeps every offset aligned with the original text.
    """
    out = list(text)
    index, length = 0, len(text)
    while index < length:
        if text.startswith("//", index):
            end = text.find("\n", index)
            end = length if end < 0 else end
        elif text.startswith("/*", index):
            depth, end = 0, index
            while end < length:
                if text.startswith("/*", end):
                    depth += 1
                    end += 2
                elif text.startswith("*/", end):
                    depth -= 1
                    end += 2
                    if depth == 0:
                        break
                else:
                    end += 1
        elif text.startswith('"""', index):
            end = text.find('"""', index + 3)
            end = length if end < 0 else end + 3
        elif text[index] in ('"', "'"):
            quote, end = text[index], index + 1
            while end < length:
                if text[end] == "\\":
                    end += 2
                    continue
                if text[end] == quote:
                    end += 1
                    break
                if text[end] == "\n":
                    break
                end += 1
        else:
            index += 1
            continue
        for offset in range(index, min(end, length)):
            if text[offset] != "\n":
                out[offset] = " "
        index = end
    return "".join(out)


def _kt_package(masked: str) -> str:
    match = _KT_PACKAGE.search(masked)
    return match.group(1) if match else ""


def _kt_imports(masked: str) -> list[str]:
    return [match.group(1) for match in _KT_IMPORT.finditer(masked)]


def _kt_declarations(masked: str) -> list[tuple[tuple[str, ...], int]]:
    """Every declared type as (nesting path, offset).

    `object A { sealed class B { data class C } }` yields `("A",)` and `("A", "B")` and
    `("A", "B", "C")`, so each type keeps the outer chain that qualifies it.
    """
    depth, depths = 0, []
    for char in masked:
        depths.append(depth)
        if char == "{":
            depth += 1
        elif char == "}":
            depth = max(0, depth - 1)
    found: list[tuple[tuple[str, ...], int]] = []
    stack: list[tuple[int, str]] = []
    for match in _KT_DECL.finditer(masked):
        here = depths[match.start()]
        while stack and stack[-1][0] >= here:
            stack.pop()
        found.append((tuple(name for _d, name in stack) + (match.group(1),), match.start()))
        stack.append((here, match.group(1)))
    return found


def _preceded_by_dot(masked: str, start: int) -> bool:
    """True when the token at `start` is a member access (`x.Name`) rather than a bare name."""
    index = start - 1
    while index >= 0 and masked[index].isspace():
        index -= 1
    return index >= 0 and masked[index] == "."


class MainSourceIndex:
    """What src/main declares, imports and where — i.e. what a name in src/main resolves to.

    Only used by A2: it decides whether a src/main use of a simple name belongs to the src/debug
    type of that name or to a src/main type that happens to share the name.
    """

    def __init__(self, sources: dict[str, str]) -> None:
        self.masked: dict[str, str] = {}
        self.package: dict[str, str] = {}
        self.imports: dict[str, list[str]] = {}
        self.declared: dict[str, set[str]] = {}
        self.top_level: dict[str, set[str]] = {}
        for path, text in sources.items():
            masked = _mask_kotlin(text)
            self.masked[path] = masked
            self.package[path] = _kt_package(masked)
            self.imports[path] = _kt_imports(masked)
            declarations = _kt_declarations(masked)
            self.declared[path] = {decl[0][-1] for decl in declarations}
            for decl_path, _offset in declarations:
                if len(decl_path) == 1:
                    self.top_level.setdefault(decl_path[0], set()).add(self.package[path])

    def resolves_locally(self, path: str, name: str, debug_pkg: str) -> bool:
        """True when src/main resolves `name` without needing the src/debug declaration of it."""
        if name in self.declared[path]:
            return True  # this very file declares the name (top-level or nested)
        if self.package[path] in self.top_level.get(name, ()):
            return True  # a top-level src/main type of the same package
        for imported in self.imports[path]:
            if not imported.endswith("." + name):
                continue
            owner = imported.rsplit(".", 1)[0]
            if owner != debug_pkg:
                return True  # explicit import of a src/main (or library) type of the same name
        return False

    def reference_for(self, debug_pkg: str, decl_path: tuple[str, ...]) -> tuple[str, str] | None:
        """The first src/main (file, simple name) that really references this src/debug type."""
        name = decl_path[-1]
        fully_qualified = ".".join([part for part in ([debug_pkg] if debug_pkg else []) + list(decl_path) if part])
        # Qualified spellings that name *this* type: the fully qualified name, plus the chain from
        # any declared outer type down to it (`SpikeDecodeResult.DecodeResult`). The bare simple
        # name is deliberately absent here: it is only a reference when src/main cannot resolve it
        # to a declaration of its own, which the scan below decides per file.
        qualified = [fully_qualified] + [
            ".".join(decl_path[index:]) for index in range(len(decl_path) - 1)
        ]
        for path, masked in self.masked.items():
            if fully_qualified in self.imports[path]:
                return path, name
            for candidate in qualified:
                if not re.search(rf"(?<![\w.]){re.escape(candidate)}(?![\w])", masked):
                    continue
                head, _sep, rest = candidate.partition(".")
                if head and rest and self.resolves_locally(path, head, debug_pkg) \
                        and rest.rsplit(".", 1)[-1] in self.declared[path]:
                    # `HeatGrid.DecodeResult`: an outer type of src/main followed by its own
                    # nested type, whatever simple name that nested type happens to have.
                    continue
                return path, name
            if self.resolves_locally(path, name, debug_pkg):
                continue
            for match in re.finditer(rf"\b{re.escape(name)}\b", masked):
                if _preceded_by_dot(masked, match.start()):
                    # A member access on some receiver: `HeatGrid.DecodeResult` names HeatGrid's
                    # nested type, and the qualified spellings above already covered our own.
                    continue
                return path, name
        return None


def first_main_reference(
    index: MainSourceIndex, debug_text: str
) -> tuple[str | None, str | None]:
    """The first (src/main file, type name) that references a type this src/debug file declares."""
    masked = _mask_kotlin(debug_text)
    debug_pkg = _kt_package(masked)
    for decl_path, _offset in _kt_declarations(masked):
        found = index.reference_for(debug_pkg, decl_path)
        if found:
            return found
    return None, None

# --- rules ---------------------------------------------------------------------------------


def rule_a1_android_demo_material(root: str, rep: Report) -> None:
    hits: list[str] = []
    for sub in (ANDROID_MAIN, ANDROID_RELEASE):
        for path in _iter_files(root, sub, ("*.kt", "*.java", "*.json", "*.xml")):
            text = _read(path).lower()
            for token, label in DEMO_TOKENS:
                if token.lower() in text:
                    hits.append(f"{_rel(root, path)}: {label}")
    rep.add(
        "A1 android-src-demo-material",
        "FAIL" if hits else "PASS",
        "; ".join(hits) if hits else "no demo organizer seed/public key in src/main or src/release",
    )


def rule_a2_android_flavor_pairing(root: str, rep: Report) -> None:
    debug_files = _iter_files(root, ANDROID_DEBUG, ("*.kt",))
    if not debug_files:
        rep.add("A2 android-flavor-pairing", "SKIP", "no src/debug sources")
        return
    main_index = MainSourceIndex(
        {path: _read(path) for path in _iter_files(root, ANDROID_MAIN, ("*.kt",))}
    )
    hits: list[str] = []
    self_contained: list[str] = []
    for path in debug_files:
        rel = os.path.relpath(path, os.path.join(root, ANDROID_DEBUG))
        stub = os.path.join(root, ANDROID_RELEASE, rel)
        if not os.path.exists(stub):
            # A debug-only file is fine when no src/main source references what it declares;
            # it then simply does not exist in release. It is a leak risk only when main
            # references the symbol, because then the symbol must come from somewhere.
            # "References" is resolved by name (package-qualified, imported, or an unqualified use
            # that resolves to no src/main declaration), never by a bare-word match: a src/main
            # nested type that shares a simple name is a different type, not a reference.
            where, symbol = first_main_reference(main_index, _read(path))
            if where is not None:
                hits.append(
                    f"{_rel(root, path)} has no src/release stub but {symbol} is used by {_rel(root, where)}"
                )
            else:
                self_contained.append(_rel(root, path))
            continue
        stub_text = _read(stub).lower()
        for token, label in DEMO_TOKENS:
            if token.lower() in stub_text:
                hits.append(f"{_rel(root, stub)}: {label} in a release stub")
        if re.search(r"\blog\.[idwv]\(", stub_text):
            hits.append(f"{_rel(root, stub)}: release stub logs (should be inert)")
    note = f"{len(debug_files)} src/debug source(s): release stubs inert"
    if self_contained:
        note += f"; self-contained debug-only (never referenced from src/main): {', '.join(self_contained)}"
    rep.add("A2 android-flavor-pairing", "FAIL" if hits else "PASS", "; ".join(hits) if hits else note)


def rule_a3_android_logv1(root: str, rep: Report) -> None:
    hits: list[str] = []
    logv1 = os.path.join(root, ANDROID_MAIN, "java", "org", "linkup", "app", "ble", "LogV1.kt")
    if os.path.exists(logv1):
        text = _read(logv1)
        if re.search(r"val\s+enabled\s*:\s*Boolean\s*=\s*true", text):
            hits.append("LogV1.kt: LogV1Logger defaults to enabled = true (fail-open in release)")
    for path in _iter_files(root, ANDROID_MAIN, ("*.kt",)):
        text = _read(path)
        for match in re.finditer(r"LogV1Logger\s*\(", text):
            # Skip the class declaration itself (`class LogV1Logger(`).
            if re.search(r"(class|object)\s+$", text[max(0, match.start() - 20): match.start()]):
                continue
            window = text[match.start(): match.start() + 600]
            depth = 0
            args_end = 0
            for index, char in enumerate(window):
                if char == "(":
                    depth += 1
                elif char == ")":
                    depth -= 1
                    if depth == 0:
                        args_end = index
                        break
            args = window[: args_end + 1]
            if "enabled = BuildConfig.DEBUG" not in args:
                line = text.count("\n", 0, match.start()) + 1
                hits.append(f"{_rel(root, path)}:{line}: LogV1Logger built without enabled = BuildConfig.DEBUG")
    rep.add(
        "A3 android-logv1-gated",
        "FAIL" if hits else "PASS",
        "; ".join(hits) if hits else "LogV1 peer log: fail-closed default + every builder gated by BuildConfig.DEBUG",
    )


def rule_a4_android_debug_defaults(root: str, rep: Report) -> None:
    pattern = re.compile(r"\b(isDebug|enabled)\s*:\s*Boolean\s*=\s*true\b")
    hits: list[str] = []
    for path in _iter_files(root, ANDROID_MAIN, ("*.kt",)):
        for lineno, line in enumerate(_read(path).splitlines(), start=1):
            if pattern.search(line):
                hits.append(f"{_rel(root, path)}:{lineno}: {line.strip()[:100]}")
    rep.add(
        "A4 android-debug-defaults",
        "FAIL" if hits else "PASS",
        "; ".join(hits) if hits else "no debug-only flag defaults to true in src/main",
    )


def rule_a5_android_assets(root: str, rep: Report) -> None:
    asset = os.path.join(root, ANDROID_MAIN, "assets", "org_keys.json")
    if not os.path.exists(asset):
        rep.add("A5 android-assets-clean", "PASS", "no bundled org_keys.json in src/main/assets")
        return
    raw = _read(asset).strip()
    try:
        parsed = json.loads(raw or "[]")
    except json.JSONDecodeError:
        rep.add("A5 android-assets-clean", "FAIL", f"{_rel(root, asset)} is not valid JSON")
        return
    leaks = any(token.lower() in raw.lower() for token, _ in DEMO_TOKENS)
    if parsed == [] and not leaks:
        rep.add("A5 android-assets-clean", "PASS", "bundled org_keys.json is empty ([]), no organizer keys ship")
    else:
        rep.add(
            "A5 android-assets-clean",
            "FAIL",
            f"{_rel(root, asset)} carries organizer key material: {raw[:120]}",
        )


def rule_a6_android_test_hooks(root: str, rep: Report) -> None:
    hex_seed = re.compile(r"\"[0-9a-fA-F]{64}\"")
    hits: list[str] = []
    for path in _iter_files(root, ANDROID_MAIN, ("*.kt",)):
        text = _read(path)
        for match in re.finditer(r"fun\s+(sendTest\w*|demo\w*|inject\w*)\s*\(", text):
            body_start = match.start()
            body = text[body_start: body_start + 2000]
            if hex_seed.search(body):
                line = text.count("\n", 0, body_start) + 1
                hits.append(f"{_rel(root, path)}:{line}: {match.group(1)} embeds a 32-byte seed literal")
    rep.add(
        "A6 android-test-hooks",
        "FAIL" if hits else "PASS",
        "; ".join(hits) if hits else "no sendTest*/demo*/inject* in src/main embeds a seed literal",
    )


def _artifact_paths(root: str, explicit: list[str]) -> list[str]:
    found: list[str] = []
    for given in explicit:
        path = given if os.path.isabs(given) else os.path.join(root, given)
        if os.path.exists(path):
            found.append(path)
    for pattern in APK_GLOBS:
        import glob as _glob

        found.extend(_glob.glob(os.path.join(root, pattern)))
    return sorted(set(found))


def _scan_archive(path: str) -> list[str]:
    hits: list[str] = []
    tokens = [(token.lower().encode(), label) for token, label in DEMO_TOKENS]
    hook_tokens = [(token.lower().encode(), label) for token, label in DEBUG_HOOK_TOKENS]
    with zipfile.ZipFile(path) as archive:
        for name in archive.namelist():
            if not (name.endswith(".dex") or name.endswith(".json") or name.endswith(".arsc")
                    or name.endswith(".xml") or name.endswith(".so") or name == "resources.pb"):
                continue
            data = archive.read(name)
            lowered = data.lower()
            for token, label in tokens:
                if token in lowered:
                    hits.append(f"{os.path.basename(path)}!{name}: {label}")
            if name.endswith(".dex"):
                for token, label in hook_tokens:
                    if token in lowered:
                        hits.append(f"{os.path.basename(path)}!{name}: debug-only {label} present in the artifact")
            if name.endswith("org_keys.json"):
                body = data.decode("utf-8", "replace").strip()
                if body not in ("", "[]"):
                    hits.append(f"{os.path.basename(path)}!{name}: bundled organizer keys {body[:80]}")
    return hits


def rule_a7_android_artifact(root: str, rep: Report, explicit: list[str], strict: bool) -> None:
    paths = _artifact_paths(root, explicit)
    if not paths:
        status = "FAIL" if strict else "SKIP"
        detail = "no release APK/AAB found (run :app:assembleRelease or pass --apk)"
        rep.add("A7 android-artifact", status, detail)
        return
    hits: list[str] = []
    for path in paths:
        try:
            hits.extend(_scan_archive(path))
        except zipfile.BadZipFile:
            hits.append(f"{os.path.basename(path)}: not a zip (corrupt or wrong file)")
    names = ", ".join(os.path.basename(p) for p in paths)
    unique_hits = list(dict.fromkeys(hits))  # an APK may carry the same entry twice
    rep.add(
        "A7 android-artifact",
        "FAIL" if unique_hits else "PASS",
        "; ".join(unique_hits)
        if unique_hits
        else f"scanned {names}: no demo material and no src/debug hook symbol in dex/assets/resources",
    )


def run_artifact_negative_control(paths: list[str]) -> int:
    """The artifact scan must FAIL on an artifact that really carries leaks.

    The debug APK is the natural dirty artifact: it is built from the same src/main plus the
    src/debug sourceset, so it contains the demo key material and every debug-only hook. If the
    scan stays quiet on it, A7 is blind and the strict CI gate is decoration.
    """
    bad = 0
    for given in paths:
        path = os.path.abspath(given)
        if not os.path.exists(path):
            print(f"artifact negative control: {given} not found", file=sys.stderr)
            return 2
        try:
            hits = list(dict.fromkeys(_scan_archive(path)))
        except zipfile.BadZipFile:
            print(f"artifact negative control: {given} is not a zip", file=sys.stderr)
            return 2
        if hits:
            print(f"artifact negative control OK: {os.path.basename(path)} is dirty and the scan saw it")
            for hit in hits[:8]:
                print(f"  {hit}")
            if len(hits) > 8:
                print(f"  ... {len(hits) - 8} more")
        else:
            print(f"artifact negative control BROKEN: the scan found nothing in {os.path.basename(path)}",
                  file=sys.stderr)
            bad += 1
    return 1 if bad else 0


def rule_i1_ios_demo_material(root: str, rep: Report) -> None:
    hits: list[str] = []
    for path in _iter_files(root, IOS_APP, ("*.swift",)):
        hits.extend(find_unconditional(path, DEMO_TOKENS))
    rep.add(
        "I1 ios-demo-material-outside-debug",
        "FAIL" if hits else "PASS",
        "; ".join(_rel(root, h) if h.startswith(root) else h for h in hits[:6])
        if hits
        else "all demo material in ios/LinkUp is inside #if DEBUG",
    )


def rule_i2_ios_test_hooks(root: str, rep: Report) -> None:
    declarations = [
        (r"\b(demoTestKey1SeedHex|demoTestKey1PublicKeyHex)\b", "demo key constant"),
        (r"\bfunc\s+hasDemoTestKey1\b", "demo key helper"),
        (r"\bvar\s+canUseDemoOrganizerTestKey1\b", "demo key UI gate"),
    ]
    hits: list[str] = []
    guarded_bodies = 0
    for path in _iter_files(root, IOS_APP, ("*.swift",)):
        text = _read(path)
        lines = text.splitlines()
        rows = dict(debug_regions(text))
        for lineno, line in enumerate(lines, start=1):
            for pattern, label in declarations:
                if not re.search(pattern, line):
                    continue
                if rows.get(lineno, False):
                    continue
                # A declaration may live outside #if DEBUG when its own body is guarded
                # (release path returns a constant), which is how AUDIT-1 shipped iOS.
                body = "\n".join(lines[lineno - 1: lineno + 20])
                if "#if DEBUG" in body:
                    guarded_bodies += 1
                    continue
                # Transitive guard: this property just forwards to a helper that I2 checks separately
                # (`hasDemoTestKey1` returns false in release via #else).
                if "hasDemoTestKey1" in body:
                    guarded_bodies += 1
                    continue
                hits.append(f"{_rel(root, path)}:{lineno}: {label} neither #if DEBUG-gated nor body-guarded")
    if hits:
        detail = "; ".join(hits)
    else:
        detail = f"all demo/test-hook declarations are #if DEBUG-gated ({guarded_bodies} body-guarded)"
    rep.add("I2 ios-test-hooks-gated", "FAIL" if hits else "PASS", detail)


def rule_i3_ios_release_config(root: str, rep: Report) -> None:
    project = os.path.join(root, "ios", "project.yml")
    if not os.path.exists(project):
        rep.add("I3 ios-release-config", "SKIP", "ios/project.yml not found")
        return
    text = _read(project)
    hits: list[str] = []
    in_release = False
    for lineno, line in enumerate(text.splitlines(), start=1):
        stripped = line.strip()
        if re.match(r"^[A-Za-z]*Release[A-Za-z]*:\s*$", stripped):
            in_release = True
            continue
        if re.match(r"^[A-Za-z]+:\s*$", stripped) and not re.match(r"^[A-Za-z]*Release", stripped):
            in_release = False
        if in_release and "-DDEBUG" in line:
            hits.append(f"ios/project.yml:{lineno}: -DDEBUG in a Release configuration")
    plist = os.path.join(root, "ios", "LinkUp", "Info.plist")
    if os.path.exists(plist):
        plist_text = _read(plist)
        if re.search(r"<key>\s*(DEBUG|SwiftFlags)\s*</key>", plist_text):
            hits.append("ios/LinkUp/Info.plist defines DEBUG/SwiftFlags")
    rep.add(
        "I3 ios-release-config",
        "FAIL" if hits else "PASS",
        "; ".join(hits) if hits else "no -DDEBUG / DEBUG key in iOS release configuration",
    )


def rule_i4_ios_assets(root: str, rep: Report) -> None:
    """The iOS target has ONE `Resources` folder shared by Debug and Release.

    Android can move the demo organizer key into `src/debug/assets` (A5); iOS cannot, so whatever
    sits in `ios/LinkUp/Resources/org_keys.json` ships in the App Store build. The demo key exists
    on iOS only as `#if DEBUG` Swift constants (I2), which keeps this file empty.
    """
    asset = os.path.join(root, IOS_APP, "Resources", "org_keys.json")
    if not os.path.exists(asset):
        rep.add("I4 ios-assets-clean", "PASS", "no bundled ios/LinkUp/Resources/org_keys.json")
        return
    raw = _read(asset).strip()
    try:
        parsed = json.loads(raw or "[]")
    except json.JSONDecodeError:
        rep.add("I4 ios-assets-clean", "FAIL", f"{_rel(root, asset)} is not valid JSON")
        return
    leaks = any(token.lower() in raw.lower() for token, _ in DEMO_TOKENS)
    if parsed == [] and not leaks:
        rep.add("I4 ios-assets-clean", "PASS", "bundled org_keys.json is empty ([]), no organizer keys ship")
    else:
        rep.add("I4 ios-assets-clean", "FAIL", f"{_rel(root, asset)} carries organizer key material: {raw[:120]}")


def rule_x1_identity_literals(root: str, rep: Report) -> None:
    """Placeholder identities must not hardcode a demo peer.

    `0123456789abcdef` is also the hexadecimal alphabet, so a hit only counts when the line does
    not look like a hex codec (alphabet tables, hexString helpers) and is not a comment. Swift UI-test
    fixtures sit inside `#if DEBUG` (the RADAR-6b fixture in AppState.swift does) and never reach a
    release build, so those lines are skipped the way I1/I2 skip them.
    """
    codec_markers = (
        "tochararray", ".utf8", "set(", "allsatisfy", "hex_chars", "alphabet",
        "hexstring", "val hex =", "rfc3986", "hexchars",
    )
    hits: list[str] = []
    for sub in (ANDROID_MAIN, IOS_APP):
        for path in _iter_files(root, sub, ("*.kt", "*.swift")):
            text = _read(path)
            debug_rows = dict(debug_regions(text)) if path.endswith(".swift") else {}
            for lineno, line in enumerate(text.splitlines(), start=1):
                stripped = line.strip()
                if stripped.startswith(("//", "*", "/*", "///")):
                    continue
                if debug_rows.get(lineno, False):
                    continue
                lowered = line.lower()
                for literal in PLACEHOLDER_IDS:
                    if literal not in lowered:
                        continue
                    if literal == "0123456789abcdef" and any(marker in lowered for marker in codec_markers):
                        continue
                    hits.append(f"{_rel(root, path)}:{lineno}: placeholder id {literal}")
    rep.add(
        "X1 no-demo-identity-literals",
        "FAIL" if hits else "PASS",
        "; ".join(hits) if hits else "no placeholder user ids in production sources (hex alphabets excluded)",
    )


def run_sweep(root: str, explicit_apks: list[str], strict: bool) -> Report:
    rep = Report()
    rule_a1_android_demo_material(root, rep)
    rule_a2_android_flavor_pairing(root, rep)
    rule_a3_android_logv1(root, rep)
    rule_a4_android_debug_defaults(root, rep)
    rule_a5_android_assets(root, rep)
    rule_a6_android_test_hooks(root, rep)
    rule_a7_android_artifact(root, rep, explicit_apks, strict)
    rule_i1_ios_demo_material(root, rep)
    rule_i2_ios_test_hooks(root, rep)
    rule_i3_ios_release_config(root, rep)
    rule_i4_ios_assets(root, rep)
    rule_x1_identity_literals(root, rep)
    return rep


# --- negative control ----------------------------------------------------------------------

NEGATIVE_CONTROL_INJECTIONS = [
    (
        os.path.join("android", "app", "src", "main", "java", "org", "linkup", "app", "ble", "LeakProbe.kt"),
        "package org.linkup.app.ble\n\n"
        "// negative control: a demo seed hardcoded into release sources (AUDIT-1 class)\n"
        f"internal object LeakProbe {{\n    const val SEED_HEX = \"{DEMO_SEED_HEX}\"\n}}\n",
        "A1 android-src-demo-material",
    ),
    (
        os.path.join("ios", "LinkUp", "Models", "LeakProbe.swift"),
        "import Foundation\n\n// negative control: demo key constant outside #if DEBUG (AUDIT-1 class)\n"
        f"public enum LeakProbe {{\n    public static let demoTestKey1SeedHex = \"{DEMO_SEED_HEX}\"\n}}\n",
        "I1 ios-demo-material-outside-debug",
    ),
    (
        os.path.join("android", "app", "src", "main", "java", "org", "linkup", "app", "ble", "LeakProbeLog.kt"),
        "package org.linkup.app.ble\n\n// negative control: LogV1 built without the debug gate (AUDIT-5 class)\n"
        "internal fun probeLogger(store: JsonlRingLogStore, own: org.linkup.app.protocol.Bytes8) =\n"
        "    LogV1Logger(ownUserId = own, store = store)\n",
        "A3 android-logv1-gated",
    ),
    (
        os.path.join("ios", "LinkUp", "Resources", "org_keys.json"),
        '[{"key_id": 1, "pk": "' + DEMO_PK_HEX + '", "label": "negative control demo organizer"}]\n',
        "I4 ios-assets-clean",
    ),
    (
        os.path.join("ios", "LinkUp", "Models", "LeakProbePeerId.swift"),
        "import Foundation\n\n// negative control: a placeholder peer id hardcoded outside #if DEBUG (X1 class)\n"
        "public enum LeakProbePeerId {\n    public static let demoPeerIdHex = \"deadbeefdeadbeef\"\n}\n",
        "X1 no-demo-identity-literals",
    ),
    # A2 needs a pair: a stub-less src/debug type AND a src/main source that really names it. A
    # name-AWARE rule must still fail here (a bare-word rule failed on names it merely collided
    # with, which is what this pair proves is no longer the mechanism).
    (
        os.path.join("android", "app", "src", "debug", "java", "org", "linkup", "app", "debug",
                     "LeakProbeDebugOnly.kt"),
        "package org.linkup.app.debug\n\n"
        "// negative control: a src/debug-only type with no src/release stub (A2 class)\n"
        "internal object LeakProbeDebugOnly {\n    fun probe(): String = \"debug only\"\n}\n",
        "A2 android-flavor-pairing",
    ),
    (
        os.path.join("android", "app", "src", "main", "java", "org", "linkup", "app", "ble",
                     "LeakProbeA2Reference.kt"),
        "package org.linkup.app.ble\n\n"
        "// negative control: src/main references a type that only src/debug declares (A2 class)\n"
        "internal fun probeDebugOnly(): String = LeakProbeDebugOnly.probe()\n",
        "A2 android-flavor-pairing",
    ),
]


def run_negative_control(root: str) -> int:
    """Injects known leaks into a throwaway copy of the tree and requires the sweep to FAIL."""
    tmp = tempfile.mkdtemp(prefix="auditx-negative-")
    try:
        copy_root = os.path.join(tmp, "repo")
        shutil.copytree(
            root,
            copy_root,
            ignore=shutil.ignore_patterns(".git", "build", ".gradle", "node_modules", "*.apk", "*.aab"),
        )
        expected: list[str] = []
        for rel_path, content, rule in NEGATIVE_CONTROL_INJECTIONS:
            target = os.path.join(copy_root, rel_path)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with io.open(target, "w", encoding="utf-8") as handle:
                handle.write(content)
            expected.append(rule)
        print(f"negative control: injected {len(NEGATIVE_CONTROL_INJECTIONS)} leaks into a copy of the tree")
        rep = run_sweep(copy_root, [], strict=False)
        rep.print()
        failed_rules = {rule for rule, status, _ in rep.rows if status == "FAIL"}
        missed = [rule for rule in expected if rule not in failed_rules]
        if missed:
            print(f"\nNEGATIVE CONTROL BROKEN: the sweep stayed green for {', '.join(missed)}")
            return 1
        print(f"\nNEGATIVE CONTROL OK: sweep FAILED on the injected leaks ({', '.join(expected)})")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="AUDIT-X release-leak sweep")
    parser.add_argument("--root", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    parser.add_argument("--apk", action="append", default=[], help="release APK/AAB to scan (repeatable)")
    parser.add_argument("--strict", action="store_true",
                        help="a missing release artifact is a FAIL (use in CI after assembleRelease)")
    parser.add_argument("--negative-control", action="store_true",
                        help="inject known leaks into a copy and require this sweep to fail")
    parser.add_argument("--artifact-negative-control", metavar="APK", action="append", default=[],
                        help="scan these artifacts and require the A7 scan to FAIL (use the debug APK)")
    args = parser.parse_args(argv)
    root = os.path.abspath(args.root)
    if not os.path.isdir(os.path.join(root, "android")):
        print(f"error: {root} does not look like the LinkUp repo root", file=sys.stderr)
        return 2
    if args.negative_control:
        return run_negative_control(root)
    if args.artifact_negative_control:
        return run_artifact_negative_control(args.artifact_negative_control)
    print(f"AUDIT-X release-leak sweep on {root}")
    rep = run_sweep(root, args.apk, args.strict)
    rep.print()
    if rep.failed():
        print("\nRESULT: FAIL - release-leak material found, see the FAIL rows above")
        return 1
    print("\nRESULT: PASS - no demo key, LogV1, test-hook or debug-default leak found")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
