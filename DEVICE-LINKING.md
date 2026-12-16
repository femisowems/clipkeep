# ClipKeep device linking — protocol v1 (Mac ↔ Android)

Link two ClipKeep devices directly over the local Wi-Fi: no
account, no ClipKeep cloud, no backup. The whole library
syncs, including Protected rooms as sealed ciphertext.
Android syncs while the app is open. Links are pairwise —
each pair confirms once, then reconnects automatically on
the same Wi-Fi. Web joins in a later phase.

This document is the shared spec. The Android implementation
lives in `src/lib/link/` (pure protocol core in
`protocol.ts`, asserted by `scripts/link-test.mjs` in CI)
plus the Kotlin Expo module in `modules/clipkeep-link`
(NsdManager discovery/registration + TCP sockets, no
third-party native dependency). The Mac client mirrors this
spec with Network.framework + CryptoKit and asserts the
same test vectors.

Decisions (Femi, Dec 16, 2026): code first with QR as the
shortcut; whole library including Protected sealed
envelopes; Android syncs while the app is open; pairwise
trust; web later.

## Why not SPAKE2

A short code ideally authenticates the key exchange itself
(PAKE), but there is no maintained SPAKE2 pair that
interoperates between Swift/CryptoKit and JS/Hermes.
v1 therefore uses code-gated pairing plus both-screens
fingerprint confirmation (the KDE Connect model). The
confirmation step is non-negotiable: it is what defeats a
LAN man-in-the-middle.

## Discovery

- Bonjour service `_clipkeep._tcp`, TXT records `v=1`,
  `id=<deviceId>`, `name=<device name>`, `plat=mac|android`.
  No clip metadata ever rides in TXT.
- The device name is visible to others on the Wi-Fi while a
  device is advertising (paired, or showing a code). The UI
  discloses this.
- Manual-IP fallback: host + port entry. The listener tries
  port **47831** first and falls back to an ephemeral port;
  the UI shows the actual address/port under the code.
- Guest-Wi-Fi client isolation and VPNs break discovery;
  the manual address is the workaround, stated in the UI.

## Identity

- Ed25519 signing keypair per device, generated once.
  Android: secret seed in SecureStore. Mac: Keychain.
- `deviceId` = first 16 hex chars of SHA-256(identity
  public key). A hello whose claimed deviceId does not match
  its identity key is rejected.
- Pinned peers are stored with name, platform, identity
  public key, lastSeen, lastSync. Unpairing deletes the pin
  locally; the other device learns on its next failed
  handshake. There is no server to enforce revocation.

## Pairing (code shown on A, entered on B)

Roles are fixed for the session: **A** = listener / code
shower, **B** = connector / code enterer, regardless of
platform.

- Code: 8 characters from `ABCDEFGHJKMNPQRSTUVWXYZ23456789`
  (31 unambiguous symbols), displayed `XXXX-XXXX`.
  Single-use, 5-minute expiry, burned after 3 failed
  attempts. QR encodes
  `clipkeep://link?code=XXXX-XXXX&id=<deviceId>`.
- Hello exchange: each side sends one **length-prefixed
  plaintext JSON frame** (4-byte big-endian length + UTF-8
  JSON): B sends `{t:"hello", v, deviceId, name, plat,
  idPub, ephPub, nonce}`, A replies the same shape with
  `t:"helloAck"`. `idPub` is the base64 Ed25519 identity
  key (32 bytes), `ephPub` a base64 X25519 ephemeral
  (32 bytes), `nonce` base64 random (16 bytes). A version
  mismatch is answered with a plaintext
  `{t:"error", code:"version"}` frame and a close.
  Everything after the hello is encrypted framing (below).
