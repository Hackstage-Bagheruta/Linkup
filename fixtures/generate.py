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
    dest, relay_id = SPEC["C"], SPEC["B"]

    def replace(frame, offset, value):
        return frame[:offset] + value + frame[offset + len(value):]

    def broadcast(payload):
        unsigned = SPEC["frame"](
            SPEC["T_BCAST"], 0, 0, 2, signed[6:14], now, 1800,
            SPEC["org_src"], SPEC["BROADCAST_ID"], payload,
        )
        return unsigned + SPEC["sign"](SPEC["SK"], SPEC["signed_bytes"](unsigned))

    long_message = SPEC["frame"](
        SPEC["T_MSG"], 0, 0, 2, SPEC["MID"], now, 3600,
        SPEC["A"], dest, b"x" * 281,
    )
    cases = [
        ("direct", direct, dest, now, [], "deliver"),
        ("direct_at_relay", direct, relay_id, now, [], "relay"),
        ("one_hop", one_hop, dest, now, [], "deliver"),
        ("two_hop", SPEC["relay"](one_hop, second_relay), dest, now, [], "deliver"),
        ("receipt", examples["3_receipt"], SPEC["A"], now + 5, [], "deliver"),
        ("signed_broadcast", signed, dest, now, [], "deliver_and_relay"),
        ("relayed_broadcast", examples["5_bcast_relayed_by_B"], dest, now, [], "deliver_and_relay"),
        ("duplicate", one_hop, dest, now, [SPEC["MID"].hex()], "drop:duplicate"),
        ("expiry_boundary", direct, dest, now + 3600, [], "deliver"),
        ("expired", direct, dest, now + 3601, [], "drop:expired"),
        ("bad_signature", replace(signed, 40, bytes([signed[40] ^ 1])), dest, now, [], "drop:bad_signature"),
        ("forged_broadcast", bad_sig, dest, now, [], "drop:bad_signature"),
        ("oversized", oversized, dest, now, [], "drop:oversized"),
        ("unknown_version", replace(direct, 0, b"\x02"), dest, now, [], "drop:version"),
        ("max_hops_3", replace(direct, 4, b"\x03"), dest, now, [], "drop:max_hops"),
        ("hop_count_3", replace(direct, 3, b"\x03")[:38] + SPEC["A"] + relay_id + second_relay + direct[38:], dest, now, [], "drop:hop_count"),
        ("length_mismatch", replace(direct, 36, b"\x00\x05"), dest, now, [], "drop:length_mismatch"),
        ("unknown_key", replace(signed, 38, b"\x02"), dest, now, [], "drop:unknown_key"),
        ("altered_source", replace(signed, 20, SPEC["A"]), dest, now, [], "drop:organizer_source"),
        ("ttl_zero", replace(direct, 18, bytes(2)), dest, now, [], "drop:ttl"),
        ("ttl_too_large", replace(direct, 18, (21601).to_bytes(2, "big")), dest, now, [], "drop:ttl"),
        ("future_created", replace(direct, 14, (now + 301).to_bytes(4, "big")), dest, now, [], "drop:clock_skew"),
        ("message_to_broadcast", replace(direct, 28, SPEC["BROADCAST_ID"]), dest, now, [], "drop:destination"),
        ("broadcast_to_user", replace(signed, 28, dest), dest, now, [], "drop:destination"),
        ("broadcast_payload_395", broadcast(b"\x01\x02" + b'{"a":"' + b"x" * 385 + b'"}'), dest, now, [], "drop:payload_len"),
        ("unknown_broadcast_kind", broadcast(b"\x01\x03x"), dest, now, [], "drop:broadcast_kind"),
        ("msg_payload_281", long_message, dest, now, [], "drop:payload_len"),
    ]
    return {
        "spec_version": "1.1",
        "identity_value_hex": examples["6_identity_value"].hex(),
        "organizer_test_key": {
            "key_id": 1,
            "seed_hex": SPEC["SK"].hex(),
            "public_key_hex": SPEC["PK"].hex(),
        },
        "frames": [
            {"id": name, "hex": frame.hex(), "now_unix_sec": at,
             "receiver_id": receiver.hex(), "seen_message_ids": seen, "expected": expected}
            for name, frame, receiver, at, seen, expected in cases
        ],
        "sequences": [{"id": "forged_then_real", "frames": ["forged_broadcast", "signed_broadcast"]}],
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
