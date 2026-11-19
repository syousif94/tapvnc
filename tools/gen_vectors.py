"""Generate cross-implementation test vectors for RemoteDesk's Swift protocol code.

The functions below are independent Python transcriptions based on published protocol documentation
and reference implementations. Nothing from the referenced repository is imported or executed.

Usage: python3 gen_vectors.py <out.swift>
"""
import hashlib
import hmac
import plistlib
import struct
import sys
import zlib

from Crypto.Cipher import AES

out_path = sys.argv[1]
V = {}


def h(b):
    return bytes(b).hex()


# ---------------------------------------------------------------- SRTP (RFC 3711, AES-256-CM, HMAC-SHA1-80)
def kdf(key, salt, label, n):
    kid = bytearray(14)
    kid[7] = label
    iv0 = bytes(kid[i] ^ salt[i] for i in range(14))
    ecb = AES.new(key, AES.MODE_ECB)
    out = bytearray()
    ctr = 0
    while len(out) < n:
        out += ecb.encrypt(iv0 + ctr.to_bytes(2, "big"))
        ctr += 1
    return bytes(out[:n])


def ctr_xor(key, iv_int, data):
    c = AES.new(key, AES.MODE_CTR, nonce=b"", initial_value=iv_int.to_bytes(16, "big"))
    return c.encrypt(data)


def srtp_protect(blob, ssrc, seq, roc, ts, pt, marker, payload):
    k, s = blob[:32], blob[32:]
    ck, ak, salt = kdf(k, s, 0, 32), kdf(k, s, 1, 20), kdf(k, s, 2, 14)
    hdr = struct.pack(">BBHII", 0x80, (pt & 0x7F) | (0x80 if marker else 0), seq, ts, ssrc)
    index = (roc << 16) | seq
    iv = int.from_bytes(salt + b"\0\0", "big") ^ (ssrc << 64) ^ (index << 16)
    body = hdr + ctr_xor(ck, iv, payload)
    tag = hmac.new(ak, body + roc.to_bytes(4, "big"), "sha1").digest()[:10]
    return body + tag


def srtcp_protect(blob, index, pkt):
    k, s = blob[:32], blob[32:]
    ck, ak, salt = kdf(k, s, 3, 32), kdf(k, s, 4, 20), kdf(k, s, 5, 14)
    ssrc = struct.unpack(">I", pkt[4:8])[0]
    iv = int.from_bytes(salt + b"\0\0", "big") ^ (ssrc << 64) ^ (index << 16)
    body = pkt[:8] + ctr_xor(ck, iv, pkt[8:]) + struct.pack(">I", 0x80000000 | index)
    return body + hmac.new(ak, body, "sha1").digest()[:10]


blob = bytes(range(46))
V["srtpBlob"] = h(blob)
V["srtpCipherKey"] = h(kdf(blob[:32], blob[32:], 0, 32))
V["srtpAuthKey"] = h(kdf(blob[:32], blob[32:], 1, 20))
V["srtpSalt"] = h(kdf(blob[:32], blob[32:], 2, 14))
payload = bytes((i * 7) & 0xFF for i in range(300))
V["srtpPayload"] = h(payload)
# seq 0xFFFE, 0xFFFF (roc 0), then 0x0000 with roc 1 — exercises rollover tracking.
V["srtpPackets"] = [h(srtp_protect(blob, 0x11223344, s, r, 480 * i, 100, True, payload))
                    for i, (s, r) in enumerate([(0xFFFE, 0), (0xFFFF, 0), (0x0000, 1)])]

rr = struct.pack(">BBHI", 0x80, 201, 1, 0xAABBCCDD)
fir = (rr
       + struct.pack(">BBH", 0x84, 206, 4) + struct.pack(">IIIB3x", 0xAABBCCDD, 0, 0x01020304, 7)
       + struct.pack(">BBH", 0x81, 206, 2) + struct.pack(">II", 0xAABBCCDD, 0x01020304)
       + struct.pack(">BBHI", 0x80, 192, 1, 0x01020304))
V["rtcpEmptyRR"] = h(rr)
V["rtcpKeyframe"] = h(fir)
V["srtcpProtected0"] = h(srtcp_protect(blob, 0, rr))
V["srtcpProtected1"] = h(srtcp_protect(blob, 1, fir))

