"""Self-tests verifying ALL positive & negative BLE-SPEC v1.3 fixtures (LOC 0x04, FRIEND_REQ 0x05, FRIEND_ACK 0x06, FRIEND_CONFIRM 0x07, SAS, QR v=2, bearing math)."""

import base64
import hashlib
import hmac
import json
import struct
import unittest
from pathlib import Path
from urllib.parse import parse_qs, urlparse

from cryptography.exceptions import InvalidSignature, InvalidTag
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

FIXTURE_PATH = Path(__file__).resolve().parent / "ble-v1.3.json"
BROADCAST_ID = b"\xff" * 8


def evaluate_loc(frame: bytes, now: int, rx_id: bytes, rx_priv: bytes, tx_pub: bytes, last_rx_seq: int = 0) -> str:
    if len(frame) != 82 or frame[0] != 0x01 or frame[1] != 0x04:
        return "drop:length_mismatch"
    hop_count, max_hops = frame[3], frame[4]
    if max_hops != 0 or hop_count != 0:
        return "drop:max_hops"
    created_at, ttl_sec = struct.unpack(">IH", frame[14:20])
    if ttl_sec < 1 or ttl_sec > 60:
        return "drop:ttl"
    src_id, dst_id = frame[20:28], frame[28:36]
    if dst_id == BROADCAST_ID or dst_id != rx_id:
        return "drop:destination"
    if created_at < now - ttl_sec - 300 or created_at > now + 300:
        return "drop:expired"

    header = frame[:38]
    nonce, ct_and_tag = frame[38:50], frame[50:82]
    shared = X25519PrivateKey.from_private_bytes(rx_priv).exchange(X25519PublicKey.from_public_bytes(tx_pub))
    salt = min(src_id, dst_id) + max(src_id, dst_id)
    info = b"linkup-loc-v1" + src_id + dst_id
    key = HKDF(algorithm=hashes.SHA256(), length=32, salt=salt, info=info).derive(shared)
    try:
        pt = AESGCM(key).decrypt(nonce, ct_and_tag, header)
    except InvalidTag:
        return "drop:bad_aead"

    _, _, _, seq, _, _ = struct.unpack(">iiHIBB", pt)
    if seq <= last_rx_seq:
        return "drop:replay_seq"
    return "deliver"


def evaluate_friend_req(
    frame: bytes,
    now: int,
    rx_id: bytes,
    active_token: bytes,
    token_expires: int,
    token_used: bool = False,
    prompt_already_active: bool = False,
    existing_friend_ik: bytes | None = None,
    existing_friend_xpk: bytes | None = None,
) -> str:
    if len(frame) < 38 + 82 + 64 or frame[0] != 0x01 or frame[1] != 0x05:
        return "drop:length_mismatch"
    hop_count, max_hops = frame[3], frame[4]
    if max_hops != 0 or hop_count != 0:
        return "drop:max_hops"
    msg_id = frame[6:14]
    created_at, ttl_sec = struct.unpack(">IH", frame[14:20])
    if now > created_at + ttl_sec or created_at > now + 300:
        return "drop:expired"
    src_id, dst_id = frame[20:28], frame[28:36]
    if dst_id == BROADCAST_ID or dst_id != rx_id:
        return "drop:destination"
    payload_len = struct.unpack(">H", frame[36:38])[0]
    if len(frame) != 38 + payload_len + 64:
        return "drop:length_mismatch"
    payload = frame[38:38 + payload_len]
    sig = frame[38 + payload_len:]
    sender_ik, sender_xpk, qr_proof = payload[:32], payload[32:64], payload[64:80]
    try:
        Ed25519PublicKey.from_public_bytes(sender_ik).verify(sig, frame[:38] + payload)
    except InvalidSignature:
        return "drop:bad_signature"
    if token_used:
        return "drop:used_token"
    if now > token_expires:
        return "drop:expired_token"
    expected_proof = hmac.new(active_token, b"linkup-freq-v1" + src_id + sender_ik + sender_xpk + msg_id, hashlib.sha256).digest()[:16]
    if not hmac.compare_digest(qr_proof, expected_proof):
        return "drop:bad_qr_proof"
    if prompt_already_active:
        return "drop:prompt_busy"
    if (existing_friend_ik is not None and existing_friend_ik != sender_ik) or (existing_friend_xpk is not None and existing_friend_xpk != sender_xpk):
        return "drop:key_mismatch"
    return "deliver"


