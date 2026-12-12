"""Generate or check shared BLE-SPEC v1.3 fixtures (LOW-1 LOC 0x04 + LOW-2 FRIEND_REQ 0x05 + QR pk + bearing math)."""

import argparse
import base64
import hashlib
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
BROADCAST_ID = b"\xff" * 8
T0 = 1797064800  # 2026-12-12T08:40:00Z

# Deterministic test identities (matching SPEC.md §9)
ID_A = bytes.fromhex("a1" * 8)
ID_B = bytes.fromhex("b2" * 8)
ID_C = bytes.fromhex("c3" * 8)

# Deterministic RFC 7748 test X25519 private keys (TEST ONLY — never ship)
X25519_PRIV_A_HEX = "77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a"
X25519_PRIV_B_HEX = "5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb"

# Deterministic RFC 8032 test Ed25519 seed for A's FRIEND_REQ signing (TEST ONLY — never ship)
ED25519_SEED_A_HEX = "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb"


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


def derive_loc_key(priv_bytes: bytes, peer_pub_bytes: bytes, src_id: bytes, dst_id: bytes) -> tuple[bytes, bytes, bytes, bytes]:
    priv = X25519PrivateKey.from_private_bytes(priv_bytes)
    peer_pub = X25519PublicKey.from_public_bytes(peer_pub_bytes)
    shared = priv.exchange(peer_pub)
    salt = min(src_id, dst_id) + max(src_id, dst_id)
    info = b"linkup-loc-v1" + src_id + dst_id
    key = HKDF(algorithm=hashes.SHA256(), length=32, salt=salt, info=info).derive(shared)
    return shared, salt, info, key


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
    shared, salt, info, key = derive_loc_key(priv_bytes, peer_pub_bytes, src_id, dst_id)
    plaintext = encode_loc_plaintext(lat_e7, lon_e7, accuracy_dm, seq, loc_flags)
    header = make_header(T_LOC, 0, hop_count, max_hops, msg_id, created_at, ttl_sec, src_id, dst_id, 44)
    ct_and_tag = AESGCM(key).encrypt(nonce, plaintext, header)
    ciphertext, tag = ct_and_tag[:16], ct_and_tag[16:]
    payload = nonce + ct_and_tag
    frame = header + payload
    assert len(frame) == 82
    return {
        "shared_secret_hex": shared.hex(),
        "hkdf_salt_hex": salt.hex(),
        "hkdf_info_hex": info.hex(),
        "derived_key_hex": key.hex(),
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


def make_qr_proof(dst_id: bytes, dst_x25519_pub: bytes) -> bytes:
    return hashlib.sha256(b"linkup-qr-v1" + dst_id + dst_x25519_pub).digest()[:8]


def make_friend_req(
    ed_seed_bytes: bytes,
    src_id: bytes,
    dst_id: bytes,
    msg_id: bytes,
    created_at: int,
    ttl_sec: int,
    display_name: str,
    qr_proof: bytes,
    max_hops: int = 1,
) -> dict:
    ed_priv = Ed25519PrivateKey.from_private_bytes(ed_seed_bytes)
    ed_pub = ed_priv.public_key().public_bytes(
        encoding=serialization.Encoding.Raw,
        format=serialization.PublicFormat.Raw,
    )
    name_bytes = display_name.encode("utf-8")
    payload = ed_pub + qr_proof + bytes([len(name_bytes)]) + name_bytes
    header = make_header(T_FRIEND_REQ, 0, 0, max_hops, msg_id, created_at, ttl_sec, src_id, dst_id, len(payload))
    signed_bytes = header + payload
    sig = ed_priv.sign(signed_bytes)
    frame = header + payload + sig
    return {
        "sender_ed25519_pk_hex": ed_pub.hex(),
        "qr_proof_hex": qr_proof.hex(),
        "display_name": display_name,
        "signed_bytes_hex": signed_bytes.hex(),
        "signature_hex": sig.hex(),
        "frame_hex": frame.hex(),
    }


def relay_signed_frame(frame: bytes, relay_id: bytes) -> bytes:
    hop = frame[3]
    header = frame[:3] + bytes([hop + 1]) + frame[4:38]
    trace_end = 38 + 8 * hop
    return header + frame[38:trace_end] + relay_id + frame[trace_end:]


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
    pub_a = X25519PrivateKey.from_private_bytes(priv_a).public_key().public_bytes(
        encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw
    )
    pub_b = X25519PrivateKey.from_private_bytes(priv_b).public_key().public_bytes(
        encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw
    )
    ed_seed_a = bytes.fromhex(ED25519_SEED_A_HEX)

    # 3 mandatory AEAD LOC test vectors (fixed keys, nonces, plaintexts -> exact ciphertext + tag + 82B frame)
    loc_v1 = make_loc_frame(
        priv_a, pub_b, ID_A, ID_B,
        msg_id=bytes.fromhex("4001020304050607"),
        created_at=T0, ttl_sec=30,
        nonce=bytes.fromhex("000102030405060708090a0b"),
        lat_e7=439421000, lon_e7=286314500, accuracy_dm=85, seq=1, loc_flags=0,
    )
    loc_v2 = make_loc_frame(
        priv_b, pub_a, ID_B, ID_A,
        msg_id=bytes.fromhex("4002020304050608"),
        created_at=T0 + 5, ttl_sec=30,
        nonce=bytes.fromhex("101112131415161718191a1b"),
        lat_e7=-338688200, lon_e7=-1512093000, accuracy_dm=120, seq=42, loc_flags=0,
    )
    loc_v3_stop = make_loc_frame(
        priv_a, pub_b, ID_A, ID_B,
        msg_id=bytes.fromhex("4003020304050609"),
        created_at=T0 + 12, ttl_sec=30,
        nonce=bytes.fromhex("202122232425262728292a2b"),
        lat_e7=0, lon_e7=0, accuracy_dm=0, seq=2, loc_flags=0x01,
    )

    f1 = bytes.fromhex(loc_v1["frame_hex"])
    loc_bad_tag = f1[:-1] + bytes([f1[-1] ^ 0x01])
    loc_bad_max_hops = f1[:4] + b"\x01" + f1[5:]
    loc_bad_ttl = f1[:18] + (61).to_bytes(2, "big") + f1[20:]
    loc_broadcast = f1[:28] + BROADCAST_ID + f1[36:]

    # FRIEND_REQ (0x05) test vectors
    qr_proof_b = make_qr_proof(ID_B, pub_b)
    freq_origin = make_friend_req(
        ed_seed_a, ID_A, ID_B,
        msg_id=bytes.fromhex("5001020304050607"),
        created_at=T0, ttl_sec=600,
        display_name="Alex!",
        qr_proof=qr_proof_b,
        max_hops=1,
    )
    freq_bytes = bytes.fromhex(freq_origin["frame_hex"])
    freq_relayed = relay_signed_frame(freq_bytes, ID_C)
    freq_bad_sig = freq_bytes[:-1] + bytes([freq_bytes[-1] ^ 0x01])
    freq_bad_max_hops = freq_bytes[:4] + b"\x02" + freq_bytes[5:]
    freq_broadcast = freq_bytes[:28] + BROADCAST_ID + freq_bytes[36:]

    return {
        "spec_version": "1.3",
        "test_keys": {
            "x25519_a": {"private_hex": X25519_PRIV_A_HEX, "public_hex": pub_a.hex(), "public_b64url": b64url_nopad(pub_a)},
            "x25519_b": {"private_hex": X25519_PRIV_B_HEX, "public_hex": pub_b.hex(), "public_b64url": b64url_nopad(pub_b)},
            "ed25519_a": {"seed_hex": ED25519_SEED_A_HEX, "public_hex": freq_origin["sender_ed25519_pk_hex"]},
        },
        "qr_uris": {
            "valid_v13_a": f"linkup://pair?v=1&id={ID_A.hex()}&n=Alex%21&pk={b64url_nopad(pub_a)}",
            "valid_v13_b": f"linkup://pair?v=1&id={ID_B.hex()}&n=Bella&pk={b64url_nopad(pub_b)}",
            "valid_v12_legacy": f"linkup://pair?v=1&id={ID_A.hex()}&n=Alex%21",
            "invalid_short_pk": f"linkup://pair?v=1&id={ID_A.hex()}&n=Alex%21&pk=AAAA",
            "invalid_padded_pk": f"linkup://pair?v=1&id={ID_A.hex()}&n=Alex%21&pk={b64url_nopad(pub_a)}=",
        },
        "loc_aead_vectors": [
            {"id": "loc_a_to_b_outdoor_fix", **loc_v1},
            {"id": "loc_b_to_a_negative_coords", **loc_v2},
            {"id": "loc_a_to_b_flag_stop_revoke", **loc_v3_stop},
        ],
        "loc_negative_frames": [
            {"id": "loc_bad_gcm_tag", "hex": loc_bad_tag.hex(), "now_unix_sec": T0, "receiver_id": ID_B.hex(), "expected": "drop:bad_aead"},
            {"id": "loc_max_hops_1", "hex": loc_bad_max_hops.hex(), "now_unix_sec": T0, "receiver_id": ID_B.hex(), "expected": "drop:max_hops"},
            {"id": "loc_ttl_61", "hex": loc_bad_ttl.hex(), "now_unix_sec": T0, "receiver_id": ID_B.hex(), "expected": "drop:ttl"},
            {"id": "loc_broadcast_dst", "hex": loc_broadcast.hex(), "now_unix_sec": T0, "receiver_id": ID_B.hex(), "expected": "drop:destination"},
            {"id": "loc_replay_seq_1", "hex": f1.hex(), "now_unix_sec": T0 + 1, "receiver_id": ID_B.hex(), "persisted_last_rx_seq": 1, "expected": "drop:replay_seq"},
        ],
        "friend_req_vectors": [
            {"id": "friend_req_origin_hop0", "now_unix_sec": T0, "receiver_id": ID_B.hex(), "expected": "deliver", **freq_origin},
            {"id": "friend_req_relayed_hop1_by_c", "now_unix_sec": T0 + 2, "receiver_id": ID_B.hex(), "frame_hex": freq_relayed.hex(), "expected": "deliver"},
            {"id": "friend_req_bad_signature", "now_unix_sec": T0, "receiver_id": ID_B.hex(), "frame_hex": freq_bad_sig.hex(), "expected": "drop:bad_signature"},
            {"id": "friend_req_max_hops_2", "now_unix_sec": T0, "receiver_id": ID_B.hex(), "frame_hex": freq_bad_max_hops.hex(), "expected": "drop:max_hops"},
            {"id": "friend_req_broadcast_dst", "now_unix_sec": T0, "receiver_id": ID_B.hex(), "frame_hex": freq_broadcast.hex(), "expected": "drop:destination"},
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
