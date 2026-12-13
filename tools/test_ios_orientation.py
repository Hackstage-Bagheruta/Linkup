#!/usr/bin/env python3
"""Portrait-only guard for the iOS app target (UWB-DIRECTION-ACCURACY follow-up, task 194edba9).

WHY THIS GUARD EXISTS. The Nearby Interaction direction vector is expressed in the DEVICE frame, and
`UWBDirectionMath.relativeAzimuthDegrees` projects it with `+x` = the right edge and `+y` = the top edge — a
PORTRAIT description. Nothing locked the orientation and `ios/project.yml` declared no
`UISupportedInterfaceOrientations`, so the app inherited the platform default and a phone held sideways
rotated every UWB azimuth by a hard +/-90 deg. That is an entire error class that looks exactly like "the
direction is off while the distance is right", and it leaves no trace in the logs.

The human lead's decision was to DELETE the ambiguity rather than solve it: the app is portrait-only, because
guessing the `UIDeviceOrientation` vs `UIInterfaceOrientation` mapping (the two are swapped, and guessing
wrong turns 90 deg into 180) is how a fix becomes a second bug. A future landscape Find needs the
measured-attitude path — CoreMotion attitude feeding a real pitch/roll into the projection — not a 90-degree
patch on the azimuth.

WHAT THIS ENFORCES, and it is a discovery assertion rather than a pinned string:

  1. `ios/project.yml` declares `UISupportedInterfaceOrientations` for the app target, and it lists portrait
     and nothing else. Declaring nothing is the bug this test was written for, so absence FAILS.
  2. No landscape value appears anywhere in the manifest.
  3. If the target ever ships on iPad too (`TARGETED_DEVICE_FAMILY` containing 2), the `~ipad` key must exist
     and must also be portrait-only — the iPad is the device where "just support landscape" gets added.
  4. No Swift source reintroduces it: the symbols that would (a `supportedInterfaceOrientations` override, a
     `.landscape` orientation, a `UIDeviceOrientation`/`interfaceOrientation` read, or a rotation of the
     azimuth) fail the test, because those are exactly the ways the class comes back.

The parser is exercised against synthetic manifests that must FAIL as well as the real one that must pass, so
this file cannot quietly always-pass.

Run: python3 -m unittest tools/test_ios_orientation.py
"""

from __future__ import annotations

import pathlib
import re
import unittest

REPO = pathlib.Path(__file__).resolve().parent.parent
PROJECT = REPO / "ios" / "project.yml"
SWIFT_ROOTS = [REPO / "ios" / "LinkUp"]

PORTRAIT = "UIInterfaceOrientationPortrait"


def orientation_keys(text: str) -> dict:
    """Every `UISupportedInterfaceOrientations*` key and the values listed under it.

    Deliberately a line scan, not a YAML parse: this repo has no YAML dependency and the manifest is generated
    by hand. A key is a line whose stripped form starts with the key name and ends with a colon; its values are
    the following `- UIInterfaceOrientationX` items, i.e. lines indented deeper that start with a dash.
    """
    out = {}
    lines = text.split("\n")
    for i, line in enumerate(lines):
        stripped = line.strip()
        if not stripped.startswith("UISupportedInterfaceOrientations"):
            continue
        if not stripped.endswith(":"):
            continue
        key = stripped[:-1]
        base_indent = len(line) - len(line.lstrip())
        values = []
        for nxt in lines[i + 1:]:
            if not nxt.strip():
                continue
            indent = len(nxt) - len(nxt.lstrip())
            if indent <= base_indent:
                break
            item = nxt.strip()
            if item.startswith("- "):
                values.append(item[2:].strip())
        out[key] = values
    return out


def device_families(text: str) -> str:
    """The `TARGETED_DEVICE_FAMILY` values declared for the app target, as one string."""
    found = re.findall(r"TARGETED_DEVICE_FAMILY:\s*\"?([0-9,]+)\"?", text)
    return ",".join(sorted(set(found)))