# ---------------------------------------------------------------- Record layer (AES-128-CBC + SHA-1 trailer)
wrap = bytes(range(100, 116))
ck, civ = bytes(range(200, 216)), bytes(range(50, 66))
ecb = AES.new(wrap, AES.MODE_ECB)
rekey = struct.pack(">I", 1) + ecb.encrypt(ck) + ecb.encrypt(civ)
V["wrapKey"] = h(wrap)
V["rekeyBody"] = h(rekey)


def set_encodings():
    encs = (1010, 1011, 1002, 6, 16, 1104, 1100, -223, 1101, 1105, 1107, 1109, 1110)
    return struct.pack(">BBH", 2, 0, len(encs)) + b"".join(struct.pack(">i", e) for e in encs)


msgs = [set_encodings(), bytes([3, 0, 0, 0, 0, 0, 255, 255, 255, 255]), b"\x04\x01\x00\x00\x00\x00\xff\x0d"]
cbc = AES.new(ck, AES.MODE_CBC, iv=civ)
sealed = []
for seq, m in enumerate(msgs):
    pad = (-(2 + len(m) + 20)) % 16
    framed = struct.pack(">H", len(m)) + m + b"\0" * pad
    block = framed + hashlib.sha1(struct.pack(">I", seq) + framed).digest()
    ct = cbc.encrypt(block)
    sealed.append(struct.pack(">H", len(ct)) + ct)
V["recordPlain"] = [h(m) for m in msgs]
V["recordSealed"] = [h(s) for s in sealed]
V["recordServerStream"] = h(b"".join(sealed))   # same key/iv in both directions, independent contexts
V["pointerEvent"] = h(b"\x10\x00" + AES.new(ck, AES.MODE_ECB).encrypt(
    b"\0" * 10 + b"\xff" + bytes([1]) + struct.pack(">HH", 1234, 567)))

# ---------------------------------------------------------------- Messages
mask = bytearray(32)
mask[0], mask[2], mask[3], mask[4], mask[10] = 0xB0, 0x0C, 0x03, 0x90, 0x40
V["viewerInfo"] = h(struct.pack(">BBHHIIIIIII", 0x21, 0, 0x3E, 1, 2, 6, 1, 0, 15, 3, 0) + bytes(mask))
V["followUp"] = h(struct.pack(">BBHHHI", 0x12, 0, 1, 1, 1, 1))
V["setEncodings"] = h(set_encodings())


def display_config(width, height, scale, mode_count=5, name="TapVNC Virtual Display"):
    di_size = 0x9C + 28 * mode_count
    di = bytearray(di_size)
    struct.pack_into(">H", di, 0, di_size)
    nb = name.encode()[:119]
    di[2:2 + len(nb)] = nb
    struct.pack_into(">I", di, 0x7A, 1)
    struct.pack_into(">I", di, 0x7E, 4)
    struct.pack_into(">f", di, 0x82, 369.4545593261719)
    struct.pack_into(">f", di, 0x86, 207.81817626953125)
    struct.pack_into(">H", di, 0x92, 0)
    struct.pack_into(">H", di, 0x94, 0)
    struct.pack_into(">I", di, 0x96, 7)
    struct.pack_into(">H", di, 0x9A, mode_count)
    modes = [(1920, 1080), (1440, 900), (1920, 1080), (1440, 810), (1312, 848)]
    sx, sy = width / 1920.0, height / 1080.0
    for i in range(mode_count):
        bw, bh = modes[i % 5]
        msw, msh = int(bw * sx + 0.5), int(bh * sy + 0.5)
        mw, mh = int(msw * scale + 0.5), int(msh * scale + 0.5)
        m = 0x9C + 28 * i
        struct.pack_into(">IIII", di, m, mw, mh, msw, msh)
        struct.pack_into(">d", di, m + 0x10, 60.0)
        struct.pack_into(">I", di, m + 0x18, 0)
    struct.pack_into(">I", di, 0x8A, 3840)
    struct.pack_into(">I", di, 0x8E, 2160)
    return struct.pack(">BBHHHI", 0x1D, 0, 8 + di_size, 1, 1, 0) + bytes(di)


V["displayConfig1920x2"] = h(display_config(1920, 1080, 2.0))
V["displayConfig1366x1"] = h(display_config(1366, 1024, 1.0))


