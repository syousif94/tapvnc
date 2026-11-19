# RemoteDesk — iPhone/iPad client for macOS Screen Sharing (High Performance)

## Profiles

The protocol supports three cumulative profiles:

| Profile | What you get | Our milestone |
|---|---|---|
| **A** — TCP framebuffer | Type-33 auth, encrypted record layer, virtual display, raw/zlib rects, cursor | M1 |
| **B** — Apple still-image codecs | `0x3ea` / `0x3f3` DCT codecs over TCP | (skip unless needed) |
| **C** — Adaptive media | HEVC 4:4:4 + AAC-ELD over SRTP/UDP — the real "High Performance" | M2 |

## Wire protocol summary

1. TCP 5900. Banner `RFB 003.889`.
2. Security type **33**: RSA-2048 (PKCS#1 v1.5) envelope carrying the username → **SRP-6a**
   (4096-bit RFC 5054 group, g=5, SHA-512, password = PBKDF2-HMAC-SHA512(pw, salt, iterations, 128)).
   Iterations come from the server and differ per account.
   Wrap key = `SHA-256(K)[0..<16]`.
3. ClientInit / ServerInit → cleartext Apple prelude (ViewerInfo, SetEncryption 1, SetMode, SetEncryption 2).
   The server's `0x44f` rekey can arrive mid-prelude.
4. Rekey: AES-128-ECB-unwrap key+IV → **AES-128-CBC record layer** with a SHA-1 trailer, persistent CBC
   state, and per-direction sequence numbers.
5. Encrypted preface: `SetDisplayConfiguration (0x1d)` (virtual display + mode table) → `SetEncodings`.
6. Metadata burst: cursor `0x450`, display layout `0x451`, keysyms `0x453`, input source `0x455`,
   device info `0x456`. Arm `AutoFrameBufferUpdate (0x09)`.
7. Media: advertise `0x3f2`, send the `0x1c` MediaStreamOptions offer (fixed struct + 6 × 46-byte SRTP keys
   + AVConference protobuf offer blobs, zlib'd) → answer → UDP starts.
   - Video: UDP 5901, RTP PT 100, **HEVC RExt 4:4:4 8-bit**, 4 horizontal tiles on 4 SSRCs with
     cross-tile references. All tiles go to **one** decoder. Their offer can request `tilesPerFrame = 1`.
   - Audio: UDP 5900, RTP PT 101, AAC-ELD-SBR.
   - SRTP AES-256-CM + HMAC-SHA1-80. Receive with `key2`. ROC is tracked per SSRC.
   - RTP payload is RFC 7798 with **a DONL on every packet type** (Apple variant).
   - Feedback: RTCP RR/SDES + FIR (PT 192 legacy or AVPF 206/4), NACK, LTR APP acks.
8. Input: pointer events wrapped in `0x10` (encrypted event message), keys as standard `0x04` KeyEvent,
   all inside the record layer.
9. Resize: send a new `0x1d` with the dynamic flag → `0x451` → **re-send `0x1c`**, or media stalls.

## iOS building blocks

| Need | iOS API |
|---|---|
| TCP control, UDP media | `Network.framework` (`NWConnection`) |
| RSA-2048 PKCS#1 v1.5 | `Security` — `SecKeyCreateWithData` + `.rsaEncryptionPKCS1` |
| SRP-6a 4096-bit, PBKDF2-SHA512 | BigInt math (`attaswift/BigInt`, or `swift-srp`'s BigNum) + `CommonCrypto` `CCKeyDerivationPBKDF` |
| AES-128-ECB/CBC, AES-256-CTR | `CommonCrypto` (`CCCryptorCreateWithMode`) — CryptoKit has none of these |
| SHA-1/256/512, HMAC-SHA1 | `CryptoKit` (`Insecure.SHA1`, `HMAC<Insecure.SHA1>`) |
| zlib (`0x1c` blobs, zlib rects) | `Compression` (raw deflate; handle the 2-byte zlib header) or system libz |
| HEVC 4:4:4 decode | `VTDecompressionSession` → `444f` (`kCVPixelFormatType_444YpCbCr8BiPlanarFullRange`) |
| Rendering | Metal: `CVMetalTextureCache`, a YCbCr 4:4:4 → RGB shader, `MTKView` |
| AAC-ELD-SBR | `AudioConverter` (supported natively on iOS) → `AVAudioEngine` |

### Biggest technical risk
Does iPhone/iPad VideoToolbox **hardware-decode HEVC RExt 4:4:4**? Assumed yes. The decoder asks for `444f` and falls back to the native output format; the stats overlay shows which one you got. **Day-1 spike:** record a
session on a Mac, then replay the depayloaded HEVC into `VTDecompressionSession` on an iPad and iPhone. Fallbacks if it fails:
(a) their AVC offer path (H.264, 1 tile), (b) Profile A TCP framebuffer only.

## Module layout

```
RemoteDesk/
  Session/        RemoteSession protocol, MockSession, HPSession (orchestrator/state machine)
  Protocol/       RFBHandshake, Auth33 (RSA1 + SRP), RecordLayer (CBC+SHA1), Messages (0x1d, 0x1c, 0x45x…),
                  DisplayConfig, Offers (AVConference protobuf builder)
  Media/          SRTP (KDF, CTR, auth, ROC), RTPDepacketizer (HEVC+DONL), TileAssembler,
                  HEVCDecoder (VT), AudioDecoder (AAC-ELD), RTCPFeedback
  Render/         MetalFramebufferView (444f + BGRA paths), CursorOverlay
  Input/          PointerMapper, KeyMapper (UIKey → keysym / 0x453 vendor keysyms), ModifierBar
  Views/          (current scaffold)
```

## Milestones

- **M0 — UI scaffold** ✅
- **M1 + M2 — Control channel and media streaming** ✅ (untested on hardware)
  - Type-33 auth, record layer, prelude, virtual display, metadata, cursor (0x450), layout (0x451) with re-offer
  - 0x1c offer (HEVC bank, LTRP off, tilesPerFrame = 1), SRTP/SRTCP, DONL depacketizer, SSRC-group following
  - VideoToolbox decode to `444f`, Metal renderer, RTCP RR/SR + audio keepalive, FIR on loss
  - AAC-ELD audio, clipboard both ways, pointer (0x10 encrypted events), keyboard (hardware + software)
- **Next:** test on a device against a real Mac → fix what breaks. Then: device-driven dynamic resize,
  Keychain, share-console / alt-session for when another user is logged in, H.264 fallback.

## Host setup
Apple-silicon Mac, recent macOS, System Settings → General → Sharing → Screen Sharing on.
Sign in with a macOS account username + password (type 33).

## Open questions
1. Personal/sideload only, or App Store eventually?
2. iOS 17 or 18 minimum?
3. LAN, tailnet, or both? (UDP 5900–5902 has to get through.)
