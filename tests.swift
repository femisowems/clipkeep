// ClipKeep logic tests (v2.14.0).
//
// Built only by run-tests.sh, which CI runs before the app
// build: bash run-tests.sh (it strips the app entry from
// main.swift into a copy, then compiles it with this file).
// The flag compiles out main.swift's app entry point, so the
// @main below is the test runner's entry. The checks cover
// the pure logic — text helpers, colour parsing, hashing,
// the ClipItem model and ClipStore behaviour — the parts a
// compile-only CI could not see break. Any failure exits 1
// and fails the CI run.
import Foundation
import AppKit

var totalChecks = 0
var failedChecks = 0

func check(_ name: String, _ condition: Bool) {
    totalChecks += 1
    if condition {
        print("PASS: \(name)")
    } else {
        failedChecks += 1
        print("FAIL: \(name)")
    }
}

func checkEqual<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
    if actual != expected {
        print("  expected: \(expected)")
        print("  actual:   \(actual)")
    }
    check(name, actual == expected)
}

// Theme legibility helpers (Nov 18, 2026) — composite a
// possibly translucent foreground over its background, then
// take the WCAG contrast ratio. This is the math that would
// have caught the Warm Tint footer bug (a white tint on
// white cards) before it shipped.
func contrastRatio(_ fg: NSColor, over bg: NSColor) -> Double {
    func srgb(_ c: NSColor) -> (r: Double, g: Double, b: Double, a: Double) {
        let c = c.usingColorSpace(.sRGB) ?? c
        return (Double(c.redComponent), Double(c.greenComponent),
                Double(c.blueComponent), Double(c.alphaComponent))
    }
    func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
        func lin(_ v: Double) -> Double {
            v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }
    let f = srgb(fg), b = srgb(bg)
    let fgL = luminance(f.r * f.a + b.r * (1 - f.a),
                        f.g * f.a + b.g * (1 - f.a),
                        f.b * f.a + b.b * (1 - f.a))
    let bgL = luminance(b.r, b.g, b.b)
    let (hi, lo) = fgL >= bgL ? (fgL, bgL) : (bgL, fgL)
    return (hi + 0.05) / (lo + 0.05)
}