- Both sides compute:
  - `transcript = SHA256("clipkeep-link-v1" ‖ A.idPub ‖
    B.idPub ‖ A.ephPub ‖ B.ephPub ‖ A.nonce ‖ B.nonce)`
    (raw bytes; every field after the label is fixed-length)
  - `sessionKey = HKDF-SHA256(ECDH(eph), salt=transcript,
    info="clipkeep-link-session", 32)`
  - `confirmWords` = 4 words from the frozen 256-word list
    (`src/lib/link/words.ts`, SHA-256 of the newline-joined
    list `4b4f3380…57cbef5`) indexed by transcript bytes 0–3.
- B proves the code: first encrypted frame
  `{t:"codeProof", proof}` where
  `proof = HMAC-SHA256(key=SHA256("clipkeep-code:"+code),
  msg=transcript)`, code normalized (uppercase, separators
  stripped). The code itself never crosses the wire. A
  verifies against its live code: wrong → `{t:"error",
  code:"wrong-code"}` + close, attempt counted; expired →
  `code:"expired"`; third failure burns the code
  (`code:"burned"`). A correct proof consumes the code
  immediately and A replies `{t:"proofOk"}`.
  Offline brute force of a captured proof is time-boxed by
  the single-use 5-minute code; identity pinning still
  requires user confirmation on both screens.
- Both screens show the confirm words + peer name. The user
  confirms on **both**. Each side then sends
  `{t:"confirm", sig}` with `sig = Ed25519Sign(idPriv,
  transcript)`. On receiving the peer's valid confirm plus
  the local user's confirm, each side pins the peer and
  sync begins. Reject sends `{t:"error", code:"rejected"}`;
  a 60-second confirm timeout sends `code:"timeout"`. Either
  burns the code.
- Already-pinned reconnect: B sends `{t:"auth", sig}` (same
  transcript signature) instead of a code proof; A verifies
  it against the pinned key and replies with its own
  `{t:"auth", sig}` for mutual verification. No code, no
  words. An unpinned or unverifiable peer gets
  `{t:"error", code:"not-paired"}`. When both devices are
  listening, the lower `deviceId` initiates the connection
  so the pair never double-connects.

## Framing

- Length-prefixed: 4-byte big-endian length +
  ChaCha20-Poly1305 ciphertext. Plaintext is UTF-8 JSON
  `{t: <type>, ...}`.
- Nonce = 4-byte direction tag (`1` for A→B, `2` for B→A)
  + 8-byte big-endian counter starting at 0, incremented
  per frame. Receivers enforce the counter strictly — a
  replayed or reordered frame fails authentication.
- AAD = transcript, so frames cannot be replayed into
  another session.
- Max frame 1 MiB (ciphertext). Blobs chunk at 256 KiB.

## Sync messages

A sync round is symmetric; either side may start one (on
connect, on foreground, on a local change under an open
session — live push). Chunked list messages carry a `more`
boolean; the final chunk has `more:false`, and an empty
list is one chunk with `more:false`.

- `digest` `{records:[{id, updatedAt, deleted, hash}],
  more}` — sent by both. `hash` is the hex SHA-256 of the
  record's canonical JSON (keys sorted at every depth, no
  whitespace, numbers in shortest round-trip form — integers
  without a decimal point).
- `want` `{ids:[...], more}` — records the peer has that
  are missing locally or beat the local version:
  last-writer-wins by `updatedAt`, ties to the higher hash
  (deterministic on both sides). Tombstones are ordinary
  records here; deletes propagate and never resurrect.
- `records` `{items:[<schema:1 record>], more}` — batches
  of at most 50, also byte-capped well under the frame cap.
  Protected records carry their sealed envelope verbatim;
  the vault passphrase never crosses the link, and a
  receiving device materializes only after local unlock
  (existing behaviour). A protected record carrying
  plaintext content keys is rejected on receipt.
- `blobWant` `{hashes:[...], more}` — sent after the peer's
  records are applied: open-image bytes and Protected
  ciphertext blobs this device is missing, by SHA-256.
- `blob` `{hash, offset, dataB64, final}` — 256 KiB chunks
  in order, digest-verified on receipt before placement. A
  blob the sender does not have is simply not sent; the
  receiver asks again next round.
