# ClipKeep Device Linking Protocol v1 (Mac ↔ Android)

Decisions (Femi, Dec 16, 2026): code first + QR shortcut; whole library
including Protected sealed envelopes (ciphertext only); pairwise trust;
Android syncs while the app is open; web is phase 2.

This file is the in-repo copy of the protocol both platforms implement.
Shared test vectors: `device-linking-vectors.json` (fixed keys/nonces/code →
transcript, session key, confirmation words, code proof, confirm signatures,
one sealed frame). The Mac asserts them in `tests.swift`; Android must assert
the same file's values in its JS tests.

## Spike outcome

- SPAKE2 Swift↔JS: no maintained interop pair (CryptoKit has no PAKE; JS
  SPAKE2 libs unmaintained/Hermes-unproven). Fallback: code-gated pairing +
  both-screens fingerprint confirmation (KDE Connect model). The
  confirmation step is non-negotiable and is what defeats LAN MITM.
- Android transport: small custom Expo module (Kotlin NSD + TCP), no
  third-party native dependency.
- Session crypto: X25519 ECDH + HKDF-SHA256 + ChaCha20-Poly1305 framing.
  Mac CryptoKit ↔ JS @noble/curves, @noble/ciphers, @noble/hashes.

## Discovery

- Bonjour service `_clipkeep._tcp`, TXT: `v=1`, `id=<deviceId>`,
  `name=<device name>`, `plat=mac|android`. No clip metadata. Device name
  visible on LAN — disclosed in UI.
- Mac: `NWListener` + `NWBrowser` (Network.framework), default TCP port
  47474 (falls back to an ephemeral port if taken; the actual port is shown
  with the pairing code). Manual-IP fallback: host:port entry.
- The Mac advertises only while linking is in use: Linked Devices tab open,
  a code showing, or at least one peer pinned (so a linked phone can find
  it for auto-sync).

## Identity

- Ed25519 signing keypair per device, generated once. Mac: Keychain.
  Android: SecureStore (private key).
  `deviceId` = first 16 hex of SHA-256(public key).
- Pinned peers stored with name, platform, public key, lastSeen, lastSync.

## Pairing (code shown on A, entered on B)

Roles are fixed: **A** shows the code and listens, **B** enters the code
and connects. For a pinned reconnect A is still the listener and B the
connector, so transcript/framing never depend on who wanted to sync.

- Code: 8 chars, alphabet `ABCDEFGHJKMNPQRSTUVWXYZ23456789` (31 symbols,
  unambiguous), displayed `XXXX-XXXX`. Single use, 5-minute expiry, burned
  after 3 failed attempts. QR encodes
  `clipkeep://link?code=XXXX-XXXX&id=<deviceId>`.
- B connects TCP to A. First frame each way is plaintext, length-prefixed
  (4-byte big-endian length + UTF-8 JSON):
  B sends `hello {t, v, deviceId, name, plat, idPub, ephPub, nonce}`
  (base64 fields; idPub/ephPub 32 bytes, nonce 16 bytes), A replies
  `helloAck` with the same fields. Each side checks
  `deviceId == first16hex(SHA256(idPub))`.
- Both compute:
  - `transcript = SHA256("clipkeep-link-v1" || A.idPub || B.idPub || A.ephPub || B.ephPub || A.nonce || B.nonce)`
  - `sessionKey = HKDF-SHA256(ECDH(eph), salt=transcript, info="clipkeep-link-session", 32)`
  - `confirmWords` = 4 words from the frozen 256-word list
    (`device-linking-vectors.json`) indexed by transcript bytes 0–3.
- B proves the code in the first encrypted frame:
  `{t:"codeProof", proof}` where
  `codeProof = HMAC-SHA256(key=SHA256("clipkeep-code:"+codeNormalized), msg=transcript)`.
  A verifies; wrong → fail count++, `{t:"error", code:"wrong-code"}` frame,
  close. After 3 failures the code is burned (`code:"code-burned"`).
  Expired/used code → `code:"code-expired"`. No code showing and peer not
  pinned → `code:"no-code"`.
