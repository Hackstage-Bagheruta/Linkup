"""Generate or check shared BLE-SPEC v1.3 fixtures (LOC 0x04, FRIEND_REQ 0x05, FRIEND_ACK 0x06, FRIEND_CONFIRM 0x07, SAS, QR v=2, bearing math)."""

import argparse
import base64
import hashlib
import hmac
import json
import math
import struct
from pathlib import Path

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

ROOT = Path(__file__).resolve().parent

VERSION = 0x01
T_LOC = 0x04
T_FRIEND_REQ = 0x05
T_FRIEND_ACK = 0x06
T_FRIEND_CONFIRM = 0x07
BROADCAST_ID = b"\xff" * 8
T0 = 1797064800  # 2026-12-12T08:40:00Z

# Deterministic test identities (matching SPEC.md §9)
ID_A = bytes.fromhex("a1" * 8)
ID_B = bytes.fromhex("b2" * 8)

# Deterministic RFC 7748 test X25519 private keys (TEST ONLY — never ship)
X25519_PRIV_A_HEX = "77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a"
X25519_PRIV_B_HEX = "5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb"
X25519_PRIV_ATK_HEX = "1111111111111111111111111111111111111111111111111111111111111111"

# Deterministic RFC 8032 test Ed25519 identity seeds (TEST ONLY — never ship)
ED25519_SEED_A_HEX = "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb"
ED25519_SEED_B_HEX = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"
ED25519_SEED_ATK_HEX = "c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7"

# Deterministic 16-byte rotating pairing token t and challenge nonce_B (TEST ONLY)
QR_TOKEN_B_HEX = "f0e1d2c3b4a5968778695a4b3c2d1e0f"
QR_TOKEN_WRONG_HEX = "00112233445566778899aabbccddeeff"
NONCE_B_HEX = "a0b1c2d3e4f5061728394a5b6c7d8e9f"