def evaluate_friend_ack(frame: bytes, rx_id: bytes, peer_ik_from_qr: bytes, qr_token: bytes, pending_req_msg_id: bytes) -> str:
    if len(frame) != 142 or frame[0] != 0x01 or frame[1] != 0x06:
        return "drop:length_mismatch"
    hop_count, max_hops = frame[3], frame[4]
    if max_hops != 0 or hop_count != 0:
        return "drop:max_hops"
    ack_msg_id = frame[6:14]
    src_id, dst_id = frame[20:28], frame[28:36]
    if dst_id == BROADCAST_ID or dst_id != rx_id:
        return "drop:destination"
    payload = frame[38:78]
    sig = frame[78:142]
    req_msg_id, nonce_b, ack_proof = payload[:8], payload[8:24], payload[24:40]
    try:
        Ed25519PublicKey.from_public_bytes(peer_ik_from_qr).verify(sig, frame[:38] + payload)
    except InvalidSignature:
        return "drop:bad_signature"
    if req_msg_id != pending_req_msg_id:
        return "drop:unknown_req"
    expected_proof = hmac.new(qr_token, b"linkup-fack-v1" + src_id + dst_id + req_msg_id + nonce_b + ack_msg_id, hashlib.sha256).digest()[:16]
    if not hmac.compare_digest(ack_proof, expected_proof):
        return "drop:bad_ack_proof"
    return "deliver"


def evaluate_friend_confirm(frame: bytes, rx_id: bytes, sender_ik: bytes, qr_token: bytes, nonce_b: bytes, pending_req_msg_id: bytes, b_user_confirmed: bool = True) -> str:
    if len(frame) != 126 or frame[0] != 0x01 or frame[1] != 0x07:
        return "drop:length_mismatch"
    hop_count, max_hops = frame[3], frame[4]
    if max_hops != 0 or hop_count != 0:
        return "drop:max_hops"
    confirm_msg_id = frame[6:14]
    src_id, dst_id = frame[20:28], frame[28:36]
    if dst_id == BROADCAST_ID or dst_id != rx_id:
        return "drop:destination"
    payload = frame[38:62]
    sig = frame[62:126]
    req_msg_id, confirm_proof = payload[:8], payload[8:24]
    try:
        Ed25519PublicKey.from_public_bytes(sender_ik).verify(sig, frame[:38] + payload)
    except InvalidSignature:
        return "drop:bad_signature"
    if req_msg_id != pending_req_msg_id:
        return "drop:unknown_req"
    expected_proof = hmac.new(qr_token, b"linkup-fconf-v1" + src_id + dst_id + req_msg_id + nonce_b + confirm_msg_id, hashlib.sha256).digest()[:16]
    if not hmac.compare_digest(confirm_proof, expected_proof):
        return "drop:bad_confirm_proof"
    return "deliver" if b_user_confirmed else "hold:pending_confirm"