class PortraitOnlyManifestTests(unittest.TestCase):
    def setUp(self):
        self.text = PROJECT.read_text(encoding="utf-8")
        self.keys = orientation_keys(self.text)

    def test_project_declares_portrait_only_for_the_app(self):
        self.assertIn(
            "UISupportedInterfaceOrientations", self.keys,
            "ios/project.yml must declare UISupportedInterfaceOrientations: an undeclared orientation is the "
            "whole +/-90 deg UWB bearing error class this guard exists for",
        )
        self.assertEqual(
            self.keys["UISupportedInterfaceOrientations"], [PORTRAIT],
            "the iOS app target must be PORTRAIT ONLY; a landscape Find needs the measured-attitude path",
        )

    def test_no_landscape_value_anywhere_in_the_manifest(self):
        offenders = [
            line for line in self.text.split("\n")
            if "landscape" in line.lower() and not line.strip().startswith("#")
        ]
        self.assertEqual(offenders, [], f"landscape survived in ios/project.yml: {offenders}")

    def test_ipad_entry_is_required_and_portrait_if_the_target_ships_on_ipad(self):
        families = device_families(self.text)
        self.assertTrue(families, "TARGETED_DEVICE_FAMILY must be declared for the app target")
        if "2" not in families.split(","):
            # iPhone only (`1`): the ~ipad key is not required. If this ever changes, the branch below fires.
            return
        self.assertIn(
            "UISupportedInterfaceOrientations~ipad", self.keys,
            "an app that ships on iPad must declare UISupportedInterfaceOrientations~ipad explicitly, or the "
            "iPad inherits the platform default and the landscape class comes straight back",
        )
        self.assertEqual(self.keys["UISupportedInterfaceOrientations~ipad"], [PORTRAIT])

    def test_no_swift_source_reintroduces_landscape(self):
        # These are the ways the class comes back: an orientation override, a landscape case, a device-orientation
        # read used to rotate the azimuth, or the rotation itself.
        forbidden = re.compile(
            r"\bsupportedInterfaceOrientations\b|\.landscape(Left|Right)?\b|\bUIDeviceOrientation\b"
            r"|\.interfaceOrientation\b|\bisLandscape\b",
        )
        hits = []
        for root in SWIFT_ROOTS:
            for path in sorted(root.rglob("*.swift")):
                for lineno, line in enumerate(path.read_text(encoding="utf-8").split("\n"), start=1):
                    code = line.split("//", 1)[0]
                    if forbidden.search(code):
                        hits.append(f"{path.relative_to(REPO)}:{lineno}: {line.strip()}")
        self.assertEqual(
            hits, [],
            "portrait-only by decision: a landscape path needs the measured-attitude fix, not an azimuth "
            f"rotation. Offenders:\n" + "\n".join(hits),
        )


class ParserCanFailTests(unittest.TestCase):
    """Anti-vacuity: the guard must reject the manifests that describe the bug."""

    def test_a_manifest_with_no_orientation_key_is_rejected(self):
        text = "targets:\n  LinkUp:\n    info:\n      properties:\n        UILaunchScreen: {}\n"
        self.assertNotIn("UISupportedInterfaceOrientations", orientation_keys(text))

    def test_a_landscape_manifest_is_rejected(self):
        text = (
            "        UISupportedInterfaceOrientations:\n"
            "          - UIInterfaceOrientationPortrait\n"
            "          - UIInterfaceOrientationLandscapeLeft\n"
        )
        self.assertEqual(
            orientation_keys(text)["UISupportedInterfaceOrientations"],
            [PORTRAIT, "UIInterfaceOrientationLandscapeLeft"],
        )
        self.assertNotEqual(orientation_keys(text)["UISupportedInterfaceOrientations"], [PORTRAIT])

    def test_the_ipad_key_is_parsed_separately(self):
        text = (
            "        UISupportedInterfaceOrientations:\n"
            "          - UIInterfaceOrientationPortrait\n"
            "        UISupportedInterfaceOrientations~ipad:\n"
            "          - UIInterfaceOrientationLandscapeLeft\n"
        )
        keys = orientation_keys(text)
        self.assertEqual(keys["UISupportedInterfaceOrientations"], [PORTRAIT])
        self.assertEqual(keys["UISupportedInterfaceOrientations~ipad"], ["UIInterfaceOrientationLandscapeLeft"])

    def test_device_family_parsing_finds_ipad(self):
        self.assertEqual(device_families('TARGETED_DEVICE_FAMILY: "1,2"'), "1,2")
        self.assertEqual(device_families('TARGETED_DEVICE_FAMILY: "1"'), "1")


if __name__ == "__main__":
    unittest.main()