# ---------------------------------------------------------------- Offer protobuf
def varint(v):
    out = bytearray()
    while v > 0x7F:
        out.append((v & 0x7F) | 0x80)
        v >>= 7
    out.append(v)
    return bytes(out)


def fv(f, v):
    return varint(f << 3) + varint(v)


def fb(f, b):
    return varint((f << 3) | 2) + varint(len(b)) + b


tiers = [(0, 40_000_000, 12288), (0, 6_000_000, 131072), (4074, 0, 16384), (16, 4100, None),
         (0, 75_000_000, 524288), (0, 20_000_000, 98304), (4, 6500, None), (0, 60_000_000, 262144),
         (1, 299, None), (0, 100_000_000, 1048576)]
f9 = b""
for a, b, c in tiers:
    body = b"\x08" + varint(a) + b"\x10" + varint(b) + (b"\x18" + varint(c) if c is not None else b"")
    f9 += b"\x4a" + varint(len(body)) + body


def media_blob(mode, sid, ts, tiles=4, audio_on=True, ltrp=True, name="TapVNC 1.0"):
    if mode == 7:
        r1 = fv(1, 1) + fv(2, 1) + fv(3, 50115) + fv(4, 0)
        r2 = fv(1, 1) + fv(2, 2) + fv(3, 50115) + fv(4, 0)
        hevc_params = (b"FLS;MS:-1;LF:-1;LTR;CABAC;POS:0;EOD:1;HTS:2;RR:3;AR:16/9,5/8;XR:16/9,5/8;" if ltrp
                       else b"FLS;MS:-1;LF:-1;CABAC;POS:0;EOD:1;HTS:2;RR:3;AR:16/9,5/8;XR:16/9,5/8;")
        avc_params = b"FLS;LF:-1;POS:5;EOD:1;HTS:2;RR:3;POSE:4;AR:16/9,5/8;XR:16/9,5/8;"
        bank123 = fv(1, 123) + fb(2, r1) + fb(2, r2) + fb(2, r1) + fb(2, r2) + fb(3, hevc_params) + fv(4, 1)
        bank100 = fv(1, 100) + fb(2, r1) + fb(2, r2) + fb(3, avc_params) + fv(4, 14)
        desc = fb(5, fv(1, sid) + fv(2, 1 if ltrp else 0) + fb(3, bank123) + fb(3, bank100)
                  + fv(6, tiles) + fv(7, 1 if ltrp else 0) + fv(8, 63) + fv(9, 1) + fv(12, 1))
    else:
        desc = fb(3, fv(1, sid) + fv(2, 0) + fv(3, 0) + fv(4, 24191 if audio_on else 1000) + fv(5, 0) + fv(6, 0))
    return (fv(1, 1) + fv(2, 1) + desc + fb(6, name.encode()) + fv(8, 0) + f9
            + fv(13, ts) + fv(14, 2) + fv(16, 0) + fv(18, 1))


V["videoBlob"] = h(media_blob(7, 0xDEADBEEF, 1_700_000_000_123_456_789))
V["audioBlob"] = h(media_blob(8, 0x01234567, 1_700_000_000_123_456_789))

ans_blob = fv(1, 1) + fb(5, fv(4, 3024) + fv(5, 1964) + fv(6, 1) + fv(7, 0))
plist = plistlib.dumps({"avcMediaStreamNegotiatorMediaBlob": zlib.compress(ans_blob),
                        "avcMediaStreamNegotiatorMode": 7}, fmt=plistlib.FMT_BINARY)
rect = struct.pack(">HHHHi", 0, 0, 0, 0, 1010) + struct.pack(">H", len(plist)) + plist
V["answerFBU"] = h(b"\x00\x00" + struct.pack(">H", 1) + rect)

# ---------------------------------------------------------------- SRP-6a (4096-bit RFC 5054, g=5, SHA-512)
N_HEX = (
    "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD"
    "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED"
    "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F"
    "83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B"
    "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510"
    "15728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7"
    "ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864D87602733EC86A64521F2B18177B200C"
    "BBE117577A615D6C770988C0BAD946E208E24FA074E5AB3143DB5BFCE0FD108E4B82D120A92108011A723C12A787E6D7"
    "88719A10BDBA5B2699C327186AF4E23C1A946834B6150BDA2583E9CA2AD44CE8DBBBC2DB04DE8EF92E8EFC141FBECAA6"
    "287C59474E6BC05D99B2964FA090C3A2233BA186515BE7ED1F612970CEE2D7AFB81BDD762170481CD0069127D5B05AA9"
    "93B4EA988D8FDDC186FFB7DC90A6C08F4DF435C934063199FFFFFFFFFFFFFFFF")
