"""Self-tests verifying BLE-SPEC v1.3 fixtures (LOC 0x04 AEAD, FRIEND_REQ 0x05 Ed25519, QR pk, bearing math)."""

import base64
import hashlib
import json
import math
import struct
import unittest
from pathlib import Path

from cryptography.exceptions import InvalidSignature, InvalidTag
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

FIXTURE_PATH = Path(__file__).resolve().parent / "ble-v1.3.json"


class BleV13VectorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = json.loads(FIXTURE_PATH.read_text())

    def test_loc_aead_round_trip_and_aad_binding(self):
        priv_a = bytes.fromhex(self.data["test_keys"]["x25519_a"]["private_hex"])
        pub_a = bytes.fromhex(self.data["test_keys"]["x25519_a"]["public_hex"])
        priv_b = bytes.fromhex(self.data["test_keys"]["x25519_b"]["private_hex"])
        pub_b = bytes.fromhex(self.data["test_keys"]["x25519_b"]["public_hex"])

        self.assertEqual(len(self.data["loc_aead_vectors"]), 3)
        for vec in self.data["loc_aead_vectors"]:
            frame = bytes.fromhex(vec["frame_hex"])
            self.assertEqual(len(frame), 82)
            self.assertEqual(frame[0], 0x01)
            self.assertEqual(frame[1], 0x04)
            self.assertEqual(frame[3], 0x00)  # hop_count == 0
            self.assertEqual(frame[4], 0x00)  # max_hops == 0

            header = frame[:38]
            payload = frame[38:]
            self.assertEqual(len(payload), 44)
            nonce, ct_and_tag = payload[:12], payload[12:]

            src_id, dst_id = frame[20:28], frame[28:36]
            # Receiver uses receiver's private key + sender's public key
            rx_priv = priv_b if dst_id == bytes.fromhex("b2" * 8) else priv_a
            tx_pub = pub_a if src_id == bytes.fromhex("a1" * 8) else pub_b

            shared = X25519PrivateKey.from_private_bytes(rx_priv).exchange(
                X25519PublicKey.from_public_bytes(tx_pub)
            )
            salt = min(src_id, dst_id) + max(src_id, dst_id)
            info = b"linkup-loc-v1" + src_id + dst_id
            key = HKDF(algorithm=hashes.SHA256(), length=32, salt=salt, info=info).derive(shared)
            self.assertEqual(key.hex(), vec["derived_key_hex"])

            pt = AESGCM(key).decrypt(nonce, ct_and_tag, header)
            self.assertEqual(pt.hex(), vec["plaintext_hex"])
            lat_e7, lon_e7, acc_dm, seq, loc_flags, reserved = struct.unpack(">iiHIBB", pt)
            f = vec["fields"]
            self.assertEqual((lat_e7, lon_e7, acc_dm, seq, loc_flags, reserved),
                             (f["lat_e7"], f["lon_e7"], f["accuracy_dm"], f["seq"], f["loc_flags"], 0))

            # Flipping any byte of header (AAD) must fail GCM authentication
            tampered_header = header[:14] + bytes([header[14] ^ 0x01]) + header[15:]
            with self.assertRaises(InvalidTag):
                AESGCM(key).decrypt(nonce, ct_and_tag, tampered_header)

    def test_friend_req_ed25519_origin_and_1hop_relay(self):
        pub_b = bytes.fromhex(self.data["test_keys"]["x25519_b"]["public_hex"])
        expected_proof = hashlib.sha256(b"linkup-qr-v1" + bytes.fromhex("b2" * 8) + pub_b).digest()[:8]

        by_id = {v["id"]: v for v in self.data["friend_req_vectors"]}
        for valid_id, expected_hop in [("friend_req_origin_hop0", 0), ("friend_req_relayed_hop1_by_c", 1)]:
            frame = bytes.fromhex(by_id[valid_id]["frame_hex"])
            self.assertEqual(frame[1], 0x05)
            hop = frame[3]
            self.assertEqual(hop, expected_hop)
            self.assertLessEqual(frame[4], 1)
            payload_len = struct.unpack(">H", frame[36:38])[0]
            payload_start = 38 + 8 * hop
            payload = frame[payload_start:payload_start + payload_len]
            sig = frame[payload_start + payload_len:]
            self.assertEqual(len(sig), 64)

            sender_pk = payload[:32]
            qr_proof = payload[32:40]
            self.assertEqual(qr_proof, expected_proof)

            signed_header = frame[:3] + b"\x00" + frame[4:38]
            Ed25519PublicKey.from_public_bytes(sender_pk).verify(sig, signed_header + payload)

        # Bad signature must fail verification
        bad = bytes.fromhex(by_id["friend_req_bad_signature"]["frame_hex"])
        payload_len = struct.unpack(">H", bad[36:38])[0]
        payload = bad[38:38 + payload_len]
        sig = bad[38 + payload_len:]
        with self.assertRaises(InvalidSignature):
            Ed25519PublicKey.from_public_bytes(payload[:32]).verify(sig, bad[:38] + payload)

    def test_qr_pk_base64url_lengths(self):
        uris = self.data["qr_uris"]
        for key in ["valid_v13_a", "valid_v13_b"]:
            pk_param = uris[key].split("&pk=")[1]
            self.assertEqual(len(pk_param), 43)
            raw = base64.urlsafe_b64decode(pk_param + "=")
            self.assertEqual(len(raw), 32)

    def test_bearing_vectors_sanity(self):
        by_id = {v["id"]: v for v in self.data["bearing_math_vectors"]}
        # Due north (bearing ~0 deg), facing east (heading 90 deg) -> arrow points left (270 deg)
        v = by_id["due_north_facing_east"]
        self.assertAlmostEqual(v["bearing_deg"], 0.0, places=3)
        self.assertAlmostEqual(v["relative_arrow_deg"], 270.0, places=3)
        self.assertTrue(110.0 < v["distance_m"] < 112.0)


if __name__ == "__main__":
    unittest.main()