@main
struct ClipKeepTests {
    static func main() {
        // cleanLinkTitle — entity decoding + whitespace collapse.
        checkEqual("title: numeric entity decoded",
                   cleanLinkTitle("OMI Medical inc &#8211; Programs"),
                   "OMI Medical inc – Programs")
        checkEqual("title: hex entity decoded",
                   cleanLinkTitle("It&#x2019;s here"), "It’s here")
        checkEqual("title: named entities decoded",
                   cleanLinkTitle("Fish &amp; Chips &rsquo;round &mdash; &copy; 2026"),
                   "Fish & Chips ’round — © 2026")
        checkEqual("title: whitespace collapsed",
                   cleanLinkTitle("  A title\n  with   gaps "),
                   "A title with gaps")
        checkEqual("title: plain title untouched",
                   cleanLinkTitle("Just a title"), "Just a title")
        checkEqual("title: bogus entity left alone",
                   cleanLinkTitle("a &#xZZ; b"), "a &#xZZ; b")

        // prettyJSON — pretty-print with sorted keys; nil when
        // the text is not a JSON object/array or would not change.
        let pretty = prettyJSON("{\"b\":1,\"a\":2}")
        check("json: compact object pretty-prints", pretty != nil)
        if let pretty {
            check("json: keys sorted",
                  pretty.range(of: "\"a\"")!.lowerBound < pretty.range(of: "\"b\"")!.lowerBound)
        }
        check("json: invalid text returns nil", prettyJSON("not json") == nil)

        // extractURLs.
        let found = extractURLs("Read https://example.com/a?b=1 and https://swift.org today")
        checkEqual("urls: both found", found.count, 2)
        check("urls: first is the example link", found.first == "https://example.com/a?b=1")
        check("urls: none in plain text", extractURLs("no links at all").isEmpty)

        // trimmedText — lines trimmed, blank runs collapse to one.
        checkEqual("trim: lines trimmed, blank runs collapsed",
                   trimmedText("  hello  \n\n\n\n world \n"), "hello\n\nworld")
        checkEqual("trim: plain text untouched", trimmedText("one line"), "one line")

        // Colour parsing — the whole string must be the colour.
        checkEqual("colour: #RRGGBB round-trips",
                   colorFromLiteral("#FF8000").map { hexString(from: $0) }, "#FF8000")
        checkEqual("colour: #RGB expands",
                   colorFromLiteral("#F80").map { hexString(from: $0) }, "#FF8800")
        checkEqual("colour: rgb() parses",
                   colorFromLiteral("rgb(0, 128, 255)").map { hexString(from: $0) }, "#0080FF")
        checkEqual("colour: hsl() parses",
                   colorFromLiteral("hsl(120, 100%, 25%)").map { hexString(from: $0) }, "#008000")
        check("colour: translucent hex rejected", colorFromLiteral("#FF800080") == nil)
        check("colour: translucent rgba rejected", colorFromLiteral("rgba(255, 0, 0, 0.5)") == nil)
        check("colour: a sentence stays text", colorFromLiteral("the colour #FF8000 is nice") == nil)
        checkEqual("colour: rgbString format",
                   rgbString(from: colorFromHex("#0080FF")!), "rgb(0, 128, 255)")

        // fnvHash — image dedupe depends on its stability.
        checkEqual("hash: stable for same data", fnvHash(Data("abc".utf8)), fnvHash(Data("abc".utf8)))
        check("hash: differs by content", fnvHash(Data("abc".utf8)) != fnvHash(Data("abd".utf8)))

        // ClipItem — Codable round trip + derived properties.
        let item = ClipItem(id: "t1", kind: "text", text: "hello", imageFile: nil,
                            createdAt: 123.5, pinned: true, filePath: nil,
                            sourceApp: "Safari", sourceBundleID: "com.apple.Safari",
                            ocrText: nil, board: "B", contentHash: nil)
        let encoded = try! JSONEncoder().encode(item)
        let decoded = try! JSONDecoder().decode(ClipItem.self, from: encoded)
        check("codable: fields survive the round trip",
              decoded.id == "t1" && decoded.kind == "text" && decoded.text == "hello"
                  && decoded.pinned && decoded.board == "B" && decoded.createdAt == 123.5)
        checkEqual("item: preview is the text", item.preview, "hello")
        check("item: pinned counts as a keeper", item.isKeeper)

        // ClipStore — insert order, dedupe rules, persistence,
        // trim. Runs against the CI runner's Application
        // Support folder, which starts empty.
        UserDefaults.standard.set(200, forKey: "historyLimit")
        let store = ClipStore()
        func textItem(_ id: String, _ text: String, pinned: Bool = false) -> ClipItem {
            ClipItem(id: id, kind: "text", text: text, imageFile: nil, createdAt: 1,
                     pinned: pinned, filePath: nil, sourceApp: nil, sourceBundleID: nil,
                     ocrText: nil, board: nil, contentHash: nil)
        }
        store.insert(textItem("a", "first"))
        store.insert(textItem("b", "second"))
        checkEqual("store: newest lands first", store.items.first?.id, "b")
        store.insert(textItem("c", "first"))
        checkEqual("store: duplicate text deduped",
                   store.items.filter { $0.text == "first" }.count, 1)
        checkEqual("store: the deduped copy lands on top", store.items.first?.id, "c")
        store.insert(textItem("pin", "first", pinned: true))
        checkEqual("store: pinned insert replaces the unpinned duplicate",
                   store.items.filter { $0.text == "first" }.count, 1)
        check("store: the survivor is the pinned copy",
              store.items.first { $0.text == "first" }?.pinned == true)
        store.insert(textItem("d", "first"))
        checkEqual("store: a pinned copy survives a later duplicate",
                   store.items.filter { $0.text == "first" }.count, 2)

        // Insert position (perf audit F2): a clip takes the
        // slot its createdAt earns, so a capture that finished
        // processing late (an image off the transcode queue)
        // lands below copies made after it — while equal
        // timestamps still stack on top, as the checks above
        // rely on. Distinct texts, so dedupe stays out of it.
        func timedItem(_ id: String, _ at: Double) -> ClipItem {
            ClipItem(id: id, kind: "text", text: id, imageFile: nil, createdAt: at,
                     pinned: false, filePath: nil, sourceApp: nil, sourceBundleID: nil,
                     ocrText: nil, board: nil, contentHash: nil)
        }
        store.insert(timedItem("newer", 2))
        store.insert(timedItem("older", 0.5))
        checkEqual("store: a late-finishing capture lands below newer copies",
                   store.items.first?.id, "newer")
        check("store: the older capture sits beneath the newer one",
              (store.items.firstIndex { $0.id == "older" } ?? -1)
                  > (store.items.firstIndex { $0.id == "newer" } ?? -1))
        store.insert(timedItem("tie", 2))
        checkEqual("store: equal timestamps still land on top",
                   store.items.first?.id, "tie")

        store.saveNow()
        let reloaded = ClipStore()
        checkEqual("store: save/load round trip",
                   reloaded.items.map { $0.id }, store.items.map { $0.id })

        store.historyLimit = 1
        checkEqual("store: trim keeps keepers plus the limit", store.items.count, 2)
        check("store: the oldest unpinned clip is dropped",
              !store.items.contains { $0.id == "b" })
        UserDefaults.standard.set(200, forKey: "historyLimit")

        // Sync-ready model (v2.17.0) — origin stamps, updatedAt,
        // tombstones, the v2 file envelope and v1 migration.
        check("sync: inserted clips carry an origin stamp",
              store.items.allSatisfy { $0.originPlatform == "mac" && $0.originDevice != nil })
        check("sync: untouched clips have updatedAt == createdAt",
              store.items.allSatisfy { $0.effectiveUpdatedAt == $0.createdAt })
        check("sync: the trimmed clip left a tombstone",
              store.tombstones.contains { $0.id == "b" })
        check("sync: the tombstone is stamped with the deletion time",
              (store.tombstones.first { $0.id == "b" }?.effectiveUpdatedAt ?? 0) > 1_000_000_000)
        store.saveNow()
        let reloadedSync = ClipStore()
        checkEqual("sync: tombstones survive the v2 save/load round trip",
                   reloadedSync.tombstones.map { $0.id }, store.tombstones.map { $0.id })

        // v1 migration: a bare-array file (no envelope, none of
        // the new fields) decodes as clips with no tombstones,
        // and the missing updatedAt falls back to createdAt.
        let legacyJSON = """
        [{"id":"old1","kind":"text","text":"from v1","imageFile":null,"createdAt":42,"pinned":false}]
        """
        let legacy = ClipStore.decodeHistory(from: Data(legacyJSON.utf8))
        checkEqual("sync: v1 file migrates its clips", legacy.clips.count, 1)
        check("sync: v1 file has no tombstones", legacy.tombstones.isEmpty)
        check("sync: migrated clip's updatedAt falls back to createdAt",
              legacy.clips.first?.effectiveUpdatedAt == 42)

        // Tombstone retention: 31 days old is purged, 1 day kept.
        let purgeNow = 1_700_000_000.0
        let staleStone = textItem("stale", "x").tombstoned(at: purgeNow - 31 * 24 * 60 * 60)
        let freshStone = textItem("fresh", "y").tombstoned(at: purgeNow - 24 * 60 * 60)
        checkEqual("sync: purge drops tombstones past 30 days",
                   ClipStore.purgedTombstones([staleStone, freshStone], now: purgeNow).map { $0.id },
                   ["fresh"])
        check("sync: tombstoned() stamps the deletion time and keeps the id",
              staleStone.effectiveUpdatedAt == purgeNow - 31 * 24 * 60 * 60 && staleStone.id == "stale")

        // Auth core (v2.18.0) — SHA-256, PKCE, the authorize
        // URL, JWT claims, session expiry, base64url. The
        // vectors are the published ones (FIPS 180-4 example,
        // RFC 7636 Appendix B), so a broken digest or encoder
        // fails here instead of at a real sign-in.
        checkEqual("auth: sha256 of abc matches the FIPS vector",
                   sha256Hex(Data("abc".utf8)),
                   "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        checkEqual("auth: RFC 7636 appendix B challenge",
                   pkceChallenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
                   "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let googleURL = AuthConfig.authorizeURL(provider: .google, state: "state-123", challenge: "chal-456")
        check("auth: google authorize URL is built", googleURL != nil)
        if let googleURL {
            let query = URLComponents(url: googleURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func param(_ name: String) -> String? { query.first { $0.name == name }?.value }
            checkEqual("auth: authorize URL carries the Google IdP", param("identity_provider"), "Google")
            checkEqual("auth: authorize URL uses S256", param("code_challenge_method"), "S256")
            checkEqual("auth: authorize URL carries the redirect URI", param("redirect_uri"), "io.starterdev.clipkeep://auth")
            checkEqual("auth: authorize URL carries the state", param("state"), "state-123")
            check("auth: authorize URL has no login hint by default", param("login_hint") == nil)
        }
        // login_hint (v2.18.1): an address typed into the
        // app's email field pre-fills the hosted UI. The hint
        // is strictly percent-encoded in the raw URL — a raw
        // "+" would read as a space to form-style parsers —
        // and an absent or empty hint adds no parameter.
        let hintURL = AuthConfig.authorizeURL(provider: .email, state: "state-123", challenge: "chal-456",
                                              loginHint: "femi+test@example.com")
        check("auth: hinted authorize URL is built", hintURL != nil)
        if let hintURL {
            let hintQuery = URLComponents(url: hintURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
            checkEqual("auth: authorize URL carries the login hint",
                       hintQuery.first { $0.name == "login_hint" }?.value, "femi+test@example.com")
            check("auth: login hint is percent-encoded in the raw URL",
                  hintURL.absoluteString.contains("login_hint=femi%2Btest%40example.com"))
        }
        let emptyHintURL = AuthConfig.authorizeURL(provider: .email, state: "state-123", challenge: "chal-456",
                                                   loginHint: "")
        check("auth: empty login hint adds no parameter",
              !(emptyHintURL?.absoluteString.contains("login_hint") ?? true))
        // A hand-built unsigned JWT: header.payload.signature
        // with base64url segments throughout.
        func b64url(_ s: String) -> String { base64URLEncode(Data(s.utf8)) }
        let token = b64url("{\"alg\":\"none\",\"typ\":\"JWT\"}")
            + "." + b64url("{\"sub\":\"user-1\",\"email\":\"femi@example.com\",\"name\":\"Femi Test\"}")
            + "." + b64url("sig")
        let identity = identityFromIDToken(token)
        check("auth: JWT payload decodes to an identity", identity != nil)
        checkEqual("auth: JWT sub extracted", identity?.subject, "user-1")
        checkEqual("auth: JWT email extracted", identity?.email, "femi@example.com")
        checkEqual("auth: JWT name extracted", identity?.name, "Femi Test")

        let session = AuthSession(idToken: token, accessToken: "a", refreshToken: "r",
                                  expiresAt: 2_000, identity: identity!)
        check("auth: session valid before expiry", !session.isExpired(at: 1_999))
        check("auth: session expired at expiry", session.isExpired(at: 2_000))
        check("auth: session needs refresh inside the skew window", session.needsRefresh(at: 1_800))
        check("auth: session fresh outside the skew window", !session.needsRefresh(at: 1_000))

        // Native email code flow (v2.19.3) — the IDP API
        // request bodies and the error copy. The wire shape
        // was verified live against the pool: a wrong key
        // or challenge name fails at a real sign-in, not in
        // CI, unless it's pinned here.
        let initiate = initiateAuthBody(clientID: AuthConfig.clientID, email: "femi@example.com")
        checkEqual("otp: initiate flow is USER_AUTH",
                   initiate["AuthFlow"] as? String, "USER_AUTH")
        checkEqual("otp: initiate body carries the client id",
                   initiate["ClientId"] as? String, AuthConfig.clientID)
        checkEqual("otp: initiate body carries the username",
                   (initiate["AuthParameters"] as? [String: String])?["USERNAME"], "femi@example.com")
        checkEqual("otp: initiate asks for an email code",
                   (initiate["AuthParameters"] as? [String: String])?["PREFERRED_CHALLENGE"], "EMAIL_OTP")
        let respond = respondToAuthChallengeBody(clientID: AuthConfig.clientID,
                                                 email: "femi@example.com",
                                                 code: "123456", session: "session-123")
        checkEqual("otp: respond names the email challenge",
                   respond["ChallengeName"] as? String, "EMAIL_OTP")
        checkEqual("otp: respond body carries the client id",
                   respond["ClientId"] as? String, AuthConfig.clientID)
        checkEqual("otp: respond body carries the session",
                   respond["Session"] as? String, "session-123")
        checkEqual("otp: respond body carries the username",
                   (respond["ChallengeResponses"] as? [String: String])?["USERNAME"], "femi@example.com")
        checkEqual("otp: respond body carries the code",
                   (respond["ChallengeResponses"] as? [String: String])?["EMAIL_OTP_CODE"], "123456")
        checkEqual("otp: wrong code message",
                   otpErrorMessage(cognitoType: "CodeMismatchException", message: "nope"),
                   "That code didn't match. Check it and try again.")
        checkEqual("otp: expired code message",
                   otpErrorMessage(cognitoType: "ExpiredCodeException", message: nil),
                   "That code has expired. Send a new one and try again.")
        checkEqual("otp: not-authorized message",
                   otpErrorMessage(cognitoType: "NotAuthorizedException", message: nil),
                   "This sign-in can't be completed that way.")
        checkEqual("otp: limit message",
                   otpErrorMessage(cognitoType: "LimitExceededException", message: nil),
                   "Too many attempts. Wait a few minutes and try again.")
        checkEqual("otp: too-many-requests message",
                   otpErrorMessage(cognitoType: "TooManyRequestsException", message: nil),
                   "Too many attempts. Wait a few minutes and try again.")
        checkEqual("otp: unknown error falls back",
                   otpErrorMessage(cognitoType: "SomethingElseException", message: "boom"),
                   "Something went wrong talking to ClipKeep Cloud. Check your connection and try again.")
        checkEqual("otp: missing error falls back",
                   otpErrorMessage(cognitoType: nil, message: nil),
                   "Something went wrong talking to ClipKeep Cloud. Check your connection and try again.")
        checkEqual("otp: clipboard code, plain",
                   otpCodeFromClipboard("123456"), "123456")
        checkEqual("otp: clipboard code, padded",
                   otpCodeFromClipboard(" 123456\n"), "123456")
        checkEqual("otp: clipboard code, spaced groups",
                   otpCodeFromClipboard("123 456"), "123456")
        checkEqual("otp: clipboard code, hyphenated",
                   otpCodeFromClipboard("123-456"), "123456")
        checkEqual("otp: clipboard code, five digits is not a code",
                   otpCodeFromClipboard("12345"), nil)
        checkEqual("otp: clipboard code, seven digits is not a code",
                   otpCodeFromClipboard("1234567"), nil)
        checkEqual("otp: clipboard code, sentence is not a code",
                   otpCodeFromClipboard("Your code is 123456"), nil)
        checkEqual("otp: clipboard code, letters are not a code",
                   otpCodeFromClipboard("abcdef"), nil)
        checkEqual("otp: clipboard code, empty is not a code",
                   otpCodeFromClipboard(""), nil)
        checkEqual("otp: clipboard code, nil is not a code",
                   otpCodeFromClipboard(nil), nil)

        // Sync engine — the wire mapping both directions,
        // the LWW acceptance rule, watermark advancement and
        // outbox batching. The wire shape was verified live
        // against the deployed API (Nov 25–27, 2026); these
        // pin the client half of that contract.
        func localClip(id: String = "s1", kind: String = "text", text: String? = "hello") -> ClipItem {
            ClipItem(id: id, kind: kind, text: text, imageFile: nil, createdAt: 400,
                     pinned: false, filePath: nil, sourceApp: nil, sourceBundleID: nil,
                     ocrText: nil, board: nil, contentHash: nil)
        }
        func wireRecord(id: String = "w1", kind: String = "text", text: String? = "hello",
                        linkTitle: String? = nil, updatedAt: Double = 500,
                        device: String = "dev-b") -> SyncClipRecord {
            SyncClipRecord(schema: 1, id: id, kind: kind, text: text, linkTitle: linkTitle,
                           image: nil, ocrText: nil, file: nil, sourceApp: nil, sourceId: nil,
                           createdAt: 400, updatedAt: updatedAt, pinned: false, board: nil,
                           origin: SyncOrigin(deviceId: device, platform: "mac"),
                           deleted: false, rev: 7, serverUpdatedAt: 600)
        }

        // Mapping out: local clip → wire record.
        var outClip = localClip()
        outClip.pinned = true
        outClip.board = "B"
        outClip.sourceApp = "Safari"
        outClip.sourceBundleID = "com.apple.Safari"
        let outRecord = syncRecord(from: outClip, image: nil, fileSize: nil,
                                   deviceID: "this-mac", deleted: false)
        checkEqual("sync out: plain text stays text", outRecord.kind, "text")
        check("sync out: core fields carried",
              outRecord.text == "hello" && outRecord.createdAt == 400
                  && outRecord.pinned && outRecord.board == "B")
        check("sync out: source app + bundle id carried",
              outRecord.sourceApp == "Safari" && outRecord.sourceId == "com.apple.Safari")
        checkEqual("sync out: unstamped updatedAt falls back to createdAt", outRecord.updatedAt, 400)
        check("sync out: origin falls back to this device",
              outRecord.origin.deviceId == "this-mac" && outRecord.origin.platform == "mac")
        var stampedClip = localClip(id: "s2")
        stampedClip.originDevice = "other-mac"
        checkEqual("sync out: a stamped origin wins over the fallback",
                   syncRecord(from: stampedClip, image: nil, fileSize: nil,
                              deviceID: "this-mac", deleted: false).origin.deviceId,
                   "other-mac")
        check("sync out: outgoing records never carry a rev", outRecord.rev == nil)
        let linkRecord = syncRecord(from: localClip(kind: "text", text: "https://example.com/page"),
                                    image: nil, fileSize: nil, deviceID: "this-mac", deleted: false)
        checkEqual("sync out: a URL text clip becomes kind link", linkRecord.kind, "link")
        checkEqual("sync out: the link URL rides in text", linkRecord.text, "https://example.com/page")
        let colourRecord = syncRecord(from: localClip(kind: "color", text: "#FF8000"),
                                      image: nil, fileSize: nil, deviceID: "this-mac", deleted: false)
        check("sync out: colour clips carry their hex in text",
              colourRecord.kind == "color" && colourRecord.text == "#FF8000")
        var fileClip = localClip(kind: "file", text: nil)
        fileClip.filePath = "/tmp/report.pdf"
        let fileRecord = syncRecord(from: fileClip, image: nil, fileSize: 1234,
                                    deviceID: "this-mac", deleted: false)
        check("sync out: file clips sync metadata only",
              fileRecord.file?.name == "report.pdf" && fileRecord.file?.size == 1234
                  && fileRecord.file?.bytesSynced == false)
        let imageRef = SyncImageRef(file: "users/u/images/ab/aabb.png", sha256: "aabb", width: 10, height: 20)
        let imageRecord = syncRecord(from: localClip(kind: "image", text: nil), image: imageRef,
                                     fileSize: nil, deviceID: "this-mac", deleted: false)
        check("sync out: image clips carry the cloud ref",
              imageRecord.image?.file == "users/u/images/ab/aabb.png" && imageRecord.image?.sha256 == "aabb")
        check("sync out: a tombstone record is marked deleted",
              syncRecord(from: localClip(), image: nil, fileSize: nil,
                         deviceID: "this-mac", deleted: true).deleted)

        // The encoded push body: no rev key on the wire.
        let pushData = try! JSONEncoder().encode(SyncPushRequest(clips: [outRecord]))
        let pushObj = (try! JSONSerialization.jsonObject(with: pushData)) as? [String: Any]
        let pushedClip = (pushObj?["clips"] as? [[String: Any]])?.first
        check("sync wire: encoded clips omit rev", pushedClip?["rev"] == nil)
        checkEqual("sync wire: encoded clip kind", pushedClip?["kind"] as? String, "text")

        // Mapping in: wire record → local clip.
        let pulledLink = clipItem(from: wireRecord(kind: "link", text: "https://example.com/page",
                                                   linkTitle: "Example"))
        checkEqual("sync in: a link record lands as a text clip", pulledLink.kind, "text")
        check("sync in: a pulled link re-derives as a link",
              clipIsLink(kind: pulledLink.kind, text: pulledLink.text))
        checkEqual("sync in: the link title lands", pulledLink.linkTitle, "Example")
        var pulledImageRecord = wireRecord(kind: "image", text: nil)
        pulledImageRecord.image = imageRef
        let pulledImage = clipItem(from: pulledImageRecord)
        check("sync in: a pulled image lands metadata-first",
              pulledImage.imageFile == nil && pulledImage.remoteImageSHA256 == "aabb"
                  && pulledImage.remoteImageKey == "users/u/images/ab/aabb.png")
        var pulledFileRecord = wireRecord(kind: "file", text: nil)
        pulledFileRecord.file = SyncFileRef(name: "report.pdf", size: 10, bytesSynced: false)
        let pulledFile = clipItem(from: pulledFileRecord)
        check("sync in: a pulled file keeps its name, not a path",
              pulledFile.filePath == nil && pulledFile.remoteFileName == "report.pdf"
                  && pulledFile.preview == "report.pdf")
        let pulledStamp = clipItem(from: wireRecord())
        check("sync in: updatedAt + origin land from the wire",
              pulledStamp.updatedAt == 500 && pulledStamp.originDevice == "dev-b")

        // Round trip: a pinned, boarded text clip survives.
        let roundTripped = clipItem(from: outRecord)
        check("sync: round trip preserves the clip",
              roundTripped.id == outClip.id && roundTripped.text == "hello"
                  && roundTripped.pinned && roundTripped.board == "B"
                  && roundTripped.createdAt == 400)
        let colourBack = clipItem(from: colourRecord)
        check("sync: colour round trip preserves kind + hex",
              colourBack.kind == "color" && colourBack.text == "#FF8000")

        // clipIsLink — the shared link test.
        check("link: a bare URL is a link", clipIsLink(kind: "text", text: "https://example.com/x"))
        check("link: a sentence containing a URL is not",
              !clipIsLink(kind: "text", text: "see https://example.com/x today"))
        check("link: plain text is not", !clipIsLink(kind: "text", text: "just words"))

        // Acceptance (LWW + device-id tiebreak).
        check("lww: a newer record is accepted",
              syncAccepts(incomingUpdatedAt: 600, incomingDevice: "dev-a",
                          localUpdatedAt: 500, localDevice: "dev-b"))
        check("lww: an older record is rejected",
              !syncAccepts(incomingUpdatedAt: 400, incomingDevice: "dev-a",
                           localUpdatedAt: 500, localDevice: "dev-b"))
        check("lww: on a tie the greater device id wins",
              syncAccepts(incomingUpdatedAt: 500, incomingDevice: "dev-c",
                          localUpdatedAt: 500, localDevice: "dev-b"))
        check("lww: on a tie the lesser device id loses",
              !syncAccepts(incomingUpdatedAt: 500, incomingDevice: "dev-a",
                           localUpdatedAt: 500, localDevice: "dev-b"))
        check("lww: the same device at the same instant is a no-op",
              !syncAccepts(incomingUpdatedAt: 500, incomingDevice: "dev-b",
                           localUpdatedAt: 500, localDevice: "dev-b"))

        // Watermark: only a fully-applied page advances it.
        checkEqual("watermark: a full page advances to its last rev",
                   syncAdvancedWatermark(current: 5, pageLastRev: 9, fullyApplied: true), 9)
        checkEqual("watermark: a partial page does not advance",
                   syncAdvancedWatermark(current: 5, pageLastRev: 9, fullyApplied: false), 5)
        checkEqual("watermark: never regresses",
                   syncAdvancedWatermark(current: 9, pageLastRev: 5, fullyApplied: true), 9)

        // Batching at the API's 100-clip cap.
        let ids250 = (0..<250).map { "id-\($0)" }
        let batches = syncBatches(ids250)
        checkEqual("batch: 250 ids make 3 batches", batches.count, 3)
        checkEqual("batch: sizes are 100, 100, 50", batches.map { $0.count }, [100, 100, 50])
        check("batch: order is preserved end to end",
              batches.first?.first == "id-0" && batches.last?.last == "id-249")
        check("batch: empty input makes no batches", syncBatches([String]()).isEmpty)
        checkEqual("batch: exactly 100 makes one batch", syncBatches(Array(0..<100)).count, 1)

        // Per-account state: the persisted record round-trips.
        var acct = SyncAccountState(subject: "user-1")
        acct.watermark = 42
        acct.outbox = ["a", "b"]
        acct.ackedTombstones = ["gone": 123.0]
        acct.firstSyncDone = true
        acct.lastSyncAt = 999
        let acctData = try! JSONEncoder().encode(acct)
        let acctBack = try! JSONDecoder().decode(SyncAccountState.self, from: acctData)
        check("sync state: subject, watermark + outbox survive",
              acctBack.subject == "user-1" && acctBack.watermark == 42 && acctBack.outbox == ["a", "b"])
        check("sync state: acked tombstones + flags survive",
              acctBack.ackedTombstones == ["gone": 123.0] && acctBack.firstSyncDone
                  && acctBack.lastSyncAt == 999)

        // Enqueue filing decision (perf audit F6): the
        // outbox is filed only once an account record
        // exists on this Mac. Before that, the first
        // sync seeds the whole history, so filing would
        // be pure cost — and undrainable for a user who
        // never signs in. Once a record exists, every
        // mutation counts, including ones made while
        // signed out after having synced.
        check("enqueue: no account record, no filing",
              !syncShouldEnqueue(for: SyncAccountState(subject: "")))
        check("enqueue: a synced account's mutations are filed",
              syncShouldEnqueue(for: acct))
        let firstSyncAcct = SyncAccountState(subject: "user-2")
        check("enqueue: mid-first-sync mutations are filed",
              syncShouldEnqueue(for: firstSyncAcct))
        var drainedAcct = SyncAccountState(subject: "user-1")
        drainedAcct.firstSyncDone = true
        check("enqueue: a drained outbox still files new mutations",
              syncShouldEnqueue(for: drainedAcct))

        // Account deletion failure copy: every failure
        // path leaves the account intact, and each message
        // says so — a failed delete never reads partial.
        checkEqual("delete: no answer reads as not deleted, offline",
                   deleteAccountErrorMessage(status: 0),
                   "Couldn't reach ClipKeep Cloud, so your account has not been deleted. Check your connection and try again.")
        checkEqual("delete: expired sign-in reads as not deleted",
                   deleteAccountErrorMessage(status: 401),
                   "Your sign-in expired before the deletion went through, so your account has not been deleted. Sign in again and try once more.")
        checkEqual("delete: server error carries its status",
                   deleteAccountErrorMessage(status: 500),
                   "ClipKeep Cloud couldn't complete the deletion (error 500), so your account has not been deleted. Try again in a little while.")
        check("delete: any other status takes the server-error branch",
              deleteAccountErrorMessage(status: 404).contains("(error 404)"))

        // Feed refresh gate (perf audit F1) — the decision
        // table behind refreshList's visibility gate: a
        // visible panel rebuilds on every call (the old
        // behaviour); a hidden panel never rebuilds; the
        // panel-show path rebuilds only when the feed went
        // dirty while hidden, so a clean reopen is instant.
        check("gate: visible panel rebuilds, clean feed",
              feedShouldRebuild(panelVisible: true, panelShowing: false, dirty: false))
        check("gate: visible panel rebuilds, dirty feed",
              feedShouldRebuild(panelVisible: true, panelShowing: false, dirty: true))
        check("gate: visible panel rebuilds on the show path too",
              feedShouldRebuild(panelVisible: true, panelShowing: true, dirty: true))
        check("gate: hidden panel skips, clean feed",
              !feedShouldRebuild(panelVisible: false, panelShowing: false, dirty: false))
        check("gate: hidden panel skips even when dirty",
              !feedShouldRebuild(panelVisible: false, panelShowing: false, dirty: true))
        check("gate: show path rebuilds a dirty feed",
              feedShouldRebuild(panelVisible: false, panelShowing: true, dirty: true))
        check("gate: show path skips a clean feed",
              !feedShouldRebuild(panelVisible: false, panelShowing: true, dirty: false))

        // Image capture format (perf audit F2) — the
        // representation decision behind the image pipeline:
        // already-encoded bytes are captured as offered (PNG
        // first, then JPEG), TIFF is only the transcode
        // fallback, and nil means the pasteboard carries no
        // image at all.
        checkEqual("image format: PNG beats JPEG and TIFF",
                   imageCaptureFormat(hasPNG: true, hasJPEG: true, hasTIFF: true), "png")
        checkEqual("image format: PNG alone",
                   imageCaptureFormat(hasPNG: true, hasJPEG: false, hasTIFF: false), "png")
        checkEqual("image format: JPEG beats TIFF",
                   imageCaptureFormat(hasPNG: false, hasJPEG: true, hasTIFF: true), "jpg")
        checkEqual("image format: JPEG alone",
                   imageCaptureFormat(hasPNG: false, hasJPEG: true, hasTIFF: false), "jpg")
        checkEqual("image format: TIFF alone means transcode",
                   imageCaptureFormat(hasPNG: false, hasJPEG: false, hasTIFF: true), "tiff")
        checkEqual("image format: no representation at all",
                   imageCaptureFormat(hasPNG: false, hasJPEG: false, hasTIFF: false), nil)

        // HTML cap (perf audit F8) — the truncation behind
        // link meta extraction: bodies at or under the cap
        // pass through untouched; over it, the cut lands on a
        // UTF-8 boundary, so the page still decodes as UTF-8
        // instead of dropping to the Latin-1 fallback (which
        // would garble every non-ASCII title on the page).
        let smallHTML = Data("<html><head><title>x</title>".utf8)
        checkEqual("html cap: under the limit passes through",
                   cappedHTMLData(smallHTML, limit: 262_144), smallHTML)
        checkEqual("html cap: exactly at the limit passes through",
                   cappedHTMLData(smallHTML, limit: smallHTML.count), smallHTML)
        let asciiPage = Data(String(repeating: "a", count: 100).utf8)
        checkEqual("html cap: ASCII truncates to the limit",
                   cappedHTMLData(asciiPage, limit: 10).count, 10)
        // é = 0xC3 0xA9: a cut between the two bytes must
        // drop the partial character, and a cut after both
        // must keep it whole.
        var twoByteTail = Data("ab".utf8)
        twoByteTail.append(contentsOf: [0xC3, 0xA9])
        checkEqual("html cap: split 2-byte sequence drops the partial char",
                   cappedHTMLData(twoByteTail, limit: 3), Data("ab".utf8))
        var twoByteKept = twoByteTail
        twoByteKept.append(contentsOf: [0x7A, 0x7A]) // "zz" past the cut
        checkEqual("html cap: complete 2-byte sequence at the cut is kept",
                   cappedHTMLData(twoByteKept, limit: 4), twoByteTail)
        // € = 0xE2 0x82 0xAC: a cut after the second byte
        // drops the whole partial character.
        var threeByteTail = Data("x".utf8)
        threeByteTail.append(contentsOf: [0xE2, 0x82, 0xAC])
        checkEqual("html cap: split 3-byte sequence drops the partial char",
                   cappedHTMLData(threeByteTail, limit: 3), Data("x".utf8))
        check("html cap: truncated UTF-8 still decodes as UTF-8",
              String(data: cappedHTMLData(threeByteTail, limit: 3), encoding: .utf8) != nil)
        // The default limit is the audit's 256 KB.
        let bigPage = Data(String(repeating: "a", count: 300_000).utf8)
        checkEqual("html cap: default limit is 256 KB",
                   cappedHTMLData(bigPage).count, 262_144)

        // Search haystack (perf audit F3) — the four matched
        // fields (text, ocrText, sourceApp, filePath), in
        // order, each lowercased once, nil read as "". Kept
        // per-field, never joined: the match test is per
        // field, and a joined string could match a query
        // across a field boundary.
        checkEqual("haystack: fields lowercased in order",
                   makeSearchHaystack(text: "Hello World", ocrText: "OCR Text",
                                      sourceApp: "Safari", filePath: "/Tmp/File.PNG"),
                   ["hello world", "ocr text", "safari", "/tmp/file.png"])
        checkEqual("haystack: nil fields read as empty",
                   makeSearchHaystack(text: nil, ocrText: nil, sourceApp: nil, filePath: nil),
                   ["", "", "", ""])
        checkEqual("haystack: a partial item keeps its slots",
                   makeSearchHaystack(text: "Only Text", ocrText: nil, sourceApp: nil, filePath: nil),
                   ["only text", "", "", ""])

        // The match predicate over the cached form.
        let hs = makeSearchHaystack(text: "Hello World", ocrText: "Inner Text",
                                    sourceApp: "Safari", filePath: "/tmp/pic.png")
        check("search: matches the text field", searchHaystackMatches(hs, query: "hello"))
        check("search: matches the OCR field", searchHaystackMatches(hs, query: "inner"))
        check("search: matches the source app", searchHaystackMatches(hs, query: "safa"))
        check("search: matches the file path", searchHaystackMatches(hs, query: "pic.png"))
        check("search: no field, no match", !searchHaystackMatches(hs, query: "finder"))
        // "worldinner" spans the text/OCR boundary — the
        // per-field test must NOT find it.
        check("search: never matches across fields", !searchHaystackMatches(hs, query: "worldinner"))

        // Equivalence: the cached predicate answers exactly
        // what the original per-field expression answered,
        // query by query, on one mixed clip.
        var probe = ClipItem(id: "hs-probe", kind: "text", text: "Hello World", imageFile: nil,
                             createdAt: 1, pinned: false, filePath: "/Tmp/Pic.PNG",
                             sourceApp: "Safari", sourceBundleID: nil,
                             ocrText: "Inner Text", board: nil, contentHash: nil)
        probe.refreshSearchHaystack()
        for q in ["hello", "inner", "safa", "pic.png", "worldinner", "absent"] {
            let fields: [String?] = [probe.text, probe.ocrText, probe.sourceApp, probe.filePath]
            let original = fields.contains { ($0 ?? "").lowercased().contains(q) }
            check("search: cached == original for query '\(q)'",
                  searchHaystackMatches(probe.searchHaystack ?? [], query: q) == original)
        }

        // On the clip: a fresh clip has no cache; refresh
        // builds it; an OCR landing becomes searchable; an
        // edit drops the old text and picks up the new.
        var cacheItem = ClipItem(id: "hs1", kind: "text", text: "Mixed CASE", imageFile: nil,
                                 createdAt: 1, pinned: false, filePath: nil,
                                 sourceApp: "Notes", sourceBundleID: nil,
                                 ocrText: nil, board: nil, contentHash: nil)
        check("haystack: a fresh clip has none cached", cacheItem.searchHaystack == nil)
        cacheItem.refreshSearchHaystack()
        checkEqual("haystack: refresh builds from the item's fields",
                   cacheItem.searchHaystack, ["mixed case", "", "notes", ""])
        cacheItem.ocrText = "Landed OCR"
        cacheItem.refreshSearchHaystack()
        check("haystack: an OCR landing is searchable after refresh",
              searchHaystackMatches(cacheItem.searchHaystack ?? [], query: "landed"))
        cacheItem.text = "Fresh Words"
        cacheItem.refreshSearchHaystack()
        check("haystack: an edit drops the old text",
              !searchHaystackMatches(cacheItem.searchHaystack ?? [], query: "mixed"))
        check("haystack: an edit picks up the new text",
              searchHaystackMatches(cacheItem.searchHaystack ?? [], query: "fresh"))
        // The cache is derived, never persisted: it is not
        // in the encoded form, a decoded clip starts with
        // none (load/insert rebuild it), and every persisted
        // field survives beside it.
        let cacheJSON = String(data: try! JSONEncoder().encode(cacheItem), encoding: .utf8)!
        check("haystack: not written to the history file", !cacheJSON.contains("searchHaystack"))
        let cacheBack = try! JSONDecoder().decode(ClipItem.self, from: Data(cacheJSON.utf8))
        check("haystack: a decoded clip has none cached", cacheBack.searchHaystack == nil)
        check("haystack: persisted fields survive beside the cache",
              cacheBack.text == "Fresh Words" && cacheBack.sourceApp == "Notes"
                  && cacheBack.ocrText == "Landed OCR")

        // Through the store: an inserted clip carries its
        // haystack, so the first search never derives it.
        store.insert(textItem("hs-store", "Unique Haystack Probe"))
        checkEqual("haystack: insert caches it on the clip",
                   store.items.first { $0.id == "hs-store" }?.searchHaystack,
                   ["unique haystack probe", "", "", ""])

        // Pill counts in one pass (perf audit F3) — a mixed
        // fixture, hand-counted from countForType's branches:
        // the link is a text clip whose whole text is one
        // URL, so it counts as link, not text; a URL inside
        // prose stays text.
        func countClip(_ id: String, _ kind: String, _ text: String?) -> ClipItem {
            ClipItem(id: id, kind: kind, text: text, imageFile: nil, createdAt: 1,
                     pinned: false, filePath: nil, sourceApp: nil, sourceBundleID: nil,
                     ocrText: nil, board: nil, contentHash: nil)
        }
        let countFixture = [
            countClip("c1", "text", "plain words"),
            countClip("c2", "text", "https://example.com/page"),
            countClip("c3", "text", "see https://example.com"),
            countClip("c4", "image", nil),
            countClip("c5", "image", nil),
            countClip("c6", "file", nil),
            countClip("c7", "color", "#FF8000"),
            countClip("c8", "color", "#00FF00"),
        ]
        checkEqual("counts: one pass matches the hand count",
                   pillTypeCounts(for: countFixture),
                   ["all": 8, "text": 2, "link": 1, "image": 2, "file": 1, "color": 2])
        checkEqual("counts: an empty history is all zeroes",
                   pillTypeCounts(for: []),
                   ["all": 0, "text": 0, "link": 0, "image": 0, "file": 0, "color": 0])

        // Popup contents (perf audit F3) — the names lists
        // are the menus' variable content and therefore the
        // rebuild signal: the board list is the saved boards
        // in order, then boards clips are filed under that
        // aren't saved, in first-appearance order; the app
        // list is the distinct source apps, sorted.
        checkEqual("boards popup: saved order, then unsaved in appearance order",
                   boardPopupNames(boards: ["Work", "Home"],
                                   itemBoards: ["Home", "Trips", nil, "Work", "Trips", "Later"]),
                   ["Work", "Home", "Trips", "Later"])
        checkEqual("boards popup: no boards anywhere is empty",
                   boardPopupNames(boards: [], itemBoards: [nil, nil]), [])
        checkEqual("boards popup: unsaved only, duplicates collapse",
                   boardPopupNames(boards: [], itemBoards: ["A", "A", "B"]),
                   ["A", "B"])
        checkEqual("apps popup: distinct source apps, sorted",
                   appPopupNames(sourceApps: ["Safari", nil, "Finder", "Safari", "Notes"]),
                   ["Finder", "Notes", "Safari"])
        checkEqual("apps popup: no sources is empty",
                   appPopupNames(sourceApps: [nil, nil]), [])
        check("boards popup: a renamed board changes the signature",
              boardPopupNames(boards: ["Work"], itemBoards: [])
                  != boardPopupNames(boards: ["Jobs"], itemBoards: []))
        check("apps popup: a first clip from a new app changes the signature",
              appPopupNames(sourceApps: ["Safari"])
                  != appPopupNames(sourceApps: ["Safari", "Mail"]))

        // Bytes whose standard base64 spelling uses +, / and =.
        let tricky = Data([0xfb, 0xff, 0xfe, 0x00, 0x01])
        let encodedB64 = base64URLEncode(tricky)
        check("auth: base64url avoids +, / and =",
              !encodedB64.contains("+") && !encodedB64.contains("/") && !encodedB64.contains("="))
        checkEqual("auth: base64url round-trips", base64URLDecode(encodedB64), tricky)

        // Retention window (v2.19.0) — the keep-for period
        // beside the count cap. Default 0 = forever, so
        // behaviour is unchanged until a user opts in.
        checkEqual("retention: default is keep forever", ClipStore().retentionDays, 0)
        let retNow = 1_700_000_000.0
        func agedClip(_ id: String, ageDays: Double, pinned: Bool = false, board: String? = nil) -> ClipItem {
            ClipItem(id: id, kind: "text", text: id, imageFile: nil,
                     createdAt: retNow - ageDays * 24 * 60 * 60, pinned: pinned,
                     filePath: nil, sourceApp: nil, sourceBundleID: nil,
                     ocrText: nil, board: board, contentHash: nil)
        }
        check("retention: a 31-day-old clip is past a 30-day window",
              ClipStore.isPastRetention(agedClip("r-old", ageDays: 31), retentionDays: 30, now: retNow))
        check("retention: a 1-day-old clip is inside a 30-day window",
              !ClipStore.isPastRetention(agedClip("r-new", ageDays: 1), retentionDays: 30, now: retNow))
        check("retention: forever (0) never expires a clip",
              !ClipStore.isPastRetention(agedClip("r-old", ageDays: 31), retentionDays: 0, now: retNow))
        check("retention: pinned clips are exempt",
              !ClipStore.isPastRetention(agedClip("r-pin", ageDays: 31, pinned: true), retentionDays: 30, now: retNow))
        check("retention: boarded clips are exempt",
              !ClipStore.isPastRetention(agedClip("r-board", ageDays: 31, board: "B"), retentionDays: 30, now: retNow))

        // End to end through the store: opting into 30 days
        // prunes a 40-day-old unpinned clip on insert (with a
        // tombstone, like any trim), keeps a fresh clip, and
        // keeps an equally old pinned one. Runs last against
        // this store — opting in also sweeps its ancient
        // (createdAt = 1) unpinned test clips.
        let realNow = Date().timeIntervalSince1970
        func liveClip(_ id: String, ageDays: Double, pinned: Bool = false) -> ClipItem {
            ClipItem(id: id, kind: "text", text: id, imageFile: nil,
                     createdAt: realNow - ageDays * 24 * 60 * 60, pinned: pinned,
                     filePath: nil, sourceApp: nil, sourceBundleID: nil,
                     ocrText: nil, board: nil, contentHash: nil)
        }
        store.retentionDays = 30
        store.insert(liveClip("aged-old", ageDays: 40))
        check("retention: a 40-day-old clip is pruned at a 30-day setting",
              !store.items.contains { $0.id == "aged-old" })
        check("retention: the pruned clip left a tombstone",
              store.tombstones.contains { $0.id == "aged-old" })
        store.insert(liveClip("aged-new", ageDays: 2))
        check("retention: a 2-day-old clip survives",
              store.items.contains { $0.id == "aged-new" })
        store.insert(liveClip("aged-pin", ageDays: 40, pinned: true))
        check("retention: a 40-day-old pinned clip survives",
              store.items.contains { $0.id == "aged-pin" })

        // Purge (v2.19.0): the one-off sweep behind the
        // Settings button. The stage is set directly on the
        // store because every automatic path (insert, the
        // setter) already trims — the purge exists for clips
        // that cross the line while sitting in the list.
        store.items = [liveClip("purge-old", ageDays: 40),
                       liveClip("purge-new", ageDays: 2),
                       liveClip("purge-pin", ageDays: 40, pinned: true)]
        checkEqual("purge: removes exactly the past-period unpinned clips",
                   store.purgePastRetention(), 1)
        check("purge: the old clip is gone",
              !store.items.contains { $0.id == "purge-old" })
        check("purge: fresh and pinned clips stay",
              store.items.contains { $0.id == "purge-new" } && store.items.contains { $0.id == "purge-pin" })
        check("purge: the purged clip left a tombstone",
              store.tombstones.contains { $0.id == "purge-old" })
        store.retentionDays = 0
        checkEqual("purge: Forever purges nothing", store.purgePastRetention(), 0)
        UserDefaults.standard.removeObject(forKey: "retentionDays")

        // Storage readout (v2.19.0): after a synchronous save
        // the history file exists, so the footprint is > 0.
        store.saveNow()
        check("storage: disk usage counts the history store", store.diskUsageBytes > 0)

        // Thumbnail cache cost + decode bookkeeping (perf
        // audit F5): the NSCache charges each thumbnail its
        // decoded byte size against a fixed budget, and
        // duplicate decode requests for one file coalesce
        // onto a single in-flight decode.
        checkEqual("thumb cost: 552×552 square at 4 bytes/px",
                   thumbnailByteCost(width: 552, height: 552), 1_218_816)
        checkEqual("thumb cost: 552×311 screenshot",
                   thumbnailByteCost(width: 552, height: 311), 686_688)
        checkEqual("thumb cost: zero dimension costs nothing",
                   thumbnailByteCost(width: 0, height: 552), 0)
        checkEqual("thumb cost: negative dimensions clamp to zero",
                   thumbnailByteCost(width: -10, height: 100), 0)
        checkEqual("thumb budget: 48 MB",
                   thumbnailCacheBudgetBytes, 48 * 1024 * 1024)
        check("thumb budget: holds at least 40 worst-case thumbnails",
              thumbnailCacheBudgetBytes / thumbnailByteCost(width: 552, height: 552) >= 40)
        var loads = ThumbnailLoadBookkeeping()
        check("thumb loads: first begin starts the decode", loads.begin("a.png"))
        check("thumb loads: a duplicate begin coalesces", !loads.begin("a.png"))
        check("thumb loads: the file reads as in flight", loads.isInFlight("a.png"))
        check("thumb loads: another file is independent", loads.begin("b.png"))
        loads.finish("a.png")
        check("thumb loads: finish clears the flight", !loads.isInFlight("a.png"))
        check("thumb loads: a finished file can decode again", loads.begin("a.png"))

        // Pull-page merge index (perf audit F9): one id
        // index per pull page replaces a linear scan per
        // record. Positions stay exact across in-place
        // replacements and noted appends; a removal marks
        // the index stale and the next lookup rebuilds it
        // from the live array — so a tombstone later in a
        // page still finds a clip appended earlier in it.
        var f9Index = PullPageIndex()
        let f9Items = [localClip(id: "m-a"), localClip(id: "m-b"), localClip(id: "m-c")]
        checkEqual("merge index: finds the first clip",
                   f9Index.index(of: "m-a", in: f9Items), 0)
        checkEqual("merge index: finds the middle clip",
                   f9Index.index(of: "m-b", in: f9Items), 1)
        check("merge index: an unknown id misses",
              f9Index.index(of: "m-x", in: f9Items) == nil)
        var f9Grown = f9Items
        f9Grown.append(localClip(id: "m-d"))
        f9Index.noteAppended(id: "m-d", at: f9Grown.count - 1)
        checkEqual("merge index: an appended clip is findable",
                   f9Index.index(of: "m-d", in: f9Grown), 3)
        checkEqual("merge index: earlier positions survive an append",
                   f9Index.index(of: "m-a", in: f9Grown), 0)
        var f9Shrunk = f9Grown
        f9Shrunk.remove(at: 0)
        f9Index.noteRemoval()
        checkEqual("merge index: positions rebuild after a removal",
                   f9Index.index(of: "m-b", in: f9Shrunk), 0)
        check("merge index: the removed clip misses after the rebuild",
              f9Index.index(of: "m-a", in: f9Shrunk) == nil)
        checkEqual("merge index: the appended clip keeps its shifted position",
                   f9Index.index(of: "m-d", in: f9Shrunk), 2)
        var f9SamePage = [localClip(id: "m-a")]
        var f9SamePageIndex = PullPageIndex()
        check("merge index: a brand-new id misses before its append",
              f9SamePageIndex.index(of: "m-new", in: f9SamePage) == nil)
        f9SamePage.append(localClip(id: "m-new"))
        f9SamePageIndex.noteAppended(id: "m-new", at: f9SamePage.count - 1)
        checkEqual("merge index: a tombstone later in the page finds the clip appended earlier in it",
                   f9SamePageIndex.index(of: "m-new", in: f9SamePage), 1)
        let f9Dupes = [localClip(id: "m-a"), localClip(id: "m-a"), localClip(id: "m-b")]
        var f9DupeIndex = PullPageIndex()
        checkEqual("merge index: duplicate ids resolve to the first, like firstIndex",
                   f9DupeIndex.index(of: "m-a", in: f9Dupes), 0)
        var f9StaleItems = [localClip(id: "m-a"), localClip(id: "m-b")]
        var f9StaleIndex = PullPageIndex()
        _ = f9StaleIndex.index(of: "m-a", in: f9StaleItems)
        f9StaleItems.remove(at: 0)
        f9StaleIndex.noteRemoval()
        f9StaleItems.append(localClip(id: "m-c"))
        f9StaleIndex.noteAppended(id: "m-c", at: f9StaleItems.count - 1)
        checkEqual("merge index: an append made while stale is found by the rebuild",
                   f9StaleIndex.index(of: "m-c", in: f9StaleItems), 1)
        checkEqual("merge index: the survivor's shifted position is right after the rebuild",
                   f9StaleIndex.index(of: "m-b", in: f9StaleItems), 0)

        // Outbox drain (perf audit F9): a push batch drains
        // every id the server answered for — applied or
        // conflict-adopted alike — in one pass; unanswered
        // ids stay filed for the next trigger, in order.
        checkEqual("drain: answered ids leave, the rest keep their order",
                   syncOutboxAfterResults(["a", "b", "c", "d"], answeredIDs: ["b", "d"]),
                   ["a", "c"])
        checkEqual("drain: no answers is the identity",
                   syncOutboxAfterResults(["a", "b"], answeredIDs: []), ["a", "b"])
        checkEqual("drain: an answered id that was never filed is a no-op",
                   syncOutboxAfterResults(["a"], answeredIDs: ["zzz"]), ["a"])
        checkEqual("drain: every answer drains the outbox",
                   syncOutboxAfterResults(["a", "b"], answeredIDs: ["a", "b"]), [])
        checkEqual("drain: a duplicated filed id drains completely, like removeAll",
                   syncOutboxAfterResults(["a", "a", "b"], answeredIDs: ["a"]), ["b"])

        // Cycle refresh coalescing (perf audit F9): a cycle
        // rebuilds the feed at most once, at its end, and
        // only when it actually changed something.
        var f9Refresh = SyncCycleRefresh()
        check("cycle refresh: nothing noted, nothing pending", !f9Refresh.takePending())
        f9Refresh.noteChange()
        f9Refresh.noteChange()
        f9Refresh.noteChange()
        check("cycle refresh: many changes in one cycle flush once", f9Refresh.takePending())
        check("cycle refresh: the flush consumes the pending flag", !f9Refresh.takePending())
        f9Refresh.noteChange()
        check("cycle refresh: a later cycle can pend again", f9Refresh.takePending())

        // Theme legibility (Nov 18, 2026) — every theme's
        // footer icon tint, accent and on-accent must stay
        // readable against the surfaces they sit on (WCAG
        // non-text floor, 3:1). Guards the bug class behind
        // the Warm Tint invisible footer icons: a tint that
        // matches its card now fails CI instead of shipping.
        for theme in panelThemes {
            check("theme \(theme.name): icon tint vs card >= 3:1",
                  contrastRatio(theme.iconTint, over: theme.cardBG) >= 3.0)
            check("theme \(theme.name): accent vs card >= 3:1",
                  contrastRatio(theme.accent, over: theme.cardBG) >= 3.0)
            check("theme \(theme.name): on-accent vs accent >= 3:1",
                  contrastRatio(theme.onAccent, over: theme.accent) >= 3.0)
        }

        print("—")
        if failedChecks == 0 {
            print("ALL \(totalChecks) CHECKS PASSED")
        } else {
            print("\(failedChecks) of \(totalChecks) CHECKS FAILED")
        }
        exit(failedChecks == 0 ? 0 : 1)
    }
}
