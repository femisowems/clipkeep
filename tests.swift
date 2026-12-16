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
import CryptoKit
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
        checkEqual("colour: bare RRGGBB round-trips",
                   colorFromLiteral("D0E562").map { hexString(from: $0) }, "#D0E562")
        check("colour: bare digits stay text (sign-in code guard)", colorFromLiteral("123456") == nil)
        check("colour: bare hex-shaped word stays text", colorFromLiteral("decade") == nil)
        check("colour: bare letters-only stays text", colorFromLiteral("FFFFFF") == nil)
        // The new CSS forms are graded against the same colour the
        // converter showed for D0E562, within a couple of points
        // per channel (its LAB/LCH/HWB readouts are rounded).
        func nearD0E562(_ c: NSColor?) -> Bool {
            guard let c else { return false }
            return abs(c.redComponent * 255 - 208) <= 2
                && abs(c.greenComponent * 255 - 229) <= 2
                && abs(c.blueComponent * 255 - 98) <= 2
        }
        check("colour: hwb() parses", nearD0E562(colorFromLiteral("hwb(70 38% 10%)")))
        check("colour: hwb() comma form parses", nearD0E562(colorFromLiteral("hwb(70, 38%, 10%)")))
        check("colour: lab() parses", nearD0E562(colorFromLiteral("lab(87% -25 60)")))
        check("colour: lch() parses", nearD0E562(colorFromLiteral("lch(87% 65 112)")))
        check("colour: translucent lab rejected", colorFromLiteral("lab(87% -25 60 / 0.5)") == nil)
        check("colour: translucent hwb rejected", colorFromLiteral("hwb(70 38% 10% / 50%)") == nil)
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

        // Panel origin Y (v2.20.2) — the fixed frame's
        // bottom edge: the visible frame's bottom, lifted
        // clear of an auto-hidden bottom Dock, with the
        // lift clamped so the panel's top edge can never
        // pass the screen's top edge. Screen 0..900,
        // panel 520 tall, so the clamp ceiling is 380.
        checkEqual("panel y: visible bottom Dock keeps the visible-frame anchor",
                   panelOriginY(screenMinY: 0, screenMaxY: 900, visibleMinY: 64,
                                dockOrientation: "bottom", dockAutohide: false,
                                dockTileSize: 48, panelHeight: 520), 64)
        checkEqual("panel y: auto-hidden bottom Dock lifts by tile + 34",
                   panelOriginY(screenMinY: 0, screenMaxY: 900, visibleMinY: 0,
                                dockOrientation: "bottom", dockAutohide: true,
                                dockTileSize: 48, panelHeight: 520), 82)
        checkEqual("panel y: missing tile size falls back to 48",
                   panelOriginY(screenMinY: 0, screenMaxY: 900, visibleMinY: 0,
                                dockOrientation: "bottom", dockAutohide: true,
                                dockTileSize: 0, panelHeight: 520), 82)
        checkEqual("panel y: a huge tile size is clamped to the screen top",
                   panelOriginY(screenMinY: 0, screenMaxY: 900, visibleMinY: 0,
                                dockOrientation: "bottom", dockAutohide: true,
                                dockTileSize: 10000, panelHeight: 520), 380)
        checkEqual("panel y: side Dock never lifts",
                   panelOriginY(screenMinY: 0, screenMaxY: 900, visibleMinY: 0,
                                dockOrientation: "left", dockAutohide: true,
                                dockTileSize: 48, panelHeight: 520), 0)
        checkEqual("panel y: a screen shorter than the panel anchors at its bottom",
                   panelOriginY(screenMinY: 0, screenMaxY: 400, visibleMinY: 0,
                                dockOrientation: "bottom", dockAutohide: true,
                                dockTileSize: 48, panelHeight: 520), 0)
        checkEqual("panel y: a raised visible frame is respected when it beats the lift",
                   panelOriginY(screenMinY: 0, screenMaxY: 900, visibleMinY: 100,
                                dockOrientation: "bottom", dockAutohide: true,
                                dockTileSize: 48, panelHeight: 520), 100)

        // Feed card diff + render key (perf audit F7
        // round 1) — refreshList reuses the views of
        // cards whose render key is unchanged. The diff
        // is the pure keep/build/remove decision; the key
        // is the staleness guard — everything rowView
        // renders from is in it, so a rendered change
        // rebuilds exactly the affected card.
        func feedState(_ id: String, _ key: String) -> FeedCardState {
            FeedCardState(id: id, key: key)
        }
        let feedABC = [feedState("a", "k1"), feedState("b", "k1"), feedState("c", "k1")]
        checkEqual("feed diff: identical lists keep everything",
                   feedCardDiff(old: feedABC, new: feedABC),
                   FeedCardDiff(keep: ["a", "b", "c"], build: [], remove: []))
        checkEqual("feed diff: an appended clip builds only its own card",
                   feedCardDiff(old: feedABC, new: feedABC + [feedState("d", "k1")]),
                   FeedCardDiff(keep: ["a", "b", "c"], build: ["d"], remove: []))
        checkEqual("feed diff: a prepended clip builds only its own card",
                   feedCardDiff(old: feedABC, new: [feedState("z", "k1")] + feedABC),
                   FeedCardDiff(keep: ["a", "b", "c"], build: ["z"], remove: []))
        checkEqual("feed diff: a deleted middle clip is the only removal",
                   feedCardDiff(old: feedABC, new: [feedState("a", "k1"), feedState("c", "k1")]),
                   FeedCardDiff(keep: ["a", "c"], build: [], remove: ["b"]))
        checkEqual("feed diff: a changed key rebuilds exactly that card",
                   feedCardDiff(old: feedABC,
                                new: [feedState("a", "k1"), feedState("b", "k2"), feedState("c", "k1")]),
                   FeedCardDiff(keep: ["a", "c"], build: ["b"], remove: []))
        checkEqual("feed diff: a pure reorder rebuilds nothing",
                   feedCardDiff(old: feedABC,
                                new: [feedState("c", "k1"), feedState("a", "k1"), feedState("b", "k1")]),
                   FeedCardDiff(keep: ["a", "b", "c"], build: [], remove: []))
        checkEqual("feed diff: full replacement builds the new, removes the old",
                   feedCardDiff(old: feedABC, new: [feedState("x", "k1"), feedState("y", "k1")]),
                   FeedCardDiff(keep: [], build: ["x", "y"], remove: ["a", "b", "c"]))
        checkEqual("feed diff: empty to some builds everything",
                   feedCardDiff(old: [], new: feedABC),
                   FeedCardDiff(keep: [], build: ["a", "b", "c"], remove: []))
        checkEqual("feed diff: some to empty removes everything",
                   feedCardDiff(old: feedABC, new: []),
                   FeedCardDiff(keep: [], build: [], remove: ["a", "b", "c"]))

        // Placement postcondition (v2.20.3) — placeCards
        // trusts its reconciliation only when the arranged
        // ids are exactly the desired ids, in order; any
        // mismatch is what fires the self-heal fallback.
        check("placement verified: identical order verifies",
              feedPlacementVerified(arrangedIDs: ["a", "b", "c"], desiredIDs: ["a", "b", "c"]))
        check("placement verified: two empty lists verify",
              feedPlacementVerified(arrangedIDs: [], desiredIDs: []))
        check("placement verified: a reorder does not verify",
              !feedPlacementVerified(arrangedIDs: ["c", "a", "b"], desiredIDs: ["a", "b", "c"]))
        check("placement verified: a missing card does not verify",
              !feedPlacementVerified(arrangedIDs: ["a", "c"], desiredIDs: ["a", "b", "c"]))
        check("placement verified: an extra card does not verify",
              !feedPlacementVerified(arrangedIDs: ["a", "b", "c", "d"], desiredIDs: ["a", "b", "c"]))
        check("placement verified: an unidentified card does not verify",
              !feedPlacementVerified(arrangedIDs: ["a", "", "c"], desiredIDs: ["a", "b", "c"]))

        // The render key itself: stable for identical
        // inputs, and sensitive to every field rowView
        // renders — each variant below changes exactly
        // one rendered input of the base clip.
        func feedItem() -> ClipItem {
            ClipItem(id: "fk", kind: "text", text: "hello", imageFile: nil,
                     createdAt: 100, pinned: false, filePath: nil,
                     sourceApp: "Safari", sourceBundleID: "com.apple.Safari",
                     ocrText: nil, board: nil, contentHash: nil)
        }
        func renderKey(_ item: ClipItem, badge: Int = 1, revealed: Bool = false,
                       autoExpire: Bool = true, boards: [String] = ["B1"]) -> String {
            cardRenderKey(for: item, badge: badge, revealed: revealed,
                          autoExpireEnabled: autoExpire, boards: boards)
        }
        func keyVariant(_ mutate: (inout ClipItem) -> Void) -> String {
            var i = feedItem()
            mutate(&i)
            return renderKey(i)
        }
        let baseKey = renderKey(feedItem())
        checkEqual("render key: identical inputs give identical keys",
                   renderKey(feedItem()), baseKey)
        check("render key: text change rebuilds",
              keyVariant { $0.text = "changed" } != baseKey)
        check("render key: pin toggle rebuilds",
              keyVariant { $0.pinned = true } != baseKey)
        check("render key: board change rebuilds",
              keyVariant { $0.board = "B1" } != baseKey)
        check("render key: boards list change rebuilds (card menus change)",
              renderKey(feedItem(), boards: ["B1", "B2"]) != baseKey)
        check("render key: source app change rebuilds",
              keyVariant { $0.sourceApp = "Mail" } != baseKey)
        check("render key: source bundle change rebuilds",
              keyVariant { $0.sourceBundleID = "com.apple.Mail" } != baseKey)
        check("render key: kind change rebuilds",
              keyVariant { $0.kind = "file" } != baseKey)
        check("render key: image file change rebuilds",
              keyVariant { $0.imageFile = "x.png" } != baseKey)
        check("render key: OCR text arrival rebuilds",
              keyVariant { $0.ocrText = "found text" } != baseKey)
        check("render key: file path change rebuilds",
              keyVariant { $0.filePath = "/tmp/a.txt" } != baseKey)
        check("render key: remote file name change rebuilds",
              keyVariant { $0.remoteFileName = "a.txt" } != baseKey)
        check("render key: link title arrival rebuilds",
              keyVariant { $0.linkTitle = "A Title" } != baseKey)
        check("render key: link image arrival rebuilds",
              keyVariant { $0.linkImageFile = "p.jpg" } != baseKey)
        check("render key: badge number change rebuilds",
              renderKey(feedItem(), badge: 2) != baseKey)
        check("render key: badge loss rebuilds",
              renderKey(feedItem(), badge: 0) != baseKey)
        var rkSecretItem = feedItem()
        rkSecretItem.isSecret = true
        let secretKey = renderKey(rkSecretItem)
        check("render key: the secret flag rebuilds",
              secretKey != baseKey)
        check("render key: reveal rebuilds a secret card",
              renderKey(rkSecretItem, revealed: true) != secretKey)
        check("render key: auto-expire wording rebuilds a secret card",
              renderKey(rkSecretItem, autoExpire: false) != secretKey)
        check("render key: reveal state leaves ordinary cards alone",
              renderKey(feedItem(), revealed: true) == baseKey)
        check("render key: auto-expire leaves ordinary cards alone",
              renderKey(feedItem(), autoExpire: false) == baseKey)
        check("render key: createdAt is F4's label refresh, not a rebuild trigger",
              keyVariant { $0.createdAt = 200 } == baseKey)
        check("render key: linkChecked is never rendered, not a trigger",
              keyVariant { $0.linkChecked = true } == baseKey)

        // Scenario checks, key + diff together. The
        // capture case: a new clip lands on top, the card
        // it pushes off the ⌘1 badge rebuilds (its badge
        // changed), and a card deep in the list — badge 0
        // before and after — is kept untouched.
        var itemA = feedItem()
        itemA.text = "first"
        var itemB = feedItem()
        itemB.text = "second"
        let captureOld = [FeedCardState(id: "a", key: renderKey(itemA, badge: 1)),
                          FeedCardState(id: "b", key: renderKey(itemB, badge: 0))]
        let captureNew = [FeedCardState(id: "n", key: renderKey(feedItem(), badge: 1)),
                          FeedCardState(id: "a", key: renderKey(itemA, badge: 2)),
                          FeedCardState(id: "b", key: renderKey(itemB, badge: 0))]
        checkEqual("feed diff: a capture builds the new and badge-shifted cards, keeps the tail",
                   feedCardDiff(old: captureOld, new: captureNew),
                   FeedCardDiff(keep: ["b"], build: ["n", "a"], remove: []))
        // A single rendered change on one clip rebuilds
        // exactly that clip's card and keeps its
        // neighbour — the pin toggle, an edit, the
        // secret flag, OCR arrival and link-title
        // arrival all ride the same key mechanism.
        func rebuildsOnly(_ mutate: (inout ClipItem) -> Void) -> Bool {
            var changed = feedItem()
            mutate(&changed)
            let old = [FeedCardState(id: "a", key: renderKey(feedItem())),
                       FeedCardState(id: "b", key: renderKey(itemB, badge: 2))]
            let new = [FeedCardState(id: "a", key: renderKey(changed)),
                       FeedCardState(id: "b", key: renderKey(itemB, badge: 2))]
            return feedCardDiff(old: old, new: new)
                == FeedCardDiff(keep: ["b"], build: ["a"], remove: [])
        }
        check("feed diff: a pin toggle rebuilds only that card",
              rebuildsOnly { $0.pinned = true })
        check("feed diff: an edit rebuilds only that card",
              rebuildsOnly { $0.text = "edited" })
        check("feed diff: a secret flag rebuilds only that card",
              rebuildsOnly { $0.isSecret = true })
        check("feed diff: OCR arrival rebuilds only that card",
              rebuildsOnly { $0.ocrText = "found text" })
        check("feed diff: link-title arrival rebuilds only that card",
              rebuildsOnly { $0.linkTitle = "A Title" })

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

        // Secret detection (v2.20.0) — the detector's three
        // legs, biased hard toward NOT secret: a false
        // positive makes an ordinary clip vanish, which is
        // far worse than a missed secret. Positives pin one
        // fixture per family; negatives pin the shapes that
        // must never flag. Fixture values are assembled from
        // string fragments at runtime so the source contains
        // no credential-shaped literals (GitHub push
        // protection); the detector receives exactly the
        // same strings as if they were written out in full.
        checkEqual("secret: PEM block is a known token",
                   detectSecret(kind: "text", text: "-----BEGIN RSA PRIVATE KEY-----\n" + "MIIE" + "owIB" + "AAKC" + "AQEA7" + "\n-----END RSA PRIVATE KEY-----"),
                   .knownToken)
        checkEqual("secret: OpenAI-style key is a known token",
                   detectSecret(kind: "text", text: "sk-" + "proj-" + "abc123DEF456" + "ghi789JKL012" + "mno345PQR678" + "stu901"),
                   .knownToken)
        checkEqual("secret: GitHub PAT is a known token",
                   detectSecret(kind: "text", text: "ghp_" + "abc123DEF456" + "ghi789JKL012" + "mno345PQ"),
                   .knownToken)
        checkEqual("secret: AWS access key id is a known token",
                   detectSecret(kind: "text", text: "AKIA" + "IOSF" + "ODNN" + "7EXA" + "MPLE"),
                   .knownToken)
        checkEqual("secret: Slack token is a known token",
                   detectSecret(kind: "text", text: "xoxb-" + "123456789012-" + "1234567890123-" + "AbCdEfGhIjKlMnOp"),
                   .knownToken)
        checkEqual("secret: Google API key is a known token",
                   detectSecret(kind: "text", text: "AIza" + "SyD4" + "iE2v" + "H8xK" + "9mN1" + "pQ3r" + "S5tU" + "7vW9" + "xY1z" + "A2b"),
                   .knownToken)
        checkEqual("secret: Google OAuth token is a known token",
                   detectSecret(kind: "text", text: "ya29." + "AHES6ZRn" + "QjKmN1pQ" + "3rS5tU7v" + "W9xY1zA2" + "bC3"),
                   .knownToken)
        checkEqual("secret: JWT is a known token",
                   detectSecret(kind: "text", text: "eyJhbGciOiJIUzI1NiIs" + "InR5cCI6IkpXVCJ9." + "eyJzdWIiOiIxMjM0" + "NTY3ODkwIiwibmFtZSI6" + "IkpvaG4gRG9lIiwiaWF0" + "IjoxNTE2MjM5MDIyfQ." + "SflKxwRJSMeKKF2QT4" + "fwpMeJf36POk6yJV" + "adQssw5c"),
                   .knownToken)
        checkEqual("secret: Stripe key is a known token",
                   detectSecret(kind: "text", text: "sk_" + "live_" + "4eC3" + "9HqL" + "yjWD" + "arjt" + "T1zd" + "p7dc"),
                   .knownToken)
        checkEqual("secret: password assignment matches",
                   detectSecret(kind: "text", text: "password = hunter2"),
                   .assignment)
        checkEqual("secret: the assignment leg extracts the value",
                   secretAssignmentValue(in: "password = hunter2"), "hunter2")
        checkEqual("secret: client_secret assignment matches",
                   detectSecret(kind: "text", text: "client_secret: s3cr3tValue_9"),
                   .assignment)
        checkEqual("secret: an assignment inside a config block matches",
                   detectSecret(kind: "text", text: "host = db.internal\nport = 5432\npassword = hunter2"),
                   .assignment)
        checkEqual("secret: an unlabelled mixed token is high entropy",
                   detectSecret(kind: "text", text: "kX7vQ2mZ9pL4wR8nT3yH6sD1fG0"),
                   .highEntropy)
        checkEqual("secret: a 64-char hex key is high entropy",
                   detectSecret(kind: "text", text: "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"),
                   .highEntropy)
        checkEqual("secret: a base64 token with slashes is high entropy",
                   detectSecret(kind: "text", text: "aB3dE5gH7jK1mN3pQ5rS7tU9vW2xY4zA6bC8d/eF0gH"),
                   .highEntropy)

        check("not secret: prose using the word secret",
              detectSecret(kind: "text", text: "The secret to a good loaf is patience, time, and a very hot oven.") == nil)
        check("not secret: a colon after secret does not make prose a credential",
              detectSecret(kind: "text", text: "secret: patience is the key to good bread") == nil)
        check("not secret: a code snippet with a tokenCount variable",
              detectSecret(kind: "text", text: "let tokenCount = tokens.filter { $0.isActive }.count") == nil)
        check("not secret: a UUID",
              detectSecret(kind: "text", text: "3f8a2c1e-9b4d-4e7a-a1c5-2d6f8b0e3a47") == nil)
        check("not secret: an email address",
              detectSecret(kind: "text", text: "femi.sowemimo@example-domain.com") == nil)
        check("not secret: a whole-clip URL with a long query string",
              detectSecret(kind: "text", text: "https://example.com/verify?token=kX7vQ2mZ9pL4wR8nT3yH6sD1fG0&next=/home") == nil)
        check("not secret: a URL mentioned in prose",
              detectSecret(kind: "text", text: "see https://example.com/verify?token=kX7vQ2mZ9pL4wR8nT3yH6sD1fG0 for details") == nil)
        check("not secret: a file path",
              detectSecret(kind: "text", text: "/Users/femi/workspace/clipkeep-mac/main.swift") == nil)
        check("not secret: a bare 6-digit code",
              detectSecret(kind: "text", text: "482916") == nil)
        check("not secret: a 6-digit code inside a sentence",
              detectSecret(kind: "text", text: "your code is 482916") == nil)
        check("not secret: a placeholder assignment",
              detectSecret(kind: "text", text: "api_key = your-key-here") == nil)
        check("not secret: a long English word",
              detectSecret(kind: "text", text: "antidisestablishmentarianism") == nil)
        check("not secret: a git SHA (40 hex) stays an identifier",
              detectSecret(kind: "text", text: "a94a8fe5ccb19ba61c4c0873d391e987982fbbd3") == nil)
        check("not secret: a colour clip, whatever its text",
              detectSecret(kind: "color", text: "#FF5733") == nil)
        check("not secret: an image clip, whatever its text field holds",
              detectSecret(kind: "image", text: "sk-" + "proj-" + "abc123DEF456" + "ghi789JKL012" + "mno345PQR678" + "stu901") == nil)
        check("not secret: an sk- fragment below the length floor",
              detectSecret(kind: "text", text: "sk-abc") == nil)
        check("not secret: a photo filename",
              detectSecret(kind: "text", text: "IMG_20241128_a7b9c2d4e5f6.jpg") == nil)
        check("not secret: empty and missing text",
              detectSecret(kind: "text", text: "   ") == nil && detectSecret(kind: "text", text: nil) == nil)

        // Scan bounds (full audit 2026-11-29, axis 4.3):
        // the detector examines only a bounded prefix of
        // a clip, and the entropy leg skips tokens past
        // its length cap, so a multi-megabyte copy can't
        // make capture pay for a full-text scan. The pins:
        // behaviour inside the bounds is unchanged, and
        // the trade-off beyond them — a secret buried
        // past the cap does not flag — is deliberate and
        // documented at the caps in main.swift.
        let capPadding = String(repeating: "the quick brown fox jumps over the lazy dog. ", count: 900)
        check("secret cap: the padding fixture exceeds the scan cap",
              capPadding.count > secretScanCharacterCap)
        checkEqual("secret cap: a known token at the start of an oversized clip still flags",
                   detectSecret(kind: "text", text: "sk-" + "proj-" + "abc123DEF456" + "ghi789JKL012" + "mno345PQR678" + "stu901" + "\n" + capPadding),
                   .knownToken)
        let capInnerPadding = String(repeating: "the quick brown fox jumps over the lazy dog. ", count: 450)
        checkEqual("secret cap: an assignment inside the scanned region of an oversized clip still flags",
                   detectSecret(kind: "text", text: capInnerPadding + "\npassword = hunter2\n" + capPadding),
                   .assignment)
        check("secret cap: an entropy token beyond the scanned prefix does not flag",
              detectSecret(kind: "text", text: capPadding + " kX7vQ2mZ9pL4wR8nT3yH6sD1fG0") == nil)
        check("not secret: ordinary large prose does not flag",
              detectSecret(kind: "text", text: capPadding) == nil)
        let capAlphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
        let capLongToken = String(repeating: capAlphabet, count: 32)
        check("secret cap: the long-token fixture exceeds the entropy token cap",
              capLongToken.count > secretEntropyTokenCharacterCap)
        check("secret cap: a credential-entropy token longer than the token cap does not flag",
              detectSecret(kind: "text", text: capLongToken) == nil)
        checkEqual("secret cap: the same material under the token cap still flags",
                   detectSecret(kind: "text", text: String(repeating: capAlphabet, count: 8)),
                   .highEntropy)

        // The flag: recomputed from the clip's text, in
        // both directions — the same call insert and edit
        // save make.
        var flagProbe = ClipItem(id: "sec-probe", kind: "text", text: "just some prose",
                                 imageFile: nil, createdAt: 1, pinned: false, filePath: nil,
                                 sourceApp: nil, sourceBundleID: nil, ocrText: nil,
                                 board: nil, contentHash: nil)
        flagProbe.refreshSecretFlag()
        check("flag: prose starts unflagged", !flagProbe.isSecret)
        flagProbe.text = "sk-" + "proj-" + "abc123DEF456" + "ghi789JKL012" + "mno345PQR678" + "stu901"
        flagProbe.refreshSecretFlag()
        check("flag: secret text flags the clip", flagProbe.isSecret)
        flagProbe.text = "edited back to ordinary text"
        flagProbe.refreshSecretFlag()
        check("flag: editing back to prose unflags the clip", !flagProbe.isSecret)

        // Codable: the flag persists, and history files
        // written before it existed decode it as false.
        var secretCoded = flagProbe
        secretCoded.isSecret = true
        let secretEncoded = try! JSONEncoder().encode(secretCoded)
        let secretDecoded = try! JSONDecoder().decode(ClipItem.self, from: secretEncoded)
        check("codable: isSecret survives the round trip", secretDecoded.isSecret)
        check("codable: isSecret is in the encoded JSON",
              String(data: secretEncoded, encoding: .utf8)?.contains("\"isSecret\":true") == true)
        let legacySecretJSON = """
        [{"id":"old-secret","kind":"text","text":"from v1","imageFile":null,"createdAt":42,"pinned":false}]
        """
        check("codable: a pre-flag history file decodes isSecret as false",
              ClipStore.decodeHistory(from: Data(legacySecretJSON.utf8)).clips.first?.isSecret == false)

        // Insert runs the detector (the capture funnel):
        // a secret lands flagged, prose lands clean.
        let secretStore = ClipStore()
        secretStore.retentionDays = 0
        let nowForSecrets = Date().timeIntervalSince1970
        func freshClip(_ id: String, _ text: String, pinned: Bool = false) -> ClipItem {
            ClipItem(id: id, kind: "text", text: text, imageFile: nil, createdAt: nowForSecrets,
                     pinned: pinned, filePath: nil, sourceApp: nil, sourceBundleID: nil,
                     ocrText: nil, board: nil, contentHash: nil)
        }
        secretStore.insert(freshClip("sec-cap", "ghp_" + "abc123DEF456" + "ghi789JKL012" + "mno345PQ"))
        check("flag: a captured secret is flagged at insert",
              secretStore.items.first { $0.id == "sec-cap" }?.isSecret == true)
        secretStore.insert(freshClip("sec-plain", "a perfectly ordinary copied sentence"))
        check("flag: a captured sentence is not flagged",
              secretStore.items.first { $0.id == "sec-plain" }?.isSecret == false)

        // Sync exclusion: filing decision, seeding, and
        // what an outbox id becomes at push time.
        let secretAcct = SyncAccountState(subject: "user-1")
        check("sync secret: a secret mutation files nothing",
              !syncShouldFileMutation(itemIsSecret: true, for: secretAcct))
        check("sync secret: an ordinary mutation files as before",
              syncShouldFileMutation(itemIsSecret: false, for: secretAcct))
        check("sync secret: no account record still files nothing",
              !syncShouldFileMutation(itemIsSecret: false, for: SyncAccountState(subject: "")))
        var secretItem = freshClip("sec-sync", "kX7vQ2mZ9pL4wR8nT3yH6sD1fG0")
        secretItem.isSecret = true
        let plainItem = freshClip("sec-plain-item", "ordinary text")
        check("sync secret: a secret is not seeded on first sync", !syncSeedEligible(secretItem))
        check("sync secret: an ordinary clip is seeded", syncSeedEligible(plainItem))
        checkEqual("sync secret: a live ordinary clip pushes live",
                   syncPushAction(item: plainItem, stone: nil), .live)
        checkEqual("sync secret: a live secret pushes a scrubbed delete",
                   syncPushAction(item: secretItem, stone: nil), .deleteScrubbed)
        checkEqual("sync secret: an ordinary tombstone pushes a delete",
                   syncPushAction(item: nil, stone: plainItem), .delete)
        checkEqual("sync secret: a secret tombstone pushes a scrubbed delete",
                   syncPushAction(item: nil, stone: secretItem), .deleteScrubbed)
        checkEqual("sync secret: an id that is neither drops",
                   syncPushAction(item: nil, stone: nil), .drop)
        let scrubbed = syncScrubbedForDelete(secretItem)
        check("sync secret: scrubbing clears content but keeps identity",
              scrubbed.text == nil && scrubbed.ocrText == nil && scrubbed.linkTitle == nil
                  && scrubbed.id == secretItem.id && scrubbed.isSecret)
        let scrubbedRecord = syncRecord(from: scrubbed, image: nil, fileSize: nil,
                                        deviceID: "dev-1", deleted: true)
        check("sync secret: the scrubbed delete record carries no text",
              scrubbedRecord.deleted && scrubbedRecord.text == nil)

        // The secret-flag gap (v2.20.5): pulled records
        // are re-evaluated on arrival, local tombstones
        // of secrets are stored scrubbed, and history
        // from before detection is rescanned once.
        let pulledSecret = clipItem(from: wireRecord(id: "w-sec", text: "kX7vQ2mZ9pL4wR8nT3yH6sD1fG0"))
        check("sync secret: a pulled secret-looking record lands flagged", pulledSecret.isSecret)
        let pulledPlain = clipItem(from: wireRecord(id: "w-plain", text: "ordinary pulled text"))
        check("sync secret: a pulled ordinary record lands unflagged", !pulledPlain.isSecret)

        let stoneStore = ClipStore()
        var doomedSecret = freshClip("sec-doomed", "kX7vQ2mZ9pL4wR8nT3yH6sD1fG0")
        doomedSecret.isSecret = true
        stoneStore.recordTombstone(doomedSecret, at: 900)
        let secretStone = stoneStore.tombstones.first { $0.id == "sec-doomed" }
        check("sync secret: a secret's local tombstone is stored scrubbed",
              secretStone?.text == nil && secretStone?.isSecret == true && secretStone?.updatedAt == 900)
        stoneStore.recordTombstone(freshClip("sec-plain-stone", "ordinary text"), at: 901)
        check("sync secret: an ordinary tombstone keeps its text",
              stoneStore.tombstones.first { $0.id == "sec-plain-stone" }?.text == "ordinary text")

        var legacyItem = freshClip("sec-legacy", "kX7vQ2mZ9pL4wR8nT3yH6sD1fG0")
        legacyItem.isSecret = false
        var legacyStone = freshClip("sec-legacy-stone", "kX7vQ2mZ9pL4wR8nT3yH6sD1fG0")
        legacyStone.isSecret = false
        let rescan = ClipStore.rescanSecretFlags(items: [legacyItem, plainItem],
                                                 tombstones: [legacyStone],
                                                 detectionEnabled: true)
        check("rescan: a legacy secret is flagged and the pass reports a change",
              rescan.changed && rescan.items[0].isSecret && !rescan.items[1].isSecret)
        check("rescan: a legacy secret tombstone is flagged and scrubbed",
              rescan.tombstones[0].isSecret && rescan.tombstones[0].text == nil)
        let rescanOff = ClipStore.rescanSecretFlags(items: [legacyItem], tombstones: [],
                                                    detectionEnabled: false)
        check("rescan: detection off leaves flags untouched",
              !rescanOff.changed && !rescanOff.items[0].isSecret)

        // Auto-expire decisions: 24-hour sweep and
        // after-paste, both gated by the toggle and both
        // exempting keepers (pinning a secret is an
        // explicit keep).
        let expNow = Date().timeIntervalSince1970
        func agedSecret(_ id: String, ageHours: Double, pinned: Bool = false, board: String? = nil) -> ClipItem {
            var it = ClipItem(id: id, kind: "text", text: "kX7vQ2mZ9pL4wR8nT3yH6sD1fG0",
                              imageFile: nil, createdAt: expNow - ageHours * 3600, pinned: pinned,
                              filePath: nil, sourceApp: nil, sourceBundleID: nil,
                              ocrText: nil, board: board, contentHash: nil)
            it.isSecret = true
            return it
        }
        check("expiry: a 25-hour secret is expired",
              ClipStore.isExpiredSecret(agedSecret("x1", ageHours: 25), autoExpireEnabled: true, now: expNow))
        check("expiry: a 1-hour secret is not expired",
              !ClipStore.isExpiredSecret(agedSecret("x2", ageHours: 1), autoExpireEnabled: true, now: expNow))
        check("expiry: the toggle off stops the sweep",
              !ClipStore.isExpiredSecret(agedSecret("x3", ageHours: 25), autoExpireEnabled: false, now: expNow))
        check("expiry: a pinned secret never sweeps",
              !ClipStore.isExpiredSecret(agedSecret("x4", ageHours: 25, pinned: true), autoExpireEnabled: true, now: expNow))
        check("expiry: a boarded secret never sweeps",
              !ClipStore.isExpiredSecret(agedSecret("x5", ageHours: 25, board: "B"), autoExpireEnabled: true, now: expNow))
        check("expiry: an old ordinary clip is not the sweep's business",
              !ClipStore.isExpiredSecret(plainItem, autoExpireEnabled: true, now: expNow + 48 * 3600))
        check("expiry: a pasted secret expires",
              ClipStore.secretExpiresAfterPaste(agedSecret("x6", ageHours: 0.01), autoExpireEnabled: true))
        check("expiry: the toggle off stops paste expiry",
              !ClipStore.secretExpiresAfterPaste(agedSecret("x7", ageHours: 0.01), autoExpireEnabled: false))
        check("expiry: a pinned secret survives its paste",
              !ClipStore.secretExpiresAfterPaste(agedSecret("x8", ageHours: 0.01, pinned: true), autoExpireEnabled: true))
        check("expiry: a boarded secret survives its paste",
              !ClipStore.secretExpiresAfterPaste(agedSecret("x9", ageHours: 0.01, board: "B"), autoExpireEnabled: true))
        check("expiry: an ordinary clip never paste-expires",
              !ClipStore.secretExpiresAfterPaste(plainItem, autoExpireEnabled: true))

        // The sweep itself, through the store: an aged
        // secret goes, a pinned one stays, and the toggle
        // (default ON) blocks the whole path when off.
        check("expiry: auto-expire defaults to on", secretStore.secretAutoExpireEnabled)
        secretStore.insert(freshClip("sec-aged", "xoxb-" + "123456789012-" + "1234567890123-" + "AbCdEfGhIjKlMnOp"))
        if let idx = secretStore.items.firstIndex(where: { $0.id == "sec-aged" }) {
            secretStore.items[idx].createdAt = nowForSecrets - 25 * 3600
        }
        check("expiry: the sweep removes the aged secret",
              secretStore.sweepExpiredSecrets() >= 1)
        check("expiry: the aged secret is gone from the store",
              !secretStore.items.contains { $0.id == "sec-aged" })
        secretStore.insert(freshClip("sec-pinned", "ya29." + "AHES6ZRn" + "QjKmN1pQ" + "3rS5tU7v" + "W9xY1zA2" + "bC3", pinned: true))
        if let idx = secretStore.items.firstIndex(where: { $0.id == "sec-pinned" }) {
            secretStore.items[idx].createdAt = nowForSecrets - 25 * 3600
        }
        _ = secretStore.sweepExpiredSecrets()
        check("expiry: the pinned aged secret survives the sweep",
              secretStore.items.contains { $0.id == "sec-pinned" })
        secretStore.insert(freshClip("sec-toggle", "AKIA" + "IOSF" + "ODNN" + "7EXA" + "MPLE"))
        if let idx = secretStore.items.firstIndex(where: { $0.id == "sec-toggle" }) {
            secretStore.items[idx].createdAt = nowForSecrets - 25 * 3600
        }
        UserDefaults.standard.set(false, forKey: "ClipKeepSecretAutoExpire")
        _ = secretStore.sweepExpiredSecrets()
        check("expiry: with the toggle off the aged secret survives",
              secretStore.items.contains { $0.id == "sec-toggle" })
        UserDefaults.standard.removeObject(forKey: "ClipKeepSecretAutoExpire")

        // Round 2 — masking: a masked secret renders the
        // fixed bullet string and nothing else; the mask
        // is the same whatever the secret's length, so it
        // leaks neither content nor length. Non-secrets,
        // and secrets revealed for the panel session,
        // render their ordinary preview untouched.
        checkEqual("mask: a masked secret renders the fixed mask",
                   secretDisplayPreview(for: secretItem, revealed: false), "••••••••")
        var longSecretItem = freshClip("sec-long", "kX7vQ2mZ9pL4wR8nT3yH6sD1fG0" + "aB3dE5gH7jK1mN3pQ5rS7tU9")
        longSecretItem.isSecret = true
        check("mask: the mask does not vary with the secret's length",
              secretDisplayPreview(for: secretItem, revealed: false)
                  == secretDisplayPreview(for: longSecretItem, revealed: false))
        let maskProbeSecret = secretItem.text ?? ""
        let maskProbeChars = Array(maskProbeSecret)
        var maskLeaks = false
        if maskProbeChars.count >= 4 {
            for start in 0...(maskProbeChars.count - 4) {
                if secretMaskString.contains(String(maskProbeChars[start..<(start + 4)])) { maskLeaks = true }
            }
        }
        check("mask: no 4-character run of the secret appears in the mask", !maskLeaks)
        checkEqual("mask: a non-secret renders its preview as before",
                   secretDisplayPreview(for: plainItem, revealed: false), plainItem.preview)
        checkEqual("mask: a revealed secret renders its real preview",
                   secretDisplayPreview(for: secretItem, revealed: true), secretItem.preview)

        // Round 2 — the detection gate: the flag points
        // consult it, the detector never does. On, the
        // verdict applies in both directions; off, the
        // evaluation is skipped and the flag is left
        // exactly as it was, in both directions.
        check("gate: detection on flags secret text",
              secretFlagAfterRefresh(kind: "text", text: "kX7vQ2mZ9pL4wR8nT3yH6sD1fG0",
                                     current: false, detectionEnabled: true))
        check("gate: detection on unflags prose",
              !secretFlagAfterRefresh(kind: "text", text: "ordinary prose",
                                      current: true, detectionEnabled: true))
        check("gate: detection off does not flag a new secret",
              !secretFlagAfterRefresh(kind: "text", text: "kX7vQ2mZ9pL4wR8nT3yH6sD1fG0",
                                      current: false, detectionEnabled: false))
        check("gate: detection off leaves an existing flag untouched",
              secretFlagAfterRefresh(kind: "text", text: "ordinary prose",
                                     current: true, detectionEnabled: false))
        var gateProbe = freshClip("sec-gate", "kX7vQ2mZ9pL4wR8nT3yH6sD1fG0")
        gateProbe.refreshSecretFlag(detectionEnabled: false)
        check("gate: a gated refresh leaves a new clip unflagged", !gateProbe.isSecret)
        gateProbe.refreshSecretFlag(detectionEnabled: true)
        check("gate: an ungated refresh flags the same clip", gateProbe.isSecret)

        // Round 2 — the footer hint: a secret's footer
        // names it (and its fate, when auto-expire is on)
        // instead of the character count; ordinary clips
        // get no hint and keep footerText.
        checkEqual("footer: a secret with auto-expire on states its fate",
                   secretFooterHint(isSecret: true, autoExpireEnabled: true),
                   "Secret · expires after paste or in 24h")
        checkEqual("footer: a secret with auto-expire off is just named",
                   secretFooterHint(isSecret: true, autoExpireEnabled: false), "Secret")
        check("footer: an ordinary clip has no secret hint",
              secretFooterHint(isSecret: false, autoExpireEnabled: true) == nil)

        // Round 2 — the Settings bindings' store side:
        // detection defaults on, and insert honours the
        // toggle through the same defaults key the
        // Settings checkbox writes.
        UserDefaults.standard.removeObject(forKey: "ClipKeepSecretDetection")
        check("settings: secret detection defaults to on", secretStore.secretDetectionEnabled)
        UserDefaults.standard.set(false, forKey: "ClipKeepSecretDetection")
        secretStore.insert(freshClip("sec-nodetect", "ghp_" + "abc123DEF456" + "ghi789JKL012" + "mno345PQ"))
        check("settings: with detection off a captured secret lands unflagged",
              secretStore.items.first { $0.id == "sec-nodetect" }?.isSecret == false)
        UserDefaults.standard.removeObject(forKey: "ClipKeepSecretDetection")
        secretStore.insert(freshClip("sec-detect", "ghp_" + "abc123DEF456" + "ghi789JKL012" + "mno345PQ"))
        check("settings: with detection back on the same secret flags",
              secretStore.items.first { $0.id == "sec-detect" }?.isSecret == true)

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

        // Visual quick wins (Dec 4, 2026) — audit V5: the
        // "just now" window swallows both a just-captured
        // clip and one stamped a hair in the future (the
        // "in 0 seconds" render), and nothing outside it.
        check("time: a clip captured this instant is just now",
              relativeTimeIsJustNow(ts: 1_000, now: 1_000))
        check("time: 4.9 seconds old is still just now",
              relativeTimeIsJustNow(ts: 1_000, now: 1_004.9))
        check("time: a future-stamped clip is just now, never 'in 0 seconds'",
              relativeTimeIsJustNow(ts: 1_030, now: 1_000))
        check("time: an hour-old clip is not just now",
              !relativeTimeIsJustNow(ts: 1_000, now: 4_600))

        // Audit V3: band text picks whichever of dark/white
        // actually wins on contrast for that band colour.
        check("band luminance: black is 0",
              abs(wcagLuminance(r: 0, g: 0, b: 0)) < 0.0001)
        check("band luminance: white is 1",
              abs(wcagLuminance(r: 1, g: 1, b: 1) - 1) < 0.0001)
        check("band text: system orange takes dark text (white was 2.2:1)",
              bandPrefersDarkText(r: 1.0, g: 0.584, b: 0.0))
        check("band text: system green takes dark text",
              bandPrefersDarkText(r: 0.204, g: 0.780, b: 0.349))
        check("band text: light blue takes dark text",
              bandPrefersDarkText(r: 0.196, g: 0.678, b: 0.902))
        check("band text: system red takes dark text",
              bandPrefersDarkText(r: 1.0, g: 0.231, b: 0.188))
        check("band text: system pink takes dark text",
              bandPrefersDarkText(r: 1.0, g: 0.176, b: 0.333))
        check("band text: the link teal takes dark text",
              bandPrefersDarkText(r: 0.0, g: 0.6, b: 0.65))
        check("band text: the brand orange #E4572E takes dark text",
              bandPrefersDarkText(r: 0.894, g: 0.341, b: 0.180))
        check("band text: system blue keeps white text",
              !bandPrefersDarkText(r: 0.0, g: 0.478, b: 1.0))
        check("band text: indigo keeps white text",
              !bandPrefersDarkText(r: 0.345, g: 0.337, b: 0.839))
        check("band text: the image purple keeps white text",
              !bandPrefersDarkText(r: 0.686, g: 0.322, b: 0.871))
        check("band text: a black band takes white text",
              !bandPrefersDarkText(r: 0, g: 0, b: 0))
        check("band text: a white band takes dark text",
              bandPrefersDarkText(r: 1, g: 1, b: 1))

        // Probe film (Dec 4, 2026): H.264 frame dimensions
        // must be even — the panel's 571pt height rounds
        // down, even sizes pass through untouched.
        check("film: the panel's odd 571 height rounds to 570",
              filmEvenDimension(571) == 570)
        check("film: an even width passes through",
              filmEvenDimension(1024) == 1024)
        check("film: a small odd size rounds down",
              filmEvenDimension(3) == 2)

        // Card pass (v2.21.0, visual audit V1): the uniform
        // feed height is the tallest card's natural height,
        // capped at the feed's own height.
        check("uniform height: the tallest card sets the feed height",
              uniformCardHeightTarget(naturalHeights: [131, 286, 152], cap: 286) == 286)
        check("uniform height: a short feed stays short",
              uniformCardHeightTarget(naturalHeights: [131, 152], cap: 286) == 152)
        check("uniform height: the feed cap binds a ballooned card",
              uniformCardHeightTarget(naturalHeights: [400, 100], cap: 286) == 286)
        check("uniform height: no cards, no target",
              uniformCardHeightTarget(naturalHeights: [], cap: 286) == nil)
        check("uniform height: no layout yet, no target",
              uniformCardHeightTarget(naturalHeights: [100], cap: 0) == nil)

        // Card pass (v2.21.0, visual audit V7): the
        // aspect-fill draw rect covers the tile on both
        // axes, centred, overflow cropped evenly.
        let fillSquare = aspectFillDrawRect(sourceWidth: 48, sourceHeight: 48,
                                            targetWidth: 268, targetHeight: 150)
        check("fill: a square source covers the tile, cropped top and bottom",
              abs(fillSquare.width - 268) < 0.01 && abs(fillSquare.height - 268) < 0.01
                && abs(fillSquare.origin.x) < 0.01 && abs(fillSquare.origin.y + 59) < 0.01)
        let fillWide = aspectFillDrawRect(sourceWidth: 1200, sourceHeight: 630,
                                          targetWidth: 268, targetHeight: 150)
        check("fill: a wide source covers the tile, cropped at the sides",
              abs(fillWide.width - 285.71) < 0.01 && abs(fillWide.height - 150) < 0.01
                && abs(fillWide.origin.x + 8.86) < 0.01 && abs(fillWide.origin.y) < 0.01)
        let fillTall = aspectFillDrawRect(sourceWidth: 300, sourceHeight: 1200,
                                          targetWidth: 268, targetHeight: 150)
        check("fill: a tall source covers the tile, cropped top and bottom",
              abs(fillTall.width - 268) < 0.01 && abs(fillTall.height - 1072) < 0.01
                && abs(fillTall.origin.x) < 0.01 && abs(fillTall.origin.y + 461) < 0.01)
        let fillExact = aspectFillDrawRect(sourceWidth: 536, sourceHeight: 300,
                                           targetWidth: 268, targetHeight: 150)
        check("fill: an exact-aspect source lands on the tile exactly",
              abs(fillExact.width - 268) < 0.01 && abs(fillExact.height - 150) < 0.01
                && abs(fillExact.origin.x) < 0.01 && abs(fillExact.origin.y) < 0.01)
        check("fill: a degenerate source falls back to the tile rect",
              aspectFillDrawRect(sourceWidth: 0, sourceHeight: 100,
                                 targetWidth: 268, targetHeight: 150)
                == NSRect(x: 0, y: 0, width: 268, height: 150))

        // Audit-fix bundle (v2.21.1) — C4: a token refresh is
        // refused only on an answered HTTP 400 carrying an
        // OAuth error; everything else is transient weather
        // and must not end the session.
        check("refresh: 400 with an OAuth error is a refusal",
              AuthManager.tokenFailureKind(statusCode: 400, transportFailed: false, jsonError: "invalid_grant") == .refused)
        check("refresh: 400 without an error body is weather",
              AuthManager.tokenFailureKind(statusCode: 400, transportFailed: false, jsonError: nil) == .transient)
        check("refresh: a 5xx with an error body is weather",
              AuthManager.tokenFailureKind(statusCode: 500, transportFailed: false, jsonError: "server_error") == .transient)
        check("refresh: a transport failure is weather even at 400",
              AuthManager.tokenFailureKind(statusCode: 400, transportFailed: true, jsonError: "invalid_grant") == .transient)
        check("refresh: no response at all is weather",
              AuthManager.tokenFailureKind(statusCode: nil, transportFailed: true, jsonError: nil) == .transient)

        // C5: the staged update bundle must be the promised
        // app — bundle ID and version both match.
        let goodInfo: [String: Any] = ["CFBundleIdentifier": "io.starterdev.clipkeep",
                                       "CFBundleShortVersionString": "2.21.1"]
        check("updater: a matching bundle passes",
              AppController.updateBundleMatches(info: goodInfo, expectedVersion: "2.21.1", expectedBundleID: "io.starterdev.clipkeep"))
        check("updater: a wrong version fails",
              !AppController.updateBundleMatches(info: goodInfo, expectedVersion: "2.21.0", expectedBundleID: "io.starterdev.clipkeep"))
        check("updater: a wrong bundle ID fails",
              !AppController.updateBundleMatches(info: goodInfo, expectedVersion: "2.21.1", expectedBundleID: "com.example.other"))
        check("updater: an unreadable plist fails",
              !AppController.updateBundleMatches(info: nil, expectedVersion: "2.21.1", expectedBundleID: "io.starterdev.clipkeep"))

        // §1.2: a v2 envelope with one malformed clip decodes
        // lossily per entry — the good clips and tombstones
        // survive; only the bad entries are lost.
        let mixedEnvelope = """
        {"schemaVersion":2,"clips":[{"id":"good","kind":"text","text":"kept","imageFile":null,"createdAt":42,"pinned":false},{"id":"bad"}],"tombstones":[{"id":"gone","kind":"text","text":"deleted","imageFile":null,"createdAt":43,"pinned":false},{"nope":1}]}
        """
        let mixed = ClipStore.decodeHistory(from: Data(mixedEnvelope.utf8))
        checkEqual("envelope: the good clip survives a malformed sibling", mixed.clips.map { $0.id }, ["good"])
        checkEqual("envelope: the good tombstone survives a malformed sibling", mixed.tombstones.map { $0.id }, ["gone"])
        check("envelope: a partially recoverable file is not a total failure",
              !ClipStore.historyDecodeFailedCompletely(Data(mixedEnvelope.utf8)))
        check("envelope: garbage is a total failure",
              ClipStore.historyDecodeFailedCompletely(Data("not json at all".utf8)))
        check("envelope: an empty file is not a failure",
              !ClipStore.historyDecodeFailedCompletely(Data()))
        check("envelope: a valid empty envelope is not a failure",
              !ClipStore.historyDecodeFailedCompletely(Data("{\"schemaVersion\":2,\"clips\":[],\"tombstones\":[]}".utf8)))

        // Snippets (roadmap #8): the placeholder engine and
        // the isSnippet round trips — wire both ways, and
        // local history persistence. The engine's semantics
        // mirror the phone's Phase 1 (snippets.ts), so these
        // pin the shared contract from the Mac side.
        checkEqual("snippet: placeholders in first-appearance order, de-duplicated",
                   snippetPlaceholders("{b} then {a} then {b}"), ["b", "a"])
        checkEqual("snippet: asked excludes the four autos",
                   snippetAskedPlaceholders("Hi {name}, {date} {time} {clipboard} {myName} and {client}", myName: "Femi"),
                   ["name", "client"])
        checkEqual("snippet: an asked value is substituted",
                   resolveSnippet("Hi {name}!", askedValues: ["name": "Ada"], autos: [:], configuredName: ""),
                   "Hi Ada!")
        checkEqual("snippet: a missing asked value stays literal",
                   resolveSnippet("Hi {name}!", askedValues: [:], autos: [:], configuredName: ""),
                   "Hi {name}!")
        checkEqual("snippet: an empty asked value stays literal",
                   resolveSnippet("Hi {name}!", askedValues: ["name": ""], autos: [:], configuredName: ""),
                   "Hi {name}!")
        checkEqual("snippet: autos resolve from the autos map",
                   resolveSnippet("On {date} at {time}", askedValues: [:],
                                  autos: ["date": "Dec 7, 2026", "time": "4:22 PM"], configuredName: ""),
                   "On Dec 7, 2026 at 4:22 PM")
        checkEqual("snippet: every occurrence is replaced",
                   resolveSnippet("{x} and {x}", askedValues: ["x": "v"], autos: [:], configuredName: ""),
                   "v and v")
        checkEqual("snippet: non-placeholder braces pass through untouched",
                   resolveSnippet("a {} b {not closed c {two words} d {end",
                                  askedValues: ["two": "X"], autos: [:], configuredName: ""),
                   "a {} b {not closed c {two words} d {end")
        checkEqual("snippet: clipboard + myName resolve as autos",
                   resolveSnippet("— {myName}, clip: {clipboard}", askedValues: [:],
                                  autos: ["myName": "Femi", "clipboard": "XYZ"], configuredName: "Femi"),
                   "— Femi, clip: XYZ")
        check("snippet: the auto set is exactly date/time/clipboard/myName",
              snippetIsAutoPlaceholder("date") && snippetIsAutoPlaceholder("time")
                  && snippetIsAutoPlaceholder("clipboard") && snippetIsAutoPlaceholder("myName")
                  && !snippetIsAutoPlaceholder("name"))
        check("snippet: custom names follow the word grammar",
              snippetPlaceholderNameIsValid("clientName") && snippetPlaceholderNameIsValid("9lives")
                  && !snippetPlaceholderNameIsValid("") && !snippetPlaceholderNameIsValid("two words")
                  && !snippetPlaceholderNameIsValid("a-b"))
        let snippetCal = Calendar.current
        let fixedMoment = snippetCal.date(from: DateComponents(year: 2026, month: 12, day: 7,
                                                               hour: 16, minute: 22))!
        checkEqual("snippet: date format matches the phone's",
                   formatSnippetDate(fixedMoment), "Dec 7, 2026")
        checkEqual("snippet: time format matches the phone's",
                   formatSnippetTime(fixedMoment), "4:22 PM")
        checkEqual("snippet: midnight formats as 12 AM",
                   formatSnippetTime(snippetCal.date(from: DateComponents(year: 2026, month: 12, day: 7,
                                                                          hour: 0, minute: 5))!),
                   "12:05 AM")
        checkEqual("snippet: noon formats as 12 PM",
                   formatSnippetTime(snippetCal.date(from: DateComponents(year: 2026, month: 12, day: 7,
                                                                          hour: 12, minute: 0))!),
                   "12:00 PM")
        checkEqual("snippet: auto values compose date, time, clipboard and name",
                   snippetAutoValues(clipboardText: "CB", myName: "Femi", now: fixedMoment),
                   ["date": "Dec 7, 2026", "time": "4:22 PM", "clipboard": "CB", "myName": "Femi"])
        check("snippet: an empty name stays out of the autos",
              snippetAutoValues(clipboardText: "", myName: "", now: fixedMoment)["myName"] == nil)

        // Snippets finalize round: {word:default} syntax,
        // {myName} asked while no name is configured,
        // remembered answers, and the annotated resolution
        // the fill-in preview accents from. The semantics
        // are the shared ones — the phone's engine release
        // carries the identical rules.
        checkEqual("snippet defaults: a declared default is parsed",
                   snippetPlaceholderDefaults("In {city:Toronto} with {name}"),
                   ["city": "Toronto"])
        checkEqual("snippet defaults: the first default wins on repeats",
                   snippetPlaceholderDefaults("{city:Toronto} then {city:Ottawa}"),
                   ["city": "Toronto"])
        checkEqual("snippet defaults: a default is trimmed",
                   snippetPlaceholderDefaults("{city:  New York }"),
                   ["city": "New York"])
        checkEqual("snippet defaults: a brace inside a default ends the candidacy",
                   snippetPlaceholders("{a:{b}}"), ["b"])
        checkEqual("snippet defaults: an unterminated default is not a placeholder",
                   snippetPlaceholders("{word:unclosed"), [])
        checkEqual("snippet defaults: resolution falls back to the default",
                   resolveSnippet("Off to {city:Toronto}", askedValues: [:], autos: [:], configuredName: ""),
                   "Off to Toronto")
        checkEqual("snippet defaults: an empty field falls back to the default",
                   resolveSnippet("Off to {city:Toronto}", askedValues: ["city": ""], autos: [:], configuredName: ""),
                   "Off to Toronto")
        checkEqual("snippet defaults: a typed value beats the default",
                   resolveSnippet("Off to {city:Toronto}", askedValues: ["city": "Ottawa"], autos: [:], configuredName: ""),
                   "Off to Ottawa")
        checkEqual("snippet defaults: a default on an auto name is ignored (the auto value wins)",
                   resolveSnippet("On {date:tomorrow}", askedValues: [:], autos: ["date": "Dec 7, 2026"], configuredName: ""),
                   "On Dec 7, 2026")
        checkEqual("snippet defaults: a default on an auto name is ignored (no auto value, stays literal)",
                   resolveSnippet("On {date:tomorrow}", askedValues: [:], autos: [:], configuredName: ""),
                   "On {date:tomorrow}")
        checkEqual("snippet myName: asked when no name is configured",
                   snippetAskedPlaceholders("— {myName}", myName: ""), ["myName"])
        checkEqual("snippet myName: auto when a name is configured",
                   snippetAskedPlaceholders("— {myName}", myName: "Femi"), [])
        checkEqual("snippet myName: an asked answer resolves when no name is configured",
                   resolveSnippet("— {myName}", askedValues: ["myName": "Femi"], autos: [:], configuredName: ""),
                   "— Femi")
        checkEqual("snippet myName: a declared default is the fallback when no name is configured and the field is cleared",
                   resolveSnippet("— {myName:Friend}", askedValues: ["myName": ""], autos: [:], configuredName: ""),
                   "— Friend")
        checkEqual("snippet myName: a configured name beats the declared default",
                   resolveSnippet("— {myName:Friend}", askedValues: [:],
                                  autos: ["myName": "Femi"], configuredName: "Femi"),
                   "— Femi")
        let annotated = resolveSnippetAnnotated("Hi {name}, off to {city:Toronto} on {date}",
                                                askedValues: [:], autos: ["date": "Dec 7, 2026"],
                                                configuredName: "")
        checkEqual("snippet annotated: the resolved text matches resolveSnippet",
                   annotated.text, "Hi {name}, off to Toronto on Dec 7, 2026")
        checkEqual("snippet annotated: the unresolved ranges are the literal placeholders",
                   annotated.unresolved.map { String(annotated.text[$0]) }, ["{name}"])
        check("snippet annotated: nothing unresolved when everything resolves",
              resolveSnippetAnnotated("Hi {name}", askedValues: ["name": "Ada"], autos: [:], configuredName: "").unresolved.isEmpty)
        checkEqual("snippet prefill: a remembered answer wins over the default",
                   snippetFieldPrefill(remembered: "Ada", declaredDefault: "Toronto"), "Ada")
        checkEqual("snippet prefill: the default fills in when nothing is remembered",
                   snippetFieldPrefill(remembered: nil, declaredDefault: "Toronto"), "Toronto")
        checkEqual("snippet prefill: an empty memory falls through to the default",
                   snippetFieldPrefill(remembered: "", declaredDefault: "Toronto"), "Toronto")
        checkEqual("snippet prefill: blank when neither exists",
                   snippetFieldPrefill(remembered: nil, declaredDefault: nil), "")
        checkEqual("snippet answers merge: new values land, empties never erase",
                   snippetAnswersMerging(existing: ["name": "Ada"],
                                         used: ["name": "", "city": "Toronto"]),
                   ["name": "Ada", "city": "Toronto"])
        checkEqual("snippet answers merge: a fresh value replaces the memory",
                   snippetAnswersMerging(existing: ["name": "Ada"], used: ["name": "Grace"]),
                   ["name": "Grace"])
        checkEqual("snippet effective value: the field wins",
                   snippetEffectiveAskedValue(fieldValue: "Ottawa", declaredDefault: "Toronto"), "Ottawa")
        checkEqual("snippet effective value: an empty field uses the default",
                   snippetEffectiveAskedValue(fieldValue: "", declaredDefault: "Toronto"), "Toronto")
        checkEqual("snippet effective value: nothing anywhere is empty",
                   snippetEffectiveAskedValue(fieldValue: nil, declaredDefault: nil), "")
        let answersStore = ClipStore()
        let savedAnswers = answersStore.snippetAnswers
        answersStore.rememberSnippetAnswers(for: "test-clip", values: ["city": "Toronto", "name": ""])
        checkEqual("snippet answers: the store round-trips the non-empty values",
                   answersStore.rememberedSnippetAnswers(for: "test-clip"), ["city": "Toronto"])
        answersStore.snippetAnswers = savedAnswers

        var snippetClip = localClip()
        snippetClip.isSnippet = true
        let snippetRecord = syncRecord(from: snippetClip, image: nil, fileSize: nil,
                                       deviceID: "this-mac", deleted: false)
        check("snippet sync out: a marked clip carries isSnippet true",
              snippetRecord.isSnippet == true)
        check("snippet sync out: an unmarked clip carries nil",
              outRecord.isSnippet == nil)
        let snippetPushData = try! JSONEncoder().encode(SyncPushRequest(clips: [snippetRecord]))
        let snippetPushObj = (try! JSONSerialization.jsonObject(with: snippetPushData)) as? [String: Any]
        let snippetPushedClip = (snippetPushObj?["clips"] as? [[String: Any]])?.first
        check("snippet wire: isSnippet true is encoded",
              snippetPushedClip?["isSnippet"] as? Bool == true)
        check("snippet wire: an unmarked clip omits the key",
              pushedClip?["isSnippet"] == nil)
        var snippetWire = wireRecord()
        snippetWire.isSnippet = true
        check("snippet sync in: a marked record lands marked",
              clipItem(from: snippetWire).isSnippet)
        let oldRecordJSON = """
        {"schema":1,"id":"w9","kind":"text","text":"hi","createdAt":400,"updatedAt":500,\
        "pinned":false,"origin":{"deviceId":"dev-b","platform":"mac"},"deleted":false}
        """
        let oldRecord = try! JSONDecoder().decode(SyncClipRecord.self, from: Data(oldRecordJSON.utf8))
        check("snippet sync in: a record without the key decodes nil",
              oldRecord.isSnippet == nil)
        check("snippet sync in: a record without the key lands unmarked",
              !clipItem(from: oldRecord).isSnippet)
        let snippetBack = clipItem(from: snippetRecord)
        check("snippet sync: the round trip preserves the flag and text",
              snippetBack.isSnippet && snippetBack.text == "hello")
        let snippetItemData = try! JSONEncoder().encode(snippetClip)
        let snippetItemBack = try! JSONDecoder().decode(ClipItem.self, from: snippetItemData)
        check("snippet history: the flag survives a local encode/decode",
              snippetItemBack.isSnippet)
        let oldItemJSON = """
        {"id":"old1","kind":"text","text":"hi","createdAt":42,"pinned":false}
        """
        let oldItem = try! JSONDecoder().decode(ClipItem.self, from: Data(oldItemJSON.utf8))
        check("snippet history: a file without the key decodes unmarked",
              !oldItem.isSnippet)
        check("render key: snippet toggle rebuilds",
              keyVariant { $0.isSnippet = true } != baseKey)

        // Protected rooms — the vault crypto, pinned to the
        // SHARED test vector the phone implements too: the
        // same passphrase, salt and nonce must produce the
        // same key and the same ciphertext on both devices,
        // or nothing the phone protects can ever be read
        // here (and vice versa).
        let vectorSalt = Data(repeating: 0x07, count: 16)
        checkEqual("protected: vector salt base64",
                   vectorSalt.base64EncodedString(), "BwcHBwcHBwcHBwcHBwcHBw==")
        let vectorKey = vaultDeriveKey(passphrase: "correct horse battery staple",
                                       salt: vectorSalt, iterations: 1000)
        check("protected: key derivation succeeds", vectorKey != nil)
        checkEqual("protected: PBKDF2-HMAC-SHA256 vector",
                   vectorKey.map { vaultHex($0) },
                   "ad95c12f53f02b757889826b15237fd9abb0e8e6f7341b1259c9238df982873c")
        // The pure-Swift fallback must agree with the
        // CommonCrypto path, bit for bit.
        checkEqual("protected: PBKDF2 fallback agrees",
                   vaultHex(pbkdf2SHA256Fallback(passphrase: Data("correct horse battery staple".utf8),
                                                 salt: vectorSalt, iterations: 1000)),
                   "ad95c12f53f02b757889826b15237fd9abb0e8e6f7341b1259c9238df982873c")
        let vectorNonce = Data(repeating: 0x03, count: 12)
        checkEqual("protected: vector nonce base64",
                   vectorNonce.base64EncodedString(), "AwMDAwMDAwMDAwMD")
        let vectorCT = vectorKey.flatMap {
            vaultEncrypt(key: $0, nonce: vectorNonce, plaintext: Data("{\"text\":\"hunter2\"}".utf8))
        }
        checkEqual("protected: AES-256-GCM vector",
                   vectorCT?.base64EncodedString(),
                   "MEjyPziWvBqRPdg2VIRHNwkG+S9+1Ta/8PtsgZXJ+z+SQA==")
        let vectorBack = vectorKey.flatMap { k in
            vectorCT.flatMap { vaultDecrypt(key: k, nonce: vectorNonce, ciphertext: $0) }
        }
        checkEqual("protected: the vector decrypts back",
                   vectorBack.map { String(data: $0, encoding: .utf8) ?? "" },
                   "{\"text\":\"hunter2\"}")
        check("protected: a wrong key fails the GCM tag",
              vaultDecrypt(key: Data(repeating: 0x09, count: 32),
                           nonce: vectorNonce, ciphertext: vectorCT ?? Data()) == nil)
        check("protected: a tampered ciphertext fails the GCM tag",
              vaultDecrypt(key: vectorKey ?? Data(),
                           nonce: vectorNonce,
                           ciphertext: Data(repeating: 0x00, count: (vectorCT ?? Data()).count)) == nil)

        // The envelope: content out, content back.
        let vectorEnvelope = SyncProtectedEnvelope(
            v: 1, room: "sensitive", kdfSalt: vectorSalt.base64EncodedString(), iter: 1000,
            nonce: vectorNonce.base64EncodedString(), ct: vectorCT?.base64EncodedString() ?? "",
            blob: nil)
        checkEqual("protected: content decrypts to its text",
                   vaultDecryptContent(envelope: vectorEnvelope, key: vectorKey ?? Data())?.text,
                   "hunter2")
        check("protected: content refuses a wrong key",
              vaultDecryptContent(envelope: vectorEnvelope,
                                  key: Data(repeating: 0x09, count: 32)) == nil)
        checkEqual("protected: verify-against-record returns the key",
                   vaultVerifyAgainstRecord(passphrase: "correct horse battery staple",
                                            envelope: vectorEnvelope).map { vaultHex($0) },
                   "ad95c12f53f02b757889826b15237fd9abb0e8e6f7341b1259c9238df982873c")
        check("protected: verify-against-record refuses a wrong passphrase",
              vaultVerifyAgainstRecord(passphrase: "Tr0ub4dor&3", envelope: vectorEnvelope) == nil)

        // The check value: an empty vault can still verify
        // a passphrase — the right one opens it, a wrong
        // one does not.
        let madeCheck = vaultMakeCheck(passphrase: "correct horse battery staple",
                                       salt: vectorSalt, iterations: 1000, nonce: vectorNonce)
        check("protected: check value is built", madeCheck != nil)
        if let madeCheck {
            checkEqual("protected: the check value verifies the right passphrase",
                       vaultVerifyCheck(passphrase: "correct horse battery staple",
                                        check: madeCheck.check).map { vaultHex($0) },
                       "ad95c12f53f02b757889826b15237fd9abb0e8e6f7341b1259c9238df982873c")
            check("protected: the check value refuses a wrong passphrase",
                  vaultVerifyCheck(passphrase: "wrong horse", check: madeCheck.check) == nil)
        }

        // The wire shape: a protected record carries the
        // envelope and NO content; an ordinary record
        // carries no envelope key at all.
        let blobSHA = String(repeating: "a", count: 64)
        let protectedWireJSON = """
        {"schema":1,"id":"p1","kind":"image","createdAt":400,"updatedAt":500,\
        "pinned":false,"board":null,\
        "origin":{"deviceId":"dev-b","platform":"ios"},"deleted":false,\
        "protected":{"v":1,"room":"private","kdfSalt":"BwcHBwcHBwcHBwcHBwcHBw==",\
        "iter":210000,"nonce":"AwMDAwMDAwMDAwMD","ct":"AAAA",\
        "blob":{"sha256":"\(blobSHA)","ext":"png","size":12345,"nonce":"AwMDAwMDAwMDAwMD"}}}
        """
        let protectedWire = try! JSONDecoder().decode(SyncClipRecord.self,
                                                      from: Data(protectedWireJSON.utf8))
        check("protected wire: the envelope decodes",
              protectedWire.protected?.room == "private" && protectedWire.protected?.iter == 210000)
        check("protected wire: the blob decodes",
              protectedWire.protected?.blob?.sha256 == blobSHA
                  && protectedWire.protected?.blob?.size == 12345
                  && protectedWire.protected?.blob?.ext == "png")
        check("protected wire: content keys stay absent",
              protectedWire.text == nil && protectedWire.image == nil && protectedWire.board == nil)
        check("protected wire: an ordinary record has no envelope", outRecord.protected == nil)
        let ordinaryObj = (try! JSONSerialization.jsonObject(with: pushData)) as? [String: Any]
        let ordinaryClip = (ordinaryObj?["clips"] as? [[String: Any]])?.first
        check("protected wire: an ordinary record omits the protected key",
              ordinaryClip?["protected"] == nil)
        let protectedPushData = try! JSONEncoder().encode(SyncPushRequest(clips: [protectedWire]))
        let protectedPushObj = (try! JSONSerialization.jsonObject(with: protectedPushData)) as? [String: Any]
        let protectedPushedClip = (protectedPushObj?["clips"] as? [[String: Any]])?.first
        check("protected wire: an encoded protected record carries the envelope",
              (protectedPushedClip?["protected"] as? [String: Any])?["room"] as? String == "private")

        // Routing: where a pulled record goes.
        var heldRecord = wireRecord(id: "held-1")
        heldRecord.protected = vectorEnvelope
        var heldTombstone = wireRecord(id: "held-1")
        heldTombstone.deleted = true
        checkEqual("protected route: a protected record is held",
                   protectedRoute(record: heldRecord, heldIDs: []), .store)
        checkEqual("protected route: an ordinary record flows normally",
                   protectedRoute(record: wireRecord(id: "x"), heldIDs: []), .normal)
        checkEqual("protected route: unprotecting ends the hold and flows normally",
                   protectedRoute(record: wireRecord(id: "held-1"), heldIDs: ["held-1"]),
                   .removeAndNormal)
        checkEqual("protected route: a tombstone for a held id clears the hold",
                   protectedRoute(record: heldTombstone, heldIDs: ["held-1"]),
                   .protectedTombstone)
        checkEqual("protected route: a tombstone for an unheld id is ordinary",
                   protectedRoute(record: heldTombstone, heldIDs: []), .ordinaryTombstone)

        // The protected store: LWW holds, tombstones,
        // unprotects, the Sensitive expiry, persistence.
        let protectedDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipkeep-protected-tests-\(UUID().uuidString)")
        let pstore = ProtectedStore(directory: protectedDir)
        func protectedRec(id: String, room: String, updatedAt: Double,
                          createdAt: Double = 400) -> SyncClipRecord {
            var r = wireRecord(id: id, updatedAt: updatedAt)
            r.createdAt = createdAt
            var env = vectorEnvelope
            env.room = room
            r.protected = env
            return r
        }
        check("protected store: an upsert holds the clip",
              pstore.upsert(record: protectedRec(id: "ps1", room: "private", updatedAt: 500)))
        checkEqual("protected store: the held clip keeps its room",
                   pstore.clipsByID["ps1"]?.room, "private")
        check("protected store: an older update loses LWW",
              !pstore.upsert(record: protectedRec(id: "ps1", room: "private", updatedAt: 450)))
        check("protected store: a newer update wins LWW",
              pstore.upsert(record: protectedRec(id: "ps1", room: "private", updatedAt: 600)))
        checkEqual("protected store: the winner's updatedAt is held",
                   pstore.clipsByID["ps1"]?.updatedAt, 600)
        pstore.remove(id: "ps1")
        check("protected store: a removal ends the hold", pstore.clipsByID["ps1"] == nil)

        // Sensitive expiry: createdAt + 24h, and only the
        // Sensitive room expires.
        let expiryNow = 1_700_000_000.0
        _ = pstore.upsert(record: protectedRec(id: "old-secret", room: "sensitive",
                                               updatedAt: 500, createdAt: expiryNow - 25 * 60 * 60))
        _ = pstore.upsert(record: protectedRec(id: "fresh-secret", room: "sensitive",
                                               updatedAt: 500, createdAt: expiryNow - 60 * 60))
        _ = pstore.upsert(record: protectedRec(id: "old-media", room: "private",
                                               updatedAt: 500, createdAt: expiryNow - 25 * 60 * 60))
        check("protected expiry: 25h-old sensitive is expired",
              protectedSensitiveExpired(createdAt: expiryNow - 25 * 60 * 60, now: expiryNow))
        check("protected expiry: 1h-old sensitive is not",
              !protectedSensitiveExpired(createdAt: expiryNow - 60 * 60, now: expiryNow))
        checkEqual("protected expiry: the purge drops exactly the expired sensitive clip",
                   pstore.purgeExpiredSensitive(now: expiryNow), 1)
        check("protected expiry: the fresh sensitive and the old private clip survive",
              pstore.clipsByID["fresh-secret"] != nil && pstore.clipsByID["old-media"] != nil)

        // Local delete: the clip goes, a content-free
        // tombstone waits for its push.
        pstore.deleteLocally(id: "old-media", at: 900)
        check("protected delete: the clip leaves the hold", pstore.clipsByID["old-media"] == nil)
        check("protected delete: a pending tombstone is recorded",
              pstore.pendingTombstones["old-media"]?.updatedAt == 900)
        if let stone = pstore.pendingTombstones["old-media"] {
            let tombRecord = syncProtectedTombstoneRecord(id: "old-media", stone: stone,
                                                          deviceID: "this-mac")
            check("protected delete: the tombstone record is a bare delete",
                  tombRecord.deleted && tombRecord.protected == nil
                      && tombRecord.text == nil && tombRecord.updatedAt == 900)
        }
        pstore.clearPendingTombstone(id: "old-media")
        check("protected delete: an answered tombstone clears",
              pstore.pendingTombstones["old-media"] == nil)

        // Persistence: a second store over the same folder
        // sees the same holds and the same check value. (A
        // private clip carries this check — a sensitive
        // one would be purged by the reload's own expiry
        // sweep, its fixture dates being what they are.)
        _ = pstore.upsert(record: protectedRec(id: "persist-media", room: "private", updatedAt: 500))
        if let madeCheck { pstore.setCheck(madeCheck.check) }
        let pstoreReloaded = ProtectedStore(directory: protectedDir)
        check("protected store: holds survive a reload",
              pstoreReloaded.clipsByID["persist-media"]?.room == "private"
                  && pstoreReloaded.clipsByID["persist-media"]?.updatedAt == 500)
        check("protected store: the check value survives a reload",
              pstoreReloaded.check == pstore.check && pstoreReloaded.check != nil)
        try? FileManager.default.removeItem(at: protectedDir)

        // Protected media display (Dec 10, 2026): private
        // video/document records arrive as wire kind
        // "file" with blob ext "bin"; the true kind, name,
        // ext, duration and plaintext digest live inside
        // the sealed content. Classification, extension
        // derivation, blob decryption and the plaintext
        // digest check are pure and pinned here.
        let videoContentJSON = """
        {"kind":"video","name":"holiday.mov","ext":"mov","duration":42.5,\
        "file":{"name":"holiday.mov","size":999,"bytesSynced":true}}
        """
        let videoContent = try! JSONDecoder().decode(
            ProtectedContent.self, from: Data(videoContentJSON.utf8))
        checkEqual("protected media: sealed kind classifies video despite bin blob",
                   protectedMediaKind(kind: "file", content: videoContent, blobExt: "bin"),
                   .video)
        checkEqual("protected media: document ext classifies document",
                   protectedMediaKind(kind: "file",
                                      content: ProtectedContent(text: nil, linkTitle: nil,
                                                                ocrText: nil, image: nil,
                                                                file: nil, kind: nil,
                                                                name: "report.pdf", ext: "pdf"),
                                      blobExt: "bin"),
                   .document)
        checkEqual("protected media: image ext classifies image",
                   protectedMediaKind(kind: "image", content: nil, blobExt: "png"),
                   .image)
        checkEqual("protected media: bin blob alone classifies nothing",
                   protectedMediaKind(kind: "text", content: nil, blobExt: "bin"),
                   .none)
        checkEqual("protected media: unknown ext on a file opens as document",
                   protectedMediaKind(kind: "file",
                                      content: ProtectedContent(text: nil, linkTitle: nil,
                                                                ocrText: nil, image: nil,
                                                                file: nil, kind: nil,
                                                                name: "archive.xyz123", ext: "xyz123"),
                                      blobExt: "bin"),
                   .document)
        checkEqual("protected media: true extension from content ext",
                   protectedMediaExtension(content: videoContent, fallback: "mp4"), "mov")
        checkEqual("protected media: extension falls back to the name",
                   protectedMediaExtension(
                       content: ProtectedContent(text: nil, linkTitle: nil, ocrText: nil,
                                                 image: nil, file: nil, kind: nil,
                                                 name: "notes.PDF"),
                       fallback: "bin"),
                   "pdf")
        checkEqual("protected media: traversal ext is refused",
                   protectedSafeExtension("../../etc/passwd", fallback: "bin"), "bin")
        checkEqual("protected media: dotted ext is cleaned",
                   protectedSafeExtension(".MP4", fallback: "bin"), "mp4")

        // Blob decryption: ciphertext digest first, then
        // the GCM tag; the plaintext digest after.
        if let key = vectorKey {
            let mediaPlain = Data("fake-video-bytes".utf8)
            let mediaNonce = Data(repeating: 0x05, count: 12)
            if let mediaCT = vaultEncrypt(key: key, nonce: mediaNonce, plaintext: mediaPlain) {
                let mediaBlob = SyncProtectedBlob(sha256: sha256Hex(mediaCT), ext: "bin",
                                                  size: mediaCT.count,
                                                  nonce: mediaNonce.base64EncodedString())
                checkEqual("protected media: blob decrypts under the vault key",
                           vaultDecryptBlob(blob: mediaBlob, key: key, ciphertext: mediaCT),
                           mediaPlain)
                check("protected media: a substituted download fails the digest",
                      vaultDecryptBlob(blob: mediaBlob, key: key,
                                       ciphertext: Data("other-bytes".utf8)) == nil)
                check("protected media: a wrong key fails the blob GCM tag",
                      vaultDecryptBlob(blob: mediaBlob,
                                       key: Data(repeating: 0x09, count: 32),
                                       ciphertext: mediaCT) == nil)
                let digestContent = ProtectedContent(
                    text: nil, linkTitle: nil, ocrText: nil, image: nil, file: nil,
                    kind: "video", name: "holiday.mov", ext: "mov",
                    sha256: sha256Hex(mediaPlain))
                check("protected media: plaintext digest matches",
                      protectedPlaintextDigestMatches(content: digestContent,
                                                      plaintext: mediaPlain))
                check("protected media: plaintext digest mismatch is refused",
                      !protectedPlaintextDigestMatches(content: digestContent,
                                                       plaintext: Data("tampered".utf8)))
                check("protected media: no digest on record, nothing to refuse",
                      protectedPlaintextDigestMatches(content: videoContent,
                                                      plaintext: mediaPlain))
            } else {
                check("protected media: blob fixture encrypts", false)
            }
        }

        // Smart Boards (Dec 10, 2026) — the matcher the
        // phone implements in smartboard.ts: board names
        // match on their core name (emoji/symbols stripped),
        // sources match by identity then domain stem, and
        // the insert funnel files a boardless clip under
        // the board its source names.
        checkEqual("smartboard: emoji stripped from the board key",
                   normalizeBoardKey("Instagram 📸"), "instagram")
        checkEqual("smartboard: laptop board key",
                   normalizeBoardKey("Laptop 💻"), "laptop")
        checkEqual("smartboard: emoji-only name keys to nothing",
                   normalizeBoardKey("📸"), "")
        checkEqual("smartboard: instagram.com stems to instagram",
                   smartBoardDomainStem("https://www.instagram.com/p/ABC123/"), "instagram")
        checkEqual("smartboard: instagr.am aliases to instagram",
                   smartBoardDomainStem("https://instagr.am/p/x"), "instagram")
        checkEqual("smartboard: youtu.be aliases to youtube",
                   smartBoardDomainStem("https://youtu.be/abc123"), "youtube")
        checkEqual("smartboard: co.uk registrable is the third label",
                   smartBoardDomainStem("https://www.bbc.co.uk/news/1"), "bbc")
        checkEqual("smartboard: bundle id reduces to its app stem",
                   smartBoardSourceKeys(sourceApp: nil, sourceId: "com.instagram.android").first,
                   "instagram")
        let sbBoards = ["Instagram 📸", "Laptop 💻"]
        checkEqual("smartboard: an instagram link files under the emoji board",
                   smartBoardMatch(sourceApp: "Safari", sourceId: "com.apple.Safari",
                                   text: "https://www.instagram.com/p/ABC123/", boards: sbBoards),
                   "Instagram 📸")
        checkEqual("smartboard: a source-tagged image files by identity",
                   smartBoardMatch(sourceApp: "Instagram", sourceId: nil, text: nil, boards: sbBoards),
                   "Instagram 📸")
        check("smartboard: a non-matching source files nowhere",
              smartBoardMatch(sourceApp: "WhatsApp", sourceId: nil, text: "hello", boards: sbBoards) == nil)
        check("smartboard: no matching board exists → no filing, no creation",
              smartBoardMatch(sourceApp: nil, sourceId: nil,
                              text: "https://www.instagram.com/p/x/", boards: ["Laptop 💻"]) == nil)
        checkEqual("smartboard: case difference still matches, board keeps its spelling",
                   smartBoardMatch(sourceApp: "INSTAGRAM", sourceId: nil, text: nil, boards: ["instagram"]),
                   "instagram")

        // The insert funnel itself: a boardless capture is
        // filed; a capture already carrying a board is left
        // exactly where the user put it.
        let sbStore = ClipStore()
        sbStore.boards = ["Instagram 📸", "Laptop 💻"]
        let sbNow = Date().timeIntervalSince1970
        sbStore.insert(ClipItem(id: "sb-link", kind: "text",
                                text: "https://www.instagram.com/p/smartboard-funnel/",
                                imageFile: nil, createdAt: sbNow, pinned: false, filePath: nil,
                                sourceApp: "Safari", sourceBundleID: "com.apple.Safari",
                                ocrText: nil, board: nil, contentHash: nil))
        checkEqual("smartboard: insert files an instagram link under Instagram 📸",
                   sbStore.items.first { $0.id == "sb-link" }?.board, "Instagram 📸")
        sbStore.insert(ClipItem(id: "sb-manual", kind: "text",
                                text: "https://www.instagram.com/p/smartboard-manual/",
                                imageFile: nil, createdAt: sbNow + 1, pinned: false, filePath: nil,
                                sourceApp: "Safari", sourceBundleID: "com.apple.Safari",
                                ocrText: nil, board: "Laptop 💻", contentHash: nil))
        checkEqual("smartboard: insert never moves a manually filed clip",
                   sbStore.items.first { $0.id == "sb-manual" }?.board, "Laptop 💻")
        sbStore.boards = []


        // Device linking v1 — pinned test vectors from
        // the shipped Android contract
        // (clipkeep-mobile docs/DEVICE-LINKING.md;
        // device-linking-vectors.json in this repo).
        // Identity secrets 32x0x11 (A) / 32x0x22 (B),
        // ephemeral secrets 32x0x33 / 32x0x44, nonces
        // 16x0x55 / 16x0x66, code K7QX-4MNP.
        // A = listener/code shower, B = connector.
        checkEqual("link: word list has 256 words", linkConfirmWordList.count, 256)
        checkEqual("link: word list words are unique",
                   Set(linkConfirmWordList).count, 256)
        checkEqual("link: word list SHA-256 (newline-joined)",
                   sha256Hex(Data(linkConfirmWordList.joined(separator: "\n").utf8)),
                   "4b4f33808e8aa176e367c035dcf82feb2505569d63c2b34bd265fe92057cbef5")
        checkEqual("link: default manual port", linkDefaultPort, 47831)
        let linkAId = LinkIdentity(rawPrivateKey: Data(repeating: 0x11, count: 32))
        let linkBId = LinkIdentity(rawPrivateKey: Data(repeating: 0x22, count: 32))
        check("link: vector identities construct", linkAId != nil && linkBId != nil)
        if let linkAId, let linkBId {
            checkEqual("link: A identity pubkey", linkHex(linkAId.publicKeyData),
                       "d04ab232742bb4ab3a1368bd4615e4e6d0224ab71a016baf8520a332c9778737")
            checkEqual("link: B identity pubkey", linkHex(linkBId.publicKeyData),
                       "a09aa5f47a6759802ff955f8dc2d2a14a5c99d23be97f864127ff9383455a4f0")
            checkEqual("link: A device id", linkAId.deviceID, "10ba682c8ad13513")
            checkEqual("link: B device id", linkBId.deviceID, "1325b850c2871916")
            let linkAEph = try! Curve25519.KeyAgreement.PrivateKey(
                rawRepresentation: Data(repeating: 0x33, count: 32))
            let linkBEph = try! Curve25519.KeyAgreement.PrivateKey(
                rawRepresentation: Data(repeating: 0x44, count: 32))
            let linkTranscriptValue = linkTranscript(
                aIdentityPub: linkAId.publicKeyData,
                bIdentityPub: linkBId.publicKeyData,
                aEphemeralPub: linkAEph.publicKey.rawRepresentation,
                bEphemeralPub: linkBEph.publicKey.rawRepresentation,
                aNonce: Data(repeating: 0x55, count: 16),
                bNonce: Data(repeating: 0x66, count: 16))
            checkEqual("link: transcript", linkHex(linkTranscriptValue),
                       "56f7feeb90b36d1d735dbaeb99fdc2327ce69d91235c92d6663d8ad8635dbf85")
            checkEqual("link: confirm words",
                       linkConfirmWords(transcript: linkTranscriptValue),
                       ["wagon", "yardstick", "fret", "lathe"])
            let linkShared = linkSharedSecret(
                ephemeralPrivate: linkAEph,
                peerEphemeralPub: linkBEph.publicKey.rawRepresentation)
            let linkSharedB = linkSharedSecret(
                ephemeralPrivate: linkBEph,
                peerEphemeralPub: linkAEph.publicKey.rawRepresentation)
            checkEqual("link: shared secret agrees both ways",
                       linkShared.map(linkHex), linkSharedB.map(linkHex))
            if let linkShared {
                let linkKey = linkSessionKey(sharedSecret: linkShared,
                                             transcript: linkTranscriptValue)
                checkEqual("link: session key", linkHex(linkKey),
                           "06852748b3254e402f23dd8bd11debe1a193b8f2f4e9eee402f6ea446fbd3a7e")
                let linkProof = linkCodeProof(code: "K7QX4MNP",
                                              transcript: linkTranscriptValue)
                checkEqual("link: code proof", linkHex(linkProof),
                           "f8b29e261e6540d5673cb0305a35bbf12366d88e2c86dcc07efc3ba0924593bd")
                check("link: code proof verifies",
                      linkCodeProofMatches(proof: linkProof, code: "K7QX4MNP",
                                           transcript: linkTranscriptValue))
                check("link: wrong code proof refused",
                      !linkCodeProofMatches(proof: linkProof, code: "K7QX4MNQ",
                                            transcript: linkTranscriptValue))
                // CryptoKit's Ed25519 signing is randomized,
                // so the Mac cannot reproduce the pinned
                // (deterministic, Android/Node) signature
                // byte-for-byte — it produces a different
                // valid signature each time, and peers only
                // verify. Assert that shape here, and below
                // that the pinned signature itself verifies
                // against A's key (cross-platform proof).
                let linkASig = linkAId.sign(linkTranscriptValue)
                checkEqual("link: A confirm signature is 64 bytes",
                           linkASig?.count, 64)
                check("link: A confirm signature verifies under A",
                      linkASig.map {
                          LinkIdentity.verify(
                            signature: $0, message: linkTranscriptValue,
                            publicKey: linkAId.publicKeyData)
                      } ?? false)
                check("link: A confirm signature refused under B",
                      !(linkASig.map {
                          LinkIdentity.verify(
                            signature: $0, message: linkTranscriptValue,
                            publicKey: linkBId.publicKeyData)
                      } ?? true))
                check("link: confirm signature verifies",
                      LinkIdentity.verify(
                        signature: linkData(fromHex: "1365ac904c657057c3d80fa5297e717c22e4a566648f03212a50d3e2d663f6e8299b1a8aa50a74c1ea1baee4c545b943ac08a97385869206fae1e203e10d4b0e")!,
                        message: linkTranscriptValue,
                        publicKey: linkAId.publicKeyData))
                check("link: confirm signature refused for other key",
                      !LinkIdentity.verify(
                        signature: linkData(fromHex: "1365ac904c657057c3d80fa5297e717c22e4a566648f03212a50d3e2d663f6e8299b1a8aa50a74c1ea1baee4c545b943ac08a97385869206fae1e203e10d4b0e")!,
                        message: linkTranscriptValue,
                        publicKey: linkBId.publicKeyData))
                // A->B frame 0, plaintext {"t":"proofOk"}:
                // the pinned ciphertext+tag, with the
                // direction/counter nonce prepended on the
                // wire (combined form).
                let linkSealed = linkSealFrame(
                    plaintext: Data("{\"t\":\"proofOk\"}".utf8),
                    sessionKey: linkKey, transcript: linkTranscriptValue,
                    directionTag: 1, counter: 0)
                checkEqual("link: sealed frame (nonce + pinned ciphertext)",
                           linkSealed.map(linkHex),
                           "000000010000000000000000"
                               + "0e62f1896212cb5cc6c3a42235913e953d92e9130cb1af2ff903d28909c567")
                if let linkSealed {
                    checkEqual("link: frame opens",
                               linkOpenFrame(sealed: linkSealed, sessionKey: linkKey,
                                             transcript: linkTranscriptValue,
                                             directionTag: 1, counter: 0),
                               Data("{\"t\":\"proofOk\"}".utf8))
                    check("link: frame refused at wrong counter (replay)",
                          linkOpenFrame(sealed: linkSealed, sessionKey: linkKey,
                                        transcript: linkTranscriptValue,
                                        directionTag: 1, counter: 1) == nil)
                    check("link: frame refused in wrong direction (reflection)",
                          linkOpenFrame(sealed: linkSealed, sessionKey: linkKey,
                                        transcript: linkTranscriptValue,
                                        directionTag: 2, counter: 0) == nil)
                    var linkTampered = linkSealed
                    linkTampered[linkTampered.count - 1] ^= 0xFF
                    check("link: tampered frame refused",
                          linkOpenFrame(sealed: linkTampered, sessionKey: linkKey,
                                        transcript: linkTranscriptValue,
                                        directionTag: 1, counter: 0) == nil)
                }
            }
        }

        // Pairing code state machine: expiry, burn after
        // three wrong tries, single use.
        checkEqual("link: code normalizes", linkNormalizeCode(" abcd-efgh "), "ABCDEFGH")
        checkEqual("link: code drops ambiguous chars",
                   linkNormalizeCode("AB0O1I"), "AB")
        checkEqual("link: code displays grouped", linkDisplayCode("ABCDEFGH"), "ABCD-EFGH")
        checkEqual("link: QR payload",
                   linkQRPayload(code: "ABCDEFGH", deviceID: "abc123"),
                   "clipkeep://link?code=ABCD-EFGH&id=abc123")
        checkEqual("link: code from bytes",
                   linkCode(fromRandomBytes: [0, 1, 2, 3, 4, 5, 6, 7]), "ABCDEFGH")
        check("link: code bytes can run out",
              linkCode(fromRandomBytes: [255, 254]) == nil)
        var linkCodeState = LinkPairingCode(normalized: "ABCDEFGH", now: 1000)
        checkEqual("link: wrong code, two tries left",
                   linkCodeState.attempt(proofMatches: false, now: 1001),
                   .wrong(attemptsLeft: 2))
        checkEqual("link: wrong code, one try left",
                   linkCodeState.attempt(proofMatches: false, now: 1002),
                   .wrong(attemptsLeft: 1))
        checkEqual("link: third wrong try burns the code",
                   linkCodeState.attempt(proofMatches: false, now: 1003),
                   .burned)
        checkEqual("link: burned code refuses even the right proof",
                   linkCodeState.attempt(proofMatches: true, now: 1004),
                   .burned)
        var linkCodeState2 = LinkPairingCode(normalized: "ABCDEFGH", now: 1000)
        checkEqual("link: right code accepted inside five minutes",
                   linkCodeState2.attempt(proofMatches: true, now: 1299),
                   .accepted)
        checkEqual("link: code is single use",
                   linkCodeState2.attempt(proofMatches: true, now: 1300),
                   .alreadyUsed)
        var linkCodeState3 = LinkPairingCode(normalized: "ABCDEFGH", now: 1000)
        checkEqual("link: code expires at five minutes",
                   linkCodeState3.attempt(proofMatches: true, now: 1300),
                   .expired)

        // Frame buffer: split chunks, coalesced frames,
        // oversize refusal.
        var linkBuffer = LinkFrameBuffer()
        let linkWire = linkLengthPrefixed(Data("hello".utf8))
            + linkLengthPrefixed(Data("world!".utf8))
        checkEqual("link: partial frame yields nothing",
                   linkBuffer.append(linkWire.prefix(6)).count, 0)
        let linkFrames = linkBuffer.append(linkWire.dropFirst(6))
        checkEqual("link: coalesced frames split",
                   linkFrames, [Data("hello".utf8), Data("world!".utf8)])
        var linkBigBuffer = LinkFrameBuffer()
        _ = linkBigBuffer.append(Data([0xFF, 0xFF, 0xFF, 0xFF]))
        check("link: oversize frame is a violation", linkBigBuffer.violated)

        // Digest diff: LWW, hash tiebreak, tombstones.
        func linkEntry(_ id: String, _ updated: Double,
                       deleted: Bool = false, hash: String) -> LinkDigestEntry {
            LinkDigestEntry(id: id, updatedAt: updated, deleted: deleted, hash: hash)
        }
        let linkLocal = [linkEntry("a", 10, hash: "aa"),
                         linkEntry("b", 10, hash: "bb"),
                         linkEntry("c", 10, hash: "cc"),
                         linkEntry("d", 20, deleted: true, hash: "dd")]
        let linkRemote = [linkEntry("a", 11, hash: "aa"),
                          linkEntry("b", 9, hash: "zz"),
                          linkEntry("c", 10, hash: "cd"),
                          linkEntry("d", 10, hash: "dd"),
                          linkEntry("e", 1, hash: "ee"),
                          linkEntry("f", 5, deleted: true, hash: "ff")]
        checkEqual("link: want = newer, tie-winner, missing, tombstone",
                   Set(linkWantIDs(local: linkLocal, remote: linkRemote)),
                   Set(["a", "c", "e", "f"]))
        check("link: older live copy never resurrects a tombstone",
              !linkWantIDs(local: linkLocal, remote: linkRemote).contains("d"))
        let linkSampleRecord = SyncClipRecord(
            schema: 1, id: "x", kind: "text", text: "hi", linkTitle: nil,
            image: nil, ocrText: nil, file: nil, sourceApp: nil, sourceId: nil,
            createdAt: 1, updatedAt: 10, pinned: false, board: nil,
            origin: SyncOrigin(deviceId: "dev", platform: "mac"),
            deleted: false, rev: 7, serverUpdatedAt: 99)
        var linkSampleRecordClean = linkSampleRecord
        linkSampleRecordClean.rev = nil
        linkSampleRecordClean.serverUpdatedAt = nil
        checkEqual("link: canonical hash ignores server fields",
                   linkRecordHash(linkSampleRecord), linkRecordHash(linkSampleRecordClean))
        check("link: apply newer record",
              linkShouldApply(incoming: linkSampleRecord,
                              local: linkEntry("x", 9, hash: "zz")))
        check("link: refuse older record",
              !linkShouldApply(incoming: linkSampleRecord,
                               local: linkEntry("x", 11, hash: "aa")))
        check("link: apply record we do not hold",
              linkShouldApply(incoming: linkSampleRecord, local: nil))

        // Canonical JSON hashing (Android canonicalJson):
        // sorted keys at every depth, board:null present,
        // integers without a decimal point, no whitespace.
        checkEqual("link: canonical record JSON",
                   linkCanonicalRecordData(linkSampleRecord).map {
                       String(decoding: $0, as: UTF8.self)
                   },
                   "{\"board\":null,\"createdAt\":1,\"deleted\":false,\"id\":\"x\",\"kind\":\"text\",\"origin\":{\"deviceId\":\"dev\",\"platform\":\"mac\"},\"pinned\":false,\"schema\":1,\"text\":\"hi\",\"updatedAt\":10}")
        let linkNested: [String: Any] = ["b": ["d": 1, "c": [true, NSNull()] as [Any]] as [String: Any], "a": "x/y"]
        checkEqual("link: canonical JSON sorts nested keys",
                   linkCanonicalJSON(linkNested),
                   "{\"a\":\"x/y\",\"b\":{\"c\":[true,null],\"d\":1}}")
        check("link: wire object carries board null",
              linkRecordJSONObject(linkSampleRecord)?["board"] is NSNull)
        check("link: wire object strips server fields",
              linkRecordJSONObject(linkSampleRecord)?["rev"] == nil)

        // Record validation mirroring Android isLinkRecord.
        check("link: ordinary record valid", linkRecordIsValid(linkSampleRecord))
        var linkProtectedRecord = linkSampleRecord
        linkProtectedRecord.text = nil
        linkProtectedRecord.protected = SyncProtectedEnvelope(
            v: 1, room: "private", kdfSalt: "c2FsdA==", iter: 210000,
            nonce: "bm9uY2U=", ct: "Y2lwaGVy", blob: nil)
        check("link: sealed protected record valid",
              linkRecordIsValid(linkProtectedRecord))
        var linkLeakyRecord = linkProtectedRecord
        linkLeakyRecord.text = "plaintext"
        check("link: protected record with plaintext rejected",
              !linkRecordIsValid(linkLeakyRecord))
        check("link: raw protected record with text key rejected",
              !linkRawRecordIsValid(["board": NSNull(), "protected": ["v": 1],
                                     "text": "plaintext", "deleted": false]))
        check("link: raw record without board key rejected",
              !linkRawRecordIsValid(["id": "x"]))
        check("link: raw record with unknown key rejected",
              !linkRawRecordIsValid(["board": NSNull(), "rev": 3]))

        // Chunked lists (`more` flags): empty is one
        // chunk; slices respect the cap.
        checkEqual("link: empty list is one chunk",
                   linkChunks([Int](), size: 400), [[]])
        checkEqual("link: chunks slice at cap",
                   linkChunks(Array(0 ..< 5), size: 2),
                   [[0, 1], [2, 3], [4]])
        checkEqual("link: record batches cap at 50",
                   linkRecordBatches(Array(repeating: linkSampleRecord, count: 51))
                       .map { $0.count },
                   [50, 1])
        checkEqual("link: empty records is one empty batch",
                   linkRecordBatches([]).map { $0.count }, [0])

        // Peer store: pin, touch, unpair.
        let linkDefaults = UserDefaults(suiteName: "clipkeep-link-tests")!
        linkDefaults.removePersistentDomain(forName: "clipkeep-link-tests")
        let linkPeers = LinkPeerStore(defaults: linkDefaults)
        linkPeers.pin(LinkPinnedPeer(deviceID: "peer1", name: "Phone",
                                     platform: "android", publicKeyB64: "AAAA",
                                     lastSeen: 1, lastSync: nil))
        checkEqual("link: peer pinned", linkPeers.peers.count, 1)
        linkPeers.touch(deviceID: "peer1", synced: 42)
        checkEqual("link: peer lastSync touched",
                   linkPeers.peer(deviceID: "peer1")?.lastSync, 42)
        checkEqual("link: peers persist",
                   LinkPeerStore(defaults: linkDefaults).peers.count, 1)
        check("link: unpair removes the pin", linkPeers.unpair(deviceID: "peer1"))
        checkEqual("link: unpair leaves no peers", linkPeers.peers.count, 0)
        check("link: unpair of unknown peer is a no-op",
              !linkPeers.unpair(deviceID: "nope"))
        linkDefaults.removePersistentDomain(forName: "clipkeep-link-tests")

        print("—")
        if failedChecks == 0 {
            print("ALL \(totalChecks) CHECKS PASSED")
        } else {
            print("\(failedChecks) of \(totalChecks) CHECKS FAILED")
        }
        exit(failedChecks == 0 ? 0 : 1)
    }
}
