"""Generate and self-check the worked hex examples for LinkUp BLE-SPEC v1.

Pure Python (RFC 8032 Ed25519 reference code), no dependencies.
"""
import hashlib
import struct

# ---------------- Ed25519 (RFC 8032 section 6, reference) ----------------
p = 2**255 - 19
L = 2**252 + 27742317777372353535851937790883648493
d = -121665 * pow(121666, p - 2, p) % p
I = pow(2, (p - 1) // 4, p)


def sha512(m):
    return hashlib.sha512(m).digest()


def recover_x(y, sign):
    x2 = (y * y - 1) * pow(d * y * y + 1, p - 2, p)
    x = pow(x2, (p + 3) // 8, p)
    if (x * x - x2) % p != 0:
        x = x * I % p
    if x & 1 != sign:
        x = p - x
    return x


gy = 4 * pow(5, p - 2, p) % p
gx = recover_x(gy, 0)
G = (gx, gy, 1, gx * gy % p)


def add(P, Q):
    A = (P[1] - P[0]) * (Q[1] - Q[0]) % p
    B = (P[1] + P[0]) * (Q[1] + Q[0]) % p
    C = 2 * P[3] * Q[3] * d % p
    D = 2 * P[2] * Q[2] % p
    E, F, G_, H = B - A, D - C, D + C, B + A
    return (E * F % p, G_ * H % p, F * G_ % p, E * H % p)


def mul(s, P):
    Q = (0, 1, 1, 0)
    while s:
        if s & 1:
            Q = add(Q, P)
        P = add(P, P)
        s >>= 1
    return Q


def compress(P):
    zinv = pow(P[2], p - 2, p)
    x, y = P[0] * zinv % p, P[1] * zinv % p
    return int.to_bytes(y | ((x & 1) << 255), 32, "little")


def secret_expand(sk):
    h = sha512(sk)
    a = int.from_bytes(h[:32], "little")
    a &= (1 << 254) - 8
    a |= 1 << 254
    return a, h[32:]


def pubkey(sk):
    a, _ = secret_expand(sk)
    return compress(mul(a, G))


def sign(sk, msg):
    a, prefix = secret_expand(sk)
    A = compress(mul(a, G))
    r = int.from_bytes(sha512(prefix + msg), "little") % L
    R = compress(mul(r, G))
    h = int.from_bytes(sha512(R + A + msg), "little") % L
    s = (r + h * a) % L
    return R + int.to_bytes(s, 32, "little")


# RFC 8032 test 1 self-check
SK = bytes.fromhex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")
PK = pubkey(SK)
assert PK.hex() == "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
assert sign(SK, b"").hex() == (
    "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155"
    "5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"
)

# ---------------- LinkUp frame encoding ----------------
VERSION = 0x01
T_MSG, T_RECEIPT, T_BCAST = 0x01, 0x02, 0x03
F_NEEDS_RECEIPT = 0x01
BROADCAST_ID = b"\xff" * 8
HDR = struct.Struct(">BBBBBB8sIH8s8sH")  # 38 bytes
assert HDR.size == 38


def frame(ftype, flags, hop_count, max_hops, msg_id, created, ttl, src, dst, payload, trace=b"", sig=b""):
    assert len(trace) == 8 * hop_count
    hdr = HDR.pack(VERSION, ftype, flags, hop_count, max_hops, 0, msg_id, created, ttl, src, dst, len(payload))
    return hdr + trace + payload + sig


def signed_bytes(fr):
    """Header with hop_count forced to 0, then payload (trace and signature excluded)."""
    hdr = bytearray(fr[:38])
    hop = hdr[3]
    hdr[3] = 0
    plen = struct.unpack(">H", fr[36:38])[0]
    payload = fr[38 + 8 * hop: 38 + 8 * hop + plen]
    return bytes(hdr) + payload


def relay(fr, relay_id):
    b = bytearray(fr)
    hop = b[3]
    assert hop < b[4]
    insert_at = 38 + 8 * hop
    b[3] = hop + 1
    return bytes(b[:insert_at]) + relay_id + bytes(b[insert_at:])


def chunks(fr, frame_seq, mtu):
    size = mtu - 3 - 4
    parts = [fr[i:i + size] for i in range(0, len(fr), size)]
    return [struct.pack(">HBB", frame_seq, i, len(parts)) + c for i, c in enumerate(parts)]


def hexdump(b):
    return " ".join(b[i:i + 1].hex() for i in range(len(b)))


A = bytes.fromhex("a1a1a1a1a1a1a1a1")
B = bytes.fromhex("b2b2b2b2b2b2b2b2")
C = bytes.fromhex("c3c3c3c3c3c3c3c3")
T0 = 1797064800  # 2026-12-12T08:40:00Z
MID = bytes.fromhex("0102030405060708")

ex = {}
ex["1_msg_direct"] = frame(T_MSG, F_NEEDS_RECEIPT, 0, 2, MID, T0, 3600, A, C, "hi C".encode())
ex["2_msg_relayed_by_B"] = relay(ex["1_msg_direct"], B)
ex["3_receipt"] = frame(T_RECEIPT, 0, 0, 2, bytes.fromhex("1112131415161718"), T0 + 5, 3600, C, A, MID)

bpayload = bytes([0x01, 0x01]) + "Main stage delayed 15 min".encode()  # key_id=1, kind=1 alert
org_src = hashlib.sha256(PK).digest()[:8]
unsigned = frame(T_BCAST, 0, 0, 2, bytes.fromhex("0b0b0b0b0b0b0b0b"), T0, 1800, org_src, BROADCAST_ID, bpayload)
sig = sign(SK, signed_bytes(unsigned))
ex["4_bcast_signed"] = unsigned + sig
ex["5_bcast_relayed_by_B"] = relay(ex["4_bcast_signed"], B)

# signature must survive relay
assert signed_bytes(ex["5_bcast_relayed_by_B"]) == signed_bytes(ex["4_bcast_signed"])
assert ex["5_bcast_relayed_by_B"][-64:] == sig

ident = A + bytes([5]) + "Alex".encode() + b"!"  # name "Alex!"
ex["6_identity_value"] = ident

if __name__ == "__main__":
    print("org test pk", PK.hex())
    print("org src_id", org_src.hex())
    print("signed_bytes(4)", signed_bytes(ex["4_bcast_signed"]).hex())
    for k, v in ex.items():
        print(f"\n## {k} ({len(v)} bytes)\n{hexdump(v)}")
    print("\n## 7_chunks of example 2 at MTU 23")
    for c in chunks(ex["2_msg_relayed_by_B"], 0x0007, 23):
        print(hexdump(c))