def b64url_nopad(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def make_header(
    frame_type: int,
    flags: int,
    hop_count: int,
    max_hops: int,
    msg_id: bytes,
    created_at: int,
    ttl_sec: int,
    src_id: bytes,
    dst_id: bytes,
    payload_len: int,
) -> bytes:
    return struct.pack(
        ">BBBBBB8sIH8s8sH",
        VERSION,
        frame_type,
        flags,
        hop_count,
        max_hops,
        0,
        msg_id,
        created_at,
        ttl_sec,
        src_id,
        dst_id,
        payload_len,
    )


def derive_loc_key(priv_bytes: bytes, peer_pub_bytes: bytes, src_id: bytes, dst_id: bytes) -> tuple[bytes, bytes, bytes, bytes, bytes]:
    priv = X25519PrivateKey.from_private_bytes(priv_bytes)
    peer_pub = X25519PublicKey.from_public_bytes(peer_pub_bytes)
    shared = priv.exchange(peer_pub)
    salt = min(src_id, dst_id) + max(src_id, dst_id)
    info = b"linkup-loc-v1" + src_id + dst_id
    key = HKDF(algorithm=hashes.SHA256(), length=32, salt=salt, info=info).derive(shared)
    key_fp = hashlib.sha256(key).digest()[:8]
    return shared, salt, info, key, key_fp


def derive_sas(token: bytes, id_a: bytes, id_b: bytes, ik_a: bytes, ik_b: bytes, xpk_a: bytes, xpk_b: bytes, nonce_b: bytes) -> str:
    ikm = token + ik_a + ik_b + xpk_a + xpk_b + nonce_b
    salt = min(id_a, id_b) + max(id_a, id_b)
    sas_bytes = HKDF(algorithm=hashes.SHA256(), length=4, salt=salt, info=b"linkup-sas-v1").derive(ikm)
    code = struct.unpack(">I", sas_bytes)[0] % 1_000_000
    return f"{code:06d}"


def encode_loc_plaintext(lat_e7: int, lon_e7: int, accuracy_dm: int, seq: int, loc_flags: int = 0) -> bytes:
    return struct.pack(">iiHIBB", lat_e7, lon_e7, accuracy_dm, seq, loc_flags, 0)


def make_loc_frame(
    priv_bytes: bytes,
    peer_pub_bytes: bytes,
    src_id: bytes,
    dst_id: bytes,
    msg_id: bytes,
    created_at: int,
    ttl_sec: int,
    nonce: bytes,
    lat_e7: int,
    lon_e7: int,
    accuracy_dm: int,
    seq: int,
    loc_flags: int = 0,
    max_hops: int = 0,
    hop_count: int = 0,
) -> dict:
    shared, salt, info, key, key_fp = derive_loc_key(priv_bytes, peer_pub_bytes, src_id, dst_id)
    plaintext = encode_loc_plaintext(lat_e7, lon_e7, accuracy_dm, seq, loc_flags)
    header = make_header(T_LOC, 0, hop_count, max_hops, msg_id, created_at, ttl_sec, src_id, dst_id, 44)
    ct_and_tag = AESGCM(key).encrypt(nonce, plaintext, header)
    ciphertext, tag = ct_and_tag[:16], ct_and_tag[16:]
    frame = header + nonce + ct_and_tag
    assert len(frame) == 82
    return {
        "shared_secret_hex": shared.hex(),
        "hkdf_salt_hex": salt.hex(),
        "hkdf_info_hex": info.hex(),
        "derived_key_hex": key.hex(),
        "key_fingerprint_hex": key_fp.hex(),
        "nonce_hex": nonce.hex(),
        "aad_header_hex": header.hex(),
        "plaintext_hex": plaintext.hex(),
        "ciphertext_hex": ciphertext.hex(),
        "gcm_tag_hex": tag.hex(),
        "frame_hex": frame.hex(),
        "fields": {
            "src_id": src_id.hex(),
            "dst_id": dst_id.hex(),
            "msg_id": msg_id.hex(),
            "created_at": created_at,
            "ttl_sec": ttl_sec,
            "lat_e7": lat_e7,
            "lon_e7": lon_e7,
            "accuracy_dm": accuracy_dm,
            "seq": seq,
            "loc_flags": loc_flags,
        },
    }


def make_freq_proof(token: bytes, src_id: bytes, sender_ik: bytes, sender_xpk: bytes, msg_id: bytes) -> bytes:
    return hmac.new(token, b"linkup-freq-v1" + src_id + sender_ik + sender_xpk + msg_id, hashlib.sha256).digest()[:16]


def make_fack_proof(token: bytes, src_id: bytes, dst_id: bytes, req_msg_id: bytes, nonce_b: bytes, ack_msg_id: bytes) -> bytes:
    return hmac.new(token, b"linkup-fack-v1" + src_id + dst_id + req_msg_id + nonce_b + ack_msg_id, hashlib.sha256).digest()[:16]


def make_fconf_proof(token: bytes, src_id: bytes, dst_id: bytes, req_msg_id: bytes, nonce_b: bytes, confirm_msg_id: bytes) -> bytes:
    return hmac.new(token, b"linkup-fconf-v1" + src_id + dst_id + req_msg_id + nonce_b + confirm_msg_id, hashlib.sha256).digest()[:16]


def make_friend_req(
    ed_seed_bytes: bytes,
    sender_xpk: bytes,
    token: bytes,
    src_id: bytes,
    dst_id: bytes,
    msg_id: bytes,
    created_at: int,
    ttl_sec: int,
    display_name: str,
    max_hops: int = 0,
    override_qr_proof: bytes | None = None,
) -> dict:
    ed_priv = Ed25519PrivateKey.from_private_bytes(ed_seed_bytes)
    ed_pub = ed_priv.public_key().public_bytes(encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw)
    qr_proof = override_qr_proof if override_qr_proof is not None else make_freq_proof(token, src_id, ed_pub, sender_xpk, msg_id)
    name_bytes = display_name.encode("utf-8")
    payload = ed_pub + sender_xpk + qr_proof + bytes([len(name_bytes)]) + name_bytes
    header = make_header(T_FRIEND_REQ, 0, 0, max_hops, msg_id, created_at, ttl_sec, src_id, dst_id, len(payload))
    signed_bytes = header + payload
    sig = ed_priv.sign(signed_bytes)
    return {
        "sender_ik_hex": ed_pub.hex(),
        "sender_ik_fp8": hashlib.sha256(ed_pub).hexdigest()[:8],
        "sender_xpk_hex": sender_xpk.hex(),
        "qr_proof_hex": qr_proof.hex(),
        "display_name": display_name,
        "signed_bytes_hex": signed_bytes.hex(),
        "signature_hex": sig.hex(),
        "frame_hex": (header + payload + sig).hex(),
    }


def make_friend_ack(
    ed_seed_bytes: bytes,
    token: bytes,
    src_id: bytes,
    dst_id: bytes,
    ack_msg_id: bytes,
    req_msg_id: bytes,
    nonce_b: bytes,
    created_at: int,
    ttl_sec: int,
    max_hops: int = 0,
    override_ack_proof: bytes | None = None,
) -> dict:
    ed_priv = Ed25519PrivateKey.from_private_bytes(ed_seed_bytes)
    ed_pub = ed_priv.public_key().public_bytes(encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw)
    ack_proof = override_ack_proof if override_ack_proof is not None else make_fack_proof(token, src_id, dst_id, req_msg_id, nonce_b, ack_msg_id)
    payload = req_msg_id + nonce_b + ack_proof
    assert len(payload) == 40
    header = make_header(T_FRIEND_ACK, 0, 0, max_hops, ack_msg_id, created_at, ttl_sec, src_id, dst_id, len(payload))
    signed_bytes = header + payload
    sig = ed_priv.sign(signed_bytes)
    frame = header + payload + sig
    assert len(frame) == 142
    return {
        "signer_ik_hex": ed_pub.hex(),
        "req_msg_id_hex": req_msg_id.hex(),
        "nonce_b_hex": nonce_b.hex(),
        "ack_proof_hex": ack_proof.hex(),
        "signed_bytes_hex": signed_bytes.hex(),
        "signature_hex": sig.hex(),
        "frame_hex": frame.hex(),
    }


def make_friend_confirm(
    ed_seed_bytes: bytes,
    token: bytes,
    src_id: bytes,
    dst_id: bytes,
    confirm_msg_id: bytes,
    req_msg_id: bytes,
    nonce_b: bytes,
    created_at: int,
    ttl_sec: int,
    max_hops: int = 0,
    override_confirm_proof: bytes | None = None,
) -> dict:
    ed_priv = Ed25519PrivateKey.from_private_bytes(ed_seed_bytes)
    ed_pub = ed_priv.public_key().public_bytes(encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw)
    confirm_proof = override_confirm_proof if override_confirm_proof is not None else make_fconf_proof(token, src_id, dst_id, req_msg_id, nonce_b, confirm_msg_id)
    payload = req_msg_id + confirm_proof
    assert len(payload) == 24
    header = make_header(T_FRIEND_CONFIRM, 0, 0, max_hops, confirm_msg_id, created_at, ttl_sec, src_id, dst_id, len(payload))
    signed_bytes = header + payload
    sig = ed_priv.sign(signed_bytes)
    frame = header + payload + sig
    assert len(frame) == 126
    return {
        "signer_ik_hex": ed_pub.hex(),
        "req_msg_id_hex": req_msg_id.hex(),
        "confirm_proof_hex": confirm_proof.hex(),
        "signed_bytes_hex": signed_bytes.hex(),
        "signature_hex": sig.hex(),
        "frame_hex": frame.hex(),
    }


def bearing_and_distance(lat1_deg: float, lon1_deg: float, lat2_deg: float, lon2_deg: float, heading_deg: float) -> dict:
    r_earth = 6_371_000.0
    phi1, phi2 = math.radians(lat1_deg), math.radians(lat2_deg)
    dphi = math.radians(lat2_deg - lat1_deg)
    dlam = math.radians(lon2_deg - lon1_deg)

    a = math.sin(dphi / 2.0) ** 2 + math.cos(phi1) * math.cos(phi2) * math.sin(dlam / 2.0) ** 2
    dist_m = 2.0 * r_earth * math.atan2(math.sqrt(a), math.sqrt(1.0 - a))

    y = math.sin(dlam) * math.cos(phi2)
    x = math.cos(phi1) * math.sin(phi2) - math.sin(phi1) * math.cos(phi2) * math.cos(dlam)
    bearing_deg = (math.degrees(math.atan2(y, x)) + 360.0) % 360.0
    arrow_deg = (bearing_deg - heading_deg + 360.0) % 360.0
    return {
        "from_lat": lat1_deg,
        "from_lon": lon1_deg,
        "to_lat": lat2_deg,
        "to_lon": lon2_deg,
        "compass_heading_deg": heading_deg,
        "bearing_deg": round(bearing_deg, 6),
        "relative_arrow_deg": round(arrow_deg, 6),
        "distance_m": round(dist_m, 4),
    }


def vectors() -> dict:
    priv_a = bytes.fromhex(X25519_PRIV_A_HEX)
    priv_b = bytes.fromhex(X25519_PRIV_B_HEX)
    priv_atk = bytes.fromhex(X25519_PRIV_ATK_HEX)
    pub_a = X25519PrivateKey.from_private_bytes(priv_a).public_key().public_bytes(encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw)
    pub_b = X25519PrivateKey.from_private_bytes(priv_b).public_key().public_bytes(encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw)
    pub_atk = X25519PrivateKey.from_private_bytes(priv_atk).public_key().public_bytes(encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw)

    ed_seed_a = bytes.fromhex(ED25519_SEED_A_HEX)
    ed_seed_b = bytes.fromhex(ED25519_SEED_B_HEX)
    ed_seed_atk = bytes.fromhex(ED25519_SEED_ATK_HEX)
    ed_pub_a = Ed25519PrivateKey.from_private_bytes(ed_seed_a).public_key().public_bytes(encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw)
    ed_pub_b = Ed25519PrivateKey.from_private_bytes(ed_seed_b).public_key().public_bytes(encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw)
    ed_pub_atk = Ed25519PrivateKey.from_private_bytes(ed_seed_atk).public_key().public_bytes(encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw)

    token_b = bytes.fromhex(QR_TOKEN_B_HEX)
    token_wrong = bytes.fromhex(QR_TOKEN_WRONG_HEX)
    nonce_b = bytes.fromhex(NONCE_B_HEX)

    # 3 positive AEAD LOC test vectors
    loc_v1 = make_loc_frame(
        priv_a, pub_b, ID_A, ID_B,
        msg_id=bytes.fromhex("4001020304050607"), created_at=T0, ttl_sec=30,
        nonce=bytes.fromhex("000102030405060708090a0b"),
        lat_e7=439421000, lon_e7=286314500, accuracy_dm=85, seq=1, loc_flags=0,
    )
    loc_v2 = make_loc_frame(
        priv_b, pub_a, ID_B, ID_A,
        msg_id=bytes.fromhex("4002020304050608"), created_at=T0 + 5, ttl_sec=30,
        nonce=bytes.fromhex("101112131415161718191a1b"),
        lat_e7=-338688200, lon_e7=-1512093000, accuracy_dm=120, seq=42, loc_flags=0,
    )
    loc_v3_stop = make_loc_frame(
        priv_a, pub_b, ID_A, ID_B,
        msg_id=bytes.fromhex("4003020304050609"), created_at=T0 + 12, ttl_sec=30,
        nonce=bytes.fromhex("202122232425262728292a2b"),
        lat_e7=0, lon_e7=0, accuracy_dm=0, seq=2, loc_flags=0x01,
    )

    f1 = bytes.fromhex(loc_v1["frame_hex"])
    loc_bad_tag = f1[:-1] + bytes([f1[-1] ^ 0x01])
    loc_wrong_key = make_loc_frame(
        priv_atk, pub_b, ID_A, ID_B,
        msg_id=bytes.fromhex("400402030405060a"), created_at=T0, ttl_sec=30,
        nonce=bytes.fromhex("303132333435363738393a3b"),
        lat_e7=439421000, lon_e7=286314500, accuracy_dm=85, seq=3,
    )["frame_hex"]
    loc_max_hops_1 = make_loc_frame(
        priv_a, pub_b, ID_A, ID_B,
        msg_id=bytes.fromhex("400502030405060b"), created_at=T0, ttl_sec=30,
        nonce=bytes.fromhex("404142434445464748494a4b"),
        lat_e7=439421000, lon_e7=286314500, accuracy_dm=85, seq=4, max_hops=1,
    )["frame_hex"]
    loc_ttl_61 = make_loc_frame(
        priv_a, pub_b, ID_A, ID_B,
        msg_id=bytes.fromhex("400602030405060c"), created_at=T0, ttl_sec=61,
        nonce=bytes.fromhex("505152535455565758595a5b"),
        lat_e7=439421000, lon_e7=286314500, accuracy_dm=85, seq=5,
    )["frame_hex"]
    loc_broadcast = make_loc_frame(
        priv_a, pub_b, ID_A, BROADCAST_ID,
        msg_id=bytes.fromhex("400702030405060d"), created_at=T0, ttl_sec=30,
        nonce=bytes.fromhex("606162636465666768696a6b"),
        lat_e7=439421000, lon_e7=286314500, accuracy_dm=85, seq=6,
    )["frame_hex"]

    # FRIEND_REQ (0x05), FRIEND_ACK (0x06), FRIEND_CONFIRM (0x07), and SAS vectors
    req_msg_id = bytes.fromhex("5001020304050607")
    ack_msg_id = bytes.fromhex("6001020304050607")
    conf_msg_id = bytes.fromhex("7001020304050607")

    freq_valid = make_friend_req(
        ed_seed_a, pub_a, token_b, ID_A, ID_B,
        msg_id=req_msg_id, created_at=T0, ttl_sec=60, display_name="Alex!", max_hops=0,
    )
    freq_valid_bytes = bytes.fromhex(freq_valid["frame_hex"])
    freq_bad_sig = (freq_valid_bytes[:-1] + bytes([freq_valid_bytes[-1] ^ 0x01])).hex()
    freq_max_hops_1 = make_friend_req(
        ed_seed_a, pub_a, token_b, ID_A, ID_B,
        msg_id=bytes.fromhex("5002020304050608"), created_at=T0, ttl_sec=60, display_name="Alex!", max_hops=1,
    )["frame_hex"]
    freq_broadcast = make_friend_req(
        ed_seed_a, pub_a, token_b, ID_A, BROADCAST_ID,
        msg_id=bytes.fromhex("5003020304050609"), created_at=T0, ttl_sec=60, display_name="Alex!", max_hops=0,
    )["frame_hex"]
    freq_bad_qr_proof = make_friend_req(
        ed_seed_a, pub_a, token_wrong, ID_A, ID_B,
        msg_id=bytes.fromhex("500402030405060a"), created_at=T0, ttl_sec=60, display_name="Alex!", max_hops=0,
    )["frame_hex"]
    freq_zero_qr_proof = make_friend_req(
        ed_seed_a, pub_a, token_b, ID_A, ID_B,
        msg_id=bytes.fromhex("500502030405060b"), created_at=T0, ttl_sec=60, display_name="Alex!", max_hops=0,
        override_qr_proof=bytes(16),
    )["frame_hex"]

    fack_valid = make_friend_ack(
        ed_seed_b, token_b, ID_B, ID_A,
        ack_msg_id=ack_msg_id, req_msg_id=req_msg_id, nonce_b=nonce_b, created_at=T0 + 2, ttl_sec=30, max_hops=0,
    )
    fack_forged_signer = make_friend_ack(
        ed_seed_atk, token_b, ID_B, ID_A,
        ack_msg_id=bytes.fromhex("6002020304050608"), req_msg_id=req_msg_id, nonce_b=nonce_b, created_at=T0 + 2, ttl_sec=30, max_hops=0,
    )["frame_hex"]
    fack_bad_proof = make_friend_ack(
        ed_seed_b, token_wrong, ID_B, ID_A,
        ack_msg_id=bytes.fromhex("6003020304050609"), req_msg_id=req_msg_id, nonce_b=nonce_b, created_at=T0 + 2, ttl_sec=30, max_hops=0,
    )["frame_hex"]
    fack_max_hops_1 = make_friend_ack(
        ed_seed_b, token_b, ID_B, ID_A,
        ack_msg_id=bytes.fromhex("600402030405060a"), req_msg_id=req_msg_id, nonce_b=nonce_b, created_at=T0 + 2, ttl_sec=30, max_hops=1,
    )["frame_hex"]
    fack_wrong_req_id = make_friend_ack(
        ed_seed_b, token_b, ID_B, ID_A,
        ack_msg_id=bytes.fromhex("600502030405060b"), req_msg_id=bytes.fromhex("9999999999999999"), nonce_b=nonce_b,
        created_at=T0 + 2, ttl_sec=30, max_hops=0,
    )["frame_hex"]

    fconf_valid = make_friend_confirm(
        ed_seed_a, token_b, ID_A, ID_B,
        confirm_msg_id=conf_msg_id, req_msg_id=req_msg_id, nonce_b=nonce_b, created_at=T0 + 6, ttl_sec=30, max_hops=0,
    )
    fconf_forged_signer = make_friend_confirm(
        ed_seed_atk, token_b, ID_A, ID_B,
        confirm_msg_id=bytes.fromhex("7002020304050608"), req_msg_id=req_msg_id, nonce_b=nonce_b, created_at=T0 + 6, ttl_sec=30, max_hops=0,
    )["frame_hex"]
    fconf_bad_proof = make_friend_confirm(
        ed_seed_a, token_wrong, ID_A, ID_B,
        confirm_msg_id=bytes.fromhex("7003020304050609"), req_msg_id=req_msg_id, nonce_b=nonce_b, created_at=T0 + 6, ttl_sec=30, max_hops=0,
    )["frame_hex"]
    fconf_max_hops_1 = make_friend_confirm(
        ed_seed_a, token_b, ID_A, ID_B,
        confirm_msg_id=bytes.fromhex("700402030405060a"), req_msg_id=req_msg_id, nonce_b=nonce_b, created_at=T0 + 6, ttl_sec=30, max_hops=1,
    )["frame_hex"]

    sas_legit = derive_sas(token_b, ID_A, ID_B, ed_pub_a, ed_pub_b, pub_a, pub_b, nonce_b)
    sas_mitm = derive_sas(token_b, ID_A, ID_B, ed_pub_atk, ed_pub_b, pub_atk, pub_b, nonce_b)
    assert sas_legit != sas_mitm

    return {
        "spec_version": "1.3",
        "test_keys": {
            "x25519_a": {"private_hex": X25519_PRIV_A_HEX, "public_hex": pub_a.hex(), "public_b64url": b64url_nopad(pub_a)},
            "x25519_b": {"private_hex": X25519_PRIV_B_HEX, "public_hex": pub_b.hex(), "public_b64url": b64url_nopad(pub_b)},
            "x25519_attacker": {"private_hex": X25519_PRIV_ATK_HEX, "public_hex": pub_atk.hex()},
            "ed25519_a": {"seed_hex": ED25519_SEED_A_HEX, "public_hex": ed_pub_a.hex(), "public_b64url": b64url_nopad(ed_pub_a), "fp8": hashlib.sha256(ed_pub_a).hexdigest()[:8]},
            "ed25519_b": {"seed_hex": ED25519_SEED_B_HEX, "public_hex": ed_pub_b.hex(), "public_b64url": b64url_nopad(ed_pub_b), "fp8": hashlib.sha256(ed_pub_b).hexdigest()[:8]},
            "ed25519_attacker": {"seed_hex": ED25519_SEED_ATK_HEX, "public_hex": ed_pub_atk.hex()},
            "qr_token_b": {"token_hex": QR_TOKEN_B_HEX, "token_b64url": b64url_nopad(token_b), "expires_unix_sec": T0 + 600},
            "nonce_b_hex": NONCE_B_HEX,
        },
        "qr_uris": {
            "valid_v2_b": f"linkup://pair?v=2&id={ID_B.hex()}&n=Bella&pk={b64url_nopad(pub_b)}&ik={b64url_nopad(ed_pub_b)}&t={b64url_nopad(token_b)}",
            "valid_v1_legacy": f"linkup://pair?v=1&id={ID_A.hex()}&n=Alex%21",
            "invalid_v2_missing_t": f"linkup://pair?v=2&id={ID_B.hex()}&n=Bella&pk={b64url_nopad(pub_b)}&ik={b64url_nopad(ed_pub_b)}",
            "invalid_v2_short_pk": f"linkup://pair?v=2&id={ID_B.hex()}&n=Bella&pk=AAAA&ik={b64url_nopad(ed_pub_b)}&t={b64url_nopad(token_b)}",
            "invalid_v3_unknown": f"linkup://pair?v=3&id={ID_B.hex()}&n=Bella",
        },
        "sas_vectors": {
            "legitimate_a_b": {"sas_code": sas_legit, "matches_both_phones": True},
            "mitm_attacker_keys_same_token_and_nonce": {"sas_code": sas_mitm, "matches_legitimate": False},
        },
        "loc_aead_vectors": [
            {"id": "loc_a_to_b_outdoor_fix", **loc_v1},
            {"id": "loc_b_to_a_negative_coords", **loc_v2},
            {"id": "loc_a_to_b_flag_stop_revoke", **loc_v3_stop},
        ],
        "loc_negative_frames": [
            {"id": "loc_bad_gcm_tag", "hex": loc_bad_tag.hex(), "now_unix_sec": T0, "receiver_id": ID_B.hex(), "expected": "drop:bad_aead"},
            {"id": "loc_wrong_key", "hex": loc_wrong_key, "now_unix_sec": T0, "receiver_id": ID_B.hex(), "expected": "drop:bad_aead"},
            {"id": "loc_max_hops_1", "hex": loc_max_hops_1, "now_unix_sec": T0, "receiver_id": ID_B.hex(), "expected": "drop:max_hops"},
            {"id": "loc_ttl_61", "hex": loc_ttl_61, "now_unix_sec": T0, "receiver_id": ID_B.hex(), "expected": "drop:ttl"},
            {"id": "loc_broadcast_dst", "hex": loc_broadcast, "now_unix_sec": T0, "receiver_id": ID_B.hex(), "expected": "drop:destination"},
            {"id": "loc_expired_beyond_skew", "hex": f1.hex(), "now_unix_sec": T0 + 331, "receiver_id": ID_B.hex(), "expected": "drop:expired"},
            {"id": "loc_replay_seq_1", "hex": f1.hex(), "now_unix_sec": T0 + 1, "receiver_id": ID_B.hex(), "persisted_last_rx_seq": 1, "expected": "drop:replay_seq"},
        ],
        "friend_req_vectors": [
            {"id": "friend_req_valid_direct", "now_unix_sec": T0, "receiver_id": ID_B.hex(), "expected": "deliver", **freq_valid},
            {"id": "friend_req_bad_signature", "now_unix_sec": T0, "receiver_id": ID_B.hex(), "frame_hex": freq_bad_sig, "expected": "drop:bad_signature"},
            {"id": "friend_req_max_hops_1", "now_unix_sec": T0, "receiver_id": ID_B.hex(), "frame_hex": freq_max_hops_1, "expected": "drop:max_hops"},
            {"id": "friend_req_broadcast_dst", "now_unix_sec": T0, "receiver_id": ID_B.hex(), "frame_hex": freq_broadcast, "expected": "drop:destination"},
            {"id": "friend_req_bad_qr_proof", "now_unix_sec": T0, "receiver_id": ID_B.hex(), "frame_hex": freq_bad_qr_proof, "expected": "drop:bad_qr_proof"},
            {"id": "friend_req_zero_qr_proof", "now_unix_sec": T0, "receiver_id": ID_B.hex(), "frame_hex": freq_zero_qr_proof, "expected": "drop:bad_qr_proof"},
            {"id": "friend_req_expired_token_valid_header", "now_unix_sec": T0 + 10, "receiver_id": ID_B.hex(), "token_expires_unix_sec": T0 + 5, "frame_hex": freq_valid["frame_hex"], "expected": "drop:expired_token"},
            {"id": "friend_req_expired_header", "now_unix_sec": T0 + 61, "receiver_id": ID_B.hex(), "token_expires_unix_sec": T0 + 600, "frame_hex": freq_valid["frame_hex"], "expected": "drop:expired"},
            {"id": "friend_req_replayed_used_token", "now_unix_sec": T0 + 5, "receiver_id": ID_B.hex(), "token_already_used": True, "frame_hex": freq_valid["frame_hex"], "expected": "drop:used_token"},
            {"id": "friend_req_concurrent_prompt", "now_unix_sec": T0 + 1, "receiver_id": ID_B.hex(), "prompt_already_active": True, "frame_hex": freq_valid["frame_hex"], "expected": "drop:prompt_busy"},
            {"id": "friend_req_key_mismatch", "now_unix_sec": T0 + 1, "receiver_id": ID_B.hex(), "existing_friend_ik_hex": ed_pub_atk.hex(), "existing_friend_xpk_hex": pub_atk.hex(), "frame_hex": freq_valid["frame_hex"], "expected": "drop:key_mismatch"},
        ],
        "friend_ack_vectors": [
            {"id": "friend_ack_valid_direct", "now_unix_sec": T0 + 2, "receiver_id": ID_A.hex(), "pending_req_msg_id": req_msg_id.hex(), "expected": "deliver", **fack_valid},
            {"id": "friend_ack_forged_signer", "now_unix_sec": T0 + 2, "receiver_id": ID_A.hex(), "pending_req_msg_id": req_msg_id.hex(), "frame_hex": fack_forged_signer, "expected": "drop:bad_signature"},
            {"id": "friend_ack_bad_proof", "now_unix_sec": T0 + 2, "receiver_id": ID_A.hex(), "pending_req_msg_id": req_msg_id.hex(), "frame_hex": fack_bad_proof, "expected": "drop:bad_ack_proof"},
            {"id": "friend_ack_max_hops_1", "now_unix_sec": T0 + 2, "receiver_id": ID_A.hex(), "pending_req_msg_id": req_msg_id.hex(), "frame_hex": fack_max_hops_1, "expected": "drop:max_hops"},
            {"id": "friend_ack_wrong_req_id", "now_unix_sec": T0 + 2, "receiver_id": ID_A.hex(), "pending_req_msg_id": req_msg_id.hex(), "frame_hex": fack_wrong_req_id, "expected": "drop:unknown_req"},
        ],
        "friend_confirm_vectors": [
            {"id": "friend_confirm_valid_direct", "now_unix_sec": T0 + 6, "receiver_id": ID_B.hex(), "pending_req_msg_id": req_msg_id.hex(), "b_user_confirmed": True, "expected": "deliver", **fconf_valid},
            {"id": "friend_confirm_before_b_user_confirms", "now_unix_sec": T0 + 4, "receiver_id": ID_B.hex(), "pending_req_msg_id": req_msg_id.hex(), "b_user_confirmed": False, "frame_hex": fconf_valid["frame_hex"], "expected": "hold:pending_confirm"},
            {"id": "friend_confirm_forged_signer", "now_unix_sec": T0 + 6, "receiver_id": ID_B.hex(), "pending_req_msg_id": req_msg_id.hex(), "b_user_confirmed": True, "frame_hex": fconf_forged_signer, "expected": "drop:bad_signature"},
            {"id": "friend_confirm_bad_proof", "now_unix_sec": T0 + 6, "receiver_id": ID_B.hex(), "pending_req_msg_id": req_msg_id.hex(), "b_user_confirmed": True, "frame_hex": fconf_bad_proof, "expected": "drop:bad_confirm_proof"},
            {"id": "friend_confirm_max_hops_1", "now_unix_sec": T0 + 6, "receiver_id": ID_B.hex(), "pending_req_msg_id": req_msg_id.hex(), "b_user_confirmed": True, "frame_hex": fconf_max_hops_1, "expected": "drop:max_hops"},
        ],
        "bearing_math_vectors": [
            {"id": "due_north_facing_east", **bearing_and_distance(43.94200, 28.63100, 43.94300, 28.63100, 90.0)},
            {"id": "costinesti_main_to_camping", **bearing_and_distance(43.94210, 28.63145, 43.94350, 28.63300, 315.0)},
            {"id": "southwest_facing_south", **bearing_and_distance(44.42680, 26.10250, 44.42580, 26.10100, 180.0)},
        ],
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    output = json.dumps(vectors(), indent=2) + "\n"
    path = ROOT / "ble-v1.3.json"
    if args.check:
        if path.read_text() != output:
            raise SystemExit("ble-v1.3.json differs from the reference encoding")
        print("BLE v1.3 fixtures match the reference encoding byte for byte")
    else:
        path.write_text(output)
        print(f"Wrote {path} ({len(output)} bytes)")
