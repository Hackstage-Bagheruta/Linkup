"""Exercise receiver-facing fixture inputs without requiring a phone."""

import json
from pathlib import Path
import struct
import unittest

DATA = json.loads(Path(__file__).with_name("ble-v1.json").read_text())
FRAMES = {case["id"]: case for case in DATA["frames"]}


class FixtureTests(unittest.TestCase):
    def test_identity_value(self):
        identity = bytes.fromhex(DATA["identity_value_hex"])
        self.assertEqual(identity[:8].hex(), "a1" * 8)
        self.assertEqual(identity[8], len(identity[9:]))
        self.assertEqual(identity[9:].decode("utf-8"), "Alex!")

    def test_expiry_and_duplicate_boundaries(self):
        for name in ("direct", "one_hop", "duplicate", "expiry_boundary", "expired"):
            with self.subTest(name=name):
                case = FRAMES[name]
                frame = bytes.fromhex(case["hex"])
                created, ttl = struct.unpack_from(">IH", frame, 14)
                message_id = frame[6:14].hex()
                result = "accept"
                if case["now_unix_sec"] > created + ttl:
                    result = "expired"
                elif message_id in case["seen_message_ids"]:
                    result = "duplicate"
                self.assertEqual(result, case["expected"])

    def test_chunks_reassemble_to_shared_bytes(self):
        for transfer in DATA["chunk_transfers"]:
            with self.subTest(frame=transfer["frame"]):
                chunks = [bytes.fromhex(value) for value in transfer["chunks_hex"]]
                for index, chunk in enumerate(chunks):
                    self.assertLessEqual(len(chunk), transfer["mtu"] - 3)
                    self.assertEqual(struct.unpack_from(">HBB", chunk),
                                     (transfer["frame_seq"], index, len(chunks)))
                reassembled = b"".join(chunk[4:] for chunk in chunks)
                case = FRAMES[transfer["frame"]]
                self.assertEqual(reassembled.hex(), case["hex"])
                self.assertEqual(len(reassembled) > 512, case["expected"] == "oversized")


if __name__ == "__main__":
    unittest.main()
