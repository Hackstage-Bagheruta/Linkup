#!/usr/bin/env python3
"""Independent integrity check for the shared QR payload fixtures.

fixtures/qr-v1.json and fixtures/qr-v2.json are a cross-platform CONTRACT: the Kotlin replay
test (android/app/src/test/java/org/linkup/app/protocol/QrFixturesReplayTest.kt) and the Swift
replay test (ios/LinkUpTests/QrFixturesReplayTests.swift) both read the same bytes. This script
does not run either codec. It re-derives the byte-level claims of every vector from first
principles with the Python standard library only — hex <-> base64url <-> RFC 3986 — so a
hand-edited fixture that no longer describes real bytes fails here, before either platform
suite gets a chance to disagree with it.

Run: python3 fixtures/test_qr_vectors.py
"""

import base64
import hashlib
import json
import unittest
from pathlib import Path

FIXTURES = Path(__file__).resolve().parent
UNRESERVED = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

# Platform-neutral refusal vocabulary. One token == one refusal rule; a token with no
# vector behind it is an unpinned rule, which is what "one per named refusal" forbids.
REFUSAL_TOKENS = {
    # envelope
    "missing_version", "unsupported_version", "unknown_host", "missing_query", "malformed_query",
    # v=1 / v=2 pair, identity
    "missing_id", "invalid_id", "reserved_id",
    # v=1 / v=2 pair, display name
    "missing_name", "name_raw_plus_or_whitespace", "name_bad_percent_escape",
    "name_invalid_utf8", "name_too_long",
    # v=2 only, key material
    "missing_pk", "invalid_pk", "missing_ik", "invalid_ik", "missing_token", "invalid_token",
    # org (§8.2)
    "missing_kid", "invalid_kid", "missing_org_pk", "invalid_org_pk", "missing_label",
    "label_bad_percent_escape",
}

VERDICTS = {"accept", "refuse"}


def load(name):
    return json.loads((FIXTURES / name).read_text(encoding="utf-8"))


