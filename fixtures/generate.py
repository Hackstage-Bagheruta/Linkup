"""Generate or check shared BLE-SPEC v1 fixtures using the reference encoder."""

import argparse
import json
from pathlib import Path
import runpy

ROOT = Path(__file__).resolve().parent
SPEC = runpy.run_path(str(ROOT.parent / "docs" / "spec_examples.py"))


def vectors():
    examples = SPEC["ex"]
    direct = examples["1_msg_direct"]
    one_hop = examples["2_msg_relayed_by_B"]
    second_relay = bytes.fromhex("d4" * 8)
    signed = examples["4_bcast_signed"]
    bad_sig = signed[:-1] + bytes([signed[-1] ^ 1])
    oversized = SPEC["frame"](
        SPEC["T_MSG"], 0, 0, 2, SPEC["MID"], SPEC["T0"], 3600,
        SPEC["A"], SPEC["C"], b"x" * 475,
    )
    now = SPEC["T0"]
    cases = [
        ("direct", direct, now, [], "accept"),
        ("one_hop", one_hop, now, [], "accept"),
        ("two_hop", SPEC["relay"](one_hop, second_relay), now, [], "accept"),
        ("receipt", examples["3_receipt"], now, [], "accept"),
        ("signed_broadcast", signed, now, [], "accept"),
        ("relayed_broadcast", examples["5_bcast_relayed_by_B"], now, [], "accept"),
        ("duplicate", one_hop, now, [SPEC["MID"].hex()], "duplicate"),
        ("expiry_boundary", direct, now + 3600, [], "accept"),
        ("expired", direct, now + 3601, [], "expired"),
        ("bad_signature", bad_sig, now, [], "bad_signature"),
        ("oversized", oversized, now, [], "oversized"),
    ]
    return {
        "spec_version": 1,
        "identity_value_hex": examples["6_identity_value"].hex(),
        "organizer_test_key": {
            "key_id": 1,
            "seed_hex": SPEC["SK"].hex(),
            "public_key_hex": SPEC["PK"].hex(),
        },
        "frames": [
            {"id": name, "hex": frame.hex(), "now_unix_sec": at,
             "seen_message_ids": seen, "expected": expected}
            for name, frame, at, seen, expected in cases
        ],
        "chunk_transfers": [
            {"frame": name, "mtu": 23, "frame_seq": seq,
             "chunks_hex": [c.hex() for c in SPEC["chunks"](frame, seq, 23)]}
            for name, frame, seq in [("one_hop", one_hop, 7), ("oversized", oversized, 8)]
        ],
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    output = json.dumps(vectors(), indent=2) + "\n"
    path = ROOT / "ble-v1.json"
    if args.check:
        if path.read_text() != output:
            raise SystemExit("ble-v1.json differs from the reference encoding")
        print("BLE fixtures match the reference encoding byte for byte")
    else:
        path.write_text(output)