class BleV13VectorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = json.loads(FIXTURE_PATH.read_text())

    def test_loc_positive_aead_and_key_fingerprints(self):
        priv_a = bytes.fromhex(self.data["test_keys"]["x25519_a"]["private_hex"])
        pub_a = bytes.fromhex(self.data["test_keys"]["x25519_a"]["public_hex"])
        priv_b = bytes.fromhex(self.data["test_keys"]["x25519_b"]["private_hex"])
        pub_b = bytes.fromhex(self.data["test_keys"]["x25519_b"]["public_hex"])

        self.assertEqual(len(self.data["loc_aead_vectors"]), 3)
        for vec in self.data["loc_aead_vectors"]:
            frame = bytes.fromhex(vec["frame_hex"])
            dst_id = frame[28:36]
            rx_priv = priv_b if dst_id == bytes.fromhex("b2" * 8) else priv_a
            tx_pub = pub_a if dst_id == bytes.fromhex("b2" * 8) else pub_b
            self.assertEqual(evaluate_loc(frame, vec["fields"]["created_at"], dst_id, rx_priv, tx_pub), "deliver")
            self.assertEqual(hashlib.sha256(bytes.fromhex(vec["derived_key_hex"])).hexdigest()[:16], vec["key_fingerprint_hex"])

    def test_all_loc_negative_frames(self):
        priv_b = bytes.fromhex(self.data["test_keys"]["x25519_b"]["private_hex"])
        pub_a = bytes.fromhex(self.data["test_keys"]["x25519_a"]["public_hex"])
        for vec in self.data["loc_negative_frames"]:
            got = evaluate_loc(
                bytes.fromhex(vec["hex"]),
                vec["now_unix_sec"],
                bytes.fromhex(vec["receiver_id"]),
                priv_b,
                pub_a,
                last_rx_seq=vec.get("persisted_last_rx_seq", 0),
            )
            self.assertEqual(got, vec["expected"], f"LOC vector {vec['id']} mismatch")

    def test_all_friend_req_vectors(self):
        token_b = bytes.fromhex(self.data["test_keys"]["qr_token_b"]["token_hex"])
        default_exp = self.data["test_keys"]["qr_token_b"]["expires_unix_sec"]
        for vec in self.data["friend_req_vectors"]:
            got = evaluate_friend_req(
                bytes.fromhex(vec["frame_hex"]),
                vec["now_unix_sec"],
                bytes.fromhex(vec["receiver_id"]),
                token_b,
                vec.get("token_expires_unix_sec", default_exp),
                token_used=vec.get("token_already_used", False),
                prompt_already_active=vec.get("prompt_already_active", False),
                existing_friend_ik=bytes.fromhex(vec["existing_friend_ik_hex"]) if "existing_friend_ik_hex" in vec else None,
                existing_friend_xpk=bytes.fromhex(vec["existing_friend_xpk_hex"]) if "existing_friend_xpk_hex" in vec else None,
            )
            self.assertEqual(got, vec["expected"], f"FRIEND_REQ vector {vec['id']} mismatch")

    def test_all_friend_ack_vectors(self):
        ed_pub_b = bytes.fromhex(self.data["test_keys"]["ed25519_b"]["public_hex"])
        token_b = bytes.fromhex(self.data["test_keys"]["qr_token_b"]["token_hex"])
        for vec in self.data["friend_ack_vectors"]:
            got = evaluate_friend_ack(
                bytes.fromhex(vec["frame_hex"]),
                bytes.fromhex(vec["receiver_id"]),
                ed_pub_b,
                token_b,
                bytes.fromhex(vec["pending_req_msg_id"]),
            )
            self.assertEqual(got, vec["expected"], f"FRIEND_ACK vector {vec['id']} mismatch")

    def test_all_friend_confirm_vectors(self):
        ed_pub_a = bytes.fromhex(self.data["test_keys"]["ed25519_a"]["public_hex"])
        token_b = bytes.fromhex(self.data["test_keys"]["qr_token_b"]["token_hex"])
        nonce_b = bytes.fromhex(self.data["test_keys"]["nonce_b_hex"])
        for vec in self.data["friend_confirm_vectors"]:
            got = evaluate_friend_confirm(
                bytes.fromhex(vec["frame_hex"]),
                bytes.fromhex(vec["receiver_id"]),
                ed_pub_a,
                token_b,
                nonce_b,
                bytes.fromhex(vec["pending_req_msg_id"]),
                b_user_confirmed=vec.get("b_user_confirmed", True),
            )
            self.assertEqual(got, vec["expected"], f"FRIEND_CONFIRM vector {vec['id']} mismatch")

    def test_sas_derivation_and_mitm_mismatch(self):
        tk = self.data["test_keys"]
        token_b = bytes.fromhex(tk["qr_token_b"]["token_hex"])
        nonce_b = bytes.fromhex(tk["nonce_b_hex"])
        id_a, id_b = bytes.fromhex("a1" * 8), bytes.fromhex("b2" * 8)
        ik_a, ik_b = bytes.fromhex(tk["ed25519_a"]["public_hex"]), bytes.fromhex(tk["ed25519_b"]["public_hex"])
        xpk_a, xpk_b = bytes.fromhex(tk["x25519_a"]["public_hex"]), bytes.fromhex(tk["x25519_b"]["public_hex"])
        ik_atk, xpk_atk = bytes.fromhex(tk["ed25519_attacker"]["public_hex"]), bytes.fromhex(tk["x25519_attacker"]["public_hex"])

        def calc_sas(ik1, xpk1):
            ikm = token_b + ik1 + ik_b + xpk1 + xpk_b + nonce_b
            salt = min(id_a, id_b) + max(id_a, id_b)
            out = HKDF(algorithm=hashes.SHA256(), length=4, salt=salt, info=b"linkup-sas-v1").derive(ikm)
            return f"{struct.unpack('>I', out)[0] % 1_000_000:06d}"

        legit = calc_sas(ik_a, xpk_a)
        mitm = calc_sas(ik_atk, xpk_atk)
        self.assertEqual(legit, self.data["sas_vectors"]["legitimate_a_b"]["sas_code"])
        self.assertEqual(mitm, self.data["sas_vectors"]["mitm_attacker_keys_same_token_and_nonce"]["sas_code"])
        self.assertNotEqual(legit, mitm)

    def test_qr_v2_uri_params(self):
        parsed = urlparse(self.data["qr_uris"]["valid_v2_b"])
        q = parse_qs(parsed.query)
        self.assertEqual(q["v"], ["2"])
        self.assertEqual(len(q["pk"][0]), 43)
        self.assertEqual(len(q["ik"][0]), 43)
        self.assertEqual(len(q["t"][0]), 22)
        self.assertEqual(len(base64.urlsafe_b64decode(q["pk"][0] + "=")), 32)
        self.assertEqual(len(base64.urlsafe_b64decode(q["ik"][0] + "=")), 32)
        self.assertEqual(len(base64.urlsafe_b64decode(q["t"][0] + "==")), 16)

    def test_bearing_vectors_sanity(self):
        by_id = {v["id"]: v for v in self.data["bearing_math_vectors"]}
        v = by_id["due_north_facing_east"]
        self.assertAlmostEqual(v["bearing_deg"], 0.0, places=3)
        self.assertAlmostEqual(v["relative_arrow_deg"], 270.0, places=3)
        self.assertTrue(110.0 < v["distance_m"] < 112.0)


if __name__ == "__main__":
    unittest.main()