def b64url_decode(text):
    """Unpadded base64url -> bytes, raising on anything not in the URL-safe alphabet."""
    if not text or any(c not in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_" for c in text):
        raise ValueError("not unpadded base64url: %r" % (text,))
    pad = "=" * ((4 - len(text) % 4) % 4)
    return base64.urlsafe_b64decode(text + pad)


def b64url_encode(raw):
    return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def pct_encode(text):
    """RFC 3986 §2.3: escape every byte outside unreserved, uppercase hex, space is %20."""
    return "".join(
        chr(b) if chr(b) in UNRESERVED else "%%%02X" % b for b in text.encode("utf-8")
    )


def pct_decode(text):
    out = bytearray()
    i = 0
    while i < len(text):
        if text[i] == "%":
            out.append(int(text[i + 1:i + 3], 16))
            i += 3
        else:
            out.extend(text[i].encode("utf-8"))
            i += 1
    return out.decode("utf-8")


def truncate_name(text, max_bytes=32):
    """§2 name width: truncate on a Unicode code-point boundary, never inside a scalar."""
    out, used = [], 0
    for ch in text:
        cost = len(ch.encode("utf-8"))
        if used + cost > max_bytes:
            break
        out.append(ch)
        used += cost
    return "".join(out)


def query_params(uri):
    _, _, rest = uri.partition("?")
    params = {}
    for part in rest.split("&"):
        key, _, value = part.partition("=")
        params[key] = value
    return params


def own_uri_params(uri, key):
    """Raw (still percent-encoded) value of a query parameter, as both codecs see it."""
    return query_params(uri)[key]


class QrV2FixtureTest(unittest.TestCase):
    """fixtures/qr-v2.json — one accepted vector with real bytes, one vector per named refusal."""

    @classmethod
    def setUpClass(cls):
        cls.doc = load("qr-v2.json")

    def test_encoding_bases_are_real_bytes(self):
        bases = self.doc["encoding_bases"]
        prov = self.doc["provenance"]
        for pair in (
            ("x25519_pk_a_b64url", "x25519_pk_a_hex"),
            ("x25519_pk_b_b64url", "x25519_pk_b_hex"),
            ("ed25519_ik_b64url", "ed25519_ik_hex"),
            ("token_a_b64url", "token_a_hex"),
            ("token_b_b64url", "token_b_hex"),
        ):
            b64_name, hex_name = pair
            raw = b64url_decode(bases[b64_name])
            self.assertEqual(
                raw.hex(), prov[hex_name],
                "%s does not decode to the declared %s" % (b64_name, hex_name),
            )
            self.assertEqual(b64url_encode(raw), bases[b64_name], "%s is not canonical" % b64_name)
        self.assertEqual(len(b64url_decode(bases["x25519_pk_a_b64url"])), 32)
        self.assertEqual(len(b64url_decode(bases["x25519_pk_b_b64url"])), 32)
        self.assertEqual(len(b64url_decode(bases["ed25519_ik_b64url"])), 32)
        self.assertEqual(len(b64url_decode(bases["token_a_b64url"])), 16)
        self.assertEqual(len(b64url_decode(bases["token_b_b64url"])), 16)

    def test_field_widths(self):
        widths = self.doc["encoding_bases"]["widths"]
        bases = self.doc["encoding_bases"]
        self.assertEqual(len(bases["x25519_pk_a_b64url"]), widths["pk_chars"])
        self.assertEqual(len(bases["ed25519_ik_b64url"]), widths["ik_chars"])
        self.assertEqual(len(bases["token_a_b64url"]), widths["token_chars"])
        self.assertEqual(widths["id_chars"], 16)

    def test_accepted_vectors_carry_real_decodable_bytes(self):
        for row in self.doc["accepted"]:
            exp = row["expected"]
            self.assertTrue(exp["ok"], row["id"])
            self.assertEqual(exp["kind"], "pairV2", row["id"])
            self.assertEqual(row["verdicts"], {"android": "accept", "ios": "accept"}, row["id"])
            self.assertEqual(len(exp["user_id_hex"]), 16, row["id"])
            self.assertTrue(exp["user_id_hex"] == exp["user_id_hex"].lower(), row["id"])
            params = query_params(row["uri"])
            self.assertEqual(params["v"], "2", row["id"])
            self.assertEqual(params["id"], exp["user_id_hex"], row["id"])
            # Every key field: declared hex, URI text and byte width must all agree.
            for name, b64 in (("pk", "x25519_public_hex"), ("ik", "ed25519_public_hex"), ("t", "token_hex")):
                raw = b64url_decode(params[name])
                self.assertEqual(raw.hex(), exp[b64], "%s %s" % (row["id"], name))
                self.assertEqual(b64url_encode(raw), params[name], "%s %s not canonical" % (row["id"], name))
            self.assertEqual(len(b64url_decode(params["pk"])), 32, row["id"])
            self.assertEqual(len(b64url_decode(params["ik"])), 32, row["id"])
            self.assertEqual(len(b64url_decode(params["t"])), 16, row["id"])
            # The name must be exactly the percent-encoding of the declared display name — EXCEPT for a
            # row that exists precisely to carry a RAW (unescaped) name (`raw_input`), which must instead
            # be the literal name with no escapes at all. F-07's row is that case: the whole point is that
            # an unescaped astral scalar must survive decoding, not be re-encoded by the fixture.
            self.assertEqual(pct_decode(params["n"]), exp["display_name"], row["id"])
            if row.get("raw_input"):
                self.assertEqual(params["n"], exp["display_name"], row["id"])
                self.assertNotIn("%", params["n"], row["id"])
            else:
                self.assertEqual(pct_encode(exp["display_name"]), params["n"], row["id"])
            self.assertEqual(
                len(exp["display_name"].encode("utf-8")), exp["display_name_utf8_bytes"], row["id"]
            )
            self.assertLessEqual(exp["display_name_utf8_bytes"], 32, row["id"])

    def test_every_named_refusal_is_backed_by_a_vector(self):
        used = {row["reason"] for row in self.doc["refusals"]}
        missing = REFUSAL_TOKENS - used - {"missing_kid", "invalid_kid", "missing_org_pk",
                                           "invalid_org_pk", "missing_label",
                                           "label_bad_percent_escape"}
        self.assertEqual(missing, set(), "v=2 fixture does not pin these refusal rules")
        self.assertEqual(used - REFUSAL_TOKENS, set(), "unknown refusal token in fixture")

    def test_refusals_are_shared_verdicts_and_well_formed(self):
        for row in self.doc["refusals"]:
            self.assertEqual(row["verdicts"], {"android": "refuse", "ios": "refuse"}, row["id"])
            self.assertIn(row["reason"], REFUSAL_TOKENS, row["id"])
            self.assertTrue(row["android_message"].strip(), row["id"])
            self.assertTrue(row["ios_error"].strip(), row["id"])
            self.assertTrue(row["uri"].startswith("linkup://"), row["id"])

    def test_malformation_shapes_are_what_the_id_claims(self):
        """A refusal vector is only useful if the malformation is the one it names."""
        by_id = {row["id"]: row for row in self.doc["refusals"]}
        good_pk = self.doc["encoding_bases"]["x25519_pk_a_b64url"]
        good_tok = self.doc["encoding_bases"]["token_a_b64url"]

        short = own_uri_params(by_id["qr-v2-51-pk-42-chars"]["uri"], "pk")
        self.assertEqual(len(short), 42)
        self.assertEqual(len(b64url_decode(short)), 31)

        padded = own_uri_params(by_id["qr-v2-52-pk-padded"]["uri"], "pk")
        self.assertEqual(len(padded), 44)
        self.assertTrue(padded.endswith("="))

        noncanonical = own_uri_params(by_id["qr-v2-53-pk-noncanonical-pad-bits"]["uri"], "pk")
        self.assertEqual(len(noncanonical), 43)
        self.assertEqual(b64url_decode(noncanonical), b64url_decode(good_pk), "must decode to the same 32 bytes")
        self.assertNotEqual(b64url_encode(b64url_decode(noncanonical)), noncanonical, "must be non-canonical")
        self.assertEqual(b64url_decode(noncanonical)[-1], b64url_decode(good_pk)[-1])

        standard = own_uri_params(by_id["qr-v2-54-pk-standard-base64-charset"]["uri"], "pk")
        self.assertEqual(len(standard), 43)
        self.assertIn("+", standard)

        short_tok = own_uri_params(by_id["qr-v2-58-token-21-chars"]["uri"], "t")
        self.assertEqual(len(short_tok), 21)
        self.assertEqual(len(short_tok) % 4, 1, "21 chars is undecodable base64: count%4==1")

        nc_tok = own_uri_params(by_id["qr-v2-59-token-noncanonical-pad-bits"]["uri"], "t")
        self.assertEqual(len(nc_tok), 22)
        self.assertEqual(b64url_decode(nc_tok), b64url_decode(good_tok))
        self.assertNotEqual(b64url_encode(b64url_decode(nc_tok)), nc_tok)

        raw_space = own_uri_params(by_id["qr-v2-45-raw-space-in-name"]["uri"], "n")
        self.assertIn(" ", raw_space, "the raw-space vector must contain a literal U+0020")
        raw_plus = own_uri_params(by_id["qr-v2-46-raw-plus-in-name"]["uri"], "n")
        self.assertIn("+", raw_plus, "the raw-plus vector must contain a literal '+'")
        long_name = own_uri_params(by_id["qr-v2-49-name-33-bytes"]["uri"], "n")
        self.assertEqual(len(pct_decode(long_name).encode("utf-8")), 33)
        bad_utf8 = own_uri_params(by_id["qr-v2-48-invalid-utf8"]["uri"], "n")
        with self.assertRaises(UnicodeDecodeError):
            pct_decode(bad_utf8).encode("utf-8")

    def test_divergences_pin_per_platform_verdicts(self):
        """Pin rows exist because the platforms disagree: an agreeing row is misfiled."""
        self.assertTrue(self.doc["divergences"], "expected at least one pinned divergence")
        for row in self.doc["divergences"]:
            self.assertIn(row["android"]["verdict"], VERDICTS, row["id"])
            self.assertIn(row["ios"]["verdict"], VERDICTS, row["id"])
            self.assertIn("finding", row, row["id"])
            differs = row["android"]["verdict"] != row["ios"]["verdict"]
            names_differ = row["android"].get("display_name") != row["ios"].get("display_name")
            labels_differ = row["android"].get("label") != row["ios"].get("label")
            self.assertTrue(
                differs or names_differ or labels_differ,
                "%s is filed as a divergence but both platforms behave identically" % row["id"],
            )
            if row["android"].get("verdict") == "accept" and "display_name" in row["android"]:
                self.assertEqual(
                    pct_decode(own_uri_params(row["uri"], "n")), row["ios"]["display_name"], row["id"]
                )

    def test_encode_rows_round_trip_through_an_independent_encoder(self):
        for row in self.doc["encode"]:
            expected = "linkup://pair?v=2&id=%s&n=%s&pk=%s&ik=%s&t=%s" % (
                row["user_id_hex"],
                pct_encode(truncate_name(row["display_name"])),
                b64url_encode(bytes.fromhex(row["x25519_public_hex"])),
                b64url_encode(bytes.fromhex(row["ed25519_public_hex"])),
                b64url_encode(bytes.fromhex(row["qr_token_hex"])),
            )
            self.assertEqual(row["expected_uri"], expected, row["id"])
            self.assertLessEqual(len(pct_decode(query_params(expected)["n"]).encode("utf-8")), 32, row["id"])

    def test_encode_divergence_differs_only_in_the_name(self):
        for row in self.doc["encode_divergences"]:
            self.assertNotEqual(row["android_expected_uri"], row["ios_expected_uri"], row["id"])
            a = dict(query_params(row["android_expected_uri"]))
            i = dict(query_params(row["ios_expected_uri"]))
            self.assertEqual({k: v for k, v in a.items() if k != "n"},
                             {k: v for k, v in i.items() if k != "n"}, row["id"])
            self.assertNotEqual(a["n"], i["n"], row["id"])


class QrV1FixtureTest(unittest.TestCase):
    """fixtures/qr-v1.json — legacy v=1 pair and the organizer key QR."""

    @classmethod
    def setUpClass(cls):
        cls.doc = load("qr-v1.json")

    def test_accepted_vectors(self):
        for row in self.doc["accepted"]:
            exp = row["expected"]
            self.assertTrue(exp["ok"], row["id"])
            self.assertEqual(row["verdicts"], {"android": "accept", "ios": "accept"}, row["id"])
            params = query_params(row["uri"])
            if exp["kind"] == "pair":
                self.assertEqual(params["v"], "1", row["id"])
                self.assertEqual(params["id"], exp["user_id_hex"], row["id"])
                self.assertEqual(pct_decode(params["n"]), exp["display_name"], row["id"])
                self.assertEqual(pct_encode(exp["display_name"]), params["n"], row["id"])
                self.assertEqual(len(exp["display_name"].encode("utf-8")), exp["display_name_utf8_bytes"], row["id"])
            else:
                self.assertEqual(exp["kind"], "org", row["id"])
                self.assertEqual(params["v"], "1", row["id"])
                self.assertEqual(int(params["kid"]), exp["key_id"], row["id"])
                self.assertEqual(params["pk"], exp["public_key_hex"], row["id"])
                self.assertEqual(len(exp["public_key_hex"]), 64, row["id"])
                self.assertEqual(exp["public_key_hex"], exp["public_key_hex"].lower(), row["id"])
                self.assertEqual(pct_decode(params["l"]), exp["label"], row["id"])

    def test_refusal_tokens_are_known(self):
        used = {row["reason"] for row in self.doc["refusals"]}
        self.assertEqual(used - REFUSAL_TOKENS, set())
        for row in self.doc["refusals"]:
            self.assertEqual(row["verdicts"], {"android": "refuse", "ios": "refuse"}, row["id"])

    def test_f2_01_expectation_is_pinned_verbatim(self):
        """docs/TEST_MATRIX.md F2-01 asks for exactly these two URIs; keep it literal."""
        uris = {row["id"]: row["uri"] for row in self.doc["accepted"]}
        self.assertEqual(uris["qr-v1-02-space-and-bang-f2-01"],
                         "linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%20Doe%21")
        self.assertEqual(uris["qr-v1-03-multibyte-f2-01"],
                         "linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Ana%20%C8%98tefan")

    def test_org_kid_raw_sign_is_refused_on_both_platforms(self):
        """F-08/F-10, closed by QR-DEVICE-PASS: `kid=+5` used to be an Android-only ACCEPT.

        The row is no longer a divergence: both codecs now demand digits before the 0..255 range check
        (SPEC §8.2 `kid=<key_id decimal>`), so the vector lives in `refusals` like any other single-rule
        rejection. This test pins the URI and the shared verdict so the accept cannot come back.
        """
        row = {r["id"]: r for r in self.doc["refusals"]}["qr-v1-55-org-kid-raw-plus-five"]
        raw_kid = own_uri_params(row["uri"], "kid")
        self.assertEqual(raw_kid, "+5")
        self.assertEqual(int(raw_kid), 5, "python int() still accepts '+5' — the codecs must not")
        self.assertEqual(row["reason"], "invalid_kid")
        self.assertEqual(row["verdicts"], {"android": "refuse", "ios": "refuse"})
        self.assertEqual(
            {r["id"] for r in self.doc["divergences"]},
            {
                "qr-v1-div-02-org-raw-space-in-label",
                "qr-v1-div-03-org-raw-plus-in-label",
                "qr-v1-div-04-org-encoded-blank-label",
                "qr-v1-div-05-trailing-newline-trim",
            },
            "the kid-sign divergence must not come back",
        )

    def test_encode_rows_round_trip_through_an_independent_encoder(self):
        for row in self.doc["encode"]:
            if row.get("key_id") is not None:
                expected = "linkup://org?v=1&kid=%d&pk=%s&l=%s" % (
                    row["key_id"], row["public_key_hex"], pct_encode(row["label"]))
            else:
                expected = "linkup://pair?v=1&id=%s&n=%s" % (
                    row["user_id_hex"], pct_encode(truncate_name(row["display_name"])))
            self.assertEqual(row["expected_uri"], expected, row["id"])

    def test_encode_divergences_name_only(self):
        for row in self.doc["encode_divergences"]:
            self.assertNotEqual(row["android_expected_uri"], row["ios_expected_uri"], row["id"])
            a = query_params(row["android_expected_uri"])
            i = query_params(row["ios_expected_uri"])
            self.assertEqual({k: v for k, v in a.items() if k != "n"},
                             {k: v for k, v in i.items() if k != "n"}, row["id"])


class BothFixtureFilesTest(unittest.TestCase):
    def test_ids_are_unique_across_both_files(self):
        seen = {}
        for name in ("qr-v1.json", "qr-v2.json"):
            doc = load(name)
            for section in ("accepted", "refusals", "divergences", "encode", "encode_divergences"):
                for row in doc.get(section, []):
                    self.assertNotIn(row["id"], seen, "%s duplicated in %s and %s" % (row["id"], seen.get(row["id"]), name))
                    seen[row["id"]] = name
        self.assertGreaterEqual(len(seen), 40, "fixtures shrank unexpectedly")

    def test_version_bump_is_not_invisible(self):
        """The v1 file must not contain v=2 pair vectors, and vice versa (§8.6 point 5)."""
        v1 = load("qr-v1.json")
        v2 = load("qr-v2.json")
        for row in v1["accepted"] + v1["refusals"]:
            self.assertNotIn("pair?v=2", row["uri"], row["id"])
        for row in v2["accepted"] + v2["refusals"]:
            self.assertNotIn("pair?v=1", row["uri"], row["id"])
        self.assertEqual(v2["fixture_version"], 2)
        self.assertEqual(v1["fixture_version"], 1)

    def test_files_are_lf_and_hashable(self):
        """The two suites pin these hashes so a silent edit cannot pass unnoticed."""
        for name in ("qr-v1.json", "qr-v2.json"):
            raw = (FIXTURES / name).read_bytes()
            self.assertNotIn(b"\r\n", raw, "%s must be LF-only" % name)
            normalized = raw.decode("utf-8").replace("\r\n", "\n")
            print("%s sha256(lf) = %s" % (name, hashlib.sha256(normalized.encode("utf-8")).hexdigest()))


if __name__ == "__main__":
    unittest.main(verbosity=2)