N = int(N_HEX, 16)
Nb = N.to_bytes(512, "big")
g = 5
gpad = g.to_bytes(512, "big")
H = lambda *p: hashlib.sha512(b"".join(p)).digest()
salt = bytes(range(32))
iters = 1000
password = "correct horse"
dk = hashlib.pbkdf2_hmac("sha512", password.encode(), salt, iters, 128)
x = int.from_bytes(H(salt, H(b":", dk)), "big") % N
v = pow(g, x, N)
k = int.from_bytes(H(Nb, gpad), "big")
b_secret = int.from_bytes(H(b"server-secret"), "big")
B = (k * v + pow(g, b_secret, N)) % N
Bb = B.to_bytes(512, "big")
cap = b"mda=SHA-512,replay_detection,conf+int=ChaCha20-Poly1305,kdf=SALTED-SHA512-PBKDF2"
challenge = (b"\0" * 12 + b"\0" + Nb + struct.pack(">H", 1) + b"\x05" + bytes([32]) + salt
             + struct.pack(">H", 512) + Bb + struct.pack(">Q", iters) + struct.pack(">H", len(cap)) + cap)
a_raw = H(b"client-a")
a = int.from_bytes(a_raw, "big") % (N - 1) + 1
A = pow(g, a, N)
Ab = A.to_bytes(512, "big")
u = int.from_bytes(H(Ab, Bb), "big")
S = pow((B - k * pow(g, x, N)) % N, a + u * x, N)
K = H(S.to_bytes(512, "big"))
hn, hg = H(Nb), H(gpad)
M1 = H(bytes(p ^ q for p, q in zip(hn, hg)), H(b""), salt, Ab, Bb, K)
# Independent server-side check: S = (A * v^u)^b
assert H(pow(A * pow(v, u, N) % N, b_secret, N).to_bytes(512, "big")) == K
V["srpChallenge"] = h(challenge)
V["srpPassword"] = password
V["srpPrivate"] = h(a_raw)
V["srpA"] = h(Ab)
V["srpM1"] = h(M1)
V["srpK"] = h(K)
V["srpWrapKey"] = h(hashlib.sha256(K).digest()[:16])

# ---------------------------------------------------------------- HEVC RTP depacketization (DONL everywhere)
vps = bytes([0x40, 0x01]) + b"\x0c\x01\xff\xff"
sps = bytes([0x42, 0x01]) + b"\x01\x02\x03"
pps = bytes([0x44, 0x01]) + b"\xc1\x72"
ap = bytes([0x60, 0x01]) + b"\x00\x05" + b"".join(struct.pack(">H", len(n)) + n for n in (vps, sps, pps))
idr = bytes([0x26, 0x01]) + bytes(range(1, 200))
fu_hdr = bytes([(0x26 & 0x81) | (49 << 1), 0x01])
fus = [fu_hdr + bytes([0x80 | 19]) + b"\x00\x06" + idr[2:80],
       fu_hdr + bytes([19]) + b"\x00\x06" + idr[80:150],
       fu_hdr + bytes([0x40 | 19]) + b"\x00\x06" + idr[150:]]
single = bytes([0x02, 0x01]) + b"\x00\x07" + b"\xaa\xbb\xcc"
V["hevcPayloads"] = [h(p) for p in [ap] + fus + [single]]
V["hevcNalus"] = [h(n) for n in (vps, sps, pps, idr, bytes([0x02, 0x01, 0xAA, 0xBB, 0xCC]))]


def lit(v):
    if isinstance(v, list):
        return "[\n        " + ",\n        ".join(lit(x) for x in v) + ",\n    ]"
    return '"' + v + '"'


with open(out_path, "w") as f:
    f.write("// Generated by tools/gen_vectors.py. Do not edit.\n")
    f.write("enum ReferenceVectors {\n")
    for key, val in V.items():
        f.write(f"    static let {key} = {lit(val)}\n")
    f.write("}\n")
print("wrote", len(V), "vectors to", out_path)