- `done` `{applied, sent}` — sent by each side once it has
  sent its digest, the records the peer wanted, and the
  blobs the peer wanted. The round completes when both
  `done`s are in; `lastSync` updates and the connection
  stays open for live rounds while both apps are open.

Library scope notes (Android v1):

- Open-library video/document clips have no wire form (the
  schema:1 kind set is closed) and stay phone-only, exactly
  as with cloud sync. In the Private room they sync sealed
  like everything else. A Private clip moved back to the
  open library owes its sealed record a tombstone, which
  does travel.
- A Protected row this device cannot seal (no vault key
  here, or bytes missing) is left out of the digest rather
  than ever sent in the clear; sealed rows always ride
  verbatim.
- Link sealing is deterministic: envelope/blob nonces are
  HMAC-derived from the vault key + content hash, so an
  unchanged record's envelope is byte-stable across rounds
  and digests do not churn. Different content derives a
  different nonce. (Cloud sealing keeps fresh random
  nonces; it only seals dirty rows.)
- Received records join the local library with cloud
  bookkeeping preserved and marked dirty: if cloud sync is
  on, they sync to the cloud like a local capture; if it is
  off, nothing leaves the phone. The Wi-Fi-only setting
  gates automatic link sync the same way it gates media
  uploads; an explicit pairing/sync tap proceeds.
- Received Protected ciphertext is kept in a link blob
  cache so it can be materialized after unlock and
  re-served to another peer without the cloud.

## Copy (honest, both platforms)

- "Link a device — no account, stays on your Wi-Fi."
- "Both devices must be on the same Wi-Fi. Clips go
  directly between them — nothing is stored in ClipKeep's
  cloud, and there's no backup. Cloud sync stays available
  separately."
- "Other people on this Wi-Fi can see this device's name."
- Unpair: "Unpairing stops future sync. Clips already on
  the other device stay there."

## Test vectors (both repos, CI)

Identity secrets 32×`0x11` (A) / 32×`0x22` (B), ephemeral
secrets 32×`0x33` (A) / 32×`0x44` (B), nonces 16×`0x55`
(A) / 16×`0x66` (B), code `K7QX-4MNP`:

| Value | Hex / text |
|---|---|
| A identity pubkey | `d04ab232742bb4ab3a1368bd4615e4e6d0224ab71a016baf8520a332c9778737` |
| B identity pubkey | `a09aa5f47a6759802ff955f8dc2d2a14a5c99d23be97f864127ff9383455a4f0` |
| A deviceId | `10ba682c8ad13513` |
| B deviceId | `1325b850c2871916` |
| transcript | `56f7feeb90b36d1d735dbaeb99fdc2327ce69d91235c92d6663d8ad8635dbf85` |
| sessionKey | `06852748b3254e402f23dd8bd11debe1a193b8f2f4e9eee402f6ea446fbd3a7e` |
| confirmWords | `wagon yardstick fret lathe` |
| codeProof | `f8b29e261e6540d5673cb0305a35bbf12366d88e2c86dcc07efc3ba0924593bd` |
| A confirm sig | `1365ac904c657057c3d80fa5297e717c22e4a566648f03212a50d3e2d663f6e8299b1a8aa50a74c1ea1baee4c545b943ac08a97385869206fae1e203e10d4b0e` |
| A→B frame 0 `{"t":"proofOk"}` ciphertext | `0e62f1896212cb5cc6c3a42235913e953d92e9130cb1af2ff903d28909c567` |
| word-list SHA-256 (newline-joined) | `4b4f33808e8aa176e367c035dcf82feb2505569d63c2b34bd265fe92057cbef5` |

Android asserts these in `scripts/link-test.mjs`
(`npm run test:link`, chained into `test:contract` for CI),
alongside the code gate, pairing state machine, framing
tamper/replay, digest/want and record validation.