- On a correct proof A sends `{t:"codeOk"}` so both screens show the
  confirmation words together. (Words are never shown for a wrong code.)
- Both screens show confirmWords + peer name. The user confirms on BOTH.
  Each side then sends `{t:"confirm", sig}` encrypted, where
  `sig = Ed25519Sign(idPriv, transcript)`. On receiving the peer confirm
  plus local user confirmation → pin the peer, pairing done, sync starts.
  Reject (`{t:"error", code:"rejected"}`) or 60-second timeout → close,
  code burned.
- Already-pinned peer reconnect: hello includes idPub; if pinned, the code
  step is skipped, both sides exchange signed confirms automatically
  (verified against the **pinned** key, not just the presented one),
  confirmWords are not shown, and sync starts.
- Auto-reconnect on discovery: only the lexicographically smaller
  deviceId initiates, so both sides don't dial each other at once.
  Manual "Sync now" works from either side. One live session at a time
  (pairwise v1); a second incoming connection is refused.

## Framing (after hello exchange)

- Length-prefixed: 4-byte BE length + ChaCha20-Poly1305 ciphertext
  (combined form: 12-byte nonce ‖ ciphertext ‖ 16-byte tag).
- Nonce = 4-byte BE direction tag (1 = A→B, 2 = B→A) + 8-byte BE counter
  starting at 0, incremented per frame. Receivers enforce the expected
  nonce, so replays and reflections are refused.
- AAD = transcript. Max frame 1 MiB; blobs chunked at 256 KiB.
- Plaintext = UTF-8 JSON `{t: <type>, ...}`.

## Sync messages

- `digest {records:[{id, updatedAt, deleted, hash}]}` — hash = SHA-256 hex
  of the canonical record JSON (sorted keys, `rev`/`serverUpdatedAt`
  stripped). Sent by both sides when a session authenticates.
- `want {ids:[...]}` — records the peer has that are missing locally,
  newer, or win the equal-`updatedAt` tie by higher hash (deterministic;
  tombstones ride the digest, so deletes never resurrect).
- `records {items:[<schema:1 record incl. protected envelope as-is>]}`
  in batches of ≤50, terminated by one empty `records` batch (end of a
  want response). The receiver then sends `blobWant`.
- `blobWant {hashes:[...]}` — image bytes and Protected ciphertext blobs
  the receiver holds records for but not bytes. Sent after the records
  terminator during initial sync, and after live-push records.
- `blob {hash, offset, dataB64, final}` chunked at 256 KiB, in offset
  order, digest-verified on receipt before storing. A hash the sender
  doesn't hold gets `{..., dataB64:"", final:true, missing:true}` so the
  peer is never left waiting. After answering a `blobWant` during initial
  sync, the sender sends `done`.
- `done {applied, sent}` from both sides → lastSync updated; the
  connection stays open for live push.
- Live: while connected, a new/changed local clip → `records` push
  immediately (single-record batch, no terminator).
- Protected: sealed envelopes + ciphertext blobs transfer verbatim; the
  vault PIN/passphrase never crosses the link; materialize only after
  local unlock (existing behaviour). On the Mac, received ciphertext blobs
  are stored under `~/Library/Application Support/ClipKeep/link-blobs/`
  by hash and served to the gated view before any cloud fetch.
- Secret-detected clips never travel, exactly as in cloud sync. A clip
  that becomes secret after linking is not scrubbed from the peer by the
  link in v1 (cloud sync still scrubs its copy); unpairing also does not
  remove clips already synced. The UI copy says so.

## Copy (honest, both platforms)

- "Link a device — no account, stays on your Wi-Fi."
- "Both devices must be on the same Wi-Fi. Clips go directly between them —
  nothing is stored in ClipKeep's cloud, and there's no backup. Cloud sync
  stays available separately."
- "Other people on this Wi-Fi can see this device's name."
- Unpair: "Unpairing stops future sync. Clips already on the other device
  stay there."
