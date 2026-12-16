// ClipKeep — a small, private clipboard history manager for macOS.
// Menu bar app: remembers what you copy (text, images, files, colours),
// lets you search it — including the text inside images — file the
// keepers on pinboards, and paste anything back fast (click, ⌘1–⌘9,
// or a Paste Stack). History lives only on this Mac, in
// ~/Library/Application Support/ClipKeep. Items copied as
// concealed/transient (e.g. from password managers) are never recorded,
// and neither is anything copied while an excluded app is frontmost.

import Cocoa
import Carbon
import ApplicationServices
import Vision
import UniformTypeIdentifiers
import ImageIO
import CoreImage
import AuthenticationServices
import Security
import AVFoundation
import CryptoKit
import Network
#if canImport(CommonCrypto)
import CommonCrypto
#endif

// MARK: - Model

struct ClipItem: Codable {
    var id: String
    var kind: String          // "text", "image", "file" or "color"
    var text: String?         // text clips; hex string for colour clips
    var imageFile: String?    // PNG filename in the images folder (image clips)
    var createdAt: Double     // seconds since 1970
    var pinned: Bool
    // Added in v2 — all optional so v1 history files still decode.
    var filePath: String?     // file clips
    var sourceApp: String?    // app the clip was copied from
    var sourceBundleID: String?
    var ocrText: String?      // recognized text (image clips)
    var board: String?        // pinboard name, if filed
    var contentHash: String?  // image dedupe
    var linkTitle: String? = nil     // fetched page title (link clips)
    var linkImageFile: String? = nil // fetched preview image filename (link clips)
    var linkChecked: Bool? = nil     // a preview fetch has been attempted
    // Added in v2.17 (sync-ready) — optional so older files decode.
    var updatedAt: Double? = nil      // last change; nil = createdAt
    var originDevice: String? = nil   // device that created the clip
    var originPlatform: String? = nil // "mac" for clips born here
    // Added for the sync engine — optional for the same reason.
    // A pulled image clip's bytes arrive lazily: until they do,
    // these carry the cloud identity of the image (its SHA-256
    // and object key) so the card can ask for them on display.
    var remoteImageSHA256: String? = nil
    var remoteImageKey: String? = nil
    // A pulled file clip's name: the bytes stay on the device
    // that copied the file (v1 syncs file metadata only), so
    // there is no local path — but the card can still name it.
    var remoteFileName: String? = nil
    // Secret detection (v2.20.0): this clip's text matched
    // the secret detector (see detectSecret below) at
    // capture or at its last edit. A secret clip never
    // syncs, and — unless it is pinned or boarded — it
    // expires after its first paste or after 24 hours
    // (ClipStore's secret sweep). Persisted, so the flag
    // survives relaunch. Older history files have no key
    // for it: the custom init(from:) in the extension
    // below decodes it with decodeIfPresent ?? false —
    // the other late-added fields get the same tolerance
    // from being Optional, but this one must stay a plain
    // Bool, and a plain `= false` default does NOT make
    // synthesized decoding tolerate a missing key.
    var isSecret: Bool = false
    // Snippets (roadmap #8): a text/link clip marked as a
    // reusable template. Pasting it resolves its {placeholders}
    // first (see the snippet engine in the Text helpers). A
    // plain Bool like isSecret, decoded the same tolerant way —
    // older history files have no key for it. A secret clip is
    // never a snippet: the marking action refuses secrets (they
    // never sync, and a template's text is meant to travel).
    var isSnippet: Bool = false
    // The cached search haystack (perf audit F3): the four
    // fields a query matches against — text, ocrText,
    // sourceApp, filePath — lowercased once when the clip's
    // content last changed, instead of on every feed rebuild.
    // Derived, never persisted: it is deliberately absent
    // from CodingKeys below, so history files neither carry
    // it nor can resurrect a stale one; a decoded clip starts
    // with nil and the store rebuilds it on load. Kept as
    // four separate strings (not one joined string) because
    // the match test is per field — a joined string could
    // match a query across a field boundary and change which
    // clips a search returns.
    var searchHaystack: [String]? = nil

    // Every persisted field, listed so searchHaystack above
    // stays out of the history file. Adding a stored property
    // without adding it here is how a field becomes
    // write-only-by-accident — check this list when the model
    // grows.
    enum CodingKeys: String, CodingKey {
        case id, kind, text, imageFile, createdAt, pinned
        case filePath, sourceApp, sourceBundleID, ocrText, board, contentHash
        case linkTitle, linkImageFile, linkChecked
        case updatedAt, originDevice, originPlatform
        case remoteImageSHA256, remoteImageKey, remoteFileName
        case isSecret
        case isSnippet
    }

    var effectiveUpdatedAt: Double { updatedAt ?? createdAt }

    // Recompute the cached search haystack from the fields
    // it derives from. Called at every point those fields
    // are written: store insert, history load, the sync
    // wire mapping in, OCR arrival, and edit save — the
    // only in-place writes to the four fields in the app.
    mutating func refreshSearchHaystack() {
        searchHaystack = makeSearchHaystack(text: text, ocrText: ocrText,
                                            sourceApp: sourceApp, filePath: filePath)
    }

    // Re-run the secret detector over the clip's current
    // text (v2.20.0). Called at the same two points the
    // text is born or replaced: store insert (every
    // capture funnels through it) and edit save — so a
    // clip edited INTO a secret gains the flag, and one
    // edited back to ordinary text loses it.
    mutating func refreshSecretFlag() {
        refreshSecretFlag(detectionEnabled: true)
    }

    // The gated form (v2.20.0 round 2): the two flag
    // points pass the user's Detect toggle
    // (ClipKeepSecretDetection). Detection off, the flag
    // is left exactly as it is — a new clip stays
    // unflagged (its default), and a flag set while
    // detection was on survives until detection is back
    // on and the clip is re-evaluated. The detector
    // itself stays unconditional; the gate lives here
    // and in secretFlagAfterRefresh, never inside it.
    mutating func refreshSecretFlag(detectionEnabled: Bool) {
        isSecret = secretFlagAfterRefresh(kind: kind, text: text,
                                          current: isSecret,
                                          detectionEnabled: detectionEnabled)
    }

    // A tombstone copy: the same clip, stamped with its deletion
    // time. Synced devices use tombstones to learn a clip is gone
    // instead of resurrecting it from their own copy.
    func tombstoned(at time: Double) -> ClipItem {
        var copy = self
        copy.updatedAt = time
        return copy
    }

    var preview: String {
        switch kind {
        case "image": return "Image"
        case "file": return filePath.map { ($0 as NSString).lastPathComponent } ?? remoteFileName ?? "File"
        case "color": return text ?? "Colour"
        default:
            let t = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? "(empty)" : t
        }
    }

    var isKeeper: Bool { pinned || board != nil }
}

extension ClipItem {
    // Hand-written Codable, field-for-field identical to
    // what the compiler synthesized before v2.20.0, with
    // ONE difference: isSecret. Every other late-added
    // field is Optional, so synthesized decoding already
    // tolerated its absence in older history files
    // (decodeIfPresent → nil). isSecret is a non-optional
    // Bool, and synthesized decoding calls
    // decode(Bool.self, forKey: .isSecret) for those —
    // which THROWS when the key is absent, failing the
    // whole history decode (strict, bare-array and the
    // lossy per-entry fallback in decodeHistory alike).
    // Decoding it with decodeIfPresent ?? false restores
    // the tolerance the other fields have, while a present
    // key round-trips exactly. encode(to:) mirrors the
    // synthesized version (encodeIfPresent for optionals,
    // so nil fields stay out of the file), and living in
    // an extension keeps the memberwise initializer.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        kind = try container.decode(String.self, forKey: .kind)
        text = try container.decodeIfPresent(String.self, forKey: .text)
        imageFile = try container.decodeIfPresent(String.self, forKey: .imageFile)
        createdAt = try container.decode(Double.self, forKey: .createdAt)
        pinned = try container.decode(Bool.self, forKey: .pinned)
        filePath = try container.decodeIfPresent(String.self, forKey: .filePath)
        sourceApp = try container.decodeIfPresent(String.self, forKey: .sourceApp)
        sourceBundleID = try container.decodeIfPresent(String.self, forKey: .sourceBundleID)
        ocrText = try container.decodeIfPresent(String.self, forKey: .ocrText)
        board = try container.decodeIfPresent(String.self, forKey: .board)
        contentHash = try container.decodeIfPresent(String.self, forKey: .contentHash)
        linkTitle = try container.decodeIfPresent(String.self, forKey: .linkTitle)
        linkImageFile = try container.decodeIfPresent(String.self, forKey: .linkImageFile)
        linkChecked = try container.decodeIfPresent(Bool.self, forKey: .linkChecked)
        updatedAt = try container.decodeIfPresent(Double.self, forKey: .updatedAt)
        originDevice = try container.decodeIfPresent(String.self, forKey: .originDevice)
        originPlatform = try container.decodeIfPresent(String.self, forKey: .originPlatform)
        remoteImageSHA256 = try container.decodeIfPresent(String.self, forKey: .remoteImageSHA256)
        remoteImageKey = try container.decodeIfPresent(String.self, forKey: .remoteImageKey)
        remoteFileName = try container.decodeIfPresent(String.self, forKey: .remoteFileName)
        isSecret = try container.decodeIfPresent(Bool.self, forKey: .isSecret) ?? false
        isSnippet = try container.decodeIfPresent(Bool.self, forKey: .isSnippet) ?? false
        searchHaystack = nil
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(text, forKey: .text)
        try container.encodeIfPresent(imageFile, forKey: .imageFile)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(pinned, forKey: .pinned)
        try container.encodeIfPresent(filePath, forKey: .filePath)
        try container.encodeIfPresent(sourceApp, forKey: .sourceApp)
        try container.encodeIfPresent(sourceBundleID, forKey: .sourceBundleID)
        try container.encodeIfPresent(ocrText, forKey: .ocrText)
        try container.encodeIfPresent(board, forKey: .board)
        try container.encodeIfPresent(contentHash, forKey: .contentHash)
        try container.encodeIfPresent(linkTitle, forKey: .linkTitle)
        try container.encodeIfPresent(linkImageFile, forKey: .linkImageFile)
        try container.encodeIfPresent(linkChecked, forKey: .linkChecked)
        try container.encodeIfPresent(updatedAt, forKey: .updatedAt)
        try container.encodeIfPresent(originDevice, forKey: .originDevice)
        try container.encodeIfPresent(originPlatform, forKey: .originPlatform)
        try container.encodeIfPresent(remoteImageSHA256, forKey: .remoteImageSHA256)
        try container.encodeIfPresent(remoteImageKey, forKey: .remoteImageKey)
        try container.encodeIfPresent(remoteFileName, forKey: .remoteFileName)
        try container.encode(isSecret, forKey: .isSecret)
        try container.encode(isSnippet, forKey: .isSnippet)
    }
}

// On-disk history format, v2 (v2.17.0): an envelope carrying a
// schema version, the live clips and the tombstones. v1 files
// were a bare [ClipItem] array — decodeHistory still reads them.
struct HistoryFile: Codable {
    var schemaVersion: Int
    var clips: [ClipItem]
    var tombstones: [ClipItem]
}

// MARK: - Store

final class ClipStore {
    let baseDir: URL
    let imagesDir: URL
    let fileURL: URL
    var items: [ClipItem] = []   // newest first
    // Deleted clips, kept 30 days so sync can propagate the
    // deletion to every device before the record is dropped.
    var tombstones: [ClipItem] = []

    static let currentSchemaVersion = 2
    static let tombstoneRetention: Double = 30 * 24 * 60 * 60

    private let defaults = UserDefaults.standard

    var historyLimit: Int {   // unpinned/unboarded cap; 0 = unlimited
        get { defaults.object(forKey: "historyLimit") as? Int ?? 200 }
        set { defaults.set(newValue, forKey: "historyLimit"); trim(); save() }
    }

    // Keep-for period in days (v2.19.0): unpinned/unboarded
    // clips older than this roll off, whichever limit — count
    // or age — reaches them first. 0 = keep forever, the
    // default, so nothing changes until a user opts in.
    var retentionDays: Int {
        get { defaults.object(forKey: "retentionDays") as? Int ?? 0 }
        set { defaults.set(newValue, forKey: "retentionDays"); trim(); save() }
    }

    // Secret auto-expire (v2.20.0): ON by default — a
    // detected secret deletes itself after its first paste
    // and never lives past 24 hours. Settings → General
    // binds a checkbox to this key (round 2). Detection,
    // flagging and the sync exclusion do NOT depend on
    // this toggle — it gates only the two expiry paths.
    var secretAutoExpireEnabled: Bool {
        get { defaults.object(forKey: "ClipKeepSecretAutoExpire") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "ClipKeepSecretAutoExpire") }
    }

    // Secret detection (v2.20.0 round 2): ON by default.
    // Settings → General binds a checkbox to this key.
    // Off, the flag points (insert, edit save) stop
    // re-evaluating clips — new captures land unflagged
    // and existing flags are left untouched. The pure
    // detector never reads this; the gate sits in
    // ClipItem.refreshSecretFlag(detectionEnabled:).
    var secretDetectionEnabled: Bool {
        get { defaults.object(forKey: "ClipKeepSecretDetection") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "ClipKeepSecretDetection") }
    }

    // The name snippets' {myName} placeholder fills with
    // (roadmap #8). Settings → General binds a text field
    // to this key. Empty (the default) makes {myName} an
    // asked placeholder — the fill-in sheet asks for it
    // like any other name (finalize round).
    var snippetName: String {
        get { defaults.string(forKey: "ClipKeepSnippetName") ?? "" }
        set { defaults.set(newValue, forKey: "ClipKeepSnippetName") }
    }

    // Remembered snippet answers (finalize round): the
    // last value a paste used for each placeholder of
    // each snippet, keyed clip id → name → value. LOCAL
    // ONLY — deliberately not a sync key: the answers are
    // one person's on this Mac, not part of the template,
    // so the phone neither sends nor receives them.
    var snippetAnswers: [String: [String: String]] {
        get { defaults.dictionary(forKey: "ClipKeepSnippetAnswers") as? [String: [String: String]] ?? [:] }
        set { defaults.set(newValue, forKey: "ClipKeepSnippetAnswers") }
    }

    func rememberedSnippetAnswers(for clipID: String) -> [String: String] {
        snippetAnswers[clipID] ?? [:]
    }

    func rememberSnippetAnswers(for clipID: String, values: [String: String]) {
        let existing = rememberedSnippetAnswers(for: clipID)
        let merged = snippetAnswersMerging(existing: existing, used: values)
        guard merged != existing else { return }
        var all = snippetAnswers
        all[clipID] = merged
        snippetAnswers = all
    }

    var boards: [String] {
        get { defaults.stringArray(forKey: "boards") ?? [] }
        set { defaults.set(newValue, forKey: "boards") }
    }

    var excludedApps: [String] {   // bundle identifiers
        get { defaults.stringArray(forKey: "excludedApps") ?? [] }
        set { defaults.set(newValue, forKey: "excludedApps") }
    }

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        baseDir = support.appendingPathComponent("ClipKeep", isDirectory: true)
        imagesDir = baseDir.appendingPathComponent("images", isDirectory: true)
        fileURL = baseDir.appendingPathComponent("history.json")
        try? FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        load()
        // One-time secret rescan (v2.20.5): history that
        // predates detection gets its flags corrected
        // before anything — trim, seeding, the panel —
        // reads them. See rescanSecretFlagsIfNeeded.
        rescanSecretFlagsIfNeeded()
        // Age sweep (v2.19.0): time passes while the app is
        // closed, so clips can cross the retention window with
        // no capture to trigger a trim — prune once at launch.
        let loadedCount = items.count
        trim()
        if items.count != loadedCount { save() }
    }

    // Stable per-install device identity, stamped onto new clips
    // so sync can tell which device a clip came from.
    var deviceID: String {
        if let id = defaults.string(forKey: "ClipKeepDeviceID") { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: "ClipKeepDeviceID")
        return id
    }

    // Decode either on-disk format: the v2 envelope, or a v1
    // bare [ClipItem] array (strict decode first, then the lossy
    // per-entry fallback so one malformed clip can't silently
    // blank the whole history — the strict decode fails
    // atomically, every clip or none).
    static func decodeHistory(from data: Data) -> (clips: [ClipItem], tombstones: [ClipItem]) {
        let decoder = JSONDecoder()
        if let file = try? decoder.decode(HistoryFile.self, from: data) {
            return (file.clips, file.tombstones)
        }
        if let decoded = try? decoder.decode([ClipItem].self, from: data) {
            return (decoded, [])
        }
        // Envelope-aware lossy fallback (v2.21.1, audit §1.2):
        // a v2 envelope holding ONE malformed clip used to fail
        // every path above and below — the top level is an
        // object, not an array — and return an empty history.
        // Decode the envelope's arrays per entry instead, so a
        // bad clip costs itself, never the whole history.
        if let object = try? JSONSerialization.jsonObject(with: data),
           let envelope = object as? [String: Any],
           let rawClips = envelope["clips"] as? [Any] {
            func lossy(_ entries: [Any]) -> [ClipItem] {
                entries.compactMap { entry -> ClipItem? in
                    guard let entryData = try? JSONSerialization.data(withJSONObject: entry) else { return nil }
                    return try? decoder.decode(ClipItem.self, from: entryData)
                }
            }
            return (lossy(rawClips), lossy(envelope["tombstones"] as? [Any] ?? []))
        }
        if let raw = try? JSONSerialization.jsonObject(with: data) as? [Any] {
            let clips = raw.compactMap { entry -> ClipItem? in
                guard let entryData = try? JSONSerialization.data(withJSONObject: entry) else { return nil }
                return try? decoder.decode(ClipItem.self, from: entryData)
            }
            return (clips, [])
        }
        return ([], [])
    }

    // Total decode failure (v2.21.1, audit §1.2): the data is
    // non-empty yet no path — strict or lossy — recovers a
    // single clip or tombstone. A legitimately empty history
    // never lands here (an empty envelope or array decodes
    // strictly), so true means the file is corrupt, and load()
    // quarantines it instead of silently starting empty over
    // the only copy.
    static func historyDecodeFailedCompletely(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        let decoder = JSONDecoder()
        if (try? decoder.decode(HistoryFile.self, from: data)) != nil { return false }
        if (try? decoder.decode([ClipItem].self, from: data)) != nil { return false }
        let decoded = decodeHistory(from: data)
        return decoded.clips.isEmpty && decoded.tombstones.isEmpty
    }

    // Tombstones older than the retention window are dropped for
    // good — by then every synced device has had its chance to
    // learn of the deletion.
    static func purgedTombstones(_ list: [ClipItem], now: Double) -> [ClipItem] {
        list.filter { now - $0.effectiveUpdatedAt < tombstoneRetention }
    }

    // The keep-for test (v2.19.0): a clip is past its retention
    // period once its creation date sits more than retentionDays
    // behind now. Keepers — pinned or boarded — never expire,
    // and a period of 0 keeps everything forever.
    static func isPastRetention(_ item: ClipItem, retentionDays: Int, now: Double) -> Bool {
        guard retentionDays > 0, !item.isKeeper else { return false }
        return now - item.createdAt > Double(retentionDays) * 24 * 60 * 60
    }

    // The 24-hour secret expiry test (v2.20.0): a detected
    // secret older than 24 hours (by createdAt) is purged
    // by the sweep in trim(). Keepers are exempt — pinning
    // or boarding a secret is an explicit "keep this"
    // gesture, and expiring a clip the user deliberately
    // filed would be hostile. The toggle gates the whole
    // path: off, nothing expires however old it gets.
    static func isExpiredSecret(_ item: ClipItem, autoExpireEnabled: Bool, now: Double) -> Bool {
        guard autoExpireEnabled, item.isSecret, !item.isKeeper else { return false }
        return now - item.createdAt > 24 * 60 * 60
    }

    // The after-first-paste expiry test (v2.20.0): the
    // same population as the sweep — flagged, unpinned,
    // unboarded — with no age condition: the paste IS the
    // event. Copy-only actions never reach the caller of
    // this test (the paste funnel), so they never expire
    // a clip.
    static func secretExpiresAfterPaste(_ item: ClipItem, autoExpireEnabled: Bool) -> Bool {
        autoExpireEnabled && item.isSecret && !item.isKeeper
    }

    // Set by load() when the history file was corrupt
    // (v2.21.1): the app controller surfaces it once at
    // launch so a fresh start is never silent.
    private(set) var historyLoadWarning: String?

    func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        if Self.historyDecodeFailedCompletely(data) {
            // Quarantine before starting empty (audit §1.2):
            // the corrupt file is the only copy of whatever
            // it held — keep it, timestamped, beside the
            // fresh history.
            let stamp = DateFormatter()
            stamp.dateFormat = "yyyyMMdd-HHmmss"
            let name = "history.corrupt-\(stamp.string(from: Date())).json"
            try? FileManager.default.copyItem(at: fileURL,
                                              to: baseDir.appendingPathComponent(name))
            historyLoadWarning = "Your clip history couldn't be read, so ClipKeep started fresh. The unreadable file was kept as \(name) in ClipKeep's data folder."
        }
        let decoded = Self.decodeHistory(from: data)
        items = decoded.clips
        // The search haystack is never persisted (it is not
        // in ClipItem's CodingKeys), so decoded clips arrive
        // without one — build it once here rather than on
        // the first search. Tombstones are never searched
        // and skip it.
        for i in items.indices { items[i].refreshSearchHaystack() }
        tombstones = Self.purgedTombstones(decoded.tombstones, now: Date().timeIntervalSince1970)
    }

    // One-time secret rescan (v2.20.5). Detection began
    // at insert the day v2.20.0 shipped, so every clip
    // captured before then carries isSecret = false —
    // and first-sync seeding trusts that flag
    // (syncSeedEligible), which means a legacy API key
    // would have uploaded as an ordinary clip the first
    // time its owner signed in. This pass re-runs the
    // detector over the loaded history once, behind a
    // marker, and scrubs any tombstone whose text
    // detects as secret: a deleted secret's full text
    // otherwise sits in history.json for the tombstone's
    // whole 30 days (the wire record was already
    // scrubbed — syncScrubbedForDelete — the local file
    // was the remaining copy). Runs in init, right after
    // load and before the launch trim, so a newly
    // flagged secret immediately joins the same
    // auto-expire rules as any other.
    private func rescanSecretFlagsIfNeeded() {
        let marker = "ClipKeepSecretRescanV1Done"
        guard !defaults.bool(forKey: marker) else { return }
        let result = Self.rescanSecretFlags(items: items, tombstones: tombstones,
                                            detectionEnabled: secretDetectionEnabled)
        items = result.items
        tombstones = result.tombstones
        defaults.set(true, forKey: marker)
        if result.changed { save() }
    }

    // The rescan as a pure transform, so the suite can
    // drive it: live clips are re-flagged through the
    // same gated refresh insert and edit-save use;
    // tombstones are re-flagged too, and a tombstone
    // that lands on secret is replaced by its scrubbed
    // copy (identity and deletion time kept — sync
    // still needs them; content goes).
    static func rescanSecretFlags(items: [ClipItem], tombstones: [ClipItem],
                                  detectionEnabled: Bool)
        -> (items: [ClipItem], tombstones: [ClipItem], changed: Bool) {
        var items = items
        var tombstones = tombstones
        var changed = false
        for i in items.indices {
            let before = items[i].isSecret
            items[i].refreshSecretFlag(detectionEnabled: detectionEnabled)
            if items[i].isSecret != before { changed = true }
        }
        for i in tombstones.indices {
            tombstones[i].refreshSecretFlag(detectionEnabled: detectionEnabled)
            if tombstones[i].isSecret {
                let scrubbed = syncScrubbedForDelete(tombstones[i])
                if scrubbed.text != tombstones[i].text || scrubbed.ocrText != tombstones[i].ocrText {
                    tombstones[i] = scrubbed
                    changed = true
                }
            }
        }
        return (items, tombstones, changed)
    }

    // Saving used to encode the ENTIRE history and write it on
    // the caller's (main) thread on every change — every copy,
    // pin and delete paid it (lag fix, v2.12.0). Now save()
    // snapshots the items (a cheap value-type copy), and the
    // encode + write happen on a serial queue a beat later,
    // coalescing bursts into one write. saveNow() is the
    // synchronous flush, called on termination so a quit inside
    // the debounce window loses nothing.
    private let saveQueue = DispatchQueue(label: "io.starterdev.clipkeep.save")
    private var pendingSnapshot: HistoryFile?
    private var flushScheduled = false

    func save() {
        let snapshot = HistoryFile(schemaVersion: Self.currentSchemaVersion, clips: items, tombstones: tombstones)
        saveQueue.async { [weak self] in
            guard let self else { return }
            self.pendingSnapshot = snapshot
            guard !self.flushScheduled else { return }
            self.flushScheduled = true
            self.saveQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, let snap = self.pendingSnapshot else { return }
                self.flushScheduled = false
                self.pendingSnapshot = nil
                if let data = try? JSONEncoder().encode(snap),
                   (try? data.write(to: self.fileURL, options: .atomic)) != nil {
                    self.refreshRollingBackup()
                }
            }
        }
    }

    func saveNow() {
        let file = HistoryFile(schemaVersion: Self.currentSchemaVersion, clips: items, tombstones: tombstones)
        if let data = try? JSONEncoder().encode(file),
           (try? data.write(to: fileURL, options: .atomic)) != nil {
            refreshRollingBackup()
        }
    }

    // One rolling backup of the last good save (v2.21.1,
    // audit §1.2): if history.json is ever damaged between
    // saves, the previous good state survives beside it.
    private func refreshRollingBackup() {
        let backup = baseDir.appendingPathComponent("history.backup.json")
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.copyItem(at: fileURL, to: backup)
    }

    func imageURL(for item: ClipItem) -> URL? {
        guard let name = item.imageFile else { return nil }
        return imagesDir.appendingPathComponent(name)
    }

    private func deleteImageFile(of item: ClipItem) {
        if let url = imageURL(for: item) { try? FileManager.default.removeItem(at: url) }
        if let name = item.linkImageFile { try? FileManager.default.removeItem(at: imagesDir.appendingPathComponent(name)) }
    }

    // Insert, de-duplicating identical unpinned, unboarded
    // clips. The list is newest first: a clip takes the slot
    // its createdAt earns — the top for anything captured
    // just now, further down for a clip whose capture
    // finished late (an image off the transcode queue, perf
    // audit F2), so a slow capture never jumps above copies
    // made after it. Equal timestamps land above their
    // twins, exactly as the old always-on-top insert did.
    func insert(_ item: ClipItem) {
        var item = item
        // Sync-ready stamps: when the clip last changed, and the
        // device it was born on. Captures enter here, so this is
        // the one choke point every new clip passes through.
        if item.updatedAt == nil { item.updatedAt = item.createdAt }
        if item.originDevice == nil { item.originDevice = deviceID }
        if item.originPlatform == nil { item.originPlatform = "mac" }
        // The search haystack is born with the clip (perf
        // audit F3), so no rebuild ever has to derive it.
        item.refreshSearchHaystack()
        // And so is the secret flag (v2.20.0): every
        // capture funnels through insert, so this is the
        // one place detection runs for new clips — gated
        // by the Detect toggle (round 2).
        item.refreshSecretFlag(detectionEnabled: secretDetectionEnabled)
        // Smart Boards (Dec 10, 2026): a clip born with no
        // board takes the existing board its source names —
        // source app / bundle id first, then the domain of a
        // URL in its text (see smartBoardMatch below). Never
        // a secret: a boarded clip is a keeper that never
        // expires, and a secret must not be silently kept.
        // The board is set before the insert lands, so the
        // callers' noteSyncMutation carries it out like any
        // manual filing.
        if item.board == nil && !item.isSecret {
            item.board = smartBoardMatch(sourceApp: item.sourceApp,
                                         sourceId: item.sourceBundleID,
                                         text: item.text,
                                         boards: boardPopupNames(boards: boards,
                                                                 itemBoards: items.map { $0.board }))
        }
        for old in items where !old.isKeeper && sameContent(old, item) {
            remove(old)
        }
        let slot = items.firstIndex(where: { $0.createdAt <= item.createdAt }) ?? items.count
        items.insert(item, at: slot)
        trim()
        save()
    }

    private func sameContent(_ a: ClipItem, _ b: ClipItem) -> Bool {
        guard a.kind == b.kind else { return false }
        switch a.kind {
        case "text", "color": return a.text != nil && a.text == b.text
        case "file": return a.filePath != nil && a.filePath == b.filePath
        case "image": return a.contentHash != nil && a.contentHash == b.contentHash
        default: return false
        }
    }

    // Record a deletion for sync before the clip leaves the live
    // list. The tombstone carries the deletion time; the local
    // image file still goes away now (each device keeps its own).
    func recordTombstone(_ item: ClipItem, at time: Double = Date().timeIntervalSince1970) {
        tombstones.removeAll { $0.id == item.id }
        // A secret's tombstone is stored scrubbed
        // (v2.20.5): the push path already scrubbed the
        // wire record, but the local copy kept the full
        // text in history.json for the tombstone's whole
        // 30 days. Identity and timing stay — deletion
        // propagation and last-writer-wins need them.
        let stone = item.isSecret ? syncScrubbedForDelete(item) : item
        tombstones.insert(stone.tombstoned(at: time), at: 0)
    }

    // Stamp a live clip as changed (pin, board, edit) so sync's
    // last-writer-wins ordering sees the update.
    func touch(id: String) {
        if let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].updatedAt = Date().timeIntervalSince1970
        }
    }

    func remove(_ item: ClipItem) {
        recordTombstone(item)
        deleteImageFile(of: item)
        items.removeAll { $0.id == item.id }
    }

    // A deletion learned from sync: the tombstone keeps the
    // origin device's deletion time rather than stamping now,
    // so last-writer-wins compares the same instant on every
    // device. The clip leaves the live list and its local
    // image file goes away, exactly as for a local delete.
    // The caller passes the incoming clip itself — its
    // updatedAt already IS the deletion time.
    func applyRemoteDeletion(_ tombstone: ClipItem) {
        tombstones.removeAll { $0.id == tombstone.id }
        // Stored scrubbed when the deleted clip was a
        // secret (v2.20.5) — the same rule recordTombstone
        // applies to local deletes.
        tombstones.insert(tombstone.isSecret ? syncScrubbedForDelete(tombstone) : tombstone, at: 0)
        if let local = items.first(where: { $0.id == tombstone.id }) {
            deleteImageFile(of: local)
        }
        items.removeAll { $0.id == tombstone.id }
    }

    func clearHistory() {
        for old in items where !old.isKeeper {
            recordTombstone(old)
            deleteImageFile(of: old)
        }
        items.removeAll { !$0.isKeeper }
        save()
    }

    // One-off purge (v2.19.0): remove every clip past the
    // current keep-for period, right now, through the same
    // tombstone + image-delete path as the automatic trim.
    // Returns how many clips went; 0 when the period is
    // Forever (nothing can be past it).
    @discardableResult
    func purgePastRetention() -> Int {
        guard retentionDays > 0 else { return 0 }
        let now = Date().timeIntervalSince1970
        var removed = 0
        var kept: [ClipItem] = []
        for item in items {
            if Self.isPastRetention(item, retentionDays: retentionDays, now: now) {
                recordTombstone(item)
                deleteImageFile(of: item)
                removed += 1
            } else {
                kept.append(item)
            }
        }
        if removed > 0 { items = kept; save() }
        return removed
    }

    // On-disk footprint of the history store (v2.19.0): the
    // history file plus every file in the images folder.
    var diskUsageBytes: Int64 {
        var total: Int64 = 0
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? NSNumber {
            total += size.int64Value
        }
        if let files = try? FileManager.default.contentsOfDirectory(at: imagesDir, includingPropertiesForKeys: [.fileSizeKey]) {
            for file in files {
                if let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    // The 24-hour secret sweep (v2.20.0): purge every
    // expired secret through the same tombstone +
    // image-delete path as the retention purge, so a local
    // expiry looks exactly like a manual delete downstream.
    // Runs from trim(), so it rides trim's cadence points
    // (launch, every insert, the limit/period setters) —
    // including when both retention knobs are at their
    // defaults and the rest of trim() has nothing to do.
    // Returns how many clips went.
    @discardableResult
    func sweepExpiredSecrets() -> Int {
        let enabled = secretAutoExpireEnabled
        guard enabled else { return 0 }
        let now = Date().timeIntervalSince1970
        var removed = 0
        var kept: [ClipItem] = []
        for item in items {
            if Self.isExpiredSecret(item, autoExpireEnabled: enabled, now: now) {
                recordTombstone(item)
                deleteImageFile(of: item)
                removed += 1
            } else {
                kept.append(item)
            }
        }
        if removed > 0 { items = kept }
        return removed
    }

    // Prune the live list: keepers always stay; every other
    // clip rolls off when EITHER the count cap or the keep-for
    // period (v2.19.0) reaches it. Removals go through the
    // same tombstone + image-delete path as any other trim,
    // so sync learns of them exactly like a manual delete.
    func trim() {
        // The secret sweep is unconditional (v2.20.0): it
        // must run even when the count cap and the keep-for
        // period are both off, which is the default setup.
        sweepExpiredSecrets()
        let limit = historyLimit
        let days = retentionDays
        guard limit > 0 || days > 0 else { return }
        let now = Date().timeIntervalSince1970
        var seen = 0
        var kept: [ClipItem] = []
        for item in items {
            if item.isKeeper {
                kept.append(item)
            } else if Self.isPastRetention(item, retentionDays: days, now: now) {
                recordTombstone(item)
                deleteImageFile(of: item)
            } else if limit == 0 || seen < limit {
                seen += 1
                kept.append(item)
            } else {
                recordTombstone(item)
                deleteImageFile(of: item)
            }
        }
        items = kept
    }
}

// Top-down document view for the panel's scroll view: with
// isFlipped, the clip list grows downward from the top like a
// normal feed instead of upward from the bottom.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

// The card feed's stack view, flipped to match its document view.
// Unflipped, its .top alignment resolved to the VISUAL bottom for
// any arranged view shorter than the stack itself — cards parked
// at the bottom of the panel under a large empty area (Femi's
// Nov 17 Loom demo). Flipped, .top means the visual top.
final class FlippedStackView: NSStackView {
    override var isFlipped: Bool { true }
}

// Click target laid over a card: left-clicks report their
// click count (single click selects the card, double-click
// pastes it — v2.13.0, restored in v2.16.3 after v2.14.0's
// double-click-copies interlude), right-click presents the
// card's context menu. An NSButton overlay was used before, but
// buttons swallow right-clicks without ever presenting
// their menu — the card menu existed all along and simply
// never opened.
final class ClickView: NSView {
    var onClick: ((Int) -> Void)?
    var onHover: ((Bool) -> Void)?
    private var hoverArea: NSTrackingArea?
    override func mouseDown(with event: NSEvent) {
        onClick?(event.clickCount)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
    override func rightMouseDown(with event: NSEvent) {
        if let menu {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else {
            super.rightMouseDown(with: event)
        }
    }
}

// A view that never takes clicks — overlays (the scroll fade)
// sit above content without swallowing its events.
final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: Panel themes (v2.5.0)
//
// Four switchable panel themes, mocked Nov 17 and picked by
// Femi (A Warm Tint, B Midnight, E Ember, F Lagoon — Matcha,
// Bloom, and the greys didn't make the cut). A theme drives the
// panel tint, the accent, the card surface, and every button
// wash; the choice persists in UserDefaults "ClipKeepTheme".
struct PanelTheme {
    let id: String
    let name: String
    let dark: Bool
    let tint: NSColor
    let accent: NSColor
    let onAccent: NSColor
    let cardBG: NSColor
    let cardBorder: NSColor
    let iconTint: NSColor
    let trackBG: NSColor
    let fieldBG: NSColor
    let fieldHoverBG: NSColor
    let fieldBorder: NSColor
    let hoverWash: NSColor
    let pressedWash: NSColor
    let badgeBG: NSColor
}

let panelThemes: [PanelTheme] = [
    PanelTheme(id: "warm", name: "Warm Tint", dark: false,
               tint: NSColor(red: 0.98, green: 0.945, blue: 0.87, alpha: 0.45),
               accent: NSColor(red: 0, green: 0.478, blue: 1, alpha: 1),
               onAccent: .white,
               cardBG: .white,
               cardBorder: NSColor(red: 0.89, green: 0.89, blue: 0.91, alpha: 1),
               iconTint: NSColor.black.withAlphaComponent(0.78),
               trackBG: NSColor(white: 0, alpha: 0.06),
               fieldBG: NSColor(white: 1, alpha: 0.55),
               fieldHoverBG: NSColor(white: 1, alpha: 0.82),
               fieldBorder: NSColor(white: 0, alpha: 0.10),
               hoverWash: NSColor(white: 0, alpha: 0.06),
               pressedWash: NSColor(white: 0, alpha: 0.12),
               badgeBG: NSColor(white: 0, alpha: 0.10)),
    PanelTheme(id: "midnight", name: "Midnight", dark: true,
               tint: NSColor(red: 0.07, green: 0.09, blue: 0.15, alpha: 0.60),
               accent: NSColor(red: 0.49, green: 0.48, blue: 1, alpha: 1),
               onAccent: .white,
               cardBG: NSColor(red: 0.137, green: 0.173, blue: 0.239, alpha: 1),
               cardBorder: NSColor(white: 1, alpha: 0.10),
               iconTint: NSColor.white.withAlphaComponent(0.85),
               trackBG: NSColor(white: 1, alpha: 0.10),
               fieldBG: NSColor(white: 1, alpha: 0.09),
               fieldHoverBG: NSColor(white: 1, alpha: 0.16),
               fieldBorder: NSColor(white: 1, alpha: 0.13),
               hoverWash: NSColor(white: 1, alpha: 0.10),
               pressedWash: NSColor(white: 1, alpha: 0.16),
               badgeBG: NSColor(white: 1, alpha: 0.14)),
    PanelTheme(id: "ember", name: "Ember", dark: true,
               tint: NSColor(red: 0.13, green: 0.08, blue: 0.05, alpha: 0.60),
               accent: NSColor(red: 1, green: 0.624, blue: 0.263, alpha: 1),
               onAccent: NSColor(red: 0.14, green: 0.07, blue: 0.02, alpha: 1),
               cardBG: NSColor(red: 0.227, green: 0.165, blue: 0.125, alpha: 1),
               cardBorder: NSColor(white: 1, alpha: 0.10),
               iconTint: NSColor.white.withAlphaComponent(0.85),
               trackBG: NSColor(white: 1, alpha: 0.10),
               fieldBG: NSColor(white: 1, alpha: 0.08),
               fieldHoverBG: NSColor(white: 1, alpha: 0.15),
               fieldBorder: NSColor(white: 1, alpha: 0.13),
               hoverWash: NSColor(white: 1, alpha: 0.10),
               pressedWash: NSColor(white: 1, alpha: 0.16),
               badgeBG: NSColor(white: 1, alpha: 0.14)),
    PanelTheme(id: "lagoon", name: "Lagoon", dark: true,
               tint: NSColor(red: 0.02, green: 0.13, blue: 0.13, alpha: 0.60),
               accent: NSColor(red: 0.176, green: 0.831, blue: 0.749, alpha: 1),
               onAccent: NSColor(red: 0.02, green: 0.19, blue: 0.16, alpha: 1),
               cardBG: NSColor(red: 0.067, green: 0.251, blue: 0.247, alpha: 1),
               cardBorder: NSColor(white: 1, alpha: 0.10),
               iconTint: NSColor.white.withAlphaComponent(0.85),
               trackBG: NSColor(white: 1, alpha: 0.10),
               fieldBG: NSColor(white: 1, alpha: 0.08),
               fieldHoverBG: NSColor(white: 1, alpha: 0.15),
               fieldBorder: NSColor(white: 1, alpha: 0.13),
               hoverWash: NSColor(white: 1, alpha: 0.10),
               pressedWash: NSColor(white: 1, alpha: 0.16),
               badgeBG: NSColor(white: 1, alpha: 0.14))
]

// MARK: Button overhaul (v2.4.0)
//
// One button system across the panel, replacing the stock
// controls Femi circled in his Nov 17 Loom ("Improve the buttons
// entirely!!"): pill tabs with icons + counts and a sliding
// selection, every dropdown in the same toolbar chrome, icon
// actions on cards, and real hover / pressed / focus states.

// A borderless NSButton whose layer paints its own background
// for the resting / hover / pressed states. Subclasses and
// callers set the palette; tracking areas drive the hover.
class HoverButton: NSButton {
    var normalBG: NSColor = .clear { didSet { refreshChrome() } }
    var hoverBG: NSColor = NSColor(white: 0, alpha: 0.06) { didSet { refreshChrome() } }
    var pressedBG: NSColor = NSColor(white: 0, alpha: 0.12) { didSet { refreshChrome() } }
    var baseTint: NSColor? { didSet { refreshChrome() } }
    var hoverTint: NSColor?
    var chromeCornerRadius: CGFloat = 7 { didSet { refreshChrome() } }
    var chromeBorderColor: NSColor? { didSet { refreshChrome() } }
    // The border width rides in the chrome state (v2.18.1):
    // the avatar's 2pt open-state ring used to be forced on
    // the layer after refreshChrome ran, and every hover or
    // press refresh quietly reset it to 1 — the ring visibly
    // thinned under the pointer. Default 1 = the behaviour
    // every other HoverButton already has.
    var chromeBorderWidth: CGFloat = 1 { didSet { refreshChrome() } }
    // Read-only chrome state + a refresh hook (v2.19.2): the
    // avatar paints its face on its own disc subview, in step
    // with the button's hover/press refreshes.
    var isHoveringNow: Bool { hovering }
    var isPressingNow: Bool { pressing }
    var onChromeRefresh: (() -> Void)?
    private var hovering = false
    private var pressing = false
    private var hoverArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isBordered = false
        bezelStyle = .inline
        refreshChrome()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; refreshChrome() }
    override func mouseExited(with event: NSEvent) { hovering = false; refreshChrome() }
    override func mouseDown(with event: NSEvent) {
        pressing = true; refreshChrome()
        super.mouseDown(with: event)
        pressing = false; refreshChrome()
    }
    func refreshChrome() {
        layer?.backgroundColor = (pressing ? pressedBG : hovering ? hoverBG : normalBG).cgColor
        layer?.cornerRadius = chromeCornerRadius
        if let chromeBorderColor {
            layer?.borderWidth = chromeBorderWidth
            layer?.borderColor = chromeBorderColor.cgColor
        } else {
            layer?.borderWidth = 0
        }
        if hovering, let hoverTint {
            contentTintColor = hoverTint
        } else if let baseTint {
            contentTintColor = baseTint
        }
        onChromeRefresh?()
    }
}

// Hit-test-transparent face subviews (v2.19.2): the avatar's
// disc, glyph and initial ride on top of the button but must
// never intercept a click — every press belongs to the button.
final class PassthroughImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
final class PassthroughLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// Stack view that never intercepts clicks — used inside pill
// tab buttons so every click lands on the button itself.
final class PassthroughStackView: NSStackView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// One tab in the pill row: SF Symbol icon + title + count
// badge. The selection fill lives on the track's sliding
// indicator; the pill only recolours its content and paints
// its own hover wash.
final class PillTabButton: HoverButton {
    let typeValue: String
    private let titleLabel = NSTextField(labelWithString: "")
    private let iconView = NSImageView()
    private let badgeView = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private(set) var isCurrent = false

    init(type: String, title: String, symbol: String) {
        typeValue = type
        super.init(frame: .zero)
        // NSButton's built-in title defaults to "Button" and the
        // cell draws it behind the custom icon/label subviews —
        // the ghosted double-print on every pill (Nov 17). The
        // pill's own label subview is the only text it should show.
        self.title = ""
        translatesAutoresizingMaskIntoConstraints = false
        chromeCornerRadius = 13
        hoverBG = NSColor(white: 0, alpha: 0.07)

        let stack = PassthroughStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
            iconView.image = img.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        }
        iconView.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(iconView)

        titleLabel.stringValue = title
        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        stack.addArrangedSubview(titleLabel)

        badgeView.wantsLayer = true
        badgeView.layer?.cornerRadius = 7
        badgeView.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeView.addSubview(badgeLabel)
        stack.addArrangedSubview(badgeView)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 28),
            badgeLabel.leadingAnchor.constraint(equalTo: badgeView.leadingAnchor, constant: 5),
            badgeLabel.trailingAnchor.constraint(equalTo: badgeView.trailingAnchor, constant: -5),
            badgeLabel.topAnchor.constraint(equalTo: badgeView.topAnchor, constant: 1),
            badgeLabel.bottomAnchor.constraint(equalTo: badgeView.bottomAnchor, constant: -1)
        ])
        setCurrent(false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setCount(_ n: Int) { badgeLabel.stringValue = "\(n)" }

    // Theme-driven colours (Warm Tint values until a theme is
    // applied): the selected pill's content colour, the resting
    // badge wash, and the hover wash for unselected pills.
    private var selectedFG: NSColor = .white
    private var badgeBGUnselected: NSColor = NSColor(white: 0, alpha: 0.10)
    private var hoverWashUnselected: NSColor = NSColor(white: 0, alpha: 0.07)

    func applyTheme(_ theme: PanelTheme) {
        selectedFG = theme.onAccent
        badgeBGUnselected = theme.badgeBG
        hoverWashUnselected = theme.hoverWash
        setCurrent(isCurrent)
    }

    func setCurrent(_ on: Bool) {
        isCurrent = on
        let fg: NSColor = on ? selectedFG : .labelColor
        titleLabel.textColor = fg
        iconView.contentTintColor = fg
        badgeLabel.textColor = on ? selectedFG : .secondaryLabelColor
        badgeView.layer?.backgroundColor = (on ? selectedFG.withAlphaComponent(0.30)
                                              : badgeBGUnselected).cgColor
        hoverBG = on ? .clear : hoverWashUnselected
    }
}

// The pill tab row: a rounded track holding the pills, with an
// accent indicator that slides under the selected pill.
final class PillTabsView: NSView {
    var onChange: (() -> Void)?
    private(set) var selectedType = "all"
    private let indicator = NSView()
    private let stack = NSStackView()
    private var pills: [PillTabButton] = []
    private var indicatorRetryScheduled = false

    init(types: [(type: String, title: String, symbol: String)]) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0, alpha: 0.06).cgColor
        layer?.cornerRadius = 16

        indicator.wantsLayer = true
        indicator.layer?.backgroundColor = NSColor.systemBlue.cgColor
        indicator.layer?.cornerRadius = 13
        indicator.layer?.shadowColor = NSColor.systemBlue.cgColor
        indicator.layer?.shadowOpacity = 0.35
        indicator.layer?.shadowRadius = 4
        indicator.layer?.shadowOffset = NSSize(width: 0, height: -1)
        addSubview(indicator)

        stack.orientation = .horizontal
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            heightAnchor.constraint(equalToConstant: 32)
        ])
        for entry in types {
            let pill = PillTabButton(type: entry.type, title: entry.title, symbol: entry.symbol)
            pill.target = self
            pill.action = #selector(pillClicked(_:))
            pills.append(pill)
            stack.addArrangedSubview(pill)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func pillClicked(_ sender: PillTabButton) {
        guard sender.typeValue != selectedType else { return }
        select(type: sender.typeValue, animate: true)
        onChange?()
    }

    func select(type: String, animate: Bool) {
        guard pills.contains(where: { $0.typeValue == type }) else { return }
        selectedType = type
        for pill in pills { pill.setCurrent(pill.typeValue == type) }
        positionIndicator(animated: animate)
    }

    func setCounts(_ counts: [String: Int]) {
        for pill in pills {
            let n = counts[pill.typeValue] ?? 0
            pill.setCount(n)
            // Zero-count types leave the row (visual audit
            // V6, Dec 4, 2026) — except All, and except the
            // selected pill, which stays so the active
            // filter never vanishes out from under the user.
            pill.isHidden = n == 0 && pill.typeValue != "all" && pill.typeValue != selectedType
        }
    }

    func applyTheme(_ theme: PanelTheme) {
        layer?.backgroundColor = theme.trackBG.cgColor
        indicator.layer?.backgroundColor = theme.accent.cgColor
        indicator.layer?.shadowColor = theme.accent.cgColor
        for pill in pills { pill.applyTheme(theme) }
    }

    override func layout() {
        super.layout()
        // The pills are arranged by the stack, whose frames only
        // settle once the stack's own layout has run — on the
        // first pass this view's layout() runs before that, so
        // the indicator read zero frames and never appeared at
        // launch: the remembered tab showed its selected-state
        // text (dark on-accent on the dark themes) on the bare
        // track, with no accent fill behind it (Femi's Nov 18
        // screenshot — the Files tab near-black on load). The
        // panel's frame is fixed, so no later layout pass ever
        // repaired it; only clicking a tab did. Force the
        // stack's subtree to lay out before measuring.
        stack.layoutSubtreeIfNeeded()
        positionIndicator(animated: false)
    }

    private func positionIndicator(animated: Bool) {
        guard let pill = pills.first(where: { $0.typeValue == selectedType }) else { return }
        let frame = pill.convert(pill.bounds, to: self)
        guard frame.width > 0 else {
            // Called before the first layout (buildPanel selects
            // the remembered tab while the row still has no
            // frames): retry once on the next runloop, when the
            // stack has arranged the pills.
            if !indicatorRetryScheduled {
                indicatorRetryScheduled = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.indicatorRetryScheduled = false
                    self.stack.layoutSubtreeIfNeeded()
                    self.positionIndicator(animated: false)
                }
            }
            return
        }
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                indicator.animator().frame = frame
            }
        } else {
            indicator.frame = frame
        }
    }
}

// The toolbar chrome shared by every filter dropdown: a
// rounded, bordered ghost button the borderless popup sits
// inside, so boards / apps / recency / sort all read as one
// system of identical buttons.
final class ToolbarShell: NSView {
    private var hovering = false
    private var hoverArea: NSTrackingArea?
    private var fieldBG: NSColor = NSColor(white: 1, alpha: 0.55)
    private var fieldHoverBG: NSColor = NSColor(white: 1, alpha: 0.82)

    init(popup: NSPopUpButton) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(white: 0, alpha: 0.10).cgColor
        applyHover()
        popup.translatesAutoresizingMaskIntoConstraints = false
        addSubview(popup)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            popup.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            popup.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            popup.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; applyHover() }
    override func mouseExited(with event: NSEvent) { hovering = false; applyHover() }
    func applyTheme(_ theme: PanelTheme) {
        fieldBG = theme.fieldBG
        fieldHoverBG = theme.fieldHoverBG
        layer?.borderColor = theme.fieldBorder.cgColor
        applyHover()
    }
    private func applyHover() {
        layer?.backgroundColor = (hovering ? fieldHoverBG : fieldBG).cgColor
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = hovering ? 0.12 : 0
        layer?.shadowRadius = 4
        layer?.shadowOffset = NSSize(width: 0, height: -1)
    }
}

// Cheap FNV-1a hash, used to dedupe identical images.
func fnvHash(_ data: Data) -> String {
    var hash: UInt64 = 14695981039346656037
    for byte in data {
        hash ^= UInt64(byte)
        hash = hash &* 1099511628211
    }
    return String(hash, radix: 16)
}

func hexString(from color: NSColor) -> String {
    guard let c = color.usingColorSpace(.sRGB) else { return "#000000" }
    return String(format: "#%02X%02X%02X",
                  Int(round(c.redComponent * 255)),
                  Int(round(c.greenComponent * 255)),
                  Int(round(c.blueComponent * 255)))
}

func colorFromHex(_ hex: String) -> NSColor? {
    var s = hex.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("#") { s.removeFirst() }
    guard s.count == 6, let value = UInt32(s, radix: 16) else { return nil }
    return NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
                   green: CGFloat((value >> 8) & 0xFF) / 255,
                   blue: CGFloat(value & 0xFF) / 255, alpha: 1)
}

// A colour written out as text: the WHOLE string must be the
// literal, so a sentence mentioning a colour stays text. Accepts
// #RGB, #RRGGBB, #RRGGBBFF, a bare RRGGBB (below), rgb(r, g, b),
// rgba(r, g, b, 1), hsl(h, s%, l%), hsla(h, s%, l%, 1) and the
// CSS Color 4 forms hwb(), lab() and lch() — a translucent colour
// stays text, because colour clips store an opaque hex and
// would misrepresent it.
//
// A bare RRGGBB (no '#') must mix at least one digit with at
// least one A–F letter: "D0E562" is a colour, but "123456" stays
// text (far more likely a sign-in code) and so does "decade"
// (a word that happens to be hex-shaped).
func colorFromLiteral(_ raw: String) -> NSColor? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("#") {
        let digits = String(s.dropFirst())
        guard digits.allSatisfy({ $0.isHexDigit }) else { return nil }
        if digits.count == 3 {
            return colorFromHex("#" + digits.map { "\($0)\($0)" }.joined())
        }
        if digits.count == 8 {
            // #RRGGBBAA — only fully opaque (AA = FF) counts.
            guard digits.suffix(2).uppercased() == "FF" else { return nil }
            return colorFromHex("#" + String(digits.prefix(6)))
        }
        return digits.count == 6 ? colorFromHex(s) : nil
    }
    if s.count == 6, s.allSatisfy({ $0.isHexDigit }),
       s.contains(where: { $0.isNumber }), s.contains(where: { $0.isLetter }) {
        return colorFromHex(s)
    }
    let lower = s.lowercased()
    let isHSLA = lower.hasPrefix("hsla(")
    if isHSLA || lower.hasPrefix("hsl(") {
        guard s.hasSuffix(")") else { return nil }
        let inner = s.dropFirst(isHSLA ? 5 : 4).dropLast()
        let parts = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 3 || parts.count == 4,
              let hDeg = Double(parts[0]) else { return nil }
        func percent(_ p: String) -> Double? {
            guard p.hasSuffix("%"), let v = Double(p.dropLast()), (0...100).contains(v) else { return nil }
            return v / 100
        }
        guard let sat = percent(parts[1]), let light = percent(parts[2]) else { return nil }
        if parts.count == 4 {
            let a = parts[3]
            if a.hasSuffix("%") { guard Double(a.dropLast()) == 100 else { return nil } }
            else { guard Double(a) == 1 else { return nil } }
        }
        // HSL → RGB (textbook sector formula, all in Double).
        let sector = ((hDeg.truncatingRemainder(dividingBy: 360) + 360)
            .truncatingRemainder(dividingBy: 360)) / 60
        let c = (1 - abs(2 * light - 1)) * sat
        let x = c * (1 - abs(sector.truncatingRemainder(dividingBy: 2) - 1))
        let m = light - c / 2
        var r = 0.0, g = 0.0, b = 0.0
        switch sector {
        case 0..<1: r = c; g = x
        case 1..<2: r = x; g = c
        case 2..<3: g = c; b = x
        case 3..<4: g = x; b = c
        case 4..<5: r = x; b = c
        default: r = c; b = x
        }
        return NSColor(srgbRed: CGFloat(r + m), green: CGFloat(g + m), blue: CGFloat(b + m), alpha: 1)
    }
    if lower.hasPrefix("hwb(") {
        guard s.hasSuffix(")") else { return nil }
        guard let t = colorFunctionTokens(String(s.dropFirst(4).dropLast())), t.values.count == 3,
              let hDeg = cssHueDegrees(t.values[0]),
              let w = cssPercent(t.values[1]), let b = cssPercent(t.values[2]),
              opaqueAlpha(t.alpha) else { return nil }
        return colorFromHWB(h: hDeg, w: w, b: b)
    }
    let isLCH = lower.hasPrefix("lch(")
    if isLCH || lower.hasPrefix("lab(") {
        guard s.hasSuffix(")") else { return nil }
        guard let t = colorFunctionTokens(String(s.dropFirst(4).dropLast())), t.values.count == 3,
              let l = labLightness(t.values[0]), opaqueAlpha(t.alpha) else { return nil }
        let a: Double, b: Double
        if isLCH {
            guard let c = Double(t.values[1]), c >= 0,
                  let hDeg = cssHueDegrees(t.values[2]) else { return nil }
            let rad = hDeg * Double.pi / 180
            a = c * cos(rad); b = c * sin(rad)
        } else {
            guard let av = Double(t.values[1]), let bv = Double(t.values[2]),
                  (-200...200).contains(av), (-200...200).contains(bv) else { return nil }
            a = av; b = bv
        }
        let rgb = srgbComponentsFromLab(l: l, a: a, b: b)
        return NSColor(srgbRed: CGFloat(rgb.r), green: CGFloat(rgb.g), blue: CGFloat(rgb.b), alpha: 1)
    }
    let isRGBA = lower.hasPrefix("rgba(")
    guard isRGBA || lower.hasPrefix("rgb("), s.hasSuffix(")") else { return nil }
    let inner = s.dropFirst(isRGBA ? 5 : 4).dropLast()
    let parts = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    guard parts.count == 3 || parts.count == 4 else { return nil }
    var rgb: [CGFloat] = []
    for p in parts.prefix(3) {
        guard let v = Int(p), (0...255).contains(v) else { return nil }
        rgb.append(CGFloat(v) / 255)
    }
    if parts.count == 4 {
        guard let a = Double(parts[3]), a == 1 else { return nil }
    }
    return NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
}

// Splits a CSS colour function's arguments: commas become
// spaces, and an alpha after '/' (or a trailing 4th value in
// the comma form) is separated out. Nil on malformed shapes.
func colorFunctionTokens(_ inner: String) -> (values: [String], alpha: String?)? {
    let parts = inner.replacingOccurrences(of: ",", with: " ")
        .split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    if let slash = parts.firstIndex(of: "/") {
        guard parts.count == slash + 2, slash >= 1 else { return nil }
        return (Array(parts[..<slash]), parts[slash + 1])
    }
    if parts.count == 4 { return (Array(parts.prefix(3)), parts[3]) }
    guard parts.count == 3 else { return nil }
    return (parts, nil)
}

// A hue angle: a bare number of degrees, or one with a "deg"
// suffix. Other CSS angle units are not accepted.
func cssHueDegrees(_ p: String) -> Double? {
    if p.hasSuffix("deg") { return Double(p.dropLast(3)) }
    return Double(p)
}

// A percentage argument as a 0...1 fraction.
func cssPercent(_ p: String) -> Double? {
    guard p.hasSuffix("%"), let v = Double(p.dropLast()), (0...100).contains(v) else { return nil }
    return v / 100
}

// LAB lightness: a percentage or a bare 0...100 number.
func labLightness(_ p: String) -> Double? {
    if p.hasSuffix("%") { return cssPercent(p).map { $0 * 100 } }
    guard let v = Double(p), (0...100).contains(v) else { return nil }
    return v
}

// An optional alpha argument counts only when fully opaque —
// the same rule the hex/rgb/hsl forms apply.
func opaqueAlpha(_ a: String?) -> Bool {
    guard let a else { return true }
    if a.hasSuffix("%") { return Double(a.dropLast()) == 100 }
    return Double(a) == 1
}

// HWB (CSS Color 4) → sRGB: the pure hue scaled toward white
// and black; when whiteness + blackness reach 1 the colour is
// the grey between them.
func colorFromHWB(h hDeg: Double, w: Double, b: Double) -> NSColor {
    let sector = ((hDeg.truncatingRemainder(dividingBy: 360) + 360)
        .truncatingRemainder(dividingBy: 360)) / 60
    let x = 1 - abs(sector.truncatingRemainder(dividingBy: 2) - 1)
    var r = 0.0, g = 0.0, bl = 0.0
    switch sector {
    case 0..<1: r = 1; g = x
    case 1..<2: r = x; g = 1
    case 2..<3: g = 1; bl = x
    case 3..<4: g = x; bl = 1
    case 4..<5: r = x; bl = 1
    default: r = 1; bl = x
    }
    if w + b >= 1 {
        let gray = w / (w + b)
        return NSColor(srgbRed: CGFloat(gray), green: CGFloat(gray), blue: CGFloat(gray), alpha: 1)
    }
    let f = 1 - w - b
    return NSColor(srgbRed: CGFloat(r * f + w), green: CGFloat(g * f + w),
                   blue: CGFloat(bl * f + w), alpha: 1)
}

// CIE LAB → sRGB under the D65 reference white — the white
// point the common colour converters use, so a value copied
// from one lands on the colour it showed. (CSS Color 4 defines
// lab() against D50 instead; the two differ by a few points per
// channel at most.) Out-of-gamut results clamp to the nearest
// displayable colour rather than failing.
func srgbComponentsFromLab(l: Double, a: Double, b: Double) -> (r: Double, g: Double, b: Double) {
    let fy = (l + 16) / 116
    func finv(_ t: Double) -> Double {
        let d = 6.0 / 29.0
        return t > d ? t * t * t : 3 * d * d * (t - 16.0 / 116.0)
    }
    let x = 0.95047 * finv(fy + a / 500)
    let y = finv(fy)
    let z = 1.08883 * finv(fy - b / 200)
    func gamma(_ c: Double) -> Double {
        let v = c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1.0 / 2.4) - 0.055
        return min(1, max(0, v))
    }
    return (gamma(3.2406 * x - 1.5372 * y - 0.4986 * z),
            gamma(-0.9689 * x + 1.8758 * y + 0.0415 * z),
            gamma(0.0557 * x - 0.2040 * y + 1.0570 * z))
}

func rgbString(from color: NSColor) -> String {
    guard let c = color.usingColorSpace(.sRGB) else { return "rgb(0, 0, 0)" }
    return "rgb(\(Int(round(c.redComponent * 255))), \(Int(round(c.greenComponent * 255))), \(Int(round(c.blueComponent * 255))))"
}

func hslString(from color: NSColor) -> String {
    guard let c = color.usingColorSpace(.sRGB) else { return "hsl(0, 0%, 0%)" }
    let r = Double(c.redComponent), g = Double(c.greenComponent), b = Double(c.blueComponent)
    let maxV = max(r, g, b), minV = min(r, g, b)
    let l = (maxV + minV) / 2
    var h = 0.0, s = 0.0
    if maxV != minV {
        let d = maxV - minV
        s = l > 0.5 ? d / (2 - maxV - minV) : d / (maxV + minV)
        if maxV == r { h = (g - b) / d + (g < b ? 6 : 0) }
        else if maxV == g { h = (b - r) / d + 2 }
        else { h = (r - g) / d + 4 }
        h *= 60
    }
    return "hsl(\(Int(round(h))), \(Int(round(s * 100)))%, \(Int(round(l * 100)))%)"
}

// MARK: - Text helpers (pure — covered by tests.swift)
//
// Free functions, not AppController methods, so the CI
// test runner can call them without standing up the app.
// Keep them free of app state.

// Fetched page titles arrive raw: HTML entities undecoded
// ("&#8211;" printed literally on a card, Nov 18) and with
// whatever newlines the page's <head> had. Decode the common
// named entities plus any numeric ones, then collapse all
// whitespace runs to single spaces.
func cleanLinkTitle(_ raw: String) -> String {
    var s = raw
    let named: [(String, String)] = [
        ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
        ("&apos;", "'"), ("&nbsp;", " "), ("&ndash;", "–"), ("&mdash;", "—"),
        ("&lsquo;", "‘"), ("&rsquo;", "’"), ("&ldquo;", "“"), ("&rdquo;", "”"),
        ("&hellip;", "…"), ("&copy;", "©"), ("&middot;", "·")
    ]
    for (entity, replacement) in named {
        s = s.replacingOccurrences(of: entity, with: replacement)
    }
    var out = ""
    var rest = Substring(s)
    while let start = rest.range(of: "&#") {
        out += rest[..<start.lowerBound]
        let tail = rest[start.upperBound...]
        if let end = tail.firstIndex(of: ";"), tail.distance(from: tail.startIndex, to: end) <= 8 {
            let code = tail[..<end]
            let value: Int? = code.hasPrefix("x") || code.hasPrefix("X")
                ? Int(code.dropFirst(), radix: 16)
                : Int(code)
            if let value, let scalar = Unicode.Scalar(value) {
                out += String(Character(scalar))
                rest = tail[tail.index(after: end)...]
                continue
            }
        }
        out += "&#"
        rest = tail
    }
    out += rest
    return out.components(separatedBy: .whitespacesAndNewlines)
        .filter { !$0.isEmpty }
        .joined(separator: " ")
}

func extractURLs(_ text: String) -> [String] {
    guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
    let range = NSRange(text.startIndex..., in: text)
    return detector.matches(in: text, range: range).compactMap { $0.url?.absoluteString }
}

func prettyJSON(_ text: String) -> String? {
    guard let data = text.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data),
          JSONSerialization.isValidJSONObject(obj),
          let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
          let s = String(data: pretty, encoding: .utf8),
          s != text.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
    return s
}

// Trim each line, drop the ragged ends, and collapse runs of
// blank lines to one — the "clean this paste up" transform.
func trimmedText(_ text: String) -> String {
    var out: [String] = []
    var lastBlank = false
    for raw in text.components(separatedBy: "\n") {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty {
            if lastBlank { continue }
            lastBlank = true
        } else {
            lastBlank = false
        }
        out.append(line)
    }
    return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: Snippets (roadmap #8, pure — covered by tests.swift)
//
// Placeholder substitution for clips marked as snippets.
// The semantics deliberately match the mobile client's
// engine (clipkeep-mobile src/lib/snippets.ts), so a
// snippet written on one device resolves the same on the
// other: a placeholder is {word} or {word:default} with
// word = [A-Za-z0-9_]+ — the first ":" splits the name
// from the default, which runs to the closing brace and
// is trimmed. {date}, {time} and {clipboard} fill
// themselves (AUTO); {myName} is AUTO too, from the
// Settings → General name — but only while a name is
// set: with none, {myName} is ASKED like any other name
// (the phone asks for it the same way). A default written
// on an AUTO name is ignored. Every other name is ASKED,
// typed at paste time; the fill-in field starts from the
// remembered answer for that snippet, else the declared
// default. An asked placeholder with no value and no
// default stays literal in the output, so a live preview
// always shows what is still missing. The two format
// functions are hand-rolled like the phone's, so the
// strings are identical whatever the device's locale.

private func isSnippetWordChar(_ c: Character) -> Bool {
    guard c.unicodeScalars.count == 1, let v = c.unicodeScalars.first?.value else { return false }
    return (v >= 65 && v <= 90) || (v >= 97 && v <= 122)   // A–Z, a–z
        || (v >= 48 && v <= 57) || v == 95                 // 0–9, _
}

func snippetIsAutoPlaceholder(_ name: String) -> Bool {
    name == "date" || name == "time" || name == "clipboard" || name == "myName"
}

/// A custom placeholder name the editor will insert: the
/// same grammar the scanner recognises, non-empty.
func snippetPlaceholderNameIsValid(_ name: String) -> Bool {
    !name.isEmpty && name.allSatisfy(isSnippetWordChar)
}

/// One recognised placeholder: its name, the default it
/// declares (nil for a plain {word}), and the range it
/// occupies (braces included). The scanner every entry
/// point shares — a "{" starts a candidate, word
/// characters follow, and then either an immediate "}"
/// closes a plain placeholder or a ":" opens a default,
/// which runs to the next "}" and may not contain a "{";
/// anything else (empty braces, a space, a missing
/// brace, an unterminated default) is ordinary text and
/// is never a placeholder.
private func scanSnippetPlaceholders(_ text: String) -> [(name: String, defaultValue: String?, range: Range<String.Index>)] {
    var found: [(name: String, defaultValue: String?, range: Range<String.Index>)] = []
    var i = text.startIndex
    while i < text.endIndex {
        if text[i] == "{" {
            var j = text.index(after: i)
            var name = ""
            while j < text.endIndex, isSnippetWordChar(text[j]) {
                name.append(text[j])
                j = text.index(after: j)
            }
            if !name.isEmpty, j < text.endIndex {
                if text[j] == "}" {
                    found.append((name, nil, i..<text.index(after: j)))
                    i = text.index(after: j)
                    continue
                }
                if text[j] == ":" {
                    var k = text.index(after: j)
                    var rawDefault = ""
                    var closed = false
                    while k < text.endIndex {
                        if text[k] == "}" { closed = true; break }
                        if text[k] == "{" { break }
                        rawDefault.append(text[k])
                        k = text.index(after: k)
                    }
                    if closed {
                        let def = rawDefault.trimmingCharacters(in: .whitespacesAndNewlines)
                        found.append((name, def, i..<text.index(after: k)))
                        i = text.index(after: k)
                        continue
                    }
                }
            }
        }
        i = text.index(after: i)
    }
    return found
}

/// Placeholder names in order of first appearance,
/// de-duplicated (the fill-in sheet asks each once).
func snippetPlaceholders(_ text: String) -> [String] {
    var names: [String] = []
    for hit in scanSnippetPlaceholders(text) where !names.contains(hit.name) {
        names.append(hit.name)
    }
    return names
}

/// The default each placeholder declares, keyed by name:
/// {word:default}. When a name repeats with different
/// defaults, the FIRST one wins — the fill-in sheet and
/// the resolver both read from this one reading of the
/// template, so they can never disagree.
func snippetPlaceholderDefaults(_ text: String) -> [String: String] {
    var defaults: [String: String] = [:]
    for hit in scanSnippetPlaceholders(text) {
        if let def = hit.defaultValue, defaults[hit.name] == nil {
            defaults[hit.name] = def
        }
    }
    return defaults
}

/// Whether `name` fills itself for a paste, given the
/// configured name: the AUTO names do, except {myName},
/// which is AUTO only while a name is set — with none it
/// is asked like any other name (finalize round).
func snippetResolvesAutomatically(_ name: String, configuredName: String) -> Bool {
    if name == "myName" { return !configuredName.isEmpty }
    return snippetIsAutoPlaceholder(name)
}

/// The placeholders the user must supply a value for.
func snippetAskedPlaceholders(_ text: String, myName: String) -> [String] {
    snippetPlaceholders(text).filter { !snippetResolvesAutomatically($0, configuredName: myName) }
}

/// "Dec 7, 2026" — hand-rolled, identical on every device.
func formatSnippetDate(_ date: Date) -> String {
    let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
                  "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    let c = Calendar.current.dateComponents([.month, .day, .year], from: date)
    return "\(months[max(1, min(12, c.month ?? 1)) - 1]) \(c.day ?? 1), \(c.year ?? 1970)"
}

/// "4:22 PM" — 12-hour clock, no leading zero, minutes padded.
func formatSnippetTime(_ date: Date) -> String {
    let c = Calendar.current.dateComponents([.hour, .minute], from: date)
    let h24 = c.hour ?? 0
    let suffix = h24 >= 12 ? "PM" : "AM"
    let h = h24 % 12 == 0 ? 12 : h24 % 12
    let m = c.minute ?? 0
    return "\(h):\(m < 10 ? "0" : "")\(m) \(suffix)"
}

/// The AUTO values for one resolution, from the caller's
/// reads (the pasteboard string is read BEFORE the paste
/// writes over it). An empty name stays out of the map:
/// with no name set, {myName} is asked at paste time
/// instead (see snippetResolvesAutomatically).
func snippetAutoValues(clipboardText: String, myName: String, now: Date) -> [String: String] {
    var values = ["date": formatSnippetDate(now),
                  "time": formatSnippetTime(now),
                  "clipboard": clipboardText]
    if !myName.isEmpty { values["myName"] = myName }
    return values
}

/// Produce the finished text, plus the ranges in it
/// (Character-offset spans converted at the end) of the
/// placeholders that stayed literal — the fill-in preview
/// accents those, so what's still missing is visible
/// before Paste, not after. An asked value that is
/// present and non-empty wins; an AUTO name resolves from
/// `autos`; an asked name with neither falls back to the
/// default its template declares; anything else stays
/// literal, braces and all. A default on a name that
/// resolves automatically is ignored — {myName} included
/// while a name is configured; with none configured
/// {myName} is asked, so its default counts like any
/// asked name's (the phone's rule). All occurrences are
/// replaced, and non-placeholder braces pass through
/// untouched.
func resolveSnippetAnnotated(_ text: String, askedValues: [String: String],
                             autos: [String: String],
                             configuredName: String) -> (text: String, unresolved: [Range<String.Index>]) {
    let hits = scanSnippetPlaceholders(text)
    guard !hits.isEmpty else { return (text, []) }
    var out = ""
    var outLength = 0   // Characters of `out` so far
    var literalSpans: [(start: Int, length: Int)] = []
    var cursor = text.startIndex
    for hit in hits {
        let before = text[cursor..<hit.range.lowerBound]
        out += before
        outLength += before.count
        if let asked = askedValues[hit.name], !asked.isEmpty {
            out += asked
            outLength += asked.count
        } else if snippetIsAutoPlaceholder(hit.name), let auto = autos[hit.name] {
            out += auto
            outLength += auto.count
        } else if !snippetResolvesAutomatically(hit.name, configuredName: configuredName),
                  let def = hit.defaultValue, !def.isEmpty {
            out += def
            outLength += def.count
        } else {
            let raw = text[hit.range]
            literalSpans.append((start: outLength, length: raw.count))
            out += raw
            outLength += raw.count
        }
        cursor = hit.range.upperBound
    }
    out += text[cursor...]
    let unresolved = literalSpans.map { span -> Range<String.Index> in
        let start = out.index(out.startIndex, offsetBy: span.start)
        return start..<out.index(start, offsetBy: span.length)
    }
    return (out, unresolved)
}

/// Produce the finished text (resolveSnippetAnnotated
/// without the literal-placeholder ranges).
func resolveSnippet(_ text: String, askedValues: [String: String],
                    autos: [String: String], configuredName: String) -> String {
    resolveSnippetAnnotated(text, askedValues: askedValues, autos: autos,
                            configuredName: configuredName).text
}

/// The value a paste actually used for one asked name:
/// the field's text, or — when the field was left empty —
/// the default the template declared.
func snippetEffectiveAskedValue(fieldValue: String?, declaredDefault: String?) -> String {
    if let fieldValue, !fieldValue.isEmpty { return fieldValue }
    if let declaredDefault, !declaredDefault.isEmpty { return declaredDefault }
    return ""
}

/// Where a fill-in field starts: the remembered answer
/// for this snippet, else the declared default, else blank.
func snippetFieldPrefill(remembered: String?, declaredDefault: String?) -> String {
    if let remembered, !remembered.isEmpty { return remembered }
    if let declaredDefault, !declaredDefault.isEmpty { return declaredDefault }
    return ""
}

/// Merge the values a paste used into a snippet's
/// remembered answers. An empty used value never erases
/// a memory — clearing a field isn't an answer.
func snippetAnswersMerging(existing: [String: String], used: [String: String]) -> [String: String] {
    var merged = existing
    for (name, value) in used where !value.isEmpty { merged[name] = value }
    return merged
}

// MARK: - Auth (v2.18.0)
//
// The Cognito client skeleton for ClipKeep Cloud. Every
// client — the Mac included — signs in through Cognito's
// OAuth web flow (authorization code + PKCE) in
// ASWebAuthenticationSession against the hosted UI on
// auth.starterdev.com: user pools cannot consume a native
// Apple/Google credential, so there is deliberately no
// native provider SDK here (RESEARCH-NOTES §2). Tokens live
// in ONE Keychain item so a rotated refresh token can never
// be half-written.
//
// AuthConfig.clientID carries the deployed pool's Mac
// app client (v2.19.0), so sign-in is live. Should it
// ever be empty, the sign-in UI stays fully visible
// (per the approved mocks) and signIn() reports "not
// configured" instead of starting a flow — the app
// ships honest, and ClipKeep stays fully local for
// anyone who never signs in.

enum AuthConfig {
    static let hostedDomain = "auth.starterdev.com"
    static let clientID = "t9qo46sedoq0k52i68uf4pl9v"   // the Mac app client (pool us-east-1_JvBBixLP9)
    // Apple sign-in returns when the Apple Developer
    // enrolment and a Cognito Apple IdP exist (removed
    // Nov 25, 2026 — it relied on a paid enrolment).
    static let callbackScheme = "io.starterdev.clipkeep"
    static let redirectURI = "io.starterdev.clipkeep://auth"

    static var isConfigured: Bool { !clientID.isEmpty }
    static var authorizeEndpoint: String { "https://\(hostedDomain)/oauth2/authorize" }
    static var tokenEndpoint: String { "https://\(hostedDomain)/oauth2/token" }
    static var revokeEndpoint: String { "https://\(hostedDomain)/oauth2/revoke" }
    // The Cognito IDP API endpoint for the native email
    // code flow (v2.19.3) — a regional host, not the
    // custom domain. The pool lives in us-east-1, so the
    // region is a literal here.
    static let idpEndpoint = "https://cognito-idp.us-east-1.amazonaws.com/"

    // The authorize URL for one provider. Google
    // deep-links its hosted-UI identity provider; email
    // opens the plain hosted UI, whose passwordless email
    // one-time code is a native Cognito (Essentials) first
    // factor — no custom challenge Lambdas.
    static func authorizeURL(provider: AuthProvider, state: String, challenge: String,
                             loginHint: String? = nil) -> URL? {
        var components = URLComponents(string: authorizeEndpoint)
        var query: [URLQueryItem] = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: "openid email profile"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state)
        ]
        if let idp = provider.identityProviderParameter {
            query.append(URLQueryItem(name: "identity_provider", value: idp))
        }
        components?.queryItems = query
        guard var url = components?.url else { return nil }
        // login_hint (v2.18.1): the address typed into the
        // app's own email field rides along so the hosted UI
        // pre-fills it instead of asking a second time. It is
        // appended with formEscape rather than as a query
        // item: URLComponents leaves "+" (and "@") raw in
        // query values, and a raw + reads as a space to
        // form-style query parsers — exactly the character
        // email aliases use.
        if let loginHint, !loginHint.isEmpty,
           let hinted = URL(string: url.absoluteString + "&login_hint=\(formEscape(loginHint))") {
            url = hinted
        }
        return url
    }
}

enum AuthProvider {
    case google, email

    // The hosted UI's identity_provider value; nil = the
    // plain hosted UI (email code lives there).
    var identityProviderParameter: String? {
        switch self {
        case .google: return "Google"
        case .email: return nil
        }
    }
}

// MARK: base64url + SHA-256 (pure — covered by tests.swift)
//
// RFC 4648 §5 base64url without padding, and a from-scratch
// SHA-256 (FIPS 180-4). The single-file swiftc build has no
// bridging header for CommonCrypto, and CryptoKit would be
// a second framework for one digest; PKCE needs exactly one
// hash — SHA-256 of the verifier — so the implementation is
// small, fixed, and pinned by test vectors in tests.swift.

func base64URLEncode(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

func base64URLDecode(_ string: String) -> Data? {
    var s = string
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    while s.count % 4 != 0 { s += "=" }
    return Data(base64Encoded: s)
}

func sha256(_ data: Data) -> Data {
    // Round constants: the first 32 bits of the fractional
    // parts of the cube roots of the first 64 primes.
    let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]
    var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                       0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]

    // Padding: message || 0x80 || zeros || the 64-bit
    // big-endian bit length, out to a multiple of 64 bytes.
    var message = [UInt8](data)
    let bitLength = UInt64(message.count) &* 8
    message.append(0x80)
    while message.count % 64 != 56 { message.append(0) }
    for shift in stride(from: 56, through: 0, by: -8) {
        message.append(UInt8((bitLength >> UInt64(shift)) & 0xff))
    }

    func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

    var w = [UInt32](repeating: 0, count: 64)
    for blockStart in stride(from: 0, to: message.count, by: 64) {
        for i in 0..<16 {
            let j = blockStart + i * 4
            w[i] = (UInt32(message[j]) << 24) | (UInt32(message[j + 1]) << 16)
                 | (UInt32(message[j + 2]) << 8) | UInt32(message[j + 3])
        }
        for i in 16..<64 {
            let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
            let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
            w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
        }
        var (a, b, c, d, e, f, g, hh) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
        for i in 0..<64 {
            let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
            let ch = (e & f) ^ (~e & g)
            let temp1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
            let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
            let maj = (a & b) ^ (a & c) ^ (b & c)
            let temp2 = s0 &+ maj
            hh = g; g = f; f = e; e = d &+ temp1
            d = c; c = b; b = a; a = temp1 &+ temp2
        }
        h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d
        h[4] &+= e; h[5] &+= f; h[6] &+= g; h[7] &+= hh
    }
    var digest = Data()
    for word in h {
        digest.append(UInt8((word >> 24) & 0xff))
        digest.append(UInt8((word >> 16) & 0xff))
        digest.append(UInt8((word >> 8) & 0xff))
        digest.append(UInt8(word & 0xff))
    }
    return digest
}

func sha256Hex(_ data: Data) -> String {
    sha256(data).map { String(format: "%02x", $0) }.joined()
}

// PKCE (RFC 7636): the verifier never leaves the app — only
// its SHA-256 rides in the authorize URL, and the token
// exchange proves possession. 32 random bytes → 43 chars.
func makePKCEVerifier() -> String {
    let bytes = (0..<32).map { _ in UInt8.random(in: UInt8.min ... UInt8.max) }
    return base64URLEncode(Data(bytes))
}

func pkceChallenge(for verifier: String) -> String {
    base64URLEncode(sha256(Data(verifier.utf8)))
}

func formEscape(_ value: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
}

struct AuthIdentity: Codable, Equatable {
    var name: String
    var email: String
    var subject: String   // the Cognito sub — sync data is keyed by this, never by email
}

// One stored session = one Keychain item (see AuthKeychain),
// so a rotated refresh token can never be half-written.
struct AuthSession: Codable {
    var idToken: String
    var accessToken: String
    var refreshToken: String
    var expiresAt: Double   // access-token expiry, seconds since 1970
    var identity: AuthIdentity

    func isExpired(at now: Double) -> Bool { now >= expiresAt }
    // Refresh a little early rather than mid-request.
    func needsRefresh(at now: Double) -> Bool { now >= expiresAt - 300 }
}

// The ID token arrives over TLS straight from the token
// endpoint, so the client decodes its claims without
// verifying the signature — verification is the sync API's
// job (the pool's JWKS, on every request).
func decodeJWTPayload(_ token: String) -> [String: Any]? {
    let parts = token.split(separator: ".")
    guard parts.count == 3, let data = base64URLDecode(String(parts[1])),
          let object = try? JSONSerialization.jsonObject(with: data),
          let claims = object as? [String: Any] else { return nil }
    return claims
}

func identityFromIDToken(_ token: String) -> AuthIdentity? {
    guard let claims = decodeJWTPayload(token),
          let subject = claims["sub"] as? String else { return nil }
    return AuthIdentity(name: claims["name"] as? String ?? "",
                        email: claims["email"] as? String ?? "",
                        subject: subject)
}

// MARK: Native email code flow (v2.19.3) — pure helpers
//
// The hosted-UI email path never reliably reached its
// code page, so the email code flow runs natively against
// the Cognito IDP API instead (the Mac client allows
// USER_AUTH): InitiateAuth asks for an EMAIL_OTP
// challenge, RespondToAuthChallenge answers it. A fresh
// address gets the same challenge — the account is
// created when the challenge completes — so nothing in
// the UI distinguishes sign-up from sign-in. These
// builders and the error copy are pure and pinned by
// tests.swift.

func initiateAuthBody(clientID: String, email: String) -> [String: Any] {
    [
        "ClientId": clientID,
        "AuthFlow": "USER_AUTH",
        "AuthParameters": [
            "USERNAME": email,
            "PREFERRED_CHALLENGE": "EMAIL_OTP"
        ]
    ]
}

func respondToAuthChallengeBody(clientID: String, email: String,
                                code: String, session: String) -> [String: Any] {
    [
        "ClientId": clientID,
        "ChallengeName": "EMAIL_OTP",
        "Session": session,
        "ChallengeResponses": [
            "USERNAME": email,
            "EMAIL_OTP_CODE": code
        ]
    ]
}

// Cognito's error names arrive in __type, sometimes
// carrying a namespace prefix ("...#CodeMismatchException")
// — match on the trailing name. The copy never echoes
// Cognito's own message: it is written for engineers, not
// for the person holding the code email.
func otpErrorMessage(cognitoType: String?, message: String?) -> String {
    let type = cognitoType?.split(separator: "#").last.map(String.init) ?? cognitoType
    switch type {
    case "CodeMismatchException":
        return "That code didn't match. Check it and try again."
    case "ExpiredCodeException":
        return "That code has expired. Send a new one and try again."
    case "NotAuthorizedException":
        return "This sign-in can't be completed that way."
    case "LimitExceededException", "TooManyRequestsException":
        return "Too many attempts. Wait a few minutes and try again."
    default:
        return "Something went wrong talking to ClipKeep Cloud. Check your connection and try again."
    }
}

// What the user is told when an account deletion does NOT
// go through. Every one of these paths leaves the account
// fully intact, and the copy says so — a failed delete
// must never read like a partial one. status is the HTTP
// status of the DELETE /account answer (0 = no answer at
// all: offline, DNS, timeout; 401 also stands in for "no
// usable token could be had", where a refused refresh has
// already ended the local session inside validIDToken —
// the account itself is still not deleted, and the copy
// says that too).
func deleteAccountErrorMessage(status: Int) -> String {
    switch status {
    case 0:
        return "Couldn't reach ClipKeep Cloud, so your account has not been deleted. Check your connection and try again."
    case 401:
        return "Your sign-in expired before the deletion went through, so your account has not been deleted. Sign in again and try once more."
    default:
        return "ClipKeep Cloud couldn't complete the deletion (error \(status)), so your account has not been deleted. Try again in a little while."
    }
}

/// The sign-in code a clipboard string carries, if it carries
/// one (v2.19.4): ignoring spaces and hyphens, the whole string
/// must be exactly six ASCII digits — "123456", " 123 456\n"
/// and "123-456" all read as the same code, while a sentence
/// containing a code, or a number of any other length, is not
/// a code. Strict on purpose: this feeds an automatic
/// sign-in attempt, so it may only fire on text that is
/// unmistakably a copied code.
func otpCodeFromClipboard(_ text: String?) -> String? {
    guard let text else { return nil }
    let stripped = text.filter { $0 != " " && $0 != "-" && $0 != "\t" && $0 != "\n" && $0 != "\r" }
    guard stripped.count == 6,
          stripped.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 })
    else { return nil }
    return stripped
}

/// Which secret-detection leg matched (v2.20.0). The
/// family rides along with the verdict so round 2's UI
/// (and any future tuning) can say WHY a clip was
/// flagged, not just that it was.
enum SecretFamily: String {
    case knownToken   // a recognised credential shape: prefix, JWT, PEM block
    case assignment   // keyword = value / keyword: value
    case highEntropy  // an unlabelled token with credential-grade entropy
}

/// Scan bounds for the secret detector (full audit
/// 2026-11-29, axis 4.3). Detection runs synchronously
/// inside ClipStore.insert — on the main thread, on the
/// capture path — so its cost must not scale with the
/// clip: a multi-megabyte paste (a log dump, a minified
/// bundle) would otherwise pay full token, assignment
/// and entropy scans over every character before the
/// copy even lands. The caps sit far above any
/// credential-bearing clip — keys and tokens are short,
/// and env/config files, the realistic multi-credential
/// clips, run from a few hundred bytes to a few KB — so
/// behaviour for every realistically-sized clip is
/// unchanged. The trade-off is explicit and accepted: a
/// secret buried beyond the cap in a giant clip will
/// not flag. Taxing every large copy for that case is
/// the worse bargain.
/// - secretScanCharacterCap: characters of clip text
///   the detector examines (~32K is thirty-odd pages of
///   text, an order of magnitude past a fat .env file).
let secretScanCharacterCap = 32_768
/// - secretEntropyTokenCharacterCap: the longest token
///   the entropy leg will judge. Unlabelled credential
///   tokens run 20–256 characters; 1,024 is four times
///   the top of that range. (Labelled long credentials
///   — JWTs — go through the known-token leg, which has
///   no per-token cap beyond the scanned prefix.)
let secretEntropyTokenCharacterCap = 1_024
/// - secretBareCodeCharacterCap: the longest clip the
///   bare-code gate will strip and count. A code is six
///   digits plus separators — a dozen characters in
///   practice; past this the clip is not a bare code,
///   and skipping the gate changes nothing downstream
///   (digits and separators match no leg anyway).
let secretBareCodeCharacterCap = 64

/// Secret detection (v2.20.0): does this clip's text look
/// like a credential — an API key, a password, a token?
///
/// FALSE POSITIVES ARE THE WORST FAILURE this feature can
/// have: a false negative leaves a secret in the history
/// (the pre-feature status quo), but a false positive
/// makes an ordinary clip vanish — it stops syncing and,
/// with auto-expire on, deletes itself after a paste or a
/// day. Every borderline call below is therefore biased
/// toward NOT secret, and the legs are deliberately
/// narrow:
///
/// - Only text clips are examined (kind is right there in
///   the signature): image, file and colour clips never
///   flag — a colour's hex and a path are not credentials.
/// - A clip that IS a link is never a secret: a URL is
///   material meant to be shared, query string and all.
/// - A bare 6-digit code is never a secret: codes are
///   transient by design, and the sign-in flow itself
///   (v2.19.4) treats a copied code as an ordinary clip.
/// - The assignment leg demands a keyword, a `:`/`=`
///   separator, and a value that does not read as prose
///   or as a placeholder — "the secret: patience" is a
///   sentence, not a credential.
/// - The entropy leg demands length, a digit, three
///   character classes and real entropy, and refuses
///   UUIDs, emails, paths, URLs and filenames outright.
/// - The scan is BOUNDED (the caps above): only a
///   prefix of the clip is examined and the entropy leg
///   skips very long tokens, so a multi-megabyte copy
///   cannot make capture pay for a full-text scan.
func detectSecret(kind: String, text: String?) -> SecretFamily? {
    guard kind == "text", let text else { return nil }
    if clipIsLink(kind: kind, text: text) { return nil }
    if text.count <= secretBareCodeCharacterCap, otpCodeFromClipboard(text) != nil { return nil }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    // Only the first secretScanCharacterCap characters
    // are examined (see the caps above): every leg below
    // works on this scanned prefix, so the detector's
    // worst case is fixed whatever the clip's size. For
    // any clip under the cap the scanned text is the
    // whole trimmed clip, exactly as before.
    let scanned = trimmed.count > secretScanCharacterCap
        ? String(trimmed.prefix(secretScanCharacterCap)) : trimmed
    // A PEM block is unmistakable and can span lines, so
    // it is tested against the scanned text, not per token.
    if scanned.contains("-----BEGIN "), scanned.contains("PRIVATE KEY-----") {
        return .knownToken
    }
    let tokens = scanned.split(whereSeparator: { $0.isWhitespace })
        .map { stripTokenEdges(String($0)) }
    for token in tokens where isKnownTokenShape(token) { return .knownToken }
    if secretAssignmentValue(in: scanned) != nil { return .assignment }
    for token in tokens where isHighEntropyToken(token) { return .highEntropy }
    return nil
}

/// The detection gate (v2.20.0 round 2): what a clip's
/// secret flag becomes when it is re-evaluated at a flag
/// point (insert, edit save). Detection on, the flag is
/// the detector's verdict, in both directions. Detection
/// off, the flag is left exactly as it was — the gate
/// skips the evaluation rather than clearing anything,
/// so toggling Detect off and back on never strips
/// protection from a clip flagged earlier. The detector
/// itself is never gated: tests call it unconditionally.
func secretFlagAfterRefresh(kind: String, text: String?, current: Bool, detectionEnabled: Bool) -> Bool {
    guard detectionEnabled else { return current }
    return detectSecret(kind: kind, text: text) != nil
}

/// The mask a secret clip's card shows instead of its
/// text (v2.20.0 round 2). A FIXED row of bullets — the
/// same string for every secret, whatever its length —
/// so the mask itself leaks nothing: not the content,
/// not even how long the secret is.
let secretMaskString = "••••••••"

/// What a card renders for a clip (v2.20.0 round 2): a
/// secret clip renders the mask unless it has been
/// revealed for this panel session; every other clip —
/// and a revealed secret — renders its ordinary preview.
/// Search still matches the real text locally (the
/// haystack is untouched): the mask is about
/// shoulder-surfing, not self-lockout, and a clip the
/// user searches for still surfaces — masked.
func secretDisplayPreview(for item: ClipItem, revealed: Bool) -> String {
    if item.isSecret && !revealed { return secretMaskString }
    return item.preview
}

/// The footer line a secret clip's card carries
/// (v2.20.0 round 2): it replaces the character count,
/// which would leak the secret's length. With
/// auto-expire on it also states the clip's fate; off,
/// it just names the clip as a secret. Nil for ordinary
/// clips, whose footer is footerText's business.
func secretFooterHint(isSecret: Bool, autoExpireEnabled: Bool) -> String? {
    guard isSecret else { return nil }
    return autoExpireEnabled ? "Secret · expires after paste or in 24h" : "Secret"
}

/// Strip the punctuation a token picks up from its
/// surroundings — the quotes and brackets of the JSON or
/// code it was copied out of, a trailing comma or full
/// stop — so shape tests see the token itself. Only the
/// edges are touched; the interior is the token.
func stripTokenEdges(_ token: String) -> String {
    token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`([{<"))
        .trimmingCharacters(in: CharacterSet(charactersIn: "\"'`)]}>,;.:"))
}

/// Recognised credential shapes (v2.20.0): prefixes and
/// structures so distinctive that the shape alone is the
/// verdict. Each leg also demands a plausible length —
/// the prefix on a stub is a fragment, not a credential.
func isKnownTokenShape(_ token: String) -> Bool {
    let n = token.count
    // OpenAI-style keys, including sk-proj- project keys.
    if token.hasPrefix("sk-"), n >= 20 { return true }
    // Stripe secret/restricted keys, live and test.
    if token.hasPrefix("sk_live_") || token.hasPrefix("rk_live_")
        || token.hasPrefix("sk_test_") || token.hasPrefix("rk_test_") {
        return n >= 24
    }
    // GitHub tokens: fine-grained PATs run long; the
    // classic gh*_ family is 40 characters in total.
    if token.hasPrefix("github_pat_") { return n >= 40 }
    if ["ghp_", "gho_", "ghu_", "ghs_", "ghr_"].contains(where: { token.hasPrefix($0) }) {
        return n >= 36
    }
    // AWS access key ids: AKIA (long-lived) or ASIA
    // (session) plus exactly 16 upper-case/digit chars.
    if n == 20, (token.hasPrefix("AKIA") || token.hasPrefix("ASIA")) {
        return token.dropFirst(4).allSatisfy { $0.isUppercase || $0.isNumber }
    }
    // Slack tokens: xox + one of b/a/p/r/s + a hyphen.
    if n >= 12, token.hasPrefix("xox"), token.dropFirst(4).hasPrefix("-"),
       let kindChar = token.dropFirst(3).first, "baprs".contains(kindChar) {
        return true
    }
    // Google API keys are exactly 39 chars from a
    // URL-safe alphabet, starting AIza.
    if token.hasPrefix("AIza"), n == 39 {
        return token.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }
    // Google OAuth access tokens start ya29.
    if token.hasPrefix("ya29.") { return n >= 15 }
    // JWTs: three base64url segments, the header segment
    // starting eyJ (the base64 of {"alg"...), and a
    // signature segment of real length.
    let segments = token.split(separator: ".", omittingEmptySubsequences: false)
    if segments.count == 3, segments[0].hasPrefix("eyJ"), segments[2].count >= 8,
       segments.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } }) {
        return true
    }
    return false
}

/// The assignment leg (v2.20.0): scan the text for a
/// credential keyword — password, api_key, client_secret
/// and kin — followed by a `:` or `=` and a value, and
/// return the value when the value itself is plausible
/// (see isPlausibleSecretValue). Segments containing
/// "://" are skipped whole: a URL's query string is not
/// an assignment, and the detector's link rule already
/// treats URLs as shareable material.
func secretAssignmentValue(in text: String) -> String? {
    let keywords = ["client_secret", "access_token", "auth_token",
                    "api_key", "api-key", "apikey", "password", "passwd", "secret"]
    for rawLine in text.split(whereSeparator: { $0.isNewline }) {
        let line = String(rawLine)
        if line.contains("://") { continue }
        for keyword in keywords {
            var searchFrom = line.startIndex
            while let range = line.range(of: keyword, options: .caseInsensitive,
                                         range: searchFrom..<line.endIndex) {
                // The character before must not be a letter
                // or a digit, so "xpassword" can't pose as
                // the keyword. An underscore is allowed:
                // my_api_key is a real variable name.
                var beforeOK = true
                if range.lowerBound != line.startIndex {
                    let c = line[line.index(before: range.lowerBound)]
                    beforeOK = !c.isLetter && !c.isNumber
                }
                if beforeOK, let value = assignmentValue(after: range.upperBound, in: line) {
                    return value
                }
                searchFrom = range.upperBound
            }
        }
    }
    return nil
}

/// The value half of an assignment: after the keyword,
/// optional spaces, a `:` or `=`, optional spaces, an
/// optional opening quote, then the value as one
/// whitespace-delimited run, minus any closing quote or
/// list punctuation the run swallowed. Nil when the
/// shape isn't an assignment or the value is prose, a
/// placeholder, or too short to be a credential.
func assignmentValue(after index: String.Index, in line: String) -> String? {
    var i = index
    while i < line.endIndex, line[i] == " " || line[i] == "\t" { i = line.index(after: i) }
    guard i < line.endIndex, line[i] == ":" || line[i] == "=" else { return nil }
    i = line.index(after: i)
    while i < line.endIndex, line[i] == " " || line[i] == "\t" { i = line.index(after: i) }
    guard i < line.endIndex else { return nil }
    if line[i] == "\"" || line[i] == "'" { i = line.index(after: i) }
    var value = ""
    while i < line.endIndex, !line[i].isWhitespace {
        value.append(line[i])
        i = line.index(after: i)
    }
    let stripped = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"',;"))
    guard isPlausibleSecretValue(stripped) else { return nil }
    return stripped
}

/// Whether an assignment's value can be a credential
/// (v2.20.0). Placeholders and documentation examples
/// (your-key-here, <...>, abc123, ...) are not secrets —
/// they are how READMEs teach, and flagging them would
/// cry wolf on every copied config sample. And a lone
/// lower-case word is prose far more often than a
/// password ("secret: patience"), so a value must carry
/// a digit, an upper-case letter, a symbol, or real
/// length before it counts.
func isPlausibleSecretValue(_ value: String) -> Bool {
    guard value.count >= 6 else { return false }
    let lower = value.lowercased()
    let placeholders: Set<String> = ["xxxxxx", "......", "changeme", "change-me",
                                     "password", "passwd", "example", "sample",
                                     "test", "testing", "demo", "null", "none",
                                     "redacted", "hidden", "secret", "abc123",
                                     "your-key-here", "your_api_key", "your-api-key",
                                     "insert-here", "placeholder"]
    if placeholders.contains(lower) { return false }
    if lower.hasPrefix("your-") || lower.hasPrefix("your_") { return false }
    if value.hasPrefix("<") || value.contains("...") { return false }
    if Set(value).count == 1 { return false }   // "aaaaaaaa" is not a credential
    let hasDigit = value.contains { $0.isNumber }
    let hasUpper = value.contains { $0.isUppercase }
    let hasSymbol = value.contains { !$0.isLetter && !$0.isNumber }
    return hasDigit || hasUpper || hasSymbol || value.count >= 12
}

/// Shannon entropy of a token, in bits per character:
/// how unpredictable its character distribution is.
/// Random credential material sits high (base64 tops out
/// at 6, hex at 4); natural language and identifiers sit
/// low, because their characters repeat unevenly.
func shannonEntropy(of token: String) -> Double {
    guard !token.isEmpty else { return 0 }
    var counts: [Character: Int] = [:]
    for ch in token { counts[ch, default: 0] += 1 }
    let n = Double(token.count)
    return counts.values.reduce(0.0) { acc, c in
        let p = Double(c) / n
        return acc - p * log2(p)
    }
}

/// The UUID shape (v2.20.0): 8-4-4-4-12 hex groups.
/// UUIDs are identifiers, not credentials, and the
/// entropy leg must never fire on one — its hyphens and
/// hex would otherwise flirt with the class test.
func isUUIDShape(_ token: String) -> Bool {
    let parts = token.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 5, parts.map(\.count) == [8, 4, 4, 4, 12] else { return false }
    return token.allSatisfy { $0.isHexDigit || $0 == "-" }
}

/// The high-entropy leg (v2.20.0): an unlabelled token
/// that still reads as generated credential material.
/// The bar, all of it required unless noted:
/// - length ≥ 20 (shorter strings are words and ids)
///   and ≤ secretEntropyTokenCharacterCap (longer
///   strings are blobs, not credentials);
/// - not an email, not a path, not a UUID, not a file
///   name with a known extension;
/// - a digit, and at least three character classes —
///   which alone excludes long English words (one class)
///   and hyphenated phrases (two);
/// - entropy ≥ 4.3 bits/char. A random base64 token
///   measures ~5+; a camelCase identifier with digits
///   (html5lib2to3ParserFactory) measures ~4.0 because
///   its letters repeat like language. 4.3 sits between
///   the two populations with room on both sides.
/// Pure hex is judged separately: hex tops out at 4.0
/// bits/char by construction, so the class test can
/// never pass it; instead length ≥ 48 (real hex API keys
/// run 64) and entropy ≥ 3.5 — which deliberately leaves
/// git SHAs (40) and MD5s (32) unflagged, because a
/// commit hash is an identifier, not a credential.
/// A slash-bearing token is a path or URL far more often
/// than a key; the one exception is base64 with slashes
/// (AWS secret keys): no leading slash, no dots, and an
/// unambiguous entropy ≥ 4.6.
func isHighEntropyToken(_ token: String) -> Bool {
    guard token.count >= 20 else { return false }
    // Past the token cap the string is a blob, not a
    // credential — and its entropy is the most expensive
    // computation in the detector (a per-character count
    // dictionary plus several full passes over the
    // token), so it is skipped rather than computed
    // (see the scan bounds above detectSecret).
    guard token.count <= secretEntropyTokenCharacterCap else { return false }
    if token.contains("@") || token.contains("\\") { return false }
    if isUUIDShape(token) { return false }
    if let dot = token.lastIndex(of: ".") {
        let ext = token[token.index(after: dot)...].lowercased()
        let fileExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "heic", "webp",
                                           "txt", "md", "pdf", "zip", "gz", "tar",
                                           "mov", "mp4", "mp3", "wav", "json", "xml",
                                           "html", "htm", "csv", "log", "swift", "js", "ts"]
        if fileExtensions.contains(ext) { return false }
    }
    let entropy = shannonEntropy(of: token)
    if token.allSatisfy({ $0.isHexDigit }) {
        return token.count >= 48 && entropy >= 3.5
    }
    var classes = 0
    if token.contains(where: { $0.isLowercase }) { classes += 1 }
    if token.contains(where: { $0.isUppercase }) { classes += 1 }
    if token.contains(where: { $0.isNumber }) { classes += 1 }
    if token.contains(where: { !$0.isLetter && !$0.isNumber }) { classes += 1 }
    guard token.contains(where: { $0.isNumber }), classes >= 3 else { return false }
    if token.contains("/") {
        guard !token.hasPrefix("/"), !token.contains("."), entropy >= 4.6 else { return false }
        return true
    }
    return entropy >= 4.3
}

/// Whether refreshList should do its rebuild (perf audit F1,
/// Nov 27, 2026): the feed is rebuilt only when someone can
/// see it. While the panel is visible, every call rebuilds —
/// exactly the old behaviour. While it is hidden, no call
/// rebuilds; the caller marks the feed dirty instead and the
/// work waits for the next open. On the panel-show path
/// itself (the panel is not yet on screen at the call) a
/// rebuild happens only when the feed is dirty, so a clean
/// reopen skips straight past it.
func feedShouldRebuild(panelVisible: Bool, panelShowing: Bool, dirty: Bool) -> Bool {
    if panelVisible { return true }
    return panelShowing && dirty
}

/// The panel's bottom-edge y (v2.20.2): the visible
/// frame's bottom, lifted clear of an auto-hidden bottom
/// Dock by the Dock's shown height (tile + ~26pt of
/// background and edge gap) plus 8pt of air. A permanently
/// visible Dock is already excluded from the visible
/// frame, and a side Dock needs no lift, so both keep the
/// plain anchor.
///
/// The lift is CLAMPED so the panel's top edge can never
/// pass the screen's top edge. Before v2.20.2 the lift
/// trusted the Dock's tile size without a bound: a bad
/// tilesize value parks the panel entirely off-screen
/// while the window still reports itself visible, and
/// every "Open ClipKeep" then fronts a window nobody can
/// see. With the clamp, the worst a bad value can do is
/// sit the panel flush with the top of the screen —
/// wrong-looking, but visible and recoverable.
func panelOriginY(screenMinY: CGFloat, screenMaxY: CGFloat, visibleMinY: CGFloat,
                  dockOrientation: String, dockAutohide: Bool, dockTileSize: Double,
                  panelHeight: CGFloat) -> CGFloat {
    var y = visibleMinY
    if dockOrientation == "bottom", dockAutohide {
        let tile: CGFloat = dockTileSize > 0 ? CGFloat(dockTileSize) : 48
        y = max(y, screenMinY + tile + 34)
    }
    let topLimit = max(screenMinY, screenMaxY - panelHeight)
    return min(y, topLimit)
}

/// One card's render key (perf audit F7 round 1,
/// Nov 30, 2026): a canonical string over EVERY input
/// rowView renders from, so two states with the same key
/// produce identical cards and a reused card can never
/// go stale. Enumerated by reading rowView, cardMenu,
/// footerText, bandColor, typeLabel and sourceAppIcon
/// field by field:
///
/// - kind — the body branch, the type label, the band.
/// - text — the text/link body preview, the colour
///   swatch and footer hex, the footer character count,
///   the colour band; link-ness (clipIsLink) derives
///   from kind + text, so the link branch, its band and
///   its label are covered too, as is the right-click
///   menu's Transform/JSON/URL presence, which reads
///   only text.
/// - pinned — the header pin mark, the footer pin
///   button, the menu's Pin/Unpin.
/// - board + the boards list — the footer popup's
///   header title and menu, the card menu's board
///   submenu. A boards-list change changes every key,
///   so every card rebuilds — the old behaviour for
///   that rare event.
/// - isSecret — the header lock + "Secret", the reveal
///   button, the menu item, the footer hint; and, for
///   secret clips only, the revealed flag (mask vs real
///   preview, lock glyph, eye glyph, menu wording) and
///   the auto-expire flag (the hint's wording). Both
///   are excluded for ordinary clips, so flipping them
///   never rebuilds a card they don't affect.
/// - isSnippet — the header snippet mark and the menu's
///   Mark/Unmark item.
/// - sourceApp + sourceBundleID — the band palette key
///   (bundle ID, falling back to app name) and the
///   source-app badge icon (bundle ID).
/// - imageFile — the image card's thumbnail binding and
///   footer format/dimensions; image bytes are
///   write-once under UUID names, so the name IS the
///   content's identity (the F5 cache keys on it too).
/// - ocrText — the image card's "Contains text" chip +
///   teaser, and the menu's Copy/Paste-as-Text items.
/// - filePath + remoteFileName — the file card's icon,
///   name (preview derives from these) and path line.
/// - linkTitle + linkImageFile — the link card's title
///   label and preview image binding.
/// - badge — the ⌘n header badge, the one rendered
///   value that comes from the card's POSITION, not the
///   clip: a capture that shifts a card's badge number
///   rebuilds that card (at most nine), and a reorder
///   that leaves every badge untouched rebuilds none.
///
/// Deliberately NOT in the key: createdAt — the header
/// time label is F4's refreshTimeLabels' job, updated
/// in place (and immutable per clip anyway);
/// linkChecked — never rendered, it only gates the
/// enrichment fetch, whose results land as linkTitle /
/// linkImageFile changes; contentHash and the origin /
/// updatedAt stamps — never rendered. One rendered
/// value lives outside the key by necessity: a file
/// card's footer byte count, which footerText reads
/// from the filesystem, not the clip — it catches up
/// on that card's next rebuild for any other reason.
///
/// Segments are length-prefixed: clip text is
/// arbitrary, so a bare separator join could collide
/// across a field boundary; a length prefix cannot.
func cardRenderKey(for item: ClipItem, badge: Int, revealed: Bool,
                   autoExpireEnabled: Bool, boards: [String]) -> String {
    var parts: [String] = []
    func add(_ s: String?) { parts.append(s.map { "\($0.count):\($0)" } ?? "-") }
    add(item.kind)
    add(item.text)
    parts.append(item.pinned ? "P" : "-")
    add(item.board)
    parts.append(item.isSecret ? "S" : "-")
    parts.append(item.isSnippet ? "T" : "-")
    if item.isSecret {
        parts.append(revealed ? "R" : "M")
        parts.append(autoExpireEnabled ? "E" : "-")
    }
    add(item.sourceApp)
    add(item.sourceBundleID)
    add(item.imageFile)
    add(item.ocrText)
    add(item.filePath)
    add(item.remoteFileName)
    add(item.linkTitle)
    add(item.linkImageFile)
    parts.append("B\(badge)")
    parts.append("N\(boards.count)")
    for name in boards { add(name) }
    return parts.joined(separator: "|")
}

/// The state of one rendered card: which clip it shows,
/// and the render key its view was built from.
struct FeedCardState: Equatable {
    let id: String
    let key: String
}

/// The diff between the cards on screen and the cards
/// a new visible list wants (perf audit F7 round 1):
/// keep reuses the existing view untouched, build makes
/// a card (or remakes one whose key changed), remove
/// tears one down. Sets, unordered — placement order is
/// the new list's own business.
struct FeedCardDiff: Equatable {
    var keep: Set<String>
    var build: Set<String>
    var remove: Set<String>
}

func feedCardDiff(old: [FeedCardState], new: [FeedCardState]) -> FeedCardDiff {
    let oldKeys = Dictionary(old.map { ($0.id, $0.key) },
                             uniquingKeysWith: { first, _ in first })
    let newIDs = Set(new.map { $0.id })
    var diff = FeedCardDiff(keep: [], build: [], remove: [])
    for state in new {
        if oldKeys[state.id] == state.key {
            diff.keep.insert(state.id)
        } else {
            diff.build.insert(state.id)
        }
    }
    for state in old where !newIDs.contains(state.id) {
        diff.remove.insert(state.id)
    }
    return diff
}

/// The one height every card in the feed takes (v2.21.0,
/// visual audit V1): the tallest card's natural height,
/// capped at the feed's own height so the document can
/// never outgrow the viewport (the same cap
/// applyCardHeightCap enforces per card). Until now each
/// card kept its own natural height, so one feed mixed
/// 131pt and 286pt cards and the short clips sat over a
/// void. Nil when there is nothing to uniform — no
/// cards, or a non-positive cap because the panel has
/// not laid out yet.
func uniformCardHeightTarget(naturalHeights: [CGFloat], cap: CGFloat) -> CGFloat? {
    guard let tallest = naturalHeights.max(), cap > 0 else { return nil }
    return min(tallest, cap)
}

/// The placement postcondition (v2.20.3): the feed's
/// arranged cards are exactly the desired clips, in
/// order — compared by the clip ids the cards carry as
/// their identifiers. placeCards checks this after
/// reconciling the arrangement, and again before it
/// trusts the result; a mismatch is what triggers the
/// self-heal fallback there.
func feedPlacementVerified(arrangedIDs: [String], desiredIDs: [String]) -> Bool {
    arrangedIDs == desiredIDs
}

/// True only for the clean-room CI self-test launch
/// (see AppController.runFeedProbe). Read once from
/// the process arguments; normal launches never set it.
/// Born Dec 2, 2026 as a one-off diagnostic on its own
/// branch — it found the blank feed's root cause the day
/// it was built — and made permanent on develop Dec 3,
/// 2026 as a standing dispatch-only regression check.
let feedProbeEnabled = ProcessInfo.processInfo.arguments.contains("--feed-probe")

/// Feed-probe stage marker: appends one line to
/// ~/clipkeep-probe/stage.txt, synchronously, so a CI
/// run that stalls still leaves a trail showing the
/// last stage reached. No-ops unless the probe is on.
func probeStage(_ name: String) {
    guard feedProbeEnabled else { return }
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("clipkeep-probe")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("stage.txt")
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(Data("\(name)\n".utf8))
        try? handle.close()
    } else {
        try? "\(name)\n".write(to: url, atomically: true, encoding: .utf8)
    }
}

/// Which pasteboard representation an image copy is captured
/// from (perf audit F2, Nov 27, 2026): the already-encoded
/// bytes, exactly as offered — PNG first (lossless, and what
/// the store has always held), then JPEG — and TIFF only when
/// nothing encoded was offered, since TIFF pays a transcode.
/// Returns the stored file's extension for the encoded
/// formats, "tiff" for the transcode path, and nil when the
/// pasteboard carries no image representation at all.
func imageCaptureFormat(hasPNG: Bool, hasJPEG: Bool, hasTIFF: Bool) -> String? {
    if hasPNG { return "png" }
    if hasJPEG { return "jpg" }
    if hasTIFF { return "tiff" }
    return nil
}

/// The HTML body a link fetch hands to meta extraction
/// (perf audit F8, Nov 27, 2026): the page, capped at `limit`
/// bytes (256 KB by default). The meta tags the fetch wants
/// live in the <head>, so nothing past the cap is ever read —
/// but an uncapped page costs a full download's worth of
/// string conversion and regex scanning per copied link.
/// When the cap lands mid–UTF-8 sequence, the trailing
/// partial bytes are dropped: left in, they would fail the
/// UTF-8 decode of the whole page and drop it to the Latin-1
/// fallback, garbling every non-ASCII title on it. (A
/// genuinely Latin-1 page loses only bytes at the unread
/// tail, and its decode never fails.) A meta tag the cap
/// cuts in half simply doesn't match — extraction sees one
/// fewer tag, never a crash or a garbage match.
func cappedHTMLData(_ data: Data, limit: Int = 262_144) -> Data {
    let limit = max(0, limit)
    guard data.count > limit else { return data }
    let bytes = [UInt8](data.prefix(limit))
    var end = bytes.count
    // Walk back over trailing continuation bytes (10xxxxxx)
    // to the sequence's lead byte.
    var continuations = 0
    var i = end - 1
    while i >= 0, continuations < 3, (bytes[i] & 0xC0) == 0x80 {
        continuations += 1
        i -= 1
    }
    if i < 0 {
        end = 0 // nothing but continuation bytes
    } else if continuations > 0 {
        let expected: Int
        switch bytes[i] {
        case 0xC0...0xDF: expected = 1
        case 0xE0...0xEF: expected = 2
        case 0xF0...0xF7: expected = 3
        default: expected = 0
        }
        // A complete sequence at the cut is kept whole;
        // anything else drops from the lead byte on.
        if continuations != expected { end = i }
    } else if bytes[i] >= 0xC0 {
        // The cut lands immediately after a lead byte whose
        // continuation bytes never made it.
        end = i
    }
    return Data(bytes[..<end])
}

/// The search haystack for one clip (perf audit F3,
/// Nov 27, 2026): the four fields a query is matched
/// against — text, ocrText, sourceApp, filePath — in that
/// order, each lowercased, a missing field read as "".
/// This is exactly the per-field preparation visibleItems
/// used to redo for every clip on every rebuild; it now
/// happens once, when a clip's content changes, and the
/// result is cached on the clip (see ClipItem.searchHaystack).
/// Four separate strings, never one joined string: the
/// match test is per field, and a joined string could
/// match a query spanning a field boundary.
func makeSearchHaystack(text: String?, ocrText: String?, sourceApp: String?, filePath: String?) -> [String] {
    [text, ocrText, sourceApp, filePath].map { ($0 ?? "").lowercased() }
}

/// Whether a cached haystack matches a query (perf audit
/// F3): the query — already trimmed and lowercased by the
/// caller — matches when any ONE field contains it. This
/// is the identical test the uncached code ran field by
/// field, so a cached clip and an uncached one answer
/// every query the same way.
func searchHaystackMatches(_ haystack: [String], query: String) -> Bool {
    haystack.contains { $0.contains(query) }
}

/// The pill-badge counts for the whole history in ONE
/// pass (perf audit F3): previously each of the six tabs
/// ran its own full filter over the store — six passes,
/// two of them re-deriving the link test per clip — on
/// every rebuild. The buckets replicate countForType's
/// branches exactly: "link" is the derived link test (a
/// text clip whose whole text is one URL), "text" is the
/// text clips that are not links, "all" is everything,
/// and image/file/color are plain kind matches. Clips of
/// any other kind fall in no bucket but "all", exactly as
/// before — the tab list has no other kinds.
func pillTypeCounts(for items: [ClipItem]) -> [String: Int] {
    var counts: [String: Int] = ["all": items.count, "text": 0, "link": 0,
                                  "image": 0, "file": 0, "color": 0]
    for item in items {
        if clipIsLink(kind: item.kind, text: item.text) {
            counts["link"]! += 1
        } else if item.kind == "text" {
            counts["text"]! += 1
        } else if item.kind == "image" || item.kind == "file" || item.kind == "color" {
            counts[item.kind]! += 1
        }
    }
    return counts
}

/// The board popup's entries below its two fixed rows
/// (perf audit F3): the saved boards in their saved
/// order, then any board a clip is filed under that is
/// not saved, in first-appearance order, duplicates
/// collapsed. This list IS the menu's variable content,
/// so refreshList rebuilds the menu only when the list
/// differs from the last build — and a board rename,
/// creation, deletion, or first filing under an unsaved
/// board all change it.
func boardPopupNames(boards: [String], itemBoards: [String?]) -> [String] {
    var names = boards
    for board in itemBoards {
        if let board, !names.contains(board) { names.append(board) }
    }
    return names
}

/// Smart Boards (Dec 10, 2026): automatic board assignment
/// by source — the same rules the phone implements in
/// smartboard.ts, ported line-for-line so a clip files
/// identically on either device. A board name matches on
/// its CORE name: emoji and symbols are stripped and case
/// is folded, so the board "Instagram 📸" is the board the
/// instagram stem matches. The emoji itself never matches
/// anything — a board named only "📸" keys to empty and is
/// unmatchable. The matcher only ever names an EXISTING
/// board; it creates nothing.

/// A board name's match key: emoji/symbols removed, case
/// folded, whitespace collapsed and trimmed.
func normalizeBoardKey(_ name: String) -> String {
    var kept = String.UnicodeScalarView()
    for scalar in name.unicodeScalars {
        if CharacterSet.symbols.contains(scalar) { continue }
        if scalar.properties.isEmojiPresentation { continue }
        if scalar == "\u{FE0F}" || scalar == "\u{200D}" || scalar == "\u{20E3}" { continue }
        kept.append(scalar)
    }
    let lowered = String(kept).lowercased()
    return lowered.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}

private let smartBoardSecondLevelSuffixes: Set<String> = [
    "co.uk", "org.uk", "ac.uk", "com.au", "net.au", "org.au",
    "co.nz", "org.nz", "com.br", "co.jp", "ne.jp", "com.cn",
    "com.tw", "com.hk", "co.in", "com.mx", "com.sg", "co.za",
    "com.ar", "com.pl",
]

/// Shorteners / shim hosts whose registrable domain is not
/// the name a board would carry. Deliberately tiny: only
/// aliases whose target is unambiguous (t.co is not one —
/// anything can hide behind it).
private let smartBoardDomainAliases: [String: String] = [
    "instagr.am": "instagram",
    "youtu.be": "youtube",
    "fb.watch": "facebook",
]

private let smartBoardHostPrefixes = ["www.", "m.", "mobile.", "l."]

/// The first http(s) URL inside a text, or nil.
func smartBoardFirstURL(in text: String) -> String? {
    let https = text.range(of: "https://", options: .caseInsensitive)?.lowerBound
    let http = text.range(of: "http://", options: .caseInsensitive)?.lowerBound
    guard let start = [https, http].compactMap({ $0 }).min() else { return nil }
    let tail = text[start...]
    let end = tail.firstIndex(where: { $0.isWhitespace || "<>\"')]".contains($0) }) ?? tail.endIndex
    return String(tail[..<end])
}

/// The board-facing stem of a URL's host: prefixes stripped
/// (www., m., and the link-shim l.), the registrable domain
/// reduced to its distinctive label (instagram.com →
/// instagram, bbc.co.uk → bbc), aliases resolved.
func smartBoardDomainStem(_ url: String) -> String? {
    guard let schemeRange = url.range(of: "://") else { return nil }
    var host = String(url[schemeRange.upperBound...])
    if let cut = host.firstIndex(where: { "/?#".contains($0) }) {
        host = String(host[..<cut])
    }
    host = host.lowercased()
    if let at = host.lastIndex(of: "@") {
        host = String(host[host.index(after: at)...])
    }
    host = host.split(separator: ":").first.map(String.init) ?? host
    var stripping = true
    while stripping {
        stripping = false
        for prefix in smartBoardHostPrefixes where host.hasPrefix(prefix) {
            host = String(host.dropFirst(prefix.count))
            stripping = true
        }
    }
    let labels = host.split(separator: ".").map(String.init).filter { !$0.isEmpty }
    guard labels.count >= 2 else { return nil }
    let lastTwo = labels.suffix(2).joined(separator: ".")
    let registrable = smartBoardSecondLevelSuffixes.contains(lastTwo) && labels.count >= 3
        ? labels.suffix(3).joined(separator: ".")
        : lastTwo
    if let alias = smartBoardDomainAliases[registrable] { return alias }
    return registrable.split(separator: ".").first.map(String.init)
}

private let smartBoardIDStopSegments: Set<String> = [
    "com", "net", "org", "io", "co", "app", "apps", "android", "ios", "mobile", "www",
]

/// Well-known bundle stems that are not the app's name.
private let smartBoardAppStemAliases: [String: String] = [
    "katana": "facebook", // com.facebook.katana
    "orca": "messenger", // com.facebook.orca
    "mobilesafari": "safari", // com.apple.mobilesafari
]

/// Ordered match keys for a clip's source identity: for
/// each of sourceId then sourceApp, a bundle/package id
/// first contributes its app stem, then the value's own
/// normalized form (the whole name for a plain app name).
func smartBoardSourceKeys(sourceApp: String?, sourceId: String?) -> [String] {
    var keys: [String] = []
    func push(_ key: String?) {
        guard let key, !key.isEmpty, !keys.contains(key) else { return }
        keys.append(key)
    }
    for raw in [sourceId, sourceApp] {
        guard let raw else { continue }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { continue }
        if trimmed.contains(".") && !trimmed.contains(" ") {
            let segments = trimmed.lowercased().split(separator: ".").map(String.init)
                .filter { !$0.isEmpty && !smartBoardIDStopSegments.contains($0) }
            if let stem = segments.last {
                push(smartBoardAppStemAliases[stem] ?? stem)
            }
        }
        push(normalizeBoardKey(trimmed))
    }
    return keys
}

/// The existing board a clip's source names, spelled the
/// way the board itself is spelled — or nil when no board
/// matches (or none exists). Signals in order: source app
/// identity, then the domain stem of the first URL in the
/// text. First board wins when two boards share a key.
func smartBoardMatch(sourceApp: String?, sourceId: String?, text: String?, boards: [String]) -> String? {
    var byKey: [String: String] = [:]
    for name in boards {
        let key = normalizeBoardKey(name)
        if !key.isEmpty && byKey[key] == nil { byKey[key] = name }
    }
    if byKey.isEmpty { return nil }
    var candidates = smartBoardSourceKeys(sourceApp: sourceApp, sourceId: sourceId)
    if let text, let url = smartBoardFirstURL(in: text),
       let stem = smartBoardDomainStem(url), !candidates.contains(stem) {
        candidates.append(stem)
    }
    for candidate in candidates {
        if let hit = byKey[candidate] { return hit }
    }
    return nil
}

/// The app popup's entries below "All apps" (perf audit
/// F3): the distinct source apps across the history,
/// sorted. Like the board list, this is the menu's whole
/// variable content and therefore its change signal — a
/// first clip from a new app changes it; any other edit
/// to a clip does not.
func appPopupNames(sourceApps: [String?]) -> [String] {
    Set(sourceApps.compactMap { $0 }).sorted()
}

/// The decoded-byte cost of one cached thumbnail (perf
/// audit F5): width × height × 4 bytes (RGBA) of the
/// thumbnail actually cached — the number NSCache charges
/// against its budget for the entry.
func thumbnailByteCost(width: Int, height: Int) -> Int {
    max(0, width) * max(0, height) * 4
}

/// The thumbnail cache's total byte budget (perf audit F5).
/// A 552px thumbnail costs at most 552 × 552 × 4 ≈ 1.2 MB
/// (a square image) and typically ~0.7 MB (a 16:9
/// screenshot), so 48 MB holds roughly 40–70 thumbnails —
/// several screenfuls of the card feed plus scroll
/// headroom — while capping the cache's worst case far
/// below the old dictionary's 300 entries (up to ~350 MB
/// at the same per-image cost) before its wipe-all cliff.
let thumbnailCacheBudgetBytes = 48 * 1024 * 1024

/// In-flight bookkeeping for background thumbnail decodes
/// (perf audit F5): the first requester for a file starts
/// its decode; later requesters for the same file while it
/// runs are coalesced onto that one decode instead of
/// starting duplicates. Main thread only, like the cache
/// and the waiter list it guards.
struct ThumbnailLoadBookkeeping {
    private(set) var inFlight: Set<String> = []

    func isInFlight(_ name: String) -> Bool { inFlight.contains(name) }

    /// True when this call starts the decode (the name was
    /// not already in flight).
    mutating func begin(_ name: String) -> Bool {
        inFlight.insert(name).inserted
    }

    mutating func finish(_ name: String) {
        inFlight.remove(name)
    }
}

/// The draw rect for painting a source image into a
/// target tile aspect-FILL (v2.21.0, visual audit V7):
/// the source scaled until it covers the tile on both
/// axes, centred, so the overflow is cropped evenly by
/// the tile's own bounds. Pure geometry — the rect can
/// extend past the tile (negative origin); the caller
/// draws it into a tile-sized image and the excess
/// simply never lands. Degenerate inputs (a zero-sized
/// source or tile) fall back to the plain tile rect.
func aspectFillDrawRect(sourceWidth: CGFloat, sourceHeight: CGFloat,
                        targetWidth: CGFloat, targetHeight: CGFloat) -> NSRect {
    guard sourceWidth > 0, sourceHeight > 0, targetWidth > 0, targetHeight > 0 else {
        return NSRect(x: 0, y: 0, width: max(0, targetWidth), height: max(0, targetHeight))
    }
    let scale = max(targetWidth / sourceWidth, targetHeight / sourceHeight)
    let w = sourceWidth * scale
    let h = sourceHeight * scale
    return NSRect(x: (targetWidth - w) / 2, y: (targetHeight - h) / 2, width: w, height: h)
}

/// A copy of img re-rendered at exactly the tile's size,
/// aspect-filled (v2.21.0, visual audit V7). An image
/// card's tile used NSImageView's proportional scaling,
/// which letterboxes anything whose aspect differs from
/// the tile's — a square clip floated in a grey box with
/// dead space either side. The derived copy matches the
/// tile's aspect, so the view's own proportional scaling
/// becomes a no-op and the picture fills the tile edge
/// to edge, centre-cropped, never distorted. The cached
/// thumbnail itself is untouched (it is shared with the
/// link cards, which keep their proportional tiles).
func aspectFillImage(_ img: NSImage, targetWidth: CGFloat, targetHeight: CGFloat) -> NSImage {
    let src = img.size
    let rect = aspectFillDrawRect(sourceWidth: src.width, sourceHeight: src.height,
                                  targetWidth: targetWidth, targetHeight: targetHeight)
    let out = NSImage(size: NSSize(width: targetWidth, height: targetHeight))
    out.lockFocus()
    img.draw(in: rect, from: NSRect(origin: .zero, size: src), operation: .copy, fraction: 1)
    out.unlockFocus()
    return out
}

// Tokens in ONE generic-password item, marked
// ThisDeviceOnly: they must not roam via iCloud Keychain or
// migrate to another Mac (RESEARCH-NOTES §4). Reads are
// failure-tolerant — a missing or unreadable item simply
// means "signed out", which matters because ad-hoc signing
// changes the app's code identity between builds and can
// orphan Keychain items across updates (the v2.16.5 TCC
// lesson, in Keychain form).
enum AuthKeychain {
    static let service = "io.starterdev.clipkeep.auth"
    static let account = "session"

    static func save(_ session: AuthSession) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemUpdate(query as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    static func load() -> AuthSession? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(AuthSession.self, from: data)
    }

    static func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

final class AuthManager: NSObject, ASWebAuthenticationPresentationContextProviding {
    enum State: Equatable {
        case signedOut
        case signingIn
        case signedIn(AuthIdentity)
        case error(String)
    }

    // The native email code flow's progress (v2.19.3),
    // tracked apart from State: a code round trip is not a
    // sign-in state, and the surfaces render it inside the
    // signed-out card rather than as a global change.
    enum OTPPhase: Equatable {
        case idle
        case sending
        case awaitingCode(email: String, destination: String)
        case confirming
    }

    private(set) var state: State = .signedOut {
        didSet { onStateChange?() }
    }
    private(set) var session: AuthSession?

    private(set) var otpPhase: OTPPhase = .idle {
        didSet { onStateChange?() }
    }
    // The code card's error line. Set before the phase
    // change that accompanies it wherever both move, so
    // the refresh it fires already shows the final pair.
    var otpError: String? {
        didSet { onStateChange?() }
    }
    private var otpSession: String?

    // Wired by AppController: refresh the panel + Settings on
    // every transition, show the "not live yet" alert, and
    // surface why an account deletion didn't go through.
    var onStateChange: (() -> Void)?
    var onNotConfigured: (() -> Void)?
    var onDeleteFailed: ((String) -> Void)?
    // The window the system auth sheet anchors to — the
    // Settings window or the panel, whichever invoked it.
    weak var anchorWindow: NSWindow?

    private var webSession: ASWebAuthenticationSession?
    private var pendingVerifier: String?
    private var pendingState: String?

    override init() {
        let stored = AuthKeychain.load()
        session = stored
        super.init()
        if let stored {
            state = .signedIn(stored.identity)
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchorWindow ?? NSApp.keyWindow ?? NSApp.windows.first ?? ASPresentationAnchor()
    }

    private func restoreState() {
        if let current = session {
            state = .signedIn(current.identity)
        } else {
            state = .signedOut
        }
    }

    func signIn(provider: AuthProvider, loginHint: String? = nil) {
        guard AuthConfig.isConfigured else {
            onNotConfigured?()
            return
        }
        guard webSession == nil else { return }
        let verifier = makePKCEVerifier()
        let nonce = UUID().uuidString
        pendingVerifier = verifier
        pendingState = nonce
        guard let url = AuthConfig.authorizeURL(provider: provider, state: nonce,
                                                challenge: pkceChallenge(for: verifier),
                                                loginHint: loginHint) else {
            state = .error("Couldn't build the sign-in address.")
            return
        }
        state = .signingIn
        let web = ASWebAuthenticationSession(url: url, callbackURLScheme: AuthConfig.callbackScheme) { [weak self] callbackURL, error in
            DispatchQueue.main.async {
                self?.finishSignIn(callbackURL: callbackURL, error: error)
            }
        }
        web.presentationContextProvider = self
        web.prefersEphemeralWebBrowserSession = false
        webSession = web
        if !web.start() {
            webSession = nil
            state = .error("Couldn't open the sign-in sheet.")
        }
    }

    // Cancels an in-flight web sign-in (v2.19.3): the
    // sheet closes and the state restores to whatever it
    // was. The completion the cancel triggers lands on
    // the same restore, so the two can't fight.
    func cancelWebSignIn() {
        guard let web = webSession else { return }
        webSession = nil
        pendingVerifier = nil
        pendingState = nil
        web.cancel()
        restoreState()
    }

    private func finishSignIn(callbackURL: URL?, error: Error?) {
        webSession = nil
        if let error {
            // The completion's errors are all in the
            // ASWebAuthenticationSession domain; a cancelled
            // sheet (code 1) is the common one and is not an
            // error state — the user just changed their mind.
            if (error as NSError).code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                restoreState()
            } else {
                state = .error(error.localizedDescription)
            }
            return
        }
        guard let callbackURL,
              let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false),
              let items = components.queryItems else {
            state = .error("Sign-in didn't return to ClipKeep.")
            return
        }
        if let message = items.first(where: { $0.name == "error_description" })?.value
            ?? items.first(where: { $0.name == "error" })?.value {
            state = .error(message)
            return
        }
        guard items.first(where: { $0.name == "state" })?.value == pendingState,
              let code = items.first(where: { $0.name == "code" })?.value,
              let verifier = pendingVerifier else {
            state = .error("Sign-in returned an unexpected response.")
            return
        }
        pendingState = nil
        pendingVerifier = nil
        exchangeCode(code, verifier: verifier)
    }

    private func exchangeCode(_ code: String, verifier: String) {
        performTokenRequest(form: [
            "grant_type": "authorization_code",
            "client_id": AuthConfig.clientID,
            "code": code,
            "redirect_uri": AuthConfig.redirectURI,
            "code_verifier": verifier
        ]) { [weak self] newSession, _ in
            if let newSession {
                self?.state = .signedIn(newSession.identity)
            } else {
                self?.state = .error("Sign-in couldn't be completed.")
            }
        }
    }

    // Refresh once when the access token is at/past the skew
    // window. Rotation rule (RESEARCH-NOTES §2): when the
    // response carries a NEW refresh token it always replaces
    // the stored one, and the merged session is written to
    // the Keychain before the state changes — a crash
    // mid-refresh can't lose the session. A refused refresh
    // means the session is over: fall back to signed-out
    // quietly, a state change and never a modal.
    func refreshIfNeeded() {
        guard AuthConfig.isConfigured, let current = session,
              current.needsRefresh(at: Date().timeIntervalSince1970),
              !current.refreshToken.isEmpty else { return }
        validIDToken(forceRefresh: true) { _ in }
    }

    // A usable ID token, for the sync engine's API calls:
    // the stored token while it is fresh, a refreshed one
    // otherwise — or forced, after the API answered 401.
    // The completion runs on the main queue. A refused
    // refresh ends the session exactly as refreshIfNeeded
    // always has (Keychain cleared, signed out quietly,
    // never a modal); any other failure also completes nil,
    // and the caller decides whether it was expiry or
    // weather.
    func validIDToken(forceRefresh: Bool, completion: @escaping (String?) -> Void) {
        guard let current = session else { completion(nil); return }
        if !forceRefresh, !current.needsRefresh(at: Date().timeIntervalSince1970) {
            completion(current.idToken)
            return
        }
        guard AuthConfig.isConfigured, !current.refreshToken.isEmpty else {
            completion(nil)
            return
        }
        performTokenRequest(form: [
            "grant_type": "refresh_token",
            "client_id": AuthConfig.clientID,
            "refresh_token": current.refreshToken
        ]) { [weak self] newSession, failure in
            if let newSession {
                completion(newSession.idToken)
            } else if failure == .refused {
                // The grant is dead (audit C4): the session
                // is over — clear it exactly as before.
                self?.session = nil
                AuthKeychain.clear()
                self?.state = .signedOut
                completion(nil)
            } else {
                // Transient (audit C4, v2.21.1): a timeout, a
                // DNS failure, a 5xx — weather, not a verdict.
                // Complete nil WITHOUT touching the stored
                // session; the next call retries the refresh.
                completion(nil)
            }
        }
    }

    // How a failed token-endpoint round trip failed
    // (v2.21.1, audit C4). Only .refused ends a session.
    enum TokenRequestFailure {
        case refused    // HTTP 400 with an OAuth error body — the grant is dead
        case transient  // transport error, 5xx, undecodable body — weather
    }

    // The refusal test, pure so the suite can pin it: a
    // refresh is refused only when the endpoint answered
    // (no transport failure) with HTTP 400 and an OAuth
    // `error` field (invalid_grant and friends). Everything
    // else — including a 400 with no error body — is
    // transient weather.
    static func tokenFailureKind(statusCode: Int?, transportFailed: Bool, jsonError: String?) -> TokenRequestFailure {
        if !transportFailed, statusCode == 400, jsonError != nil { return .refused }
        return .transient
    }

    // One token-endpoint round trip, shared by the code
    // exchange and refresh. The completion runs on the main
    // queue, with the Keychain already updated. On failure
    // the completion also carries the failure kind
    // (v2.21.1, audit C4) — the refresh caller must know
    // a refusal from weather; the code-exchange caller
    // treats any failure the same.
    private func performTokenRequest(form: [String: String], completion: @escaping (AuthSession?, TokenRequestFailure?) -> Void) {
        guard let url = URL(string: AuthConfig.tokenEndpoint) else { completion(nil, .transient); return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form
            .map { "\(formEscape($0.key))=\(formEscape($0.value))" }
            .joined(separator: "&")
            .data(using: .utf8)
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            var tokens: (idToken: String, accessToken: String, refreshToken: String?, expiresIn: Double)?
            var json: [String: Any]?
            if let data,
               let object = try? JSONSerialization.jsonObject(with: data) {
                json = object as? [String: Any]
            }
            if let json,
               let idToken = json["id_token"] as? String,
               let accessToken = json["access_token"] as? String {
                tokens = (idToken, accessToken, json["refresh_token"] as? String,
                          (json["expires_in"] as? NSNumber)?.doubleValue ?? 3600)
            }
            let statusCode = (response as? HTTPURLResponse)?.statusCode
            DispatchQueue.main.async {
                var result: AuthSession?
                if let tokens {
                    result = self?.adoptSession(idToken: tokens.idToken,
                                                accessToken: tokens.accessToken,
                                                refreshToken: tokens.refreshToken,
                                                expiresIn: tokens.expiresIn)
                }
                if let result {
                    completion(result, nil)
                } else {
                    completion(nil, Self.tokenFailureKind(statusCode: statusCode,
                                                          transportFailed: error != nil,
                                                          jsonError: json?["error"] as? String))
                }
            }
        }.resume()
    }

    // Adopts a fresh token set from either sign-in path
    // (the OAuth token endpoint above, the email code
    // flow below): builds the session, stores it, writes
    // the Keychain BEFORE the state changes — a crash
    // mid-write can't lose the session — clears any email
    // code round trip still in flight, and lands on
    // signed-in. Returns nil when the ID token doesn't
    // decode. Call on the main queue.
    @discardableResult
    private func adoptSession(idToken: String, accessToken: String,
                              refreshToken: String?, expiresIn: Double) -> AuthSession? {
        guard let identity = identityFromIDToken(idToken) else { return nil }
        // Rotation: a new refresh token in the response
        // always wins; only when the response omits one
        // does the stored token carry over. (The email
        // code flow's response always carries one.)
        let refresh = refreshToken ?? session?.refreshToken ?? ""
        let newSession = AuthSession(idToken: idToken, accessToken: accessToken,
                                     refreshToken: refresh,
                                     expiresAt: Date().timeIntervalSince1970 + expiresIn,
                                     identity: identity)
        session = newSession
        AuthKeychain.save(newSession)
        if otpPhase != .idle || otpError != nil || otpSession != nil {
            otpSession = nil
            otpError = nil
            otpPhase = .idle
        }
        state = .signedIn(identity)
        return newSession
    }

    // MARK: Native email code flow (v2.19.3)

    // Asks Cognito to email a one-time code. Also the
    // Resend path: calling again with the same address
    // starts a fresh challenge with a fresh session.
    func startEmailOTP(email: String) {
        switch otpPhase {
        case .idle, .awaitingCode: break
        case .sending, .confirming: return
        }
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, address.contains("@") else {
            otpError = "Enter your email address first."
            return
        }
        guard AuthConfig.isConfigured else {
            onNotConfigured?()
            return
        }
        otpError = nil
        otpPhase = .sending
        performIDPRequest(target: "AWSCognitoIdentityProviderService.InitiateAuth",
                          body: initiateAuthBody(clientID: AuthConfig.clientID, email: address)) { [weak self] json, errorType, _ in
            guard let self, self.otpPhase == .sending else { return }
            if let json, let result = json["AuthenticationResult"] as? [String: Any] {
                // No challenge was needed — rare, but the
                // tokens are the whole point either way.
                if self.completeOTPSignIn(result) { return }
                self.otpError = otpErrorMessage(cognitoType: nil, message: nil)
                self.otpPhase = .idle
                return
            }
            if let json, (json["ChallengeName"] as? String) == "EMAIL_OTP",
               let session = json["Session"] as? String {
                let parameters = json["ChallengeParameters"] as? [String: Any]
                let destination = parameters?["CODE_DELIVERY_DESTINATION"] as? String ?? address
                self.otpSession = session
                self.otpPhase = .awaitingCode(email: address, destination: destination)
                return
            }
            self.otpError = otpErrorMessage(cognitoType: errorType, message: nil)
            self.otpPhase = .idle
        }
    }

    func confirmEmailOTP(code: String) {
        guard case .awaitingCode(let email, let destination) = otpPhase,
              let sentSession = otpSession else { return }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            otpError = "Enter the code from the email first."
            return
        }
        otpError = nil
        otpPhase = .confirming
        performIDPRequest(target: "AWSCognitoIdentityProviderService.RespondToAuthChallenge",
                          body: respondToAuthChallengeBody(clientID: AuthConfig.clientID,
                                                           email: email, code: trimmed,
                                                           session: sentSession)) { [weak self] json, errorType, _ in
            guard let self else { return }
            // A cancel (or a newer flow) while the answer
            // was in flight wins: the late response is not
            // adopted.
            guard self.otpPhase == .confirming, self.otpSession == sentSession else { return }
            if let json, let result = json["AuthenticationResult"] as? [String: Any],
               self.completeOTPSignIn(result) {
                return
            }
            // Back to code entry with the reason showing.
            // The stored session usually survives a wrong
            // or expired code; if Cognito killed it, the
            // next answer fails too and Resend starts over.
            self.otpError = otpErrorMessage(cognitoType: errorType, message: nil)
            self.otpPhase = .awaitingCode(email: email, destination: destination)
        }
    }

    func cancelEmailOTP() {
        otpSession = nil
        otpError = nil
        otpPhase = .idle
    }

    // The AuthenticationResult half of either IDP call.
    // Its keys are CamelCase, unlike the OAuth token
    // endpoint's snake_case.
    private func completeOTPSignIn(_ tokenJSON: [String: Any]) -> Bool {
        guard let idToken = tokenJSON["IdToken"] as? String,
              let accessToken = tokenJSON["AccessToken"] as? String else { return false }
        let expiresIn = (tokenJSON["ExpiresIn"] as? NSNumber)?.doubleValue ?? 3600
        return adoptSession(idToken: idToken, accessToken: accessToken,
                            refreshToken: tokenJSON["RefreshToken"] as? String,
                            expiresIn: expiresIn) != nil
    }

    // One Cognito IDP API round trip. The completion runs
    // on the main queue with the parsed payload and, for
    // an error payload, its __type and message (the UI
    // copy comes from otpErrorMessage, never from
    // Cognito's own wording).
    private func performIDPRequest(target: String, body: [String: Any],
                                   completion: @escaping ([String: Any]?, String?, String?) -> Void) {
        guard let url = URL(string: AuthConfig.idpEndpoint),
              let httpBody = try? JSONSerialization.data(withJSONObject: body) else {
            DispatchQueue.main.async { completion(nil, nil, nil) }
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-amz-json-1.1", forHTTPHeaderField: "Content-Type")
        request.setValue(target, forHTTPHeaderField: "X-Amz-Target")
        request.httpBody = httpBody
        URLSession.shared.dataTask(with: request) { data, _, _ in
            var json: [String: Any]?
            var errorType: String?
            var errorMessage: String?
            if let data,
               let object = try? JSONSerialization.jsonObject(with: data),
               let parsed = object as? [String: Any] {
                json = parsed
                errorType = parsed["__type"] as? String
                errorMessage = parsed["message"] as? String
            }
            DispatchQueue.main.async { completion(json, errorType, errorMessage) }
        }.resume()
    }

    // Local sign-out (RESEARCH-NOTES §4): revoke the refresh
    // token best-effort so it dies server-side too, clear the
    // Keychain, and leave the local history untouched. Global
    // sign-out is deliberately NOT what this does.
    func signOut() {
        if AuthConfig.isConfigured, let current = session, !current.refreshToken.isEmpty,
           let url = URL(string: AuthConfig.revokeEndpoint) {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = "client_id=\(formEscape(AuthConfig.clientID))&token=\(formEscape(current.refreshToken))&token_type_hint=refresh_token"
                .data(using: .utf8)
            URLSession.shared.dataTask(with: request) { _, _, _ in }.resume()
        }
        session = nil
        AuthKeychain.clear()
        otpSession = nil
        otpError = nil
        otpPhase = .idle
        state = .signedOut
    }

    // Account deletion: DELETE /account wipes the Cognito
    // user, every sync row and every stored image
    // server-side. AppController confirms with the user
    // first, then lands here. On success the completion
    // receives the deleted account's subject — AppController
    // finishes the local half that lives outside
    // AuthManager through it (the sync engine's record for
    // the account, the sync toggle) — while the session
    // half happens here, as the same plain teardown as
    // signOut's local part, minus the revoke: the tokens
    // died with the user, so there is nothing to revoke.
    // The teardown is assignments only, so it cannot half
    // happen: once the server has said yes, this Mac lands
    // signed out no matter what. On any failure the
    // account AND the local session stay exactly as they
    // were, and the reason surfaces through onDeleteFailed
    // — with one inherited exception: if Cognito refuses
    // the token refresh mid-flight, validIDToken ends the
    // local session as it always has; the message still
    // says plainly that the account was not deleted.
    func deleteAccount(completion: @escaping (String) -> Void) {
        guard let current = session else { return }
        let subject = current.identity.subject
        performDeleteAccount(isRetry: false) { [weak self] status in
            guard let self else { return }
            if (200..<300).contains(status) {
                self.session = nil
                AuthKeychain.clear()
                self.otpSession = nil
                self.otpError = nil
                self.otpPhase = .idle
                self.state = .signedOut
                completion(subject)
            } else {
                self.onDeleteFailed?(deleteAccountErrorMessage(status: status))
            }
        }
    }

    // One DELETE /account round trip under the sync
    // engine's auth rule (SYNC-ENGINE-DESIGN §3): the
    // current ID token, and on 401 exactly one forced
    // refresh and one retry. The completion runs on the
    // main queue with the HTTP status — 0 when no answer
    // arrived at all, 401 also when no token could be had.
    private func performDeleteAccount(isRetry: Bool, completion: @escaping (Int) -> Void) {
        validIDToken(forceRefresh: isRetry) { [weak self] token in
            guard let self, let token else { completion(401); return }
            guard let url = URL(string: "\(SyncEngine.apiBase)/account") else {
                completion(0)
                return
            }
            var request = URLRequest(url: url)
            request.httpMethod = "DELETE"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            URLSession.shared.dataTask(with: request) { _, response, _ in
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                DispatchQueue.main.async {
                    if status == 401, !isRetry {
                        self.performDeleteAccount(isRetry: true, completion: completion)
                    } else {
                        completion(status)
                    }
                }
            }.resume()
        }
    }
}

// MARK: - Sync engine (ClipKeep Cloud)
//
// The Mac half of the deployed sync API (SYNC-ENGINE-DESIGN.md):
// push/pull against the API Gateway base below, every call
// carrying the Cognito ID token. Ordering never trusts this
// Mac's clock for sequence — the server assigns a per-user
// rev to every accepted write, and the pull watermark below
// is that rev. Within one clip, last-writer-wins runs on
// updatedAt, the server enforcing it with a conditional
// write and this engine mirroring the same rule when a pull
// lands, so the two never fight.
//
// The pure pieces (the wire mapping both directions, the
// acceptance rule, watermark advancement, batching) are free
// functions so tests.swift can pin them; SyncEngine itself
// is transport + state and is only ever driven from
// AppController, on the main queue.

struct SyncImageRef: Codable, Equatable {
    var file: String        // the cloud object key
    var sha256: String
    var width: Int?
    var height: Int?
}

struct SyncFileRef: Codable, Equatable {
    var name: String
    var size: Int
    var bytesSynced: Bool
    // Protected video/document clips carry the PLAINTEXT
    // digest here (inside the sealed content) so the Mac
    // can verify decrypted bytes before display. Optional
    // — ordinary file refs omit it on the wire.
    var sha256: String? = nil
}

struct SyncOrigin: Codable, Equatable {
    var deviceId: String
    var platform: String
}

// The on-the-wire clip (backend ClipRecord, schema 1), plus
// the two server-stamped fields a pull carries back. Clients
// never set rev/serverUpdatedAt — they stay nil on the way
// out, and the synthesized encoder omits nil keys.
// The encrypted-blob ref inside a protected envelope
// (Protected rooms): the S3 object holding one clip's
// image bytes, addressed by the SHA-256 of the CIPHERTEXT
// (the existing presign route keys objects by hash), with
// the bytes encrypted exactly like the content JSON —
// same vault key, this blob's own nonce.
struct SyncProtectedBlob: Codable, Equatable {
    var sha256: String
    var ext: String
    var size: Int
    var nonce: String
}

// A protected clip's envelope (Protected rooms, v1): the
// ONLY content-bearing part of a protected record on the
// wire. The record's own content keys (text, linkTitle,
// image, ocrText, file) stay absent, its kind stays
// truthful and its board is null; everything real lives
// in `ct` — AES-256-GCM over the content JSON (see
// ProtectedContent below), keyed by PBKDF2-HMAC-SHA256 of
// the vault passphrase with the per-VAULT salt every
// envelope of one vault shares. `ct` is ciphertext ‖
// 16-byte tag, base64; the 12-byte nonce travels beside
// it, also base64.
struct SyncProtectedEnvelope: Codable, Equatable {
    var v: Int
    var room: String        // "sensitive" or "private"
    var kdfSalt: String
    var iter: Int
    var nonce: String
    var ct: String
    var blob: SyncProtectedBlob?
}

struct SyncClipRecord: Codable, Equatable {
    var schema: Int
    var id: String
    var kind: String        // "text", "link", "image", "file", "color"
    var text: String?
    var linkTitle: String?
    var image: SyncImageRef?
    var ocrText: String?
    var file: SyncFileRef?
    var sourceApp: String?
    var sourceId: String?
    var createdAt: Double
    var updatedAt: Double
    var pinned: Bool
    var board: String?
    // Snippets (roadmap #8): the 17th contract key, added
    // by the phone's Phase 1. Optional like rev — a record
    // written before snippets omits it and decodes nil, and
    // the synthesized encoder leaves it off the wire unless
    // set, so only true ever travels.
    var isSnippet: Bool? = nil
    // Protected rooms: present ONLY on a protected
    // record, whose content keys above are then all nil.
    // Optional with a nil default like isSnippet — older
    // records omit the key and decode nil, and ordinary
    // records never carry it on the wire.
    var protected: SyncProtectedEnvelope? = nil
    var origin: SyncOrigin
    var deleted: Bool
    var rev: Int?
    var serverUpdatedAt: Double?
}

struct SyncPullResponse: Codable {
    var items: [SyncClipRecord]
    var currentRev: Int
    var nextSinceRev: Int
    var hasMore: Bool
}

struct SyncPushRequest: Codable {
    var clips: [SyncClipRecord]
}

struct SyncPushResult: Codable {
    var id: String
    var rev: Int
    var applied: Bool
    var current: SyncClipRecord?   // the winning stored version, when applied == false
}

struct SyncPushResponse: Codable {
    var currentRev: Int
    var results: [SyncPushResult]
}

struct SyncPresignResponse: Codable {
    var exists: Bool
    var key: String
    var uploadUrl: String?
    var downloadUrl: String?
    var expiresIn: Int?
}

// The engine's per-account record, persisted as JSON in
// UserDefaults. Keyed by the Cognito sub: a different
// account never inherits a watermark or an outbox — the
// engine starts it fresh (workingAccount(for:)).
struct SyncAccountState: Codable {
    var subject: String
    var watermark: Int = 0              // last fully-applied pull rev
    var outbox: [String] = []           // clip ids awaiting push, oldest first
    var ackedTombstones: [String: Double] = [:]   // id → deletion time the server has
    var firstSyncDone: Bool = false
    var lastSyncAt: Double? = nil
}

// The link test, shared by AppController.isLinkItem and the
// wire mapping: a text clip whose whole trimmed text is one
// http/https URL. "link" is not a stored kind on the Mac —
// it is derived here, and made explicit only on the wire.
func clipIsLink(kind: String, text: String?) -> Bool {
    guard kind == "text", let raw = text else { return false }
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.contains(" "), !t.contains("\n"),
          let url = URL(string: t), let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https", url.host != nil else { return false }
    return true
}

// "just now" window for card timestamps (visual audit V5,
// Dec 4, 2026): RelativeDateTimeFormatter phrases a clip
// captured a fraction of a second ago — or a hair in the
// future, when the capture clock runs ahead of the render
// clock — as "in 0 seconds". Anything inside this window
// renders "just now" instead.
func relativeTimeIsJustNow(ts: Double, now: Double) -> Bool {
    now - ts < 5
}

// WCAG relative luminance of an sRGB colour (visual audit
// V3, Dec 4, 2026).
func wcagLuminance(r: CGFloat, g: CGFloat, b: CGFloat) -> CGFloat {
    func lin(_ c: CGFloat) -> CGFloat {
        c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
}

// Whether dark text beats white text on a card band of this
// colour, decided by actual WCAG contrast ratios against
// both candidates. The old single-luminance threshold
// (0.72, Rec. 601) kept white text on every band — white on
// the system-orange band is ≈2.2:1, well under the 4.5:1
// small-text bar. Picking the better of the two per colour
// also handles Colour clips, whose band can be any hex.
func bandPrefersDarkText(r: CGFloat, g: CGFloat, b: CGFloat) -> Bool {
    let band = wcagLuminance(r: r, g: g, b: b)
    let dark = wcagLuminance(r: 0.16, g: 0.16, b: 0.16)
    let whiteContrast = 1.05 / (band + 0.05)
    let darkContrast = (band + 0.05) / (dark + 0.05)
    return darkContrast > whiteContrast
}

// H.264 needs even frame dimensions (the panel's height
// is odd — 571 — so the film canvas rounds down to even).
func filmEvenDimension(_ v: Int) -> Int { v & ~1 }

// Local clip → wire record. The image ref is precomputed by
// the caller (it needs file bytes and a presign round trip);
// fileSize likewise (the file's on-disk size, when readable).
// deleted marks the record as a tombstone push.
func syncRecord(from item: ClipItem, image: SyncImageRef?, fileSize: Int?,
                deviceID: String, deleted: Bool) -> SyncClipRecord {
    var file: SyncFileRef?
    if item.kind == "file" {
        file = SyncFileRef(
            name: item.filePath.map { ($0 as NSString).lastPathComponent } ?? item.remoteFileName ?? "File",
            size: fileSize ?? 0,
            bytesSynced: false)
    }
    return SyncClipRecord(
        schema: 1,
        id: item.id,
        kind: clipIsLink(kind: item.kind, text: item.text) ? "link" : item.kind,
        text: item.text,
        linkTitle: item.linkTitle,
        image: item.kind == "image" ? image : nil,
        ocrText: item.ocrText,
        file: file,
        sourceApp: item.sourceApp,
        sourceId: item.sourceBundleID,
        createdAt: item.createdAt,
        updatedAt: item.effectiveUpdatedAt,
        pinned: item.pinned,
        board: item.board,
        isSnippet: item.isSnippet ? true : nil,
        origin: SyncOrigin(deviceId: item.originDevice ?? deviceID,
                           platform: item.originPlatform ?? "mac"),
        deleted: deleted,
        rev: nil,
        serverUpdatedAt: nil)
}

// Wire record → local clip. Image bytes and file bytes are
// NOT here: a pulled image clip lands metadata-first (its
// cloud sha/key ride along for the lazy fetch), and a pulled
// file clip keeps only its name — v1 never moves file bytes.
func clipItem(from record: SyncClipRecord) -> ClipItem {
    var item = ClipItem(id: record.id,
                        kind: record.kind == "link" ? "text" : record.kind,
                        text: record.text, imageFile: nil,
                        createdAt: record.createdAt, pinned: record.pinned,
                        filePath: nil, sourceApp: record.sourceApp,
                        sourceBundleID: record.sourceId,
                        ocrText: record.ocrText, board: record.board,
                        contentHash: nil)
    item.linkTitle = record.linkTitle
    item.isSnippet = record.isSnippet ?? false
    item.updatedAt = record.updatedAt
    item.originDevice = record.origin.deviceId
    item.originPlatform = record.origin.platform
    item.remoteImageSHA256 = record.image?.sha256
    item.remoteImageKey = record.image?.file
    item.remoteFileName = record.file?.name
    // A pulled clip is born with its search haystack (perf
    // audit F3): every path that lands one in the store —
    // the appends and the whole-item replacements in the
    // pull merge and the push adoption — comes through
    // here, so a remote version can never be searched by
    // its predecessor's text.
    item.refreshSearchHaystack()
    // And with its secret flag re-evaluated (v2.20.5):
    // the sending device should never have uploaded a
    // secret, but a build from before detection could
    // have. Flagged here, the clip is masked locally
    // like any secret, and if its id is ever pushed it
    // takes the scrubbed-delete path (syncPushAction),
    // so the cloud copy is removed rather than the
    // content re-uploaded. The gate is the same Detect
    // toggle the local flag points read.
    item.refreshSecretFlag(detectionEnabled: UserDefaults.standard.object(forKey: "ClipKeepSecretDetection") as? Bool ?? true)
    // The snippet invariant (roadmap #8): a secret is
    // never a snippet. A pre-detection build could have
    // uploaded a marked clip whose text trips the
    // detector here — the secret flag wins, the template
    // flag goes.
    if item.isSecret { item.isSnippet = false }
    return item
}

// The acceptance rule for a pulled record, mirroring the
// server's push condition (updatedAt <= incoming applies):
// a strictly newer record wins; an older one loses; on an
// exact tie the origin device id decides — the
// lexicographically greater id wins — so two devices
// holding the same clip at the same instant converge on
// the same copy instead of flip-flopping.
func syncAccepts(incomingUpdatedAt: Double, incomingDevice: String,
                 localUpdatedAt: Double, localDevice: String) -> Bool {
    if incomingUpdatedAt != localUpdatedAt { return incomingUpdatedAt > localUpdatedAt }
    return incomingDevice > localDevice
}

// The watermark moves ONLY when a pull page was applied in
// full — a half-applied page must be re-fetched, not
// skipped — and it never moves backwards.
func syncAdvancedWatermark(current: Int, pageLastRev: Int, fullyApplied: Bool) -> Int {
    fullyApplied ? max(current, pageLastRev) : current
}

// Split the outbox into push batches (the API caps a push
// at 100 clips), oldest first, order preserved.
func syncBatches<T>(_ items: [T], limit: Int = 100) -> [[T]] {
    guard limit > 0, !items.isEmpty else { return [] }
    var batches: [[T]] = []
    var index = 0
    while index < items.count {
        batches.append(Array(items[index ..< min(index + limit, items.count)]))
        index += limit
    }
    return batches
}

// Whether a local mutation must be filed in the sync
// outbox (perf audit F6). Filing is worth its bookkeeping
// only once an account record exists on this Mac — the
// record is created by the first sync cycle, so a real
// subject means some account has synced (or started to)
// here. Before that, filing buys nothing: a fresh
// account's first sync files the whole local history
// anyway (the push phase's seeding), and for a user who
// never signs in the outbox could never drain — it would
// grow with every clip, pure cost per mutation. Once a
// record exists, EVERY mutation is filed — including
// ones made while signed out after having synced, whose
// edits and captures must be waiting in the outbox at
// the next sign-in (deletes are doubly covered: the
// push phase's tombstone sweep re-files unacknowledged
// deletions on every cycle).
func syncShouldEnqueue(for acct: SyncAccountState) -> Bool {
    !acct.subject.isEmpty
}

/// Whether a mutation to a clip may be filed in the
/// outbox (v2.20.0, on top of the F6 rule above): a
/// secret clip files NOTHING, ever — its content must
/// never reach the wire, so its captures, edits, pins
/// and board moves stay local by construction. A
/// mutation whose clip is already gone (a delete) has
/// no flag to consult and files as before: its
/// tombstone is exactly what sync needs to hear about.
func syncShouldFileMutation(itemIsSecret: Bool, for acct: SyncAccountState) -> Bool {
    !itemIsSecret && syncShouldEnqueue(for: acct)
}

/// What one outbox id becomes at push time (v2.20.0).
/// - live: the clip as it stands.
/// - delete: an ordinary tombstone push.
/// - deleteScrubbed: a tombstone push whose record has
///   been scrubbed of content first (syncScrubbedForDelete)
///   — a secret's delete must not carry the secret.
/// - drop: the id means nothing any more (purged past
///   retention); it simply leaves the outbox.
/// A LIVE secret takes the scrubbed-delete path, not
/// .live: the only way its id can be sitting in the
/// outbox is that it was filed before it became secret
/// (an edit) or by an explicit remote-deletion filing —
/// either way the cloud must end up NOT holding it, and
/// a delete is how a cloud copy goes away. The server's
/// push is a conditional put (attribute_not_exists OR
/// updatedAt <= incoming), so the delete applies
/// cleanly whether or not the server ever held the
/// clip: a never-synced secret leaves only a content-
/// free tombstone row behind.
enum SyncPushAction {
    case live, delete, deleteScrubbed, drop
}

func syncPushAction(item: ClipItem?, stone: ClipItem?) -> SyncPushAction {
    if let item {
        return item.isSecret ? .deleteScrubbed : .live
    }
    if let stone {
        return stone.isSecret ? .deleteScrubbed : .delete
    }
    return .drop
}

/// A copy of a clip with every content-bearing field
/// cleared (v2.20.0): what a secret's delete record is
/// built from, so the push that removes the cloud copy
/// never carries the secret itself to the server.
/// Identity, timing and origin stay — a tombstone still
/// needs them for last-writer-wins — and the wire
/// mapping derives kind from text, so a scrubbed record
/// also stops reading as a link.
func syncScrubbedForDelete(_ item: ClipItem) -> ClipItem {
    var copy = item
    copy.text = nil
    copy.ocrText = nil
    copy.linkTitle = nil
    copy.linkImageFile = nil
    return copy
}

/// Whether a clip joins the first-sync seeding of the
/// outbox (v2.20.0): everything local the server has
/// never seen — except secrets, which the server must
/// never see at all.
func syncSeedEligible(_ item: ClipItem) -> Bool {
    !item.isSecret
}

/// An id → position index over the store's items, built
/// once per pull page (perf audit F9): the merge used to
/// run a linear firstIndex scan per incoming record —
/// O(page × history). Positions are exact while the page
/// only replaces in place and appends (an append's
/// position never moves, and the merge notes each one);
/// a removal shifts everything after it, so a removal
/// marks the index stale and the next lookup rebuilds it
/// from the live array. A lookup therefore always answers
/// against the array as it stands at that moment —
/// including for a clip appended earlier in the same page,
/// which a tombstone later in that page must still find.
/// Duplicate ids (which the store should never hold)
/// resolve to the first position, exactly like firstIndex.
struct PullPageIndex {
    private var byID: [String: Int] = [:]
    private var stale = true

    /// The position of the clip with this id in `items`,
    /// or nil. Rebuilds from `items` first when a removal
    /// has invalidated the recorded positions.
    mutating func index(of id: String, in items: [ClipItem]) -> Int? {
        if stale {
            byID = [:]
            for (position, item) in items.enumerated() where byID[item.id] == nil {
                byID[item.id] = position
            }
            stale = false
        }
        return byID[id]
    }

    /// Note a clip appended at `position`. Ignored while
    /// stale — the rebuild on the next lookup sees the
    /// appended clip in the array anyway — and never
    /// overwrites an existing entry, so first-occurrence
    /// semantics survive.
    mutating func noteAppended(id: String, at position: Int) {
        guard !stale, byID[id] == nil else { return }
        byID[id] = position
    }

    /// A clip left the list: positions after it shifted,
    /// so the recorded ones are no longer trustworthy.
    mutating func noteRemoval() { stale = true }
}

/// The outbox after a push batch's results land (perf
/// audit F9): every id the server answered for drains —
/// applied, or not applied with its stored version
/// adopted; the drain was never conditional on the
/// outcome — and ids it never mentioned stay filed for
/// the next trigger. One filter pass over the outbox for
/// the whole batch, replacing a removeAll per result;
/// the survivors keep their order, and a filed id drains
/// completely, exactly as removeAll drained it.
func syncOutboxAfterResults(_ outbox: [String], answeredIDs: Set<String>) -> [String] {
    guard !answeredIDs.isEmpty else { return outbox }
    return outbox.filter { !answeredIDs.contains($0) }
}

/// Coalesces one sync cycle's feed refreshes into a
/// single rebuild (perf audit F9): the cycle's mutation
/// points note changes as they happen — per changed pull
/// page, per push batch that adopts a server version —
/// and the cycle's end takes the pending flag, rebuilding
/// exactly once when anything was noted and not at all
/// when the cycle changed nothing.
struct SyncCycleRefresh {
    private(set) var pending = false

    mutating func noteChange() { pending = true }

    /// The pending flag, consumed: true exactly once per
    /// stretch of noted changes.
    @discardableResult
    mutating func takePending() -> Bool {
        defer { pending = false }
        return pending
    }
}

func syncContentType(forExt ext: String) -> String {
    switch ext.lowercased() {
    case "jpg", "jpeg": return "image/jpeg"
    case "gif": return "image/gif"
    case "webp": return "image/webp"
    case "heic": return "image/heic"
    case "tiff": return "image/tiff"
    default: return "image/png"
    }
}

// MARK: Protected rooms — vault crypto + store
//
// The Mac half of ClipKeep's Protected rooms: two rooms
// behind one passphrase — Sensitive (text secrets, which
// expire 24 hours after creation, the lifetime the local
// secret sweep already uses) and Private (media and
// files). Both rooms sync fully, but only as envelopes:
// the wire record carries no content at all, and the
// content JSON below exists solely as AES-256-GCM
// plaintext under a key derived from the passphrase.
// Protected clips NEVER become ClipItems — SyncEngine's
// pull merge routes them here, to a store of their own
// beside the history store — so they can never render
// in the open panel, enter the sync outbox, or be
// re-pushed as plaintext.

// The decrypted content JSON (the envelope's plaintext):
// the same content fields a wire record carries, moved
// inside the encryption. image.sha256 is the PLAINTEXT
// hash — the content's identity — unlike the envelope
// blob's, which hashes the ciphertext.
struct ProtectedContent: Codable, Equatable {
    var text: String?
    var linkTitle: String?
    var ocrText: String?
    var image: SyncImageRef?
    var file: SyncFileRef?
    // Private video/document clips (Dec 10, 2026): the
    // wire record's kind stays "file" and the blob's ext
    // stays "bin" — the TRUE kind, name, extension,
    // duration and plaintext digest ride inside the
    // encryption, here and in the file ref. All optional
    // with nil defaults: content written before they
    // existed (protected images, text) decodes nil, and
    // the Mac falls back to the refs it already knows.
    var kind: String? = nil
    var name: String? = nil
    var ext: String? = nil
    var duration: Double? = nil
    var mimeType: String? = nil
    var sha256: String? = nil
}

// The local check value: the encryption of a known
// constant under the vault key, kept in the protected
// store's file so a passphrase can be verified even when
// the vault holds no clips yet (and so a wrong one is
// refused without touching a real clip). GCM's tag makes
// the check exact — a wrong key simply fails to open it.
struct ProtectedCheckValue: Codable, Equatable {
    var kdfSalt: String
    var iter: Int
    var nonce: String
    var ct: String
}

let vaultCheckPlaintext = "ClipKeep vault check v1"
let vaultDefaultIterations = 210000

func vaultHex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

func vaultRandomBytes(_ count: Int) -> Data {
    Data((0..<count).map { _ in UInt8.random(in: UInt8.min ... UInt8.max) })
}

// HMAC-SHA-256 over the home-grown sha256 above — the
// fallback PBKDF2's building block, and nothing else's.
func hmacSHA256(key: Data, message: Data) -> Data {
    var keyBlock = [UInt8](key)
    if keyBlock.count > 64 { keyBlock = [UInt8](sha256(Data(keyBlock))) }
    keyBlock += [UInt8](repeating: 0, count: 64 - keyBlock.count)
    let innerPad = Data(keyBlock.map { $0 ^ 0x36 })
    let outerPad = Data(keyBlock.map { $0 ^ 0x5c })
    return sha256(outerPad + sha256(innerPad + message))
}

// PBKDF2-HMAC-SHA256, one block (the derived key is one
// SHA-256 wide), pure Swift — the fallback for a build
// where CommonCrypto is somehow not importable. The
// primary path below is CommonCrypto's CCKeyDerivationPBKDF;
// both are pinned to the same shared test vector.
func pbkdf2SHA256Fallback(passphrase: Data, salt: Data, iterations: Int) -> Data {
    var firstMessage = salt
    firstMessage.append(contentsOf: [0, 0, 0, 1])
    var u = hmacSHA256(key: passphrase, message: firstMessage)
    var result = [UInt8](u)
    if iterations > 1 {
        for _ in 1 ..< iterations {
            u = hmacSHA256(key: passphrase, message: u)
            for i in result.indices { result[i] ^= u[i] }
        }
    }
    return Data(result)
}

// The vault key: PBKDF2-HMAC-SHA256(passphrase UTF-8,
// salt, iter) → 32 bytes. CommonCrypto does the work —
// the single-file build has no bridging header, but the
// SDK's Swift module import needs none.
func vaultDeriveKey(passphrase: String, salt: Data, iterations: Int) -> Data? {
    guard iterations > 0, !salt.isEmpty else { return nil }
    #if canImport(CommonCrypto)
    let saltBytes = [UInt8](salt)
    let saltPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: saltBytes.count)
    saltPtr.initialize(from: saltBytes, count: saltBytes.count)
    defer {
        saltPtr.deinitialize(count: saltBytes.count)
        saltPtr.deallocate()
    }
    let derivedPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: 32)
    defer { derivedPtr.deallocate() }
    let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                      passphrase, passphrase.utf8.count,
                                      saltPtr, saltBytes.count,
                                      CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                                      UInt32(iterations),
                                      derivedPtr, 32)
    return status == kCCSuccess ? Data(bytes: derivedPtr, count: 32) : nil
    #else
    return pbkdf2SHA256Fallback(passphrase: Data(passphrase.utf8), salt: salt,
                                iterations: iterations)
    #endif
}

// AES-256-GCM, the wire's framing: CryptoKit's combined
// sealed box is nonce ‖ ciphertext ‖ tag, while the wire
// carries the nonce separately and ct as ciphertext ‖
// tag — so sealing drops the combined form's first 12
// bytes, and opening reattaches the nonce in front.
// Returns the wire ct (ciphertext ‖ tag).
func vaultEncrypt(key: Data, nonce: Data, plaintext: Data) -> Data? {
    guard key.count == 32, nonce.count == 12,
          let gcmNonce = try? AES.GCM.Nonce(data: nonce),
          let sealed = try? AES.GCM.seal(plaintext, using: SymmetricKey(data: key),
                                         nonce: gcmNonce),
          let combined = sealed.combined else { return nil }
    return Data(combined.dropFirst(12))
}

// The inverse of vaultEncrypt. A wrong key fails here —
// GCM's tag check — never silently: callers read nil as
// "wrong passphrase" (or a corrupt envelope).
func vaultDecrypt(key: Data, nonce: Data, ciphertext: Data) -> Data? {
    guard key.count == 32, nonce.count == 12, ciphertext.count >= 16 else { return nil }
    guard let box = try? AES.GCM.SealedBox(combined: nonce + ciphertext) else { return nil }
    return try? AES.GCM.open(box, using: SymmetricKey(data: key))
}

func vaultDecryptContent(envelope: SyncProtectedEnvelope, key: Data) -> ProtectedContent? {
    guard let nonce = Data(base64Encoded: envelope.nonce),
          let ct = Data(base64Encoded: envelope.ct),
          let plain = vaultDecrypt(key: key, nonce: nonce, ciphertext: ct) else { return nil }
    return try? JSONDecoder().decode(ProtectedContent.self, from: plain)
}

// What a protected clip's blob holds, for the gated
// view's rendering (pure — covered by tests.swift).
// Private video/document records arrive as wire kind
// "file" with blob ext "bin" — deliberately uninformative
// outside the seal — so the content's own kind/ext/name
// are the strongest signals, then its MIME type, then
// the record kind and refs. The blob's ext counts only
// when it isn't "bin" (protected images keep their true
// image ext). An unknown extension on a non-text clip
// still classifies as a document — a generic file the
// user can open in its default app — rather than
// stranding bytes the Mac cannot name.
enum ProtectedMediaKind: Equatable {
    case image
    case video
    case document
    case none
}

func protectedMediaKind(kind: String, content: ProtectedContent?,
                        blobExt: String?) -> ProtectedMediaKind {
    let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp",
                                  "heic", "heif", "tiff", "tif", "bmp"]
    let videoExts: Set<String> = ["mp4", "mov", "m4v", "webm", "mkv", "avi"]
    let contentKind = content?.kind?.lowercased()
    if contentKind == "image" { return .image }
    if contentKind == "video" { return .video }
    if contentKind == "document" || contentKind == "file" { return .document }
    var ext = (content?.ext ?? "").lowercased()
    if ext.hasPrefix(".") { ext = String(ext.dropFirst()) }
    if ext.isEmpty, let name = content?.name ?? content?.file?.name {
        ext = (name as NSString).pathExtension.lowercased()
    }
    if ext.isEmpty {
        let blob = (blobExt ?? "").lowercased()
        if blob != "bin" { ext = blob }
    }
    if imageExts.contains(ext) { return .image }
    if videoExts.contains(ext) { return .video }
    if let mime = content?.mimeType?.lowercased() {
        if mime.hasPrefix("image/") { return .image }
        if mime.hasPrefix("video/") { return .video }
        if !mime.isEmpty { return .document }
    }
    if kind == "image" || content?.image != nil { return .image }
    if kind == "video" { return .video }
    if kind == "file" || content?.file != nil { return .document }
    if !ext.isEmpty && kind != "text" && kind != "link" && kind != "color" {
        return .document
    }
    return .none
}

// An extension safe to put on a temp file: short and
// alphanumeric, or the caller's fallback. The blob's
// ext comes from another device's record, so it is
// never trusted as a path component as-is.
func protectedSafeExtension(_ ext: String?, fallback: String) -> String {
    var cleaned = (ext ?? "").lowercased()
    if cleaned.hasPrefix(".") { cleaned = String(cleaned.dropFirst()) }
    guard !cleaned.isEmpty, cleaned.count <= 10,
          cleaned.allSatisfy({ $0.isLetter || $0.isNumber }) else { return fallback }
    return cleaned
}

// The true file extension for a media clip's temp
// file (pure — covered by tests.swift): the content's
// ext field (bare or dotted), else the name's path
// extension, sanitised either way. Never the blob's
// ext — that is "bin" for video/documents by design.
func protectedMediaExtension(content: ProtectedContent?, fallback: String) -> String {
    if let ext = content?.ext, !ext.isEmpty {
        return protectedSafeExtension(ext, fallback: fallback)
    }
    if let name = content?.name ?? content?.file?.name {
        return protectedSafeExtension((name as NSString).pathExtension, fallback: fallback)
    }
    return fallback
}

// Decrypt a downloaded blob (pure — covered by
// tests.swift): the ciphertext must hash to the
// envelope's address before the key is even tried, so
// a corrupt or substituted download is refused as
// corrupt, and a wrong key fails the GCM tag. Nil is
// never a plaintext fallback — there is none.
func vaultDecryptBlob(blob: SyncProtectedBlob, key: Data, ciphertext: Data) -> Data? {
    guard sha256Hex(ciphertext) == blob.sha256.lowercased(),
          let nonce = Data(base64Encoded: blob.nonce) else { return nil }
    return vaultDecrypt(key: key, nonce: nonce, ciphertext: ciphertext)
}

// The plaintext identity check: an image ref's sha256
// hashes the PLAINTEXT (see ProtectedContent), so
// decrypted bytes that don't match it are not the
// clip the envelope describes. Content without an
// image ref carries no plaintext hash to check — the
// ciphertext digest and GCM tag already vouched for
// those bytes.
func protectedPlaintextDigestMatches(content: ProtectedContent?, plaintext: Data) -> Bool {
    let expected = content?.image?.sha256 ?? content?.sha256 ?? content?.file?.sha256
    guard let expected, !expected.isEmpty else { return true }
    return sha256Hex(plaintext) == expected.lowercased()
}

// How a protected blob fetch ended, so the gated view
// can say honestly which sealed state a clip is in.
enum ProtectedBlobFetchResult {
    case bytes(Data)     // ciphertext, digest-verified
    case notUploaded     // the origin device hasn't pushed the bytes yet
    case corrupt         // bytes arrived but don't hash to the envelope
    case unavailable     // no answer: offline, signed out, sync off
}

// Build a check value for a passphrase over a salt: the
// derived key comes back with it, so a first unlock (or
// a brand-new vault) can adopt both in one step.
func vaultMakeCheck(passphrase: String, salt: Data, iterations: Int, nonce: Data)
    -> (check: ProtectedCheckValue, key: Data)? {
    guard let key = vaultDeriveKey(passphrase: passphrase, salt: salt, iterations: iterations),
          let ct = vaultEncrypt(key: key, nonce: nonce,
                                plaintext: Data(vaultCheckPlaintext.utf8)) else { return nil }
    return (ProtectedCheckValue(kdfSalt: salt.base64EncodedString(), iter: iterations,
                                nonce: nonce.base64EncodedString(),
                                ct: ct.base64EncodedString()), key)
}

// The derived key when the passphrase opens the check
// value, nil when it doesn't.
func vaultVerifyCheck(passphrase: String, check: ProtectedCheckValue) -> Data? {
    guard let salt = Data(base64Encoded: check.kdfSalt),
          let nonce = Data(base64Encoded: check.nonce),
          let ct = Data(base64Encoded: check.ct),
          let key = vaultDeriveKey(passphrase: passphrase, salt: salt, iterations: check.iter),
          let plain = vaultDecrypt(key: key, nonce: nonce, ciphertext: ct),
          String(data: plain, encoding: .utf8) == vaultCheckPlaintext else { return nil }
    return key
}

// Verify a passphrase against a real record instead —
// the first Mac unlock of a vault the phone created,
// before any local check value exists. Success is a
// content JSON that opens and decodes; the caller then
// mints the local check value from this same salt.
func vaultVerifyAgainstRecord(passphrase: String, envelope: SyncProtectedEnvelope) -> Data? {
    guard let salt = Data(base64Encoded: envelope.kdfSalt),
          let key = vaultDeriveKey(passphrase: passphrase, salt: salt,
                                   iterations: envelope.iter),
          vaultDecryptContent(envelope: envelope, key: key) != nil else { return nil }
    return key
}

// The derived key's Keychain home: one item, raw key
// bytes, with the same ThisDeviceOnly discipline as
// AuthKeychain. Written at unlock, cleared at relock —
// the passphrase gate is the app's promise, so the key
// never outlives the unlocked window.
enum VaultKeychain {
    static let service = "io.starterdev.clipkeep.vault"
    static let account = "derived-key"

    static func save(_ key: Data) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemUpdate(query as CFDictionary,
                                   [kSecValueData as String: key] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = key
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    static func load() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return data
    }

    static func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// One held protected clip: identity, timing and room
// from the wire record, the envelope untouched. The
// content exists only inside the envelope until the
// vault is unlocked — this struct is all the locked app
// ever holds.
struct ProtectedClip: Codable, Equatable {
    var id: String
    var kind: String
    var room: String
    var createdAt: Double
    var updatedAt: Double
    var envelope: SyncProtectedEnvelope
    var originDevice: String
    var originPlatform: String? = nil
    var deleted: Bool = false
}

// A locally deleted protected clip awaiting its
// tombstone push: the identity a content-free delete
// record is built from, kept until the push is answered.
struct ProtectedPendingTombstone: Codable, Equatable {
    var kind: String
    var createdAt: Double
    var updatedAt: Double   // the deletion time
}

struct ProtectedStoreFile: Codable {
    var clips: [ProtectedClip] = []
    var check: ProtectedCheckValue? = nil
    var pendingTombstones: [String: ProtectedPendingTombstone] = [:]
}

// Where one pulled record goes (pure — covered by
// tests.swift): a protected record is held here, never
// in the open history; a tombstone for a held id clears
// the hold; a record that arrives WITHOUT its envelope
// for a held id was unprotected on its origin device,
// so the hold ends and the record flows on normally.
enum ProtectedRoute: Equatable {
    case store               // protected: hold it in the protected store
    case normal              // ordinary record, no hold involved
    case removeAndNormal     // the hold ends; the record flows on normally
    case protectedTombstone  // a tombstone for a held id
    case ordinaryTombstone   // a tombstone for an id never held
}

func protectedRoute(record: SyncClipRecord, heldIDs: Set<String>) -> ProtectedRoute {
    if record.deleted {
        return heldIDs.contains(record.id) ? .protectedTombstone : .ordinaryTombstone
    }
    if record.protected != nil { return .store }
    return heldIDs.contains(record.id) ? .removeAndNormal : .normal
}

// The Sensitive room's 24-hour expiry (pure — covered by
// tests.swift): createdAt + 24h, the same lifetime the
// Mac's detected secrets get from the secret sweep.
func protectedSensitiveExpired(createdAt: Double, now: Double) -> Bool {
    now - createdAt > 24 * 60 * 60
}

// The tombstone push for a protected clip's local
// delete: identity, timing and origin only — no
// envelope, no content, exactly like the scrubbed
// deletes the secret path already sends (v2.20.0).
func syncProtectedTombstoneRecord(id: String, stone: ProtectedPendingTombstone,
                                  deviceID: String) -> SyncClipRecord {
    SyncClipRecord(schema: 1, id: id, kind: stone.kind,
                   text: nil, linkTitle: nil, image: nil, ocrText: nil, file: nil,
                   sourceApp: nil, sourceId: nil,
                   createdAt: stone.createdAt, updatedAt: stone.updatedAt,
                   pinned: false, board: nil,
                   origin: SyncOrigin(deviceId: deviceID, platform: "mac"),
                   deleted: true, rev: nil, serverUpdatedAt: nil)
}

// The protected store: every protected clip this Mac
// holds, persisted as one JSON file beside the history
// store. Writes are small and rare (a pull page, an
// unlock, a delete), so they are synchronous and atomic
// — no debounce queue to lose a deletion in.
final class ProtectedStore {
    let fileURL: URL
    private(set) var clipsByID: [String: ProtectedClip] = [:]
    private(set) var check: ProtectedCheckValue?
    private(set) var pendingTombstones: [String: ProtectedPendingTombstone] = [:]

    init(directory: URL) {
        fileURL = directory.appendingPathComponent("protected.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        load()
        purgeExpiredSensitive()
    }

    convenience init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.init(directory: support.appendingPathComponent("ClipKeep", isDirectory: true))
    }

    // Held clips, newest first — the gated view's order.
    var clips: [ProtectedClip] { clipsByID.values.sorted { $0.createdAt > $1.createdAt } }
    var heldIDs: Set<String> { Set(clipsByID.keys) }

    func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let file = try? JSONDecoder().decode(ProtectedStoreFile.self, from: data) else { return }
        clipsByID = Dictionary(file.clips.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        check = file.check
        pendingTombstones = file.pendingTombstones
    }

    func save() {
        let file = ProtectedStoreFile(clips: clips, check: check, pendingTombstones: pendingTombstones)
        guard let data = try? JSONEncoder().encode(file) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    func setCheck(_ newCheck: ProtectedCheckValue) {
        check = newCheck
        save()
    }

    // Hold one pulled protected record, last-writer-wins
    // by updatedAt — the same rule (and the same device-id
    // tiebreak) the open history's merge runs. True when
    // the hold actually changed.
    @discardableResult
    func upsert(record: SyncClipRecord) -> Bool {
        guard let envelope = record.protected else { return false }
        if let existing = clipsByID[record.id],
           !syncAccepts(incomingUpdatedAt: record.updatedAt, incomingDevice: record.origin.deviceId,
                        localUpdatedAt: existing.updatedAt, localDevice: existing.originDevice) {
            return false
        }
        clipsByID[record.id] = ProtectedClip(id: record.id, kind: record.kind, room: envelope.room,
                                             createdAt: record.createdAt, updatedAt: record.updatedAt,
                                             envelope: envelope, originDevice: record.origin.deviceId,
                                             originPlatform: record.origin.platform,
                                             deleted: false)
        // A live record supersedes a pending local delete
        // of the same id — the newer write won.
        pendingTombstones.removeValue(forKey: record.id)
        save()
        return true
    }

    // End the hold on one id (a tombstone arrived, or the
    // clip was unprotected on its origin device).
    func remove(id: String) {
        guard clipsByID.removeValue(forKey: id) != nil else { return }
        save()
    }

    // A local delete from the gated view: the clip leaves
    // the hold now, and its tombstone waits here until a
    // sync cycle's push is answered for it.
    func deleteLocally(id: String, at time: Double) {
        guard let clip = clipsByID.removeValue(forKey: id) else { return }
        pendingTombstones[id] = ProtectedPendingTombstone(kind: clip.kind,
                                                          createdAt: clip.createdAt,
                                                          updatedAt: time)
        save()
    }

    func clearPendingTombstone(id: String) {
        guard pendingTombstones.removeValue(forKey: id) != nil else { return }
        save()
    }

    // The Sensitive room's expiry, enforced locally:
    // a sensitive clip older than 24 hours leaves the
    // hold. (Its cloud copy is the server's retention
    // problem; locally it simply stops existing, exactly
    // like a detected secret ageing out of the history.)
    @discardableResult
    func purgeExpiredSensitive(now: Double = Date().timeIntervalSince1970) -> Int {
        let doomed = clipsByID.values
            .filter { $0.room == "sensitive" && protectedSensitiveExpired(createdAt: $0.createdAt, now: now) }
            .map { $0.id }
        for id in doomed { clipsByID.removeValue(forKey: id) }
        if !doomed.isEmpty { save() }
        return doomed.count
    }
}

final class SyncEngine {
    enum State: Equatable {
        case idle            // up to date (or never run)
        case syncing
        case offline         // the last attempt got no usable answer
        case signInExpired   // 401 even after one forced refresh
    }

    private(set) var state: State = .idle {
        didSet { if state != oldValue { onStateChange?() } }
    }
    // Mirrors AuthManager's wiring: AppController refreshes
    // the Sync view + Settings Account tab on every change.
    var onStateChange: (() -> Void)?
    weak var app: AppController?

    private var running = false
    private var followUpNeeded = false
    // Account generations: resetAccountState (account
    // deletion) bumps stateGeneration, and a cycle
    // remembers the generation it started in
    // (cycleGeneration). The moment they diverge, the
    // cycle is working for an account that no longer
    // exists and must stop without persisting anything.
    private var stateGeneration = 0
    private var cycleGeneration = 0
    private var debounceWork: DispatchWorkItem?
    private var imageFetchesInFlight: Set<String> = []
    // Clips whose bytes the cloud answered exists:false for —
    // a normal state (the origin device hasn't uploaded, or
    // the object is gone), not an error; don't ask again
    // this launch.
    private var imageFetchMisses: Set<String> = []
    // The one in-memory copy of the persisted account
    // record (perf audit F6): decoded from UserDefaults
    // exactly once, lazily on first touch, mutated in
    // place, and written back debounced — the enqueue
    // path never decodes. Like everything else in the
    // engine, the cache is touched only on the main
    // queue (mutations arrive there, cycle completions
    // land there, the persist timer fires there).
    private var cachedAccount: SyncAccountState?
    private var persistWork: DispatchWorkItem?
    // The running cycle's deferred feed refresh (perf
    // audit F9): the pull merge and the push adoption note
    // their changes here instead of rebuilding per page /
    // per batch, and the cycle's end — finishCycle, or
    // abortOrphanedCycle for a cycle whose account went
    // away mid-flight — flushes exactly one rebuild. Only
    // the cycle's own calls defer; user actions keep
    // calling refreshList directly.
    private var cycleRefresh = SyncCycleRefresh()
    // How long a state change may sit in memory before
    // it must reach disk. Bounded and small: a crash
    // inside the window loses at most this much
    // bookkeeping (mutations re-file on their next edit;
    // deletions also ride the push phase's tombstone
    // sweep), and the real durability points — a cycle
    // starting or finishing, sign-out, account reset,
    // termination — all flush immediately.
    private static let persistDelay: TimeInterval = 2

    static let apiBase = "https://ajiilxo2e6.execute-api.us-east-1.amazonaws.com"
    private static let stateKey = "ClipKeepSyncStateV1"

    // MARK: Persisted per-account state

    // The account record, from the in-memory cache —
    // decoded from UserDefaults exactly once, on first
    // touch. A missing or unreadable record reads as
    // the empty-subject fresh record, as before.
    private func storedAccount() -> SyncAccountState {
        if let cachedAccount { return cachedAccount }
        var acct = SyncAccountState(subject: "")
        if let data = UserDefaults.standard.data(forKey: Self.stateKey),
           let decoded = try? JSONDecoder().decode(SyncAccountState.self, from: data) {
            acct = decoded
        }
        cachedAccount = acct
        return acct
    }

    // File a new version of the record: the cache takes
    // it now; disk takes it within persistDelay. The
    // write coalesces — a burst of mutations costs one
    // encode, not one encode + defaults write each.
    private func saveStoredAccount(_ acct: SyncAccountState) {
        cachedAccount = acct
        persistWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.persistCachedAccount() }
        persistWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.persistDelay, execute: work)
    }

    // Write the cached record to UserDefaults now,
    // cancelling any pending debounced write. The
    // durability points call this: a cycle starting and
    // finishing (runCycle / finishCycle), sign-out,
    // account reset, and app termination — the moments
    // where losing the last mutations would actually
    // matter. With no cache there is nothing to write:
    // no record is conjured up for a user who never
    // had one.
    func persistCachedAccount() {
        persistWork?.cancel()
        persistWork = nil
        guard let cachedAccount,
              let data = try? JSONEncoder().encode(cachedAccount) else { return }
        UserDefaults.standard.set(data, forKey: Self.stateKey)
    }

    // The record a cycle works on: the stored one when it
    // belongs to this account, a fresh one otherwise.
    private func workingAccount(for subject: String) -> SyncAccountState {
        let stored = storedAccount()
        return stored.subject == subject ? stored : SyncAccountState(subject: subject)
    }

    // The last completed sync for the CURRENTLY signed-in
    // account (nil for any other account, or never).
    var displayLastSyncAt: Double? {
        guard let subject = app?.auth.session?.identity.subject else { return nil }
        let stored = storedAccount()
        return stored.subject == subject ? stored.lastSyncAt : nil
    }

    // Account deletion's engine half, called from
    // AppController once the server has confirmed the
    // wipe: the deleted account's record must not survive
    // — no watermark, no outbox, no acknowledged
    // tombstones — and a cycle still in flight for it
    // must not write the record back (the generation bump
    // is what orphans it; see cycleIsCurrent). A record
    // belonging to a different account is left alone: it
    // isn't this deletion's to clear. (In practice the
    // stored record is the deleted account's — only one
    // is ever kept.)
    func resetAccountState(for subject: String) {
        stateGeneration += 1
        debounceWork?.cancel()
        debounceWork = nil
        followUpNeeded = false
        let stored = storedAccount()
        if stored.subject == subject || stored.subject.isEmpty {
            // The cached copy and any pending debounced
            // write go too: a write landing after this
            // removal would resurrect the deleted
            // account's record (watermark, outbox, acked
            // tombstones) from beyond the wipe. Cancelling
            // the work item stops the scheduled write, and
            // clearing the cache means even a write that
            // somehow still ran would find nothing to
            // write. Every later save builds its record
            // from storedAccount() — post-reset state —
            // so no pre-reset values can come back either.
            persistWork?.cancel()
            persistWork = nil
            cachedAccount = nil
            UserDefaults.standard.removeObject(forKey: Self.stateKey)
        }
        if state != .idle { state = .idle }
    }

    // True while the running cycle still belongs to the
    // current account generation.
    private var cycleIsCurrent: Bool { cycleGeneration == stateGeneration }

    // An orphaned cycle stops here: no outcome, no
    // persisted last-sync, nothing — its account is gone.
    // Its feed changes are still real, though (pages it
    // applied before the orphaning were saved), so the
    // deferred refresh flushes like any cycle end — and
    // flushing here is what guarantees the deferral can
    // never be left stuck on for the next cycle.
    private func abortOrphanedCycle() {
        running = false
        followUpNeeded = false
        state = .idle
        flushCycleRefresh()
    }

    // A sync-cycle mutation that changes the feed (perf
    // audit F9): note it and mark the feed dirty — F1's
    // flag, so a panel opened mid-cycle rebuilds on its
    // show path as it would for any dirty feed — instead
    // of rebuilding now. The cycle's end flushes one
    // rebuild for everything it noted.
    private func noteCycleFeedChange() {
        cycleRefresh.noteChange()
        app?.feedDirty = true
    }

    // The cycle's single end-of-cycle rebuild: fires only
    // when the cycle actually changed something. Routed
    // through refreshList, so F1 still decides what a
    // hidden panel does (nothing — the dirty flag set at
    // note time carries the change to the next open).
    private func flushCycleRefresh() {
        if cycleRefresh.takePending() { app?.refreshList() }
    }

    // MARK: Triggers

    // A local mutation files its clip id in the outbox —
    // the drain decides later whether it goes anywhere.
    // The filing itself is in-memory now (perf audit F6):
    // a set insert against the cached record, persisted
    // debounced — not a decode + encode + defaults write
    // per mutation. And it happens only once an account
    // record exists on this Mac (syncShouldEnqueue):
    // before that there is nothing to file against, and
    // the first sync's seeding makes the backlog moot.
    // The debounced-sync trigger fires either way, as
    // before. (Mutations made under a different account
    // than the stored record's are still safe: a fresh
    // account's first sync files the whole local history
    // anyway.)
    func enqueue(_ id: String) {
        // A secret clip files nothing, ever (v2.20.0):
        // no filing, and no cycle scheduled on its behalf
        // — there is nothing it could legitimately send.
        // The clip is looked up live: a mutation whose
        // clip is already gone (a delete) finds nothing
        // here and files as before, which is exactly
        // right — its tombstone must still be pushed.
        let itemIsSecret = app?.store.items.first(where: { $0.id == id })?.isSecret ?? false
        guard syncShouldFileMutation(itemIsSecret: itemIsSecret, for: storedAccount()) else {
            if !itemIsSecret { scheduleDebouncedSync() }
            return
        }
        var acct = storedAccount()
        if !acct.outbox.contains(id) {
            acct.outbox.append(id)
            saveStoredAccount(acct)
        }
        scheduleDebouncedSync()
    }

    // File an id for REMOTE DELETION (v2.20.0): a clip
    // that just became secret through an edit may already
    // exist in the cloud from its pre-secret life, and
    // that copy has to go. This files unconditionally —
    // the secret skip in enqueue() would otherwise strand
    // the cloud copy forever — and at push time the id
    // resolves through syncPushAction to a scrubbed
    // delete record, so the removal itself carries no
    // content. (If the clip is edited back to ordinary
    // text before a cycle runs, the same id simply
    // resolves to a live record again: the outbox holds
    // ids, not intentions.)
    func enqueueRemoteDeletion(_ id: String) {
        var acct = storedAccount()
        if syncShouldEnqueue(for: acct), !acct.outbox.contains(id) {
            acct.outbox.append(id)
            saveStoredAccount(acct)
        }
        scheduleDebouncedSync()
    }

    private func scheduleDebouncedSync() {
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.syncNow() }
        debounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    // The panel opened: catch up if the last sync is stale.
    func notePanelOpened() {
        guard let last = displayLastSyncAt else { syncNow(); return }
        if Date().timeIntervalSince1970 - last > 60 { syncNow() }
    }

    // One sync cycle, when there's anything to run it with.
    // Signed out or sync off, the engine is inert — the app
    // behaves exactly as it did before sync existed.
    func syncNow() {
        guard let app, app.syncEnabled, app.auth.session != nil else { return }
        if running { followUpNeeded = true; return }
        runCycle()
    }

    // MARK: One cycle — pull, then push

    private func runCycle() {
        guard let app, let session = app.auth.session else { return }
        running = true
        cycleGeneration = stateGeneration
        state = .syncing
        let subject = session.identity.subject
        // Flush any debounced bookkeeping before the
        // cycle reads state, then persist the working
        // record up front, so an account switch is
        // durable even if this cycle dies early.
        persistCachedAccount()
        saveStoredAccount(workingAccount(for: subject))
        persistCachedAccount()
        pullPhase(subject: subject)
    }

    private func finishCycle(_ outcome: State, synced: Bool = false) {
        if synced, cycleIsCurrent, let subject = app?.auth.session?.identity.subject {
            var acct = workingAccount(for: subject)
            acct.lastSyncAt = Date().timeIntervalSince1970
            saveStoredAccount(acct)
        }
        // A finished cycle is a durability point: the
        // watermark, the drained outbox and the acked
        // tombstones it produced reach disk now, not
        // whenever the debounce happens to land. (An
        // orphaned cycle never gets here — it aborts
        // through abortOrphanedCycle and persists
        // nothing.)
        if cycleIsCurrent { persistCachedAccount() }
        running = false
        state = outcome
        // One rebuild for the whole cycle (perf audit F9),
        // flushed before any follow-up cycle starts so the
        // panel shows this cycle's end state and the next
        // cycle defers its own changes afresh.
        flushCycleRefresh()
        if followUpNeeded {
            followUpNeeded = false
            if outcome == .idle || outcome == .offline { syncNow() }
        }
    }

    private func pullPhase(subject: String) {
        guard cycleIsCurrent else { abortOrphanedCycle(); return }
        guard app != nil else { finishCycle(.offline); return }
        let watermark = workingAccount(for: subject).watermark
        guard let url = URL(string: "\(Self.apiBase)/sync/pull?sinceRev=\(watermark)") else {
            finishCycle(.offline)
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        apiCall(request) { [weak self] data, status in
            guard let self else { return }
            if status == 401 { self.finishCycle(.signInExpired); return }
            guard status == 200, let data,
                  let page = try? JSONDecoder().decode(SyncPullResponse.self, from: data) else {
                self.finishCycle(.offline)
                return
            }
            self.applyPullPage(page, subject: subject)
            if page.hasMore {
                self.pullPhase(subject: subject)
            } else {
                self.pushPhase(subject: subject)
            }
        }
    }

    // Apply one pull page in rev order, then — and only
    // then — advance the watermark to the page's end.
    // Record lookups go through a per-page id index (perf
    // audit F9) instead of a linear scan per record; the
    // merge's decisions and mutations are unchanged.
    private func applyPullPage(_ page: SyncPullResponse, subject: String) {
        guard cycleIsCurrent else { abortOrphanedCycle(); return }
        guard let app else { return }
        var acct = workingAccount(for: subject)
        var changed = false
        var insertedAny = false
        var pageIndex = PullPageIndex()
        // The Sensitive room's 24-hour expiry is enforced
        // on every page (Protected rooms): an expired held
        // clip leaves before the page's records land.
        app.protectedStore.purgeExpiredSensitive()
        for record in page.items {
            // Protected rooms intercept, BEFORE any ClipItem
            // conversion: a protected record must never
            // become a ClipItem, never render in the open
            // panel and never enter the outbox — it is held
            // in the protected store, envelope untouched.
            switch protectedRoute(record: record, heldIDs: app.protectedStore.heldIDs) {
            case .protectedTombstone:
                // Already the server's state: acknowledge it
                // locally, exactly like an ordinary tombstone,
                // and end the hold.
                acct.ackedTombstones[record.id] = record.updatedAt
                app.protectedStore.remove(id: record.id)
                app.protectedStore.clearPendingTombstone(id: record.id)
                continue
            case .store:
                if app.protectedStore.upsert(record: record) { changed = true }
                // An id that somehow also lives in the open
                // history leaves it — protected wins.
                if pageIndex.index(of: record.id, in: app.store.items) != nil {
                    app.store.items.removeAll { $0.id == record.id }
                    pageIndex.noteRemoval()
                    changed = true
                }
                continue
            case .removeAndNormal:
                // Unprotected on its origin device: the hold
                // ends and the record flows on through the
                // ordinary path below.
                app.protectedStore.remove(id: record.id)
            case .normal, .ordinaryTombstone:
                break
            }
            if record.deleted {
                // Already the server's state: acknowledge it
                // locally so the push sweep never re-sends it.
                acct.ackedTombstones[record.id] = record.updatedAt
                if pageIndex.index(of: record.id, in: app.store.items) != nil {
                    app.store.applyRemoteDeletion(clipItem(from: record))
                    pageIndex.noteRemoval()
                    changed = true
                } else if let stone = app.store.tombstones.first(where: { $0.id == record.id }),
                          record.updatedAt > stone.effectiveUpdatedAt {
                    app.store.applyRemoteDeletion(clipItem(from: record))
                }
                continue
            }
            if let stone = app.store.tombstones.first(where: { $0.id == record.id }) {
                // Deleted here; the incoming copy wins only
                // if it is strictly newer than the deletion.
                guard record.updatedAt > stone.effectiveUpdatedAt else {
                    if !acct.outbox.contains(record.id) { acct.outbox.append(record.id) }
                    continue
                }
                app.store.tombstones.removeAll { $0.id == record.id }
                app.store.items.append(clipItem(from: record))
                pageIndex.noteAppended(id: record.id, at: app.store.items.count - 1)
                changed = true
                insertedAny = true
                continue
            }
            if let idx = pageIndex.index(of: record.id, in: app.store.items) {
                let local = app.store.items[idx]
                if syncAccepts(incomingUpdatedAt: record.updatedAt, incomingDevice: record.origin.deviceId,
                               localUpdatedAt: local.effectiveUpdatedAt, localDevice: local.originDevice ?? "") {
                    var replacement = clipItem(from: record)
                    // The same image already on disk: keep the
                    // local file (and its dedupe hash) rather
                    // than refetching identical bytes.
                    if record.kind == "image", let localName = local.imageFile,
                       local.remoteImageSHA256 == record.image?.sha256 {
                        replacement.imageFile = localName
                        replacement.contentHash = local.contentHash
                    }
                    app.store.items[idx] = replacement
                    changed = true
                } else if local.effectiveUpdatedAt > record.updatedAt {
                    // Our copy is the newer one: queue it so
                    // the server converges on it.
                    if !acct.outbox.contains(record.id) { acct.outbox.append(record.id) }
                }
            } else {
                app.store.items.append(clipItem(from: record))
                pageIndex.noteAppended(id: record.id, at: app.store.items.count - 1)
                changed = true
                insertedAny = true
            }
        }
        if insertedAny {
            // Feed order: pinned first, then newest — the
            // same comparator togglePin re-sorts with.
            app.store.items.sort { a, b in
                if a.pinned != b.pinned { return a.pinned && !b.pinned }
                return a.createdAt > b.createdAt
            }
        }
        acct.watermark = syncAdvancedWatermark(current: acct.watermark,
                                               pageLastRev: page.nextSinceRev,
                                               fullyApplied: true)
        saveStoredAccount(acct)
        if changed {
            app.store.save()
            noteCycleFeedChange()
        }
    }

    private func pushPhase(subject: String) {
        guard cycleIsCurrent else { abortOrphanedCycle(); return }
        guard let app else { finishCycle(.offline); return }
        var acct = workingAccount(for: subject)
        // First sync for this account: everything local the
        // server has never seen joins the outbox (the pull
        // above already merged what the server DID have) —
        // except secrets (v2.20.0), which the server must
        // never see at all.
        if !acct.firstSyncDone {
            for item in app.store.items where syncSeedEligible(item) && !acct.outbox.contains(item.id) {
                acct.outbox.append(item.id)
            }
            acct.firstSyncDone = true
        }
        // Tombstone sweep: deletions no enqueue could see
        // (trims inside the store) still reach the server.
        // Acknowledged tombstones are skipped by their
        // deletion time, so a re-delete re-sends.
        for stone in app.store.tombstones where acct.ackedTombstones[stone.id] != stone.effectiveUpdatedAt {
            if !acct.outbox.contains(stone.id) { acct.outbox.append(stone.id) }
        }
        saveStoredAccount(acct)
        guard let batch = syncBatches(acct.outbox).first, !batch.isEmpty else {
            // The ordinary outbox is drained; any protected
            // deletions still pending ride one last push of
            // their own before the cycle closes.
            flushProtectedTombstones(subject: subject)
            return
        }
        preparePushBatch(batch, subject: subject) { [weak self] records in
            guard let self else { return }
            guard !records.isEmpty else {
                // Every clip in the batch was skipped (its
                // image upload failed): leave the outbox
                // untouched and stop — the next trigger
                // retries.
                self.finishCycle(.offline)
                return
            }
            self.sendPushBatch(records, subject: subject)
        }
    }

    // Build the wire records for one outbox batch. The
    // outbox holds ids; the store decides what an id
    // currently means — a live clip pushes its record, a
    // tombstoned id pushes a delete, an id that is neither
    // (purged past retention) is simply dropped.
    private func preparePushBatch(_ ids: [String], subject: String,
                                  completion: @escaping ([SyncClipRecord]) -> Void) {
        guard let app else { completion([]); return }
        var records: [SyncClipRecord] = []
        var index = 0
        func step() {
            if index >= ids.count { completion(records); return }
            let id = ids[index]
            index += 1
            // What this id currently means is one decision
            // (v2.20.0): a live clip pushes its record, a
            // tombstone pushes a delete, a secret — live or
            // tombstoned — pushes a SCRUBBED delete (its
            // content must never reach the wire, even to
            // say "delete this"), and an id that is neither
            // is simply dropped.
            let item = app.store.items.first(where: { $0.id == id })
            let stone = item == nil ? app.store.tombstones.first(where: { $0.id == id }) : nil
            switch syncPushAction(item: item, stone: stone) {
            case .live:
                let item = item!
                if item.kind == "image" {
                    prepareImageRecord(item) { ref in
                        if let ref {
                            records.append(syncRecord(from: item, image: ref, fileSize: nil,
                                                      deviceID: app.store.deviceID, deleted: false))
                        }
                        step()
                    }
                } else {
                    var fileSize: Int?
                    if item.kind == "file", let path = item.filePath,
                       let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                       let size = attrs[.size] as? NSNumber {
                        fileSize = size.intValue
                    }
                    records.append(syncRecord(from: item, image: nil, fileSize: fileSize,
                                              deviceID: app.store.deviceID, deleted: false))
                    step()
                }
            case .delete:
                records.append(syncRecord(from: stone!, image: nil, fileSize: nil,
                                          deviceID: app.store.deviceID, deleted: true))
                step()
            case .deleteScrubbed:
                records.append(syncRecord(from: syncScrubbedForDelete(item ?? stone!),
                                          image: nil, fileSize: nil,
                                          deviceID: app.store.deviceID, deleted: true))
                step()
            case .drop:
                var acct = workingAccount(for: subject)
                acct.outbox.removeAll { $0 == id }
                saveStoredAccount(acct)
                step()
            }
        }
        step()
    }

    private func sendPushBatch(_ records: [SyncClipRecord], subject: String) {
        guard let url = URL(string: "\(Self.apiBase)/sync/push") else {
            finishCycle(.offline)
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(SyncPushRequest(clips: records))
        apiCall(request) { [weak self] data, status in
            guard let self, let app = self.app else { return }
            guard self.cycleIsCurrent else { self.abortOrphanedCycle(); return }
            if status == 401 { self.finishCycle(.signInExpired); return }
            guard status == 200, let data,
                  let response = try? JSONDecoder().decode(SyncPushResponse.self, from: data) else {
                self.finishCycle(.offline)
                return
            }
            var acct = self.workingAccount(for: subject)
            var adopted = false
            var answeredIDs = Set<String>()
            for result in response.results {
                answeredIDs.insert(result.id)
                if let stone = app.store.tombstones.first(where: { $0.id == result.id }) {
                    acct.ackedTombstones[result.id] = stone.effectiveUpdatedAt
                }
                if !result.applied, let current = result.current {
                    // The server's stored version won: adopt
                    // it wholesale, no local arbitration.
                    self.adoptServerVersion(current)
                    if current.deleted {
                        acct.ackedTombstones[result.id] = current.updatedAt
                    }
                    adopted = true
                }
            }
            // One drain pass for the whole batch (perf
            // audit F9): every answered id leaves the
            // outbox, exactly the set the per-result
            // removeAll used to drain.
            acct.outbox = syncOutboxAfterResults(acct.outbox, answeredIDs: answeredIDs)
            self.saveStoredAccount(acct)
            if adopted {
                app.store.save()
                self.noteCycleFeedChange()
            }
            if !acct.outbox.isEmpty, !response.results.isEmpty {
                self.pushPhase(subject: subject)
            } else if !acct.outbox.isEmpty {
                // The server answered for none of the batch:
                // stop rather than loop on it — the outbox
                // keeps the ids and the next trigger retries.
                self.finishCycle(.offline)
            } else {
                self.flushProtectedTombstones(subject: subject)
            }
        }
    }

    private func adoptServerVersion(_ record: SyncClipRecord) {
        guard let app else { return }
        // Protected rooms: a protected server version is
        // held, never converted — and any server version
        // at all ends a hold whose clip it supersedes.
        if record.protected != nil {
            app.protectedStore.upsert(record: record)
            return
        }
        app.protectedStore.remove(id: record.id)
        if record.deleted {
            app.store.applyRemoteDeletion(clipItem(from: record))
            return
        }
        let incoming = clipItem(from: record)
        if let idx = app.store.items.firstIndex(where: { $0.id == record.id }) {
            var replacement = incoming
            if record.kind == "image", let localName = app.store.items[idx].imageFile,
               app.store.items[idx].remoteImageSHA256 == record.image?.sha256 {
                replacement.imageFile = localName
                replacement.contentHash = app.store.items[idx].contentHash
            }
            app.store.items[idx] = replacement
        } else {
            app.store.tombstones.removeAll { $0.id == record.id }
            app.store.items.append(incoming)
            app.store.items.sort { a, b in
                if a.pinned != b.pinned { return a.pinned && !b.pinned }
                return a.createdAt > b.createdAt
            }
        }
    }

    // MARK: Protected deletions — a parallel tombstone path
    //
    // The outbox holds ClipItem ids, and a protected clip
    // is never a ClipItem, so its deletion rides its own
    // path: the gated view records the pending tombstone
    // in the protected store, and a cycle whose ordinary
    // outbox has drained flushes the pending set as one
    // push of content-free tombstone records through the
    // same /sync/push endpoint.

    // The gated view deleted a protected clip locally:
    // the pending tombstone is already recorded in the
    // protected store — all the engine owes is a cycle.
    func noteProtectedDeletion() {
        scheduleDebouncedSync()
    }

    private func flushProtectedTombstones(subject: String) {
        guard cycleIsCurrent else { abortOrphanedCycle(); return }
        guard let app else { finishCycle(.offline); return }
        let pending = app.protectedStore.pendingTombstones
        guard !pending.isEmpty else {
            finishCycle(.idle, synced: true)
            return
        }
        let records = pending.map { id, stone in
            syncProtectedTombstoneRecord(id: id, stone: stone, deviceID: app.store.deviceID)
        }
        guard let url = URL(string: "\(Self.apiBase)/sync/push") else {
            finishCycle(.offline)
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(SyncPushRequest(clips: records))
        apiCall(request) { [weak self] data, status in
            guard let self, let app = self.app else { return }
            guard self.cycleIsCurrent else { self.abortOrphanedCycle(); return }
            if status == 401 { self.finishCycle(.signInExpired); return }
            guard status == 200, let data,
                  let response = try? JSONDecoder().decode(SyncPushResponse.self, from: data) else {
                // Unanswered: the pending tombstones stay
                // recorded and the next cycle retries them.
                self.finishCycle(.offline)
                return
            }
            for result in response.results {
                if !result.applied, let current = result.current, current.protected != nil {
                    // A newer protected version won on the
                    // server: the clip lives again — hold
                    // the winning envelope.
                    app.protectedStore.upsert(record: current)
                }
                app.protectedStore.clearPendingTombstone(id: result.id)
            }
            self.finishCycle(.idle, synced: true)
        }
    }

    // MARK: Image bytes — upload on push, lazy download on display

    // The wire ref for one image clip, uploading its bytes
    // first when the cloud doesn't have them. Completes nil
    // when the bytes can't be put in the cloud right now —
    // the clip is skipped this cycle and stays in the outbox.
    private func prepareImageRecord(_ item: ClipItem, completion: @escaping (SyncImageRef?) -> Void) {
        guard let app else { completion(nil); return }
        // Pulled clip, bytes never landed here, never edited
        // since: the cloud already holds them under this key.
        if item.imageFile == nil, let sha = item.remoteImageSHA256, let key = item.remoteImageKey {
            completion(SyncImageRef(file: key, sha256: sha, width: nil, height: nil))
            return
        }
        guard let fileURL = app.store.imageURL(for: item) else { completion(nil); return }
        DispatchQueue.global(qos: .utility).async {
            let data = try? Data(contentsOf: fileURL)
            DispatchQueue.main.async {
                guard let data else { completion(nil); return }
                let sha = sha256Hex(data)
                let ext = ((item.imageFile ?? "") as NSString).pathExtension.lowercased()
                let extOrPNG = ext.isEmpty ? "png" : ext
                var dims: (Int, Int)?
                if let name = item.imageFile, let size = app.imageDimensions(forFile: name) {
                    dims = (Int(size.width), Int(size.height))
                }
                if item.remoteImageSHA256 == sha, let key = item.remoteImageKey {
                    completion(SyncImageRef(file: key, sha256: sha, width: dims?.0, height: dims?.1))
                    return
                }
                self.presign(sha256: sha, ext: extOrPNG, action: nil) { [weak self] response in
                    guard let self, let response else { completion(nil); return }
                    if response.exists {
                        self.noteImageUploaded(itemID: item.id, sha256: sha, key: response.key)
                        completion(SyncImageRef(file: response.key, sha256: sha, width: dims?.0, height: dims?.1))
                    } else if let uploadUrl = response.uploadUrl {
                        self.uploadBytes(data, to: uploadUrl, contentType: syncContentType(forExt: extOrPNG)) { [weak self] ok in
                            guard let self else { completion(nil); return }
                            if ok {
                                self.noteImageUploaded(itemID: item.id, sha256: sha, key: response.key)
                                completion(SyncImageRef(file: response.key, sha256: sha, width: dims?.0, height: dims?.1))
                            } else {
                                completion(nil)
                            }
                        }
                    } else {
                        completion(nil)
                    }
                }
            }
        }
    }

    // Remember that a clip's bytes are in the cloud, so the
    // next push of the same clip skips the upload. Not a
    // mutation for LWW purposes — updatedAt stays put.
    private func noteImageUploaded(itemID: String, sha256: String, key: String) {
        guard let app, let idx = app.store.items.firstIndex(where: { $0.id == itemID }) else { return }
        app.store.items[idx].remoteImageSHA256 = sha256
        app.store.items[idx].remoteImageKey = key
        app.store.save()
    }

    // Lazy download: a pulled image clip's card asks for its
    // bytes the first time it renders without them. They land
    // in the images folder under their hash (identical images
    // share one file), the thumbnail cache picks them up on
    // the next rebuild, and the clip's local dedupe hash is
    // stamped so a re-copy of the same image dedupes as usual.
    func fetchImageIfNeeded(_ item: ClipItem) {
        guard let app, app.syncEnabled, app.auth.session != nil,
              item.kind == "image",
              let sha = item.remoteImageSHA256,
              !imageFetchesInFlight.contains(item.id),
              !imageFetchMisses.contains(item.id) else { return }
        if let name = item.imageFile,
           FileManager.default.fileExists(atPath: app.store.imagesDir.appendingPathComponent(name).path) {
            return
        }
        imageFetchesInFlight.insert(item.id)
        let ext = item.remoteImageKey.map { ($0 as NSString).pathExtension.lowercased() } ?? ""
        presign(sha256: sha, ext: ext.isEmpty ? "png" : ext, action: "download") { [weak self] response in
            guard let self else { return }
            guard let response, response.exists, let downloadUrl = response.downloadUrl,
                  let url = URL(string: downloadUrl) else {
                self.imageFetchesInFlight.remove(item.id)
                self.imageFetchMisses.insert(item.id)
                return
            }
            URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.imageFetchesInFlight.remove(item.id)
                    guard let data, let app = self.app,
                          let idx = app.store.items.firstIndex(where: { $0.id == item.id }) else { return }
                    let name = "\(sha).\(ext.isEmpty ? "png" : ext)"
                    let fileURL = app.store.imagesDir.appendingPathComponent(name)
                    if !FileManager.default.fileExists(atPath: fileURL.path) {
                        try? data.write(to: fileURL)
                    }
                    app.store.items[idx].imageFile = name
                    app.store.items[idx].contentHash = fnvHash(data)
                    app.store.save()
                    app.refreshList()
                }
            }.resume()
        }
    }

    // Fetch one protected clip's encrypted blob: presign
    // a download by the ciphertext's hash (the same route
    // image bytes use), pull the bytes, and verify the
    // digest before handing them over. The bytes stay
    // ciphertext here — decryption is the gated view's
    // job, under the unlocked key, and nothing is written
    // to disk on this path.
    func fetchProtectedBlob(_ blob: SyncProtectedBlob,
                            completion: @escaping (ProtectedBlobFetchResult) -> Void) {
        // A blob that arrived over a device link is
        // already on this Mac as ciphertext — no cloud
        // round trip (and it works signed out).
        if let local = app?.linkManager.localBlob(hash: blob.sha256),
           sha256Hex(local) == blob.sha256.lowercased() {
            completion(.bytes(local))
            return
        }
        presign(sha256: blob.sha256, ext: blob.ext, action: "download") { response in
            guard let response else { completion(.unavailable); return }
            guard response.exists else { completion(.notUploaded); return }
            guard let downloadUrl = response.downloadUrl,
                  let url = URL(string: downloadUrl) else {
                completion(.unavailable)
                return
            }
            URLSession.shared.dataTask(with: url) { data, _, _ in
                DispatchQueue.main.async {
                    guard let data else { completion(.unavailable); return }
                    guard sha256Hex(data) == blob.sha256.lowercased() else {
                        completion(.corrupt)
                        return
                    }
                    completion(.bytes(data))
                }
            }.resume()
        }
    }

    // MARK: Transport

    // One API call with the current ID token. On 401,
    // exactly one forced refresh and one retry; a second
    // 401 surfaces as-is and the caller reads it as an
    // expired sign-in. statusCode 0 = no answer at all.
    // Completions run on the main queue.
    private func apiCall(_ request: URLRequest, completion: @escaping (Data?, Int) -> Void) {
        guard let app else { completion(nil, 0); return }
        app.auth.validIDToken(forceRefresh: false) { [weak self] token in
            guard let self, let token else { completion(nil, 401); return }
            self.attempt(request, token: token, isRetry: false, completion: completion)
        }
    }

    private func attempt(_ request: URLRequest, token: String, isRetry: Bool,
                         completion: @escaping (Data?, Int) -> Void) {
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async {
                guard let self else { completion(nil, 0); return }
                if status == 401, !isRetry {
                    self.app?.auth.validIDToken(forceRefresh: true) { [weak self] fresh in
                        guard let self, let fresh else { completion(nil, 401); return }
                        self.attempt(request, token: fresh, isRetry: true, completion: completion)
                    }
                } else {
                    completion(data, status)
                }
            }
        }.resume()
    }

    // The presign endpoint, both directions: upload (the
    // default — mint a PUT URL, or learn the object already
    // exists) and download (action: "download" — mint a GET
    // URL for the caller's own copy). Nil = the call failed.
    private func presign(sha256: String, ext: String, action: String?,
                         completion: @escaping (SyncPresignResponse?) -> Void) {
        guard let url = URL(string: "\(Self.apiBase)/uploads/presign") else {
            completion(nil)
            return
        }
        var body: [String: Any] = ["sha256": sha256]
        if !ext.isEmpty { body["ext"] = ext }
        if let action {
            body["action"] = action
        } else {
            body["contentType"] = syncContentType(forExt: ext)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        apiCall(request) { data, status in
            guard status == 200, let data,
                  let response = try? JSONDecoder().decode(SyncPresignResponse.self, from: data) else {
                completion(nil)
                return
            }
            completion(response)
        }
    }

    private func uploadBytes(_ data: Data, to urlString: String, contentType: String,
                             completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: urlString) else { completion(false); return }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        URLSession.shared.uploadTask(with: request, from: data) { _, response, _ in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async { completion(status == 200) }
        }.resume()
    }
}

// MARK: - Device linking (local, no account)
//
// Mac half of the device-linking protocol v1
// (DEVICE-LINKING.md in the repo root; shared test
// vectors in device-linking-vectors.json). Two ClipKeep
// devices on the same Wi-Fi pair with a one-time code
// (QR as a shortcut), pin each other's Ed25519 identity
// keys, and afterwards sync the whole library — the
// exact schema:1 records cloud sync carries, Protected
// sealed envelopes included as ciphertext — directly
// over TCP. Nothing here touches the cloud account, and
// the vault passphrase never crosses the link.
//
// Pairing security is the KDE Connect model the spike
// settled on: the code gates the handshake, and BOTH
// screens show the same four confirmation words (from
// the handshake transcript) for the user to confirm.
// That confirmation is what defeats a LAN man-in-the-
// middle; it is never skipped for a first pairing.
//
// The pure pieces (code state machine, transcript /
// session-key / proof derivation, frame codec, digest
// diff) are free functions and small structs so
// tests.swift can pin them against the shared vectors.
// DeviceLinkManager is transport + state, driven only
// from AppController on the main queue.

let linkServiceType = "_clipkeep._tcp"
let linkDefaultPort: UInt16 = 47831
let linkCodeAlphabet = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"
let linkCodeLifetime: Double = 5 * 60
let linkConfirmTimeout: Double = 60
let linkMaxFrameBytes = 1_048_576
let linkBlobChunkBytes = 256 * 1024

// The 256 confirmation words, indexed by transcript
// bytes. Shared verbatim with the other platforms —
// changing a word breaks pairing confirmation against
// every already-shipped peer, so this list is frozen.
let linkConfirmWordList: [String] = [
    "otter", "badger", "falcon", "heron", "lynx", "marmot", "osprey", "puffin",
    "quokka", "raven", "sable", "tapir", "urchin", "viper", "walrus", "yak",
    "zebra", "alpaca", "bison", "cobra", "donkey", "egret", "ferret", "gecko",
    "hyena", "ibis", "jaguar", "koala", "lemur", "moose", "newt", "ocelot",
    "amber", "birch", "cedar", "dune", "ember", "fjord", "glacier", "harbor",
    "island", "juniper", "kelp", "lagoon", "meadow", "nectar", "ocean", "pebble",
    "quartz", "ridge", "summit", "tundra", "umbra", "valley", "willow", "yarrow",
    "zephyr", "acorn", "basalt", "canyon", "delta", "eclipse", "fern", "grove",
    "anchor", "basket", "candle", "domino", "easel", "feather", "goblet", "hammer",
    "inkwell", "jacket", "kettle", "lantern", "magnet", "needle", "oven", "paddle",
    "quill", "ribbon", "saddle", "trumpet", "umbrella", "violin", "wagon", "yarn",
    "zipper", "apron", "button", "compass", "drawer", "envelope", "funnel", "glove",
    "almond", "basil", "carrot", "dumpling", "elderberry", "fig", "ginger", "hazelnut",
    "icing", "jalapeno", "kiwi", "lemon", "mango", "nutmeg", "olive", "papaya",
    "quince", "radish", "sorbet", "tangerine", "vanilla", "waffle", "yam", "zucchini",
    "apricot", "bagel", "cashew", "date", "espresso", "fennel", "grape", "honeydew",
    "azure", "bronze", "copper", "denim", "emerald", "flint", "garnet", "honey",
    "indigo", "jade", "khaki", "lilac", "marble", "nickel", "onyx", "pearl",
    "ruby", "silver", "topaz", "umber", "violet", "walnut", "yellow", "zinc",
    "alabaster", "beige", "coral", "diamond", "ebony", "fuchsia", "golden", "ivory",
    "atlas", "beacon", "comet", "desert", "estuary", "forest", "geyser", "horizon",
    "isthmus", "jungle", "knoll", "lighthouse", "mesa", "nebula", "oasis", "prairie",
    "quarry", "reef", "savanna", "temple", "upland", "vortex", "waterfall", "yardang",
    "zenith", "archipelago", "bayou", "cliff", "grotto", "inlet", "jetty", "crater",
    "breeze", "cipher", "drift", "echo", "fable", "glimmer", "harvest", "impulse",
    "journey", "kindle", "lullaby", "mosaic", "nomad", "odyssey", "pioneer", "quest",
    "riddle", "solace", "tapestry", "voyage", "whisper", "yearning", "aurora", "ballad",
    "cascade", "daybreak", "emberglow", "firefly", "garden", "hammock", "inkling", "jubilee",
    "anvil", "bellows", "chisel", "dowel", "etching", "forge", "gimlet", "hinge",
    "ironwork", "jointer", "kiln", "lathe", "mallet", "notch", "oakum", "plane",
    "quiver", "rasp", "spindle", "trowel", "utensil", "vise", "wrench", "yardstick",
    "zither", "awl", "brace", "clamp", "drill", "edger", "fret", "gauge",
]

// MARK: Identity

func linkDeviceID(forPublicKey publicKey: Data) -> String {
    String(sha256Hex(publicKey).prefix(16))
}

func linkHex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

func linkData(fromHex hex: String) -> Data? {
    let chars = Array(hex)
    guard chars.count % 2 == 0 else { return nil }
    var out = Data()
    var i = 0
    while i < chars.count {
        guard let byte = UInt8(String(chars[i ... i + 1]), radix: 16) else { return nil }
        out.append(byte)
        i += 2
    }
    return out
}

// One device identity: an Ed25519 signing keypair,
// generated once. The private key's raw representation
// lives in the Keychain (LinkIdentityKeychain); this
// struct is the in-memory form.
struct LinkIdentity {
    let privateKey: Curve25519.Signing.PrivateKey

    var publicKeyData: Data { privateKey.publicKey.rawRepresentation }
    var deviceID: String { linkDeviceID(forPublicKey: publicKeyData) }

    init(privateKey: Curve25519.Signing.PrivateKey) {
        self.privateKey = privateKey
    }

    init?(rawPrivateKey: Data) {
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: rawPrivateKey)
        else { return nil }
        privateKey = key
    }

    static func generate() -> LinkIdentity {
        LinkIdentity(privateKey: Curve25519.Signing.PrivateKey())
    }

    func sign(_ data: Data) -> Data? {
        try? privateKey.signature(for: data)
    }

    static func verify(signature: Data, message: Data, publicKey: Data) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
        else { return false }
        return key.isValidSignature(signature, for: message)
    }
}

// The identity key's Keychain home, mirroring
// VaultKeychain: one generic-password item, this device
// only, never synced.
enum LinkIdentityKeychain {
    private static let service = "io.starterdev.clipkeep.link-identity"
    private static let account = "device-identity"

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func loadOrCreate() -> LinkIdentity {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        if SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           let identity = LinkIdentity(rawPrivateKey: data) {
            return identity
        }
        let identity = LinkIdentity.generate()
        var item = query
        item[kSecValueData as String] = identity.privateKey.rawRepresentation
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemDelete(query as CFDictionary)
        SecItemAdd(item as CFDictionary, nil)
        return identity
    }
}

// A pinned peer: everything remembered about a linked
// device. The public key is the trust anchor — a peer
// that cannot sign with the matching private key is
// not this device, whatever name it advertises.
struct LinkPinnedPeer: Codable, Equatable {
    var deviceID: String
    var name: String
    var platform: String
    var publicKeyB64: String
    var lastSeen: Double
    var lastSync: Double?

    var publicKeyData: Data? { Data(base64Encoded: publicKeyB64) }
}

// Pinned peers, persisted as JSON in UserDefaults.
// Unpairing is purely local: the peer learns on its
// next failed handshake. There is no server to enforce
// revocation, and clips already synced stay synced —
// the Settings copy says so.
final class LinkPeerStore {
    private let defaults: UserDefaults
    private static let key = "ClipKeepLinkedPeersV1"
    private(set) var peers: [LinkPinnedPeer] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode([LinkPinnedPeer].self, from: data) {
            peers = decoded
        }
    }

    func peer(deviceID: String) -> LinkPinnedPeer? {
        peers.first { $0.deviceID == deviceID }
    }

    func pin(_ peer: LinkPinnedPeer) {
        peers.removeAll { $0.deviceID == peer.deviceID }
        peers.append(peer)
        save()
    }

    @discardableResult
    func unpair(deviceID: String) -> Bool {
        let before = peers.count
        peers.removeAll { $0.deviceID == deviceID }
        if peers.count != before { save() }
        return peers.count != before
    }

    func touch(deviceID: String, seen: Double? = nil, synced: Double? = nil) {
        guard let idx = peers.firstIndex(where: { $0.deviceID == deviceID }) else { return }
        if let seen { peers[idx].lastSeen = seen }
        if let synced { peers[idx].lastSync = synced }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(peers) {
            defaults.set(data, forKey: Self.key)
        }
    }
}

// MARK: Pairing code (pure — covered by tests.swift)

func linkNormalizeCode(_ raw: String) -> String {
    raw.uppercased().filter { linkCodeAlphabet.contains($0) }
}

func linkDisplayCode(_ normalized: String) -> String {
    guard normalized.count == 8 else { return normalized }
    let mid = normalized.index(normalized.startIndex, offsetBy: 4)
    return String(normalized[..<mid]) + "-" + String(normalized[mid...])
}

// Map random bytes to code characters. Bytes at or
// above the largest multiple of the alphabet size are
// skipped so every character is equiprobable; the
// caller supplies more bytes than needed. Returns nil
// when the bytes run out before 8 characters.
func linkCode(fromRandomBytes bytes: [UInt8]) -> String? {
    let alphabet = Array(linkCodeAlphabet)
    let limit = UInt8(256 - (256 % alphabet.count))
    var chars: [Character] = []
    for byte in bytes {
        if byte >= limit { continue }
        chars.append(alphabet[Int(byte) % alphabet.count])
        if chars.count == 8 { return String(chars) }
    }
    return nil
}

func linkGenerateCode() -> String {
    while true {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if let code = linkCode(fromRandomBytes: bytes) { return code }
    }
}

enum LinkCodeAttempt: Equatable {
    case accepted
    case wrong(attemptsLeft: Int)
    case burned
    case expired
    case alreadyUsed
}

// The showing side's code state: single use, five
// minutes, burned after three wrong proofs. A correct
// proof consumes it; expiry and burn are terminal.
struct LinkPairingCode {
    let normalized: String
    let expiresAt: Double
    private(set) var failedAttempts = 0
    private(set) var consumed = false

    init(normalized: String, now: Double) {
        self.normalized = normalized
        expiresAt = now + linkCodeLifetime
    }

    var isBurned: Bool { failedAttempts >= 3 }
    func isExpired(now: Double) -> Bool { now >= expiresAt }

    // Judge one entered code. The proof check itself is
    // cryptographic (linkCodeProofMatches); this state
    // machine decides what a right or wrong proof means
    // for the code's remaining life.
    mutating func attempt(proofMatches: Bool, now: Double) -> LinkCodeAttempt {
        if consumed { return .alreadyUsed }
        if isBurned { return .burned }
        if isExpired(now: now) { return .expired }
        if proofMatches {
            consumed = true
            return .accepted
        }
        failedAttempts += 1
        if isBurned { return .burned }
        return .wrong(attemptsLeft: 3 - failedAttempts)
    }
}

// MARK: Handshake crypto (pure — shared test vectors)
//
// Roles are fixed: A shows the code and listens, B
// enters the code and connects. For a pinned reconnect
// A is still the listener and B the connector, so the
// transcript and frame direction tags never depend on
// who wanted to sync.

func linkTranscript(aIdentityPub: Data, bIdentityPub: Data,
                    aEphemeralPub: Data, bEphemeralPub: Data,
                    aNonce: Data, bNonce: Data) -> Data {
    var material = Data("clipkeep-link-v1".utf8)
    material.append(aIdentityPub)
    material.append(bIdentityPub)
    material.append(aEphemeralPub)
    material.append(bEphemeralPub)
    material.append(aNonce)
    material.append(bNonce)
    return sha256(material)
}

func linkConfirmWords(transcript: Data) -> [String] {
    let bytes = [UInt8](transcript)
    guard bytes.count >= 4 else { return [] }
    return (0 ..< 4).map { linkConfirmWordList[Int(bytes[$0])] }
}

func linkSessionKey(sharedSecret: Data, transcript: Data) -> Data {
    let key = HKDF<SHA256>.deriveKey(
        inputKeyMaterial: SymmetricKey(data: sharedSecret),
        salt: transcript,
        info: Data("clipkeep-link-session".utf8),
        outputByteCount: 32)
    return key.withUnsafeBytes { Data($0) }
}

func linkSharedSecret(ephemeralPrivate: Curve25519.KeyAgreement.PrivateKey,
                      peerEphemeralPub: Data) -> Data? {
    guard let peer = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerEphemeralPub),
          let shared = try? ephemeralPrivate.sharedSecretFromKeyAgreement(with: peer)
    else { return nil }
    return shared.withUnsafeBytes { Data($0) }
}

func linkCodeProof(code normalized: String, transcript: Data) -> Data {
    let key = sha256(Data("clipkeep-code:\(normalized)".utf8))
    let mac = HMAC<SHA256>.authenticationCode(
        for: transcript, using: SymmetricKey(data: key))
    return mac.withUnsafeBytes { Data($0) }
}

func linkCodeProofMatches(proof: Data, code normalized: String,
                          transcript: Data) -> Bool {
    let expected = linkCodeProof(code: normalized, transcript: transcript)
    guard proof.count == expected.count else { return false }
    // Constant-time compare: the proof is a MAC, but
    // there is no reason to leak a prefix oracle.
    var diff: UInt8 = 0
    for (a, b) in zip(proof, expected) { diff |= a ^ b }
    return diff == 0
}

// MARK: Session framing (pure — shared test vectors)
//
// Length-prefixed ChaCha20-Poly1305 frames. The nonce
// is a direction tag (1 = A→B, 2 = B→A) plus a counter,
// so a frame can never be replayed or reflected; the
// transcript is the AAD, binding every frame to this
// handshake. Plaintext is UTF-8 JSON.

func linkFrameNonce(directionTag: UInt32, counter: UInt64) -> Data {
    var nonce = Data()
    var tag = directionTag.bigEndian
    var count = counter.bigEndian
    withUnsafeBytes(of: &tag) { nonce.append(contentsOf: $0) }
    withUnsafeBytes(of: &count) { nonce.append(contentsOf: $0) }
    return nonce
}

func linkSealFrame(plaintext: Data, sessionKey: Data, transcript: Data,
                   directionTag: UInt32, counter: UInt64) -> Data? {
    guard let nonce = try? ChaChaPoly.Nonce(
        data: linkFrameNonce(directionTag: directionTag, counter: counter)),
          let box = try? ChaChaPoly.seal(
            plaintext, using: SymmetricKey(data: sessionKey),
            nonce: nonce, authenticating: transcript)
    else { return nil }
    return box.combined
}

func linkOpenFrame(sealed: Data, sessionKey: Data, transcript: Data,
                   directionTag: UInt32, counter: UInt64) -> Data? {
    guard let box = try? ChaChaPoly.SealedBox(combined: sealed),
          box.nonce.withUnsafeBytes { Data($0) } == linkFrameNonce(directionTag: directionTag, counter: counter)
    else { return nil }
    return try? ChaChaPoly.open(
        box, using: SymmetricKey(data: sessionKey), authenticating: transcript)
}

func linkLengthPrefixed(_ payload: Data) -> Data {
    var out = Data()
    var length = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
    out.append(payload)
    return out
}

// Incremental length-prefix parser: feed socket chunks,
// get whole frames back. A length over the cap is a
// protocol violation — the caller closes the session.
struct LinkFrameBuffer {
    private var buffer = Data()
    private(set) var violated = false

    mutating func append(_ chunk: Data) -> [Data] {
        buffer.append(chunk)
        var frames: [Data] = []
        while buffer.count >= 4 {
            let length = buffer.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            if length > linkMaxFrameBytes {
                violated = true
                buffer = Data()
                return frames
            }
            guard buffer.count >= 4 + length else { break }
            frames.append(buffer.subdata(in: 4 ..< 4 + length))
            buffer.removeSubrange(0 ..< 4 + length)
        }
        return frames
    }
}

// MARK: Sync digest (pure — covered by tests.swift)

struct LinkDigestEntry: Codable, Equatable {
    var id: String
    var updatedAt: Double
    var deleted: Bool
    var hash: String
}

// Canonical record JSON, exactly as the Android side
// computes it (protocol.ts canonicalJson): keys sorted
// at every depth, no whitespace, numbers in shortest
// round-trip form (integers without a decimal point).
// The wire object always carries `board` (null when
// unboarded) — Android's record validation requires the
// key — and never the server fields rev/serverUpdatedAt.
func linkRecordJSONObject(_ record: SyncClipRecord) -> [String: Any]? {
    var clean = record
    clean.rev = nil
    clean.serverUpdatedAt = nil
    guard let data = try? JSONEncoder().encode(clean),
          let object = try? JSONSerialization.jsonObject(with: data),
          var dict = object as? [String: Any] else { return nil }
    if dict["board"] == nil { dict["board"] = NSNull() }
    return dict
}

func linkCanonicalJSON(_ value: Any) -> String {
    if value is NSNull { return "null" }
    if let dict = value as? [String: Any] {
        let entries = dict.keys.sorted().map { key in
            "\(linkCanonicalJSONString(key)):\(linkCanonicalJSON(dict[key]!))"
        }
        return "{\(entries.joined(separator: ","))}"
    }
    if let array = value as? [Any] {
        return "[\(array.map(linkCanonicalJSON).joined(separator: ","))]"
    }
    if let string = value as? String {
        return linkCanonicalJSONString(string)
    }
    if let number = value as? NSNumber {
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue ? "true" : "false"
        }
        let double = number.doubleValue
        if double == double.rounded(), abs(double) < 9_007_199_254_740_992 {
            return String(Int64(double))
        }
        return "\(double)"
    }
    return "null"
}

func linkCanonicalJSONString(_ string: String) -> String {
    var out = "\""
    for scalar in string.unicodeScalars {
        switch scalar {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        default:
            if scalar.value < 0x20 {
                out += String(format: "\\u%04x", scalar.value)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
    }
    return out + "\""
}

func linkCanonicalRecordData(_ record: SyncClipRecord) -> Data? {
    guard let object = linkRecordJSONObject(record) else { return nil }
    return Data(linkCanonicalJSON(object).utf8)
}

func linkRecordHash(_ record: SyncClipRecord) -> String {
    guard let data = linkCanonicalRecordData(record) else { return "" }
    return sha256Hex(data)
}

func linkDigestEntry(for record: SyncClipRecord) -> LinkDigestEntry {
    LinkDigestEntry(id: record.id, updatedAt: record.updatedAt,
                    deleted: record.deleted, hash: linkRecordHash(record))
}

// Receiving-side record validation, mirroring Android's
// isLinkRecord: schema:1 shape only, no unknown keys,
// `board` present (null or string), and a Protected
// record carrying plaintext content keys is rejected
// outright — sealed means sealed.
let linkRecordKeys: Set<String> = [
    "schema", "id", "kind", "text", "linkTitle", "image", "ocrText",
    "file", "protected", "sourceApp", "sourceId", "createdAt",
    "updatedAt", "pinned", "isSnippet", "board", "origin", "deleted",
]

func linkRawRecordIsValid(_ object: [String: Any]) -> Bool {
    guard Set(object.keys).isSubset(of: linkRecordKeys) else { return false }
    guard object["board"] is NSNull || object["board"] is String else {
        return false
    }
    if object["protected"] != nil {
        if (object["deleted"] as? NSNumber)?.boolValue == true { return false }
        for key in ["text", "linkTitle", "image", "ocrText", "file"] {
            if object[key] != nil { return false }
        }
        if !(object["board"] is NSNull) { return false }
    }
    return true
}

func linkRecordIsValid(_ record: SyncClipRecord) -> Bool {
    guard record.schema == 1,
          !record.id.isEmpty, record.id.count <= 128,
          ["text", "link", "image", "file", "color"].contains(record.kind),
          record.createdAt.isFinite, record.updatedAt.isFinite
    else { return false }
    if let image = record.image {
        guard image.sha256.count == 64,
              image.sha256.allSatisfy({ $0.isHexDigit && !$0.isUppercase })
        else { return false }
    }
    if let envelope = record.protected {
        guard envelope.v == 1,
              envelope.room == "sensitive" || envelope.room == "private",
              envelope.iter > 0, !record.deleted,
              record.text == nil, record.linkTitle == nil,
              record.image == nil, record.ocrText == nil,
              record.file == nil, record.board == nil
        else { return false }
        if let blob = envelope.blob {
            guard blob.sha256.count == 64,
                  blob.sha256.allSatisfy({ $0.isHexDigit && !$0.isUppercase })
            else { return false }
        }
    }
    return true
}

// Chunked list messages: slices of at most `size`, the
// caller flags every slice but the last `more: true`;
// an empty list is one empty slice (`more: false`).
func linkChunks<T>(_ items: [T], size: Int) -> [[T]] {
    guard !items.isEmpty else { return [[]] }
    return stride(from: 0, to: items.count, by: size).map {
        Array(items[$0 ..< min($0 + size, items.count)])
    }
}

// Records batches: at most 50, and byte-capped at
// 384 KiB of canonical JSON, well under the frame cap
// (the same caps Android's sendRecords uses).
func linkRecordBatches(_ records: [SyncClipRecord]) -> [[SyncClipRecord]] {
    var batches: [[SyncClipRecord]] = []
    var batch: [SyncClipRecord] = []
    var batchBytes = 0
    for record in records {
        let size = linkCanonicalRecordData(record)?.count ?? 0
        if batch.count >= 50 || (!batch.isEmpty && batchBytes + size > 384 * 1024) {
            batches.append(batch)
            batch = []
            batchBytes = 0
        }
        batch.append(record)
        batchBytes += size
    }
    batches.append(batch)
    return batches
}

// Which of the peer's records we want: anything we do
// not hold, anything newer, and at an exact updatedAt
// tie the higher hash — so both sides pick the same
// winner and deletes (tombstones ride the digest like
// any record) never resurrect.
func linkWantIDs(local: [LinkDigestEntry],
                 remote: [LinkDigestEntry]) -> [String] {
    let mine = Dictionary(local.map { ($0.id, $0) },
                          uniquingKeysWith: { first, _ in first })
    return remote.compactMap { entry in
        guard let local = mine[entry.id] else { return entry.id }
        if entry.updatedAt != local.updatedAt {
            return entry.updatedAt > local.updatedAt ? entry.id : nil
        }
        return entry.hash > local.hash ? entry.id : nil
    }
}

// Whether an incoming record should replace what we
// hold — the same LWW rule the digest diff uses, so a
// record we asked for and a live push are judged alike.
func linkShouldApply(incoming: SyncClipRecord,
                     local: LinkDigestEntry?) -> Bool {
    guard let local else { return true }
    if incoming.updatedAt != local.updatedAt {
        return incoming.updatedAt > local.updatedAt
    }
    return linkRecordHash(incoming) > local.hash
}


// MARK: Link transport + session
//
// One session at a time (pairwise, v1): a second
// incoming connection while one is live is refused.
// The listener advertises only while a pairing code
// is showing or at least one peer is pinned (so a
// linked phone can find this Mac for auto-sync) —
// because the advertisement carries this Mac's name
// to everyone on the Wi-Fi, which the UI discloses.
// Browsing starts when the Linked Devices tab opens.

struct LinkDiscoveredPeer: Equatable {
    var deviceID: String
    var name: String
    var platform: String
    var endpoint: NWEndpoint

    static func == (a: LinkDiscoveredPeer, b: LinkDiscoveredPeer) -> Bool {
        a.deviceID == b.deviceID && a.name == b.name && a.platform == b.platform
    }
}

enum LinkUIState: Equatable {
    case idle
    case showingCode(display: String, secondsLeft: Int)
    case connecting(peerName: String)
    case awaitingConfirm(words: [String], peerName: String)
    case syncing(peerName: String)
    case message(String)
    case error(String)
}

struct LinkHello: Codable {
    var t: String
    var v: Int
    var deviceId: String
    var name: String
    var plat: String
    var idPub: String
    var ephPub: String
    var nonce: String
}

final class LinkSession {
    let connection: NWConnection
    let isListener: Bool
    var frameBuffer = LinkFrameBuffer()
    var helloReceived = false
    var ephemeral = Curve25519.KeyAgreement.PrivateKey()
    var nonce = Data((0 ..< 16).map { _ in UInt8.random(in: 0 ... 255) })
    var peerHello: LinkHello?
    var transcript: Data?
    var sessionKey: Data?
    var sendCounter: UInt64 = 0
    var receiveCounter: UInt64 = 0
    var codeProofAccepted = false
    var localConfirmed = false
    var peerConfirmed = false
    var authenticated = false
    var enteredCode: String?
    var appliedCount = 0
    var sentCount = 0
    // Sync-round state, mirroring Android's engine.ts:
    // a round completes when both sides have sent digest,
    // wanted records and wanted blobs, and both `done`s
    // are in.
    var roundActive = false
    var pendingRound = false
    var digestSent = false
    var peerDigest: [LinkDigestEntry] = []
    var peerDigestComplete = false
    var wantSent = false
    var peerWantIDs: [String] = []
    var peerWantReceived = false
    var recordsSent = false
    var peerRecordsComplete = false
    var blobWantSent = false
    var peerBlobWantHashes: [String] = []
    var peerBlobWantReceived = false
    var blobsSent = false
    var doneSent = false
    var doneReceived = false
    var partialBlobs: [String: Data] = [:]
    var closed = false

    init(connection: NWConnection, isListener: Bool) {
        self.connection = connection
        self.isListener = isListener
    }

    var sendDirectionTag: UInt32 { isListener ? 1 : 2 }
    var receiveDirectionTag: UInt32 { isListener ? 2 : 1 }
    var peerName: String { peerHello?.name ?? "device" }
    var peerDeviceID: String? { peerHello?.deviceId }
}

final class DeviceLinkManager {
    weak var app: AppController?
    var onStateChange: (() -> Void)?

    let identity: LinkIdentity
    let peerStore: LinkPeerStore
    var uiState: LinkUIState = .idle {
        didSet { onStateChange?() }
    }
    private(set) var discovered: [LinkDiscoveredPeer] = []
    private(set) var listeningPort: UInt16 = linkDefaultPort
    private(set) var listenerFailed = false

    private var listener: NWListener?
    private var browser: NWBrowser?
    private var session: LinkSession?
    private var pairingCode: LinkPairingCode?
    private var codeTimer: Timer?
    private var confirmWork: DispatchWorkItem?
    private var lastAutoAttempt: [String: Double] = [:]
    private var imageHashCache: [String: (size: Int, modified: Double, hash: String)] = [:]

    init(identity: LinkIdentity? = nil, peerStore: LinkPeerStore = LinkPeerStore()) {
        self.identity = identity ?? LinkIdentityKeychain.loadOrCreate()
        self.peerStore = peerStore
    }

    var deviceName: String {
        Host.current().localizedName ?? "This Mac"
    }

    var pinnedPeers: [LinkPinnedPeer] { peerStore.peers }
    var activePeerDeviceID: String? {
        guard let session, session.authenticated else { return nil }
        return session.peerDeviceID
    }

    // MARK: Lifecycle

    // Start advertising + browsing. Called when the
    // Linked Devices tab opens, when a code is shown,
    // and at launch when a peer is already pinned.
    func start() {
        startBrowser()
        // Advertise only while paired or showing a code:
        // the advertisement carries this Mac's name to
        // the whole Wi-Fi.
        if !peerStore.peers.isEmpty { startListener() }
    }

    func startIfPinned() {
        if !peerStore.peers.isEmpty { start() }
    }

    private func startListener() {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let made: NWListener?
        if let port = NWEndpoint.Port(rawValue: linkDefaultPort) {
            made = try? NWListener(using: params, on: port)
        } else {
            made = nil
        }
        let listener = made ?? (try? NWListener(using: params))
        guard let listener else {
            listenerFailed = true
            return
        }
        listener.service = NWListener.Service(
            name: deviceName, type: linkServiceType, domain: nil,
            txtRecord: NWTXTRecord([
                "v": "1", "id": identity.deviceID,
                "name": deviceName, "plat": "mac",
            ]))
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.listeningPort = listener.port?.rawValue ?? linkDefaultPort
                self.listenerFailed = false
                self.onStateChange?()
            case .failed:
                self.listenerFailed = true
                self.listener = nil
                self.onStateChange?()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            guard self.session == nil else {
                // Pairwise v1: one live session. A second
                // device is refused, not queued.
                connection.cancel()
                return
            }
            let session = LinkSession(connection: connection, isListener: true)
            self.session = session
            self.wire(session)
            connection.start(queue: .main)
        }
        self.listener = listener
        listener.start(queue: .main)
    }

    private func startBrowser() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true
        // bonjourWithTXTRecord, not bonjour: only the
        // former delivers TXT metadata (id/name/plat)
        // with each result.
        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: linkServiceType, domain: nil),
            using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            var found: [LinkDiscoveredPeer] = []
            for result in results {
                guard case .bonjour(let txt) = result.metadata else { continue }
                let fields = txt.dictionary
                guard let id = fields["id"], id != self.identity.deviceID
                else { continue }
                found.append(LinkDiscoveredPeer(
                    deviceID: id,
                    name: fields["name"] ?? "ClipKeep device",
                    platform: fields["plat"] ?? "unknown",
                    endpoint: result.endpoint))
            }
            self.discovered = found.sorted { $0.name < $1.name }
            self.onStateChange?()
            self.maybeAutoConnect()
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.browser = nil }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    // A pinned peer appeared: reconnect without a code.
    // Only the lexicographically smaller device id
    // initiates, so both sides do not dial each other
    // at once; manual Sync now works from either side.
    private func maybeAutoConnect() {
        guard session == nil else { return }
        let now = Date().timeIntervalSince1970
        for peer in discovered where peerStore.peer(deviceID: peer.deviceID) != nil {
            guard identity.deviceID < peer.deviceID else { continue }
            if let last = lastAutoAttempt[peer.deviceID], now - last < 60 { continue }
            lastAutoAttempt[peer.deviceID] = now
            connect(to: peer, enteredCode: nil)
            return
        }
    }

    // MARK: Pairing entry points (Settings UI)

    func showPairingCode() {
        start()
        startListener()
        let code = linkGenerateCode()
        pairingCode = LinkPairingCode(
            normalized: code, now: Date().timeIntervalSince1970)
        updateCodeUI()
        codeTimer?.invalidate()
        codeTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) {
            [weak self] _ in self?.updateCodeUI()
        }
    }

    private func updateCodeUI() {
        guard let code = pairingCode else { return }
        let left = Int(ceil(code.expiresAt - Date().timeIntervalSince1970))
        if left <= 0 {
            pairingCode = nil
            codeTimer?.invalidate()
            uiState = .error("That code expired. Show a new code and try again.")
            return
        }
        uiState = .showingCode(display: linkDisplayCode(code.normalized),
                               secondsLeft: left)
    }

    func cancelPairingCode() {
        pairingCode = nil
        codeTimer?.invalidate()
        if case .showingCode = uiState { uiState = .idle }
    }

    func connect(to peer: LinkDiscoveredPeer, enteredCode: String?) {
        guard session == nil else {
            uiState = .error("Already connected to another device. Finish or cancel that first.")
            return
        }
        start()
        let connection = NWConnection(to: peer.endpoint, using: .tcp)
        beginConnector(connection, peerName: peer.name, enteredCode: enteredCode)
    }

    // Manual-IP fallback for networks where discovery is
    // blocked (guest Wi-Fi client isolation, VPNs).
    func connectManual(host: String, port: UInt16, enteredCode: String?) {
        guard session == nil else {
            uiState = .error("Already connected to another device. Finish or cancel that first.")
            return
        }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            uiState = .error("That port isn't valid.")
            return
        }
        start()
        let connection = NWConnection(
            host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        beginConnector(connection, peerName: host, enteredCode: enteredCode)
    }

    private func beginConnector(_ connection: NWConnection, peerName: String,
                                enteredCode: String?) {
        let session = LinkSession(connection: connection, isListener: false)
        session.enteredCode = enteredCode.map(linkNormalizeCode)
        self.session = session
        uiState = .connecting(peerName: peerName)
        wire(session)
        connection.start(queue: .main)
    }

    func syncNow(peer: LinkPinnedPeer) {
        if let session, session.authenticated,
           session.peerDeviceID == peer.deviceID {
            startRound(session)
            return
        }
        if let found = discovered.first(where: { $0.deviceID == peer.deviceID }) {
            connect(to: found, enteredCode: nil)
        } else {
            uiState = .error("\(peer.name) isn't reachable. Both devices must be on the same Wi-Fi, with ClipKeep open on \(peer.name).")
        }
    }

    func unpair(peer: LinkPinnedPeer) {
        peerStore.unpair(deviceID: peer.deviceID)
        if session?.peerDeviceID == peer.deviceID {
            closeSession(message: nil)
        }
        uiState = .message("Unpaired \(peer.name). Unpairing stops future sync. Clips already on the other device stay there.")
    }

    func confirmPairing() {
        guard let session, session.transcript != nil else { return }
        session.localConfirmed = true
        sendConfirm(session)
        maybeFinishPairing(session)
    }

    func rejectPairing() {
        guard let session else { return }
        sendMessage(session, ["t": "error", "code": "rejected"])
        pairingCode = nil
        codeTimer?.invalidate()
        closeSession(message: "Pairing declined. The code no longer works — show a new one to try again.")
    }

    func disconnect() {
        closeSession(message: nil)
        uiState = .idle
    }

    // MARK: Session wiring

    private func wire(_ session: LinkSession) {
        session.connection.stateUpdateHandler = { [weak self] state in
            guard let self, self.session === session, !session.closed else { return }
            switch state {
            case .ready:
                if !session.isListener {
                    self.sendHello(session, type: "hello")
                }
                self.receiveLoop(session)
            case .failed, .cancelled:
                self.sessionEnded(session)
            case .waiting:
                if !session.isListener {
                    self.closeSession(
                        message: "Couldn't reach that device. Both devices must be on the same Wi-Fi.")
                }
            default:
                break
            }
        }
    }

    private func receiveLoop(_ session: LinkSession) {
        session.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) {
            [weak self] data, _, isComplete, error in
            guard let self, self.session === session, !session.closed else { return }
            if let data, !data.isEmpty {
                for frame in session.frameBuffer.append(data) {
                    self.handleFrame(session, frame: frame)
                    if session.closed { return }
                }
                if session.frameBuffer.violated {
                    self.closeSession(message: "That device sent something ClipKeep couldn't read. The connection was closed.")
                    return
                }
            }
            if isComplete || error != nil {
                self.sessionEnded(session)
                return
            }
            self.receiveLoop(session)
        }
    }

    private func sessionEnded(_ session: LinkSession) {
        guard self.session === session else { return }
        let wasAuthenticated = session.authenticated
        let name = session.peerName
        self.session = nil
        confirmWork?.cancel()
        if case .awaitingConfirm = uiState {
            uiState = .error("The connection to \(name) ended before pairing finished.")
        } else if case .connecting = uiState {
            uiState = .error("Couldn't reach \(name). Both devices must be on the same Wi-Fi, with ClipKeep open on both.")
        } else if case .syncing = uiState {
            uiState = wasAuthenticated
                ? .message("Disconnected from \(name).")
                : .error("The connection to \(name) ended.")
        }
        onStateChange?()
    }

    private func closeSession(message: String?) {
        guard let session else {
            if let message { uiState = .error(message) }
            return
        }
        session.closed = true
        session.connection.cancel()
        self.session = nil
        confirmWork?.cancel()
        if let message { uiState = .error(message) }
        onStateChange?()
    }

    // MARK: Handshake

    private func sendHello(_ session: LinkSession, type: String) {
        let hello = LinkHello(
            t: type, v: 1, deviceId: identity.deviceID, name: deviceName,
            plat: "mac",
            idPub: identity.publicKeyData.base64EncodedString(),
            ephPub: session.ephemeral.publicKey.rawRepresentation.base64EncodedString(),
            nonce: session.nonce.base64EncodedString())
        guard let data = try? JSONEncoder().encode(hello) else { return }
        session.connection.send(
            content: linkLengthPrefixed(data),
            completion: .contentProcessed { _ in })
    }

    private func handleFrame(_ session: LinkSession, frame: Data) {
        if !session.helloReceived {
            handleHello(session, frame: frame)
            return
        }
        guard let key = session.sessionKey, let transcript = session.transcript,
              let plaintext = linkOpenFrame(
                sealed: frame, sessionKey: key, transcript: transcript,
                directionTag: session.receiveDirectionTag,
                counter: session.receiveCounter),
              let object = try? JSONSerialization.jsonObject(with: plaintext),
              let message = object as? [String: Any],
              let type = message["t"] as? String
        else {
            closeSession(message: "That device sent something ClipKeep couldn't verify. The connection was closed.")
            return
        }
        session.receiveCounter += 1
        handleMessage(session, type: type, message: message)
    }

    private func handleHello(_ session: LinkSession, frame: Data) {
        // A plaintext error frame (e.g. version mismatch)
        // can arrive instead of a hello.
        if let object = try? JSONSerialization.jsonObject(with: frame),
           let dict = object as? [String: Any], dict["t"] as? String == "error" {
            closeSession(message: dict["code"] as? String == "version"
                ? "The other device speaks a different linking version. Update ClipKeep on both devices."
                : "The other device refused the connection.")
            return
        }
        guard let hello = try? JSONDecoder().decode(LinkHello.self, from: frame)
        else {
            closeSession(message: "The other device sent an invalid hello.")
            return
        }
        guard hello.v == 1 else {
            sendPlaintext(session, ["t": "error", "code": "version"])
            closeSession(message: "The other device speaks a different linking version. Update ClipKeep on both devices.")
            return
        }
        guard (session.isListener && hello.t == "hello")
                || (!session.isListener && hello.t == "helloAck"),
              hello.deviceId != identity.deviceID,
              let peerIDPub = Data(base64Encoded: hello.idPub),
              let peerEphPub = Data(base64Encoded: hello.ephPub),
              let peerNonce = Data(base64Encoded: hello.nonce),
              peerIDPub.count == 32, peerEphPub.count == 32, peerNonce.count == 16,
              linkDeviceID(forPublicKey: peerIDPub) == hello.deviceId,
              let shared = linkSharedSecret(
                ephemeralPrivate: session.ephemeral, peerEphemeralPub: peerEphPub)
        else {
            closeSession(message: "The other device sent an invalid hello.")
            return
        }
        session.helloReceived = true
        session.peerHello = hello
        let transcript: Data
        if session.isListener {
            transcript = linkTranscript(
                aIdentityPub: identity.publicKeyData, bIdentityPub: peerIDPub,
                aEphemeralPub: session.ephemeral.publicKey.rawRepresentation,
                bEphemeralPub: peerEphPub,
                aNonce: session.nonce, bNonce: peerNonce)
        } else {
            transcript = linkTranscript(
                aIdentityPub: peerIDPub, bIdentityPub: identity.publicKeyData,
                aEphemeralPub: peerEphPub,
                bEphemeralPub: session.ephemeral.publicKey.rawRepresentation,
                aNonce: peerNonce, bNonce: session.nonce)
        }
        session.transcript = transcript
        session.sessionKey = linkSessionKey(sharedSecret: shared, transcript: transcript)
        peerStore.touch(deviceID: hello.deviceId,
                        seen: Date().timeIntervalSince1970)

        if session.isListener {
            sendHello(session, type: "helloAck")
            // Wait for the connector's codeProof (pairing)
            // or auth (pinned reconnect).
        } else if peerStore.peer(deviceID: hello.deviceId) != nil {
            // Pinned reconnect: prove the pinned identity
            // instead of a code; the listener answers with
            // its own auth for mutual verification.
            sendAuth(session)
        } else if let code = session.enteredCode, code.count == 8 {
            let proof = linkCodeProof(code: code, transcript: transcript)
            sendMessage(session, ["t": "codeProof",
                                  "proof": proof.base64EncodedString()])
        } else {
            closeSession(message: "Enter the 8-character code shown on the other device.")
        }
    }

    private func sendPlaintext(_ session: LinkSession, _ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message)
        else { return }
        session.connection.send(
            content: linkLengthPrefixed(data),
            completion: .contentProcessed { _ in })
    }

    private func sendAuth(_ session: LinkSession) {
        guard let transcript = session.transcript,
              let sig = identity.sign(transcript) else { return }
        sendMessage(session, ["t": "auth", "sig": sig.base64EncodedString()])
    }

    private func sendConfirm(_ session: LinkSession) {
        guard let transcript = session.transcript,
              let sig = identity.sign(transcript) else { return }
        sendMessage(session, ["t": "confirm", "sig": sig.base64EncodedString()])
    }

    private func maybeFinishPairing(_ session: LinkSession) {
        guard session.localConfirmed, session.peerConfirmed,
              let hello = session.peerHello,
              let peerIDPub = Data(base64Encoded: hello.idPub) else { return }
        confirmWork?.cancel()
        let now = Date().timeIntervalSince1970
        if peerStore.peer(deviceID: hello.deviceId) == nil {
            peerStore.pin(LinkPinnedPeer(
                deviceID: hello.deviceId, name: hello.name,
                platform: hello.plat,
                publicKeyB64: peerIDPub.base64EncodedString(),
                lastSeen: now, lastSync: nil))
            pairingCode = nil
            codeTimer?.invalidate()
        } else {
            peerStore.touch(deviceID: hello.deviceId, seen: now)
        }
        session.authenticated = true
        uiState = .syncing(peerName: hello.name)
        startRound(session)
    }

    private func startConfirmTimeout(_ session: LinkSession) {
        confirmWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.session === session, !session.authenticated
            else { return }
            self.sendMessage(session, ["t": "error", "code": "timeout"])
            self.pairingCode = nil
            self.codeTimer?.invalidate()
            self.closeSession(message: "Pairing timed out. The code no longer works — show a new one to try again.")
        }
        confirmWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + linkConfirmTimeout,
                                      execute: work)
    }

    // MARK: Messages

    private func sendMessage(_ session: LinkSession, _ message: [String: Any]) {
        guard let key = session.sessionKey, let transcript = session.transcript,
              let plaintext = try? JSONSerialization.data(withJSONObject: message),
              let sealed = linkSealFrame(
                plaintext: plaintext, sessionKey: key, transcript: transcript,
                directionTag: session.sendDirectionTag,
                counter: session.sendCounter)
        else { return }
        session.sendCounter += 1
        session.connection.send(
            content: linkLengthPrefixed(sealed),
            completion: .contentProcessed { _ in })
    }

    private func handleMessage(_ session: LinkSession, type: String,
                               message: [String: Any]) {
        switch type {
        case "codeProof":
            handleCodeProof(session, message: message)
        case "proofOk":
            // The code matched. Show the confirmation
            // words on this side too — both users confirm.
            if !session.isListener, let transcript = session.transcript {
                uiState = .awaitingConfirm(
                    words: linkConfirmWords(transcript: transcript),
                    peerName: session.peerName)
                startConfirmTimeout(session)
            }
        case "auth":
            handleAuth(session, message: message)
        case "confirm":
            handleConfirm(session, message: message)
        case "error":
            handleError(session, message: message)
        case "digest", "want", "records", "blobWant", "blob", "done":
            guard session.authenticated else {
                closeSession(message: "Sync started before pairing finished.")
                return
            }
            handleSyncMessage(session, type: type, message: message)
        default:
            closeSession(message: "The other device sent an unknown message.")
        }
    }

    private func handleError(_ session: LinkSession, message: [String: Any]) {
        switch message["code"] as? String ?? "" {
        case "wrong-code":
            closeSession(message: "That code was not accepted. Check it and try again.")
        case "expired":
            closeSession(message: "That code has expired. Show a fresh code and try again.")
        case "burned":
            closeSession(message: "Too many wrong attempts — that code is burned. Show a fresh code.")
        case "rejected":
            pairingCode = nil
            codeTimer?.invalidate()
            closeSession(message: "Pairing was rejected on the other device.")
        case "timeout":
            pairingCode = nil
            codeTimer?.invalidate()
            closeSession(message: "Pairing timed out — start again with a fresh code.")
        case "not-paired":
            closeSession(message: "That device is not paired with this Mac. Pair it first.")
        default:
            closeSession(message: "The other device ended the session.")
        }
    }

    private func handleCodeProof(_ session: LinkSession, message: [String: Any]) {
        guard session.isListener, !session.authenticated,
              let transcript = session.transcript,
              let proofB64 = message["proof"] as? String,
              let proof = Data(base64Encoded: proofB64) else {
            closeSession(message: "Unexpected code proof.")
            return
        }
        // No live code reads as expired, as on Android.
        guard var code = pairingCode else {
            sendMessage(session, ["t": "error", "code": "expired"])
            closeSession(message: nil)
            return
        }
        let matches = linkCodeProofMatches(
            proof: proof, code: code.normalized, transcript: transcript)
        let outcome = code.attempt(
            proofMatches: matches, now: Date().timeIntervalSince1970)
        pairingCode = code
        switch outcome {
        case .accepted:
            session.codeProofAccepted = true
            sendMessage(session, ["t": "proofOk"])
            uiState = .awaitingConfirm(
                words: linkConfirmWords(transcript: transcript),
                peerName: session.peerName)
            startConfirmTimeout(session)
        case .wrong(let left):
            sendMessage(session, ["t": "error", "code": "wrong-code"])
            closeSession(message: "A device entered the wrong code. \(left) \(left == 1 ? "try" : "tries") left before the code stops working.")
            if pairingCode != nil { updateCodeUI() }
        case .burned, .alreadyUsed:
            pairingCode = nil
            codeTimer?.invalidate()
            sendMessage(session, ["t": "error", "code": "burned"])
            closeSession(message: "Too many wrong attempts — that code is burned. Show a fresh code.")
        case .expired:
            pairingCode = nil
            codeTimer?.invalidate()
            sendMessage(session, ["t": "error", "code": "expired"])
            closeSession(message: "That code has expired. Show a fresh code and try again.")
        }
    }

    // Pinned reconnect: verify against the pinned key,
    // not merely the presented one. The listener answers
    // with its own auth; the connector verifies that
    // against its pin. No code, no words.
    private func handleAuth(_ session: LinkSession, message: [String: Any]) {
        guard !session.authenticated, let transcript = session.transcript,
              let hello = session.peerHello,
              let sigB64 = message["sig"] as? String,
              let sig = Data(base64Encoded: sigB64)
        else {
            closeSession(message: "Unexpected authentication.")
            return
        }
        guard let pinned = peerStore.peer(deviceID: hello.deviceId),
              let pinnedKey = pinned.publicKeyData,
              pinnedKey == Data(base64Encoded: hello.idPub),
              LinkIdentity.verify(signature: sig, message: transcript,
                                  publicKey: pinnedKey)
        else {
            if session.isListener {
                sendMessage(session, ["t": "error", "code": "not-paired"])
            }
            closeSession(message: "That device is not paired with this Mac. Pair it first.")
            return
        }
        session.localConfirmed = true
        session.peerConfirmed = true
        if session.isListener { sendAuth(session) }
        maybeFinishPairing(session)
    }

    private func handleConfirm(_ session: LinkSession, message: [String: Any]) {
        guard !session.authenticated, let transcript = session.transcript,
              let hello = session.peerHello,
              let sigB64 = message["sig"] as? String,
              let sig = Data(base64Encoded: sigB64),
              let peerIDPub = Data(base64Encoded: hello.idPub)
        else {
            closeSession(message: "Unexpected confirmation.")
            return
        }
        // First pairing: the peer's confirm only counts
        // after the code proof on the listener side.
        if session.isListener, !session.codeProofAccepted {
            closeSession(message: "Unexpected confirmation.")
            return
        }
        guard LinkIdentity.verify(signature: sig, message: transcript,
                                  publicKey: peerIDPub) else {
            pairingCode = nil
            codeTimer?.invalidate()
            closeSession(message: "The other device's confirmation did not verify.")
            return
        }
        session.peerConfirmed = true
        maybeFinishPairing(session)
    }

    // MARK: Sync exchange
    //
    // Symmetric rounds, mirroring Android's engine.ts:
    // either side may start one (on connect, on Sync
    // now, on a local change under an open session).
    // Chunked list messages carry `more`; the final
    // chunk has more:false and an empty list is one
    // chunk with more:false.

    private func startRound(_ session: LinkSession) {
        guard session.authenticated, !session.roundActive else { return }
        session.roundActive = true
        session.pendingRound = false
        session.appliedCount = 0
        session.sentCount = 0
        session.digestSent = false
        session.peerDigest = []
        session.peerDigestComplete = false
        session.wantSent = false
        session.peerWantIDs = []
        session.peerWantReceived = false
        session.recordsSent = false
        session.peerRecordsComplete = false
        session.blobWantSent = false
        session.peerBlobWantHashes = []
        session.peerBlobWantReceived = false
        session.blobsSent = false
        session.doneSent = false
        session.doneReceived = false
        uiState = .syncing(peerName: session.peerName)
        let digest = currentRecords().map(linkDigestEntry)
            .sorted { $0.id < $1.id }
        let chunks = linkChunks(digest, size: 400)
        for (index, chunk) in chunks.enumerated() {
            let encoded = (try? JSONEncoder().encode(chunk))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? []
            sendMessage(session, ["t": "digest", "records": encoded,
                                  "more": index < chunks.count - 1])
        }
        session.digestSent = true
        maybeSendWant(session)
        maybeSendDone(session)
    }

    private func maybeSendWant(_ session: LinkSession) {
        guard session.roundActive, !session.wantSent,
              session.peerDigestComplete else { return }
        session.wantSent = true
        let local = currentRecords().map(linkDigestEntry)
        let ids = linkWantIDs(local: local, remote: session.peerDigest)
        let chunks = linkChunks(ids, size: 1000)
        for (index, chunk) in chunks.enumerated() {
            sendMessage(session, ["t": "want", "ids": chunk,
                                  "more": index < chunks.count - 1])
        }
    }

    private func maybeSendBlobWant(_ session: LinkSession) {
        guard session.roundActive, !session.blobWantSent,
              session.peerRecordsComplete else { return }
        session.blobWantSent = true
        let chunks = linkChunks(missingBlobHashes(), size: 1000)
        for (index, chunk) in chunks.enumerated() {
            sendMessage(session, ["t": "blobWant", "hashes": chunk,
                                  "more": index < chunks.count - 1])
        }
        maybeSendDone(session)
    }

    private func maybeSendDone(_ session: LinkSession) {
        guard session.roundActive, !session.doneSent, session.digestSent,
              session.peerWantReceived, session.recordsSent,
              session.peerBlobWantReceived, session.blobsSent
        else { return }
        session.doneSent = true
        sendMessage(session, ["t": "done", "applied": session.appliedCount,
                              "sent": session.sentCount])
        maybeCompleteRound(session)
    }

    private func maybeCompleteRound(_ session: LinkSession) {
        guard session.roundActive, session.doneSent, session.doneReceived,
              let peerID = session.peerDeviceID else { return }
        session.roundActive = false
        peerStore.touch(deviceID: peerID,
                        seen: Date().timeIntervalSince1970,
                        synced: Date().timeIntervalSince1970)
        uiState = .message("Synced with \(session.peerName). Clips go directly between your devices — nothing is stored in ClipKeep's cloud.")
        app?.refreshList()
        if session.pendingRound { startRound(session) }
    }

    private func handleSyncMessage(_ session: LinkSession, type: String,
                                   message: [String: Any]) {
        let more = message["more"] as? Bool ?? false
        switch type {
        case "digest":
            if !session.roundActive { startRound(session) }
            session.peerDigest.append(contentsOf: decodeDigest(message))
            if !more {
                session.peerDigestComplete = true
                maybeSendWant(session)
            }
        case "want":
            session.peerWantIDs.append(
                contentsOf: (message["ids"] as? [String] ?? []))
            if !more {
                session.peerWantReceived = true
                let ids = session.peerWantIDs
                session.peerWantIDs = []
                sendRecords(session, ids: ids)
                session.recordsSent = true
                maybeSendDone(session)
            }
        case "records":
            let items = decodeRecords(message)
            if !items.isEmpty {
                session.appliedCount += applyRecords(items)
                app?.refreshList()
            }
            if !more {
                session.peerRecordsComplete = true
                maybeSendBlobWant(session)
            }
        case "blobWant":
            let hashes = (message["hashes"] as? [String] ?? []).filter {
                $0.count == 64 && $0.allSatisfy { $0.isHexDigit && !$0.isUppercase }
            }
            session.peerBlobWantHashes.append(contentsOf: hashes)
            if !more {
                session.peerBlobWantReceived = true
                let wanted = session.peerBlobWantHashes
                session.peerBlobWantHashes = []
                for hash in wanted { sendBlob(session, hash: hash) }
                session.blobsSent = true
                maybeSendDone(session)
            }
        case "blob":
            receiveBlob(session, message: message)
        case "done":
            session.doneReceived = true
            maybeCompleteRound(session)
        default:
            break
        }
    }

    private func decodeDigest(_ message: [String: Any]) -> [LinkDigestEntry] {
        guard let raw = message["records"],
              let data = try? JSONSerialization.data(withJSONObject: raw),
              let entries = try? JSONDecoder().decode([LinkDigestEntry].self, from: data)
        else { return [] }
        return entries
    }

    private func decodeRecords(_ message: [String: Any]) -> [SyncClipRecord] {
        guard let raw = message["items"] as? [Any] else { return [] }
        return raw.compactMap { entry in
            guard let object = entry as? [String: Any],
                  linkRawRecordIsValid(object),
                  let data = try? JSONSerialization.data(withJSONObject: object),
                  let record = try? JSONDecoder().decode(SyncClipRecord.self, from: data),
                  linkRecordIsValid(record)
            else { return nil }
            return record
        }
    }

    private func sendRecords(_ session: LinkSession, ids: [String]) {
        let byID = Dictionary(currentRecords().map { ($0.id, $0) },
                              uniquingKeysWith: { first, _ in first })
        let wanted = ids.compactMap { byID[$0] }
        let batches = linkRecordBatches(wanted)
        for (index, batch) in batches.enumerated() {
            sendRecordBatch(session, batch, more: index < batches.count - 1)
            session.sentCount += batch.count
        }
    }

    private func sendRecordBatch(_ session: LinkSession,
                                 _ batch: [SyncClipRecord], more: Bool) {
        let items = batch.compactMap(linkRecordJSONObject)
        sendMessage(session, ["t": "records", "items": items, "more": more])
    }

    // Live push: a local change under an open session
    // starts a round (the digest diff carries the
    // change); during a round it queues the next one.
    // Secret clips never travel — they are excluded
    // from the digest, as in cloud sync.
    func noteLocalMutation(_ id: String) {
        guard let session, session.authenticated else { return }
        if session.roundActive {
            session.pendingRound = true
        } else {
            startRound(session)
        }
    }

    // MARK: Records — the whole library, existing format
    //
    // Open clips and tombstones map through the same
    // syncRecord the cloud push uses; Protected clips
    // are rebuilt as schema:1 records carrying their
    // sealed envelope verbatim. Secrets are excluded
    // exactly as cloud seeding excludes them.

    func currentRecords() -> [SyncClipRecord] {
        guard let app else { return [] }
        var byID: [String: SyncClipRecord] = [:]
        for item in app.store.items where !item.isSecret {
            byID[item.id] = record(for: item, deleted: false)
        }
        for stone in app.store.tombstones {
            let source = stone.isSecret ? syncScrubbedForDelete(stone) : stone
            let record = record(for: source, deleted: true)
            if let existing = byID[stone.id],
               existing.updatedAt >= record.updatedAt {
                continue
            }
            byID[stone.id] = record
        }
        for clip in app.protectedStore.clips {
            let record = SyncClipRecord(
                schema: 1, id: clip.id, kind: clip.kind,
                text: nil, linkTitle: nil, image: nil, ocrText: nil,
                file: nil, sourceApp: nil, sourceId: nil,
                createdAt: clip.createdAt, updatedAt: clip.updatedAt,
                pinned: false, board: nil, isSnippet: nil,
                protected: clip.envelope,
                origin: SyncOrigin(deviceId: clip.originDevice,
                                   platform: clip.originPlatform ?? "mac"),
                deleted: false, rev: nil, serverUpdatedAt: nil)
            if let existing = byID[clip.id],
               existing.updatedAt > record.updatedAt {
                continue
            }
            byID[clip.id] = record
        }
        for (id, stone) in app.protectedStore.pendingTombstones {
            byID[id] = syncProtectedTombstoneRecord(
                id: id, stone: stone, deviceID: app.store.deviceID)
        }
        return Array(byID.values)
    }

    private func currentRecord(id: String) -> SyncClipRecord? {
        guard let app else { return nil }
        if let clip = app.protectedStore.clipsByID[id] {
            return currentRecords().first { $0.id == clip.id }
        }
        if let item = app.store.items.first(where: { $0.id == id }) {
            if item.isSecret { return nil }
            return record(for: item, deleted: false)
        }
        if let stone = app.store.tombstones.first(where: { $0.id == id }) {
            let source = stone.isSecret ? syncScrubbedForDelete(stone) : stone
            return record(for: source, deleted: true)
        }
        if let stone = app.protectedStore.pendingTombstones[id] {
            return syncProtectedTombstoneRecord(
                id: id, stone: stone, deviceID: app.store.deviceID)
        }
        return nil
    }

    private func record(for item: ClipItem, deleted: Bool) -> SyncClipRecord {
        guard let app else {
            return syncRecord(from: item, image: nil, fileSize: nil,
                              deviceID: identity.deviceID, deleted: deleted)
        }
        var image: SyncImageRef?
        if item.kind == "image", !deleted {
            image = imageRef(for: item)
        }
        var fileSize: Int?
        if item.kind == "file", let path = item.filePath,
           let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let size = attrs[.size] as? NSNumber {
            fileSize = size.intValue
        }
        return syncRecord(from: item, image: image, fileSize: fileSize,
                          deviceID: app.store.deviceID, deleted: deleted)
    }

    // The image ref for the link: bytes are addressed by
    // their SHA-256 and fetched with blobWant, so the
    // ref's file key is just "<sha>.<ext>".
    private func imageRef(for item: ClipItem) -> SyncImageRef? {
        guard let app else { return nil }
        if let name = item.imageFile {
            let url = app.store.imagesDir.appendingPathComponent(name)
            if let hash = fileHash(url) {
                let ext = (name as NSString).pathExtension.lowercased()
                return SyncImageRef(
                    file: "\(hash).\(ext.isEmpty ? "png" : ext)",
                    sha256: hash, width: nil, height: nil)
            }
        }
        if let sha = item.remoteImageSHA256 {
            return SyncImageRef(file: item.remoteImageKey ?? "\(sha).png",
                                sha256: sha, width: nil, height: nil)
        }
        return nil
    }

    private func fileHash(_ url: URL) -> String? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? -1
        let modified = (attrs?[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? -1
        if let cached = imageHashCache[url.path],
           cached.size == size, cached.modified == modified {
            return cached.hash
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let hash = sha256Hex(data)
        imageHashCache[url.path] = (size, modified, hash)
        return hash
    }

    // Apply incoming records with the same routing the
    // cloud pull uses: Protected envelopes are held
    // sealed, tombstones delete, everything else merges
    // last-writer-wins. Returns how many changed state.
    @discardableResult
    func applyRecords(_ records: [SyncClipRecord]) -> Int {
        guard let app else { return 0 }
        var localDigest = Dictionary(
            currentRecords().map { ($0.id, linkDigestEntry(for: $0)) },
            uniquingKeysWith: { first, _ in first })
        var changed = 0
        app.protectedStore.purgeExpiredSensitive()
        for record in records where record.schema == 1 {
            guard linkShouldApply(incoming: record, local: localDigest[record.id])
            else { continue }
            localDigest[record.id] = linkDigestEntry(for: record)
            switch protectedRoute(record: record,
                                  heldIDs: app.protectedStore.heldIDs) {
            case .protectedTombstone:
                app.protectedStore.remove(id: record.id)
                app.protectedStore.clearPendingTombstone(id: record.id)
                changed += 1
            case .store:
                if app.protectedStore.upsert(record: record) { changed += 1 }
                if app.store.items.contains(where: { $0.id == record.id }) {
                    app.store.items.removeAll { $0.id == record.id }
                    changed += 1
                }
            case .removeAndNormal, .normal, .ordinaryTombstone:
                if record.protected == nil {
                    app.protectedStore.remove(id: record.id)
                }
                if record.deleted {
                    let hadItem = app.store.items.contains { $0.id == record.id }
                    let hadStone = app.store.tombstones.contains { $0.id == record.id }
                    app.store.applyRemoteDeletion(clipItem(from: record))
                    if hadItem || !hadStone { changed += 1 }
                } else {
                    var item = clipItem(from: record)
                    // Keep a local image file when the bytes
                    // are already here under the same hash.
                    if let local = app.store.items.first(where: { $0.id == record.id }),
                       let localName = local.imageFile,
                       local.remoteImageSHA256 == record.image?.sha256 {
                        item.imageFile = localName
                        item.contentHash = local.contentHash
                    } else if let sha = record.image?.sha256,
                              let name = localImageName(forHash: sha) {
                        item.imageFile = name
                    }
                    app.store.tombstones.removeAll { $0.id == record.id }
                    if let idx = app.store.items.firstIndex(where: { $0.id == record.id }) {
                        app.store.items[idx] = item
                    } else {
                        app.store.items.append(item)
                    }
                    changed += 1
                }
            }
        }
        if changed > 0 {
            app.store.items.sort { a, b in
                if a.pinned != b.pinned { return a.pinned && !b.pinned }
                return a.createdAt > b.createdAt
            }
            app.store.save()
        }
        return changed
    }

    // MARK: Blobs (image bytes + Protected ciphertext)

    var blobDirectory: URL? {
        app?.store.baseDir.appendingPathComponent("link-blobs", isDirectory: true)
    }

    func localBlob(hash: String) -> Data? {
        guard let dir = blobDirectory else { return nil }
        return try? Data(contentsOf: dir.appendingPathComponent(hash))
    }

    private func localImageName(forHash hash: String) -> String? {
        guard let app else { return nil }
        let names = (try? FileManager.default.contentsOfDirectory(
            atPath: app.store.imagesDir.path)) ?? []
        return names.first { $0.hasPrefix(hash + ".") }
    }

    // Hashes we hold records for but not bytes: image
    // clips without a local file, Protected clips whose
    // ciphertext blob is not on this Mac.
    func missingBlobHashes() -> [String] {
        guard let app else { return [] }
        var missing: Set<String> = []
        for item in app.store.items where item.kind == "image" {
            guard let sha = item.remoteImageSHA256 else { continue }
            if let name = item.imageFile,
               FileManager.default.fileExists(
                atPath: app.store.imagesDir.appendingPathComponent(name).path) {
                continue
            }
            if localImageName(forHash: sha) == nil, localBlob(hash: sha) == nil {
                missing.insert(sha)
            }
        }
        for clip in app.protectedStore.clips {
            if let blob = clip.envelope.blob, localBlob(hash: blob.sha256) == nil {
                missing.insert(blob.sha256)
            }
        }
        return Array(missing)
    }

    // Serve one blob by hash: Protected ciphertext from
    // the link-blob store, image bytes from the images
    // folder. A blob we do not have is simply not sent;
    // the peer asks again next round.
    private func sendBlob(_ session: LinkSession, hash: String) {
        guard let data = localBlob(hash: hash) ?? imageData(forHash: hash)
        else { return }
        var offset = 0
        while true {
            let end = min(offset + linkBlobChunkBytes, data.count)
            let chunk = data.subdata(in: offset ..< end)
            let isFinal = end >= data.count
            sendMessage(session, ["t": "blob", "hash": hash, "offset": offset,
                                  "dataB64": chunk.base64EncodedString(),
                                  "final": isFinal])
            if isFinal { break }
            offset = end
        }
    }

    private func imageData(forHash hash: String) -> Data? {
        guard let app else { return nil }
        if let name = localImageName(forHash: hash) {
            return try? Data(contentsOf:
                app.store.imagesDir.appendingPathComponent(name))
        }
        // An image clip whose file is not named by hash:
        // find it through the record's ref.
        for item in app.store.items where item.kind == "image" {
            if imageRef(for: item)?.sha256 == hash, let name = item.imageFile {
                return try? Data(contentsOf:
                    app.store.imagesDir.appendingPathComponent(name))
            }
        }
        return nil
    }

    private func receiveBlob(_ session: LinkSession, message: [String: Any]) {
        guard let hash = message["hash"] as? String,
              let offset = message["offset"] as? Int,
              let b64 = message["dataB64"] as? String,
              let chunk = Data(base64Encoded: b64),
              let isFinal = message["final"] as? Bool
        else { return }
        var assembled = session.partialBlobs[hash] ?? Data()
        guard offset == assembled.count else {
            session.partialBlobs.removeValue(forKey: hash)
            return
        }
        assembled.append(chunk)
        if !isFinal {
            session.partialBlobs[hash] = assembled
            return
        }
        session.partialBlobs.removeValue(forKey: hash)
        // Digest-verified on receipt, always: a blob that
        // does not hash to its address is dropped.
        guard sha256Hex(assembled) == hash.lowercased() else { return }
        storeBlob(assembled, hash: hash)
    }

    private func storeBlob(_ data: Data, hash: String) {
        guard let app, let dir = blobDirectory else { return }
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        try? data.write(to: dir.appendingPathComponent(hash), options: .atomic)
        // An image clip waiting on these bytes gets its
        // file now, named by hash like the cloud fetch.
        var touched = false
        for idx in app.store.items.indices
        where app.store.items[idx].kind == "image"
            && app.store.items[idx].remoteImageSHA256 == hash
            && app.store.items[idx].imageFile == nil {
            let ext = app.store.items[idx].remoteImageKey
                .map { ($0 as NSString).pathExtension.lowercased() } ?? ""
            let name = "\(hash).\(ext.isEmpty ? "png" : ext)"
            let url = app.store.imagesDir.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) {
                try? data.write(to: url)
            }
            app.store.items[idx].imageFile = name
            app.store.items[idx].contentHash = fnvHash(data)
            touched = true
        }
        if touched {
            app.store.save()
            app.refreshList()
        }
    }
}

// QR image for the pairing shortcut: encodes
// clipkeep://link?code=XXXX-XXXX&id=<deviceId>.
func linkQRCodeImage(payload: String, size: CGFloat = 160) -> NSImage? {
    guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    filter.setValue(Data(payload.utf8), forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let output = filter.outputImage else { return nil }
    let scale = size / output.extent.width
    let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let rep = NSCIImageRep(ciImage: scaled)
    let image = NSImage(size: rep.size)
    image.addRepresentation(rep)
    return image
}

func linkQRPayload(code normalized: String, deviceID: String) -> String {
    "clipkeep://link?code=\(linkDisplayCode(normalized))&id=\(deviceID)"
}

// MARK: - App

// Borderless panel window (v2.10.0): a .borderless NSWindow
// refuses key status by default, which would leave the search
// field unable to take keyboard focus. Overriding canBecomeKey /
// canBecomeMain restores normal key behaviour for the panel.
final class BorderlessWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class AppController: NSObject, NSApplicationDelegate, NSSearchFieldDelegate, NSWindowDelegate, URLSessionDownloadDelegate, NSMenuDelegate {
    static let shared = AppController()

    let store = ClipStore()
    var statusItem: NSStatusItem!
    var timeRefreshTimer: Timer?
    var panel: BorderlessWindow!
    var searchField: NSSearchField!
    var pillTabs: PillTabsView!
    var boardPopup: NSPopUpButton!
    var appPopup: NSPopUpButton!
    // The filter popups' contents as last built (perf audit
    // F3): refreshList rebuilds a popup only when its names
    // list differs from these, instead of on every refresh.
    var lastBoardPopupNames: [String]?
    var lastAppPopupNames: [String]?
    var recencyPopup: NSPopUpButton!
    var sortPopup: NSPopUpButton!
    var sortShell: ToolbarShell!
    var tintView: NSView!
    var overflowButton: HoverButton!
    var toolbarShells: [ToolbarShell] = []
    var currentTheme: PanelTheme = panelThemes[0]
    var stackBar: NSStackView!
    var stackLabel: NSTextField!
    var listStack: NSStackView!
    var scrollView: NSScrollView!
    var scrollFade: PassthroughView!
    // Designed empty state (v2.16.0): a centred stack — logo,
    // headline, subtext, hint rows — replacing the single grey
    // emptyLabel line. refreshList fills it in per mode and
    // restyles the hint chips for the current theme.
    var emptyStateView: NSView!
    var emptyHeadline: NSTextField!
    var emptySubtext: NSTextField!
    var emptyHints: NSStackView!
    var emptyChips: [(view: NSView, label: NSTextField)] = []
    var exclusionsWindow: NSWindow?
    var exclusionsStack: NSStackView?
    var settingsWindow: NSWindow?
    var settingsPauseSwitch: NSSwitch?
    var settingsLimitPopup: NSPopUpButton?
    var settingsRetentionPopup: NSPopUpButton?
    var settingsStorageLabel: NSTextField?
    var settingsPurgeButton: NSButton?
    var settingsThemeTiles: [NSButton] = []
    var settingsIconButtons: [NSButton] = []
    var settingsIconNameLabel: NSTextField?
    var settingsRTCheckbox: NSButton?
    var settingsClickSwitch: NSSwitch?
    var settingsSecretDetectionSwitch: NSSwitch?
    var settingsSecretAutoExpireSwitch: NSSwitch?
    var settingsNameField: NSTextField?

    // Card click behaviour: by default a single click
    // selects and a double-click pastes — copy plus a ⌘V
    // into the app underneath (v2.16.3, Femi's request:
    // double-click should land the clip, not leave him to
    // paste it separately). This Settings toggle makes a
    // single click paste instead, for anyone who wants the
    // panel gone in one click. Default off.
    var pasteOnSingleClick: Bool {
        UserDefaults.standard.bool(forKey: "ClipKeepPasteOnSingleClick")
    }
    var settingsUpdateStatus: NSTextField?
    var settingsExclusionsStack: NSStackView?

    // Account + sync (v2.18.0): one AuthManager serves the
    // panel's Sync view and the Settings Account tab alike.
    // The sync toggle persists as ClipKeepSyncEnabled
    // (default off). The SyncEngine beside it runs the
    // actual push/pull; it stays inert until the user is
    // signed in with the toggle on.
    let auth = AuthManager()
    let syncEngine = SyncEngine()
    // Protected rooms: the held protected clips live in
    // their own store (never in `store`), and the vault
    // key lives only here, in memory, while the Protected
    // window is open — closing it relocks the vault.
    let protectedStore = ProtectedStore()
    let linkManager = DeviceLinkManager()
    var settingsLinkStack: NSStackView?
    var settingsLinkCodeField: NSTextField?
    var settingsLinkManualField: NSTextField?
    var settingsLinkSelectedPeerID: String?
    var protectedWindow: NSWindow?
    var protectedPassField: NSSecureTextField?
    var protectedStatusLabel: NSTextField?
    var protectedListStack: NSStackView?
    var protectedUnlockButton: NSButton?
    var protectedLockButton: NSButton?
    var protectedKey: Data?
    var protectedClipboardClearWork: DispatchWorkItem?
    // Decrypted-media state, alive only while unlocked:
    // rendered image/video views, their players, the
    // temp files video/document plaintext was written
    // to, per-clip error/loading states, and the idle
    // relock timer. protectedCleanupMedia() empties all
    // of it — and deletes the temp directory — on every
    // relock path. The generation counter invalidates
    // blob fetches still in flight when a relock lands,
    // so a late download can never decrypt into a locked
    // (or freshly re-unlocked) session.
    var protectedMediaViews: [String: NSView] = [:]
    var protectedPlayers: [String: AVPlayer] = [:]
    var protectedTempFiles: [String: URL] = [:]
    var protectedTempDir: URL?
    var protectedMediaErrors: [String: String] = [:]
    var protectedMediaLoading: Set<String> = []
    var protectedIdleTimer: Timer?
    var protectedSessionGeneration = 0
    var syncEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "ClipKeepSyncEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "ClipKeepSyncEnabled") }
    }
    var avatarButton: HoverButton!
    var avatarDisc: PassthroughView!
    var avatarGlyph: PassthroughImageView!
    var avatarInitial: PassthroughLabel!
    var avatarDot: PassthroughView!
    var syncView: NSView!
    var syncSignedInView: NSView!
    var syncSignedOutView: NSView!
    var syncCardViews: [NSView] = []
    var syncOpen = false
    var heroRingView: NSView!
    var heroGlyphView: NSImageView!
    var heroStatusLabel: NSTextField!
    var heroDetailLabel: NSTextField!
    var heroToggle: NSSwitch!
    var heroSyncNowButton: NSButton!
    var syncIdentityLabel: NSTextField!
    var syncEmailLabel: NSTextField!
    var syncEmailField: NSTextField!
    var syncEmailButton: NSButton!
    var syncEmailErrorLabel: NSTextField!
    var syncOTPBlock: NSStackView!
    var syncOTPLabel: NSTextField!
    var syncOTPField: NSTextField!
    var syncOTPConfirmButton: NSButton!
    var syncOTPResendButton: NSButton!
    var syncOTPErrorLabel: NSTextField!
    var syncWaitingRow: NSStackView!
    var syncDeviceDot: NSView!
    var syncEscChip: NSView!
    var syncEscLabel: NSTextField!
    var settingsAccountSignedOutView: NSStackView?
    var settingsAccountSignedInView: NSStackView?
    var settingsAccountAvatarLabel: NSTextField?
    var settingsAccountNameLabel: NSTextField?
    var settingsAccountEmailLabel: NSTextField?
    var settingsSyncCheckbox: NSButton?
    var settingsSyncStatusLabel: NSTextField?
    var settingsEmailField: NSTextField?
    var settingsEmailButton: NSButton?
    var settingsEmailErrorLabel: NSTextField?
    var settingsOTPBlock: NSStackView?
    var settingsOTPLabel: NSTextField?
    var settingsOTPField: NSTextField?
    var settingsOTPConfirmButton: NSButton?
    var settingsOTPResendButton: NSButton?
    var settingsOTPErrorLabel: NSTextField?
    // The auth state the last onStateChange refresh saw —
    // the land-on-Sync rule (v2.19.3) fires only on a real
    // transition INTO signed-in, never on a refresh.
    var previousAuthState: AuthManager.State = .signedOut

    // Panel-open bookkeeping (v2.18.1): the first open after
    // a launch still needs togglePanel's second rebuild (the
    // v2.15.6 first-frame fix); later opens skip it. The
    // search debounce is the pending per-keystroke rebuild,
    // if any (delay findings F1/F2).
    var hasShownPanelOnce = false
    var searchDebounce: DispatchWorkItem?

    var timer: Timer?
    var lastChangeCount = 0
    var selfWriteChangeCount = -1
    // Pause is persisted (v2.15.5): it used to live in memory
    // only, so quitting — or the updater's swap-and-relaunch —
    // silently resumed capture. The menu-bar icon already shows
    // the state at a glance (dim + ⏸ via refreshStatusItem,
    // which runs at launch), so a remembered pause stays visible.
    var capturePaused: Bool {
        get { UserDefaults.standard.bool(forKey: "ClipKeepCapturePaused") }
        set { UserDefaults.standard.set(newValue, forKey: "ClipKeepCapturePaused") }
    }
    var hotKeyRef: EventHotKeyRef?
    var stackHotKeyRef: EventHotKeyRef?
    var stackIDs: [String] = []   // Paste Stack queue, first = next out
    // Secret reveal state (v2.20.0 round 2): the ids of
    // secret clips the user has revealed in THIS panel
    // session. In memory only — never persisted, never
    // written anywhere — and cleared when the panel
    // closes (togglePanel's close branch and the
    // click-away resign-key path) and again, defensively,
    // at every open before the feed rebuilds, so a
    // revealed secret can never survive into a new panel
    // session. Pasting or copying a secret works masked
    // or revealed; the reveal changes only what renders.
    var revealedSecretIDs: Set<String> = []
    // Perf audit F1: set when the feed's data changed while
    // the panel was hidden and the rebuild was deferred; the
    // next open consumes it. Starts dirty — nothing is built.
    var feedDirty = true
    // Perf audit F7 round 1: the render state of the cards
    // currently in the feed — id + cardRenderKey per card,
    // in display order — so refreshList can diff against
    // it and reuse the views whose key is unchanged
    // instead of rebuilding every card every time.
    var renderedCardStates: [FeedCardState] = []
    /// The current uniform-height pins (v2.21.0, visual
    /// audit V1): one per arranged card, replaced on every
    /// placeCards pass — see applyUniformCardHeights.
    var uniformCardHeightConstraints: [NSLayoutConstraint] = []
    // Set by applyTheme before its refreshList: a theme
    // change repaints every card, so the next placement
    // ignores the diff and builds the whole feed fresh.
    // Consumed by placeCards, after the F1 gate — a theme
    // change made while the panel is hidden still forces
    // the full rebuild when the feed next renders.
    var feedForceFullRebuild = false
    // Perf audit F2: image copies are hashed (and TIFF-only
    // copies transcoded) here instead of on the poll's run
    // loop. Serial, so image captures complete in the order
    // they were copied.
    let imagePipeline = DispatchQueue(label: "io.starterdev.clipkeep.image-pipeline", qos: .userInitiated)
    var keyMonitor: Any?

    // Pill-tab order matches typeFilters. "link" is not a
    // stored kind — link clips are text clips whose text is a URL;
    // the Text tab excludes them so the two stay separate.
    let typeFilters = ["all", "text", "link", "image", "file", "color"]

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        probeStage("didFinishLaunching-entered")
        NSApp.setActivationPolicy(.accessory)
        // The application menu bar (Dec 11, 2026, Femi's
        // ask): built once at launch so it is ready the
        // moment ClipKeep becomes a regular app while its
        // UI is open — see refreshActivationPolicy.
        installMainMenu()

        // Purge the retired panel-frame keys (v2.16.0): frame
        // persistence ended in v2.9.1, but existing installs
        // still carry V3–V6 saved frames in their preferences.
        // Nothing reads them — delete on sight.
        for key in ["ClipKeepPanelFrameV3", "ClipKeepPanelFrameV4",
                    "ClipKeepPanelFrameV5", "ClipKeepPanelFrameV6"] {
            UserDefaults.standard.removeObject(forKey: key)
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.action = #selector(statusItemClicked)
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        refreshStatusItem()

        buildPanel()
        // Account wiring (v2.18.0): one AuthManager, two
        // surfaces (panel Sync view + Settings Account tab).
        previousAuthState = auth.state
        auth.onStateChange = { [weak self] in
            guard let self else { return }
            let wasSignedIn: Bool
            if case .signedIn = previousAuthState { wasSignedIn = true } else { wasSignedIn = false }
            let isSignedIn: Bool
            if case .signedIn = auth.state { isSignedIn = true } else { isSignedIn = false }
            previousAuthState = auth.state
            refreshSyncView()
            refreshSettingsAccount()
            // Land on Sync (v2.19.3): a fresh interactive
            // sign-in while the panel is up opens the Sync
            // view, so the person sees the account they
            // just signed into instead of being dropped
            // back on the clips. A launch-restored session
            // never transitions (the state was already
            // signed-in when this was wired) and a token
            // refresh stays signed-in throughout, so
            // neither yanks the view.
            if !wasSignedIn, isSignedIn, panel != nil, panel.isVisible {
                setSyncView(open: true)
            }
            // A completed sign-in kicks the engine (it
            // no-ops unless sync is on).
            if !wasSignedIn, isSignedIn { syncEngine.syncNow() }
        }
        auth.onNotConfigured = { [weak self] in self?.showAccountsNotLiveAlert() }
        auth.onDeleteFailed = { [weak self] message in self?.showDeleteFailedAlert(message) }
        syncEngine.app = self
        syncEngine.onStateChange = { [weak self] in
            self?.refreshSyncView()
            self?.refreshSettingsAccount()
        }
        linkManager.app = self
        linkManager.onStateChange = { [weak self] in
            self?.refreshLinkedDevices()
        }
        // A linked device should be able to find this Mac
        // without Settings open; with nothing pinned, the
        // listener stays off until the Linked Devices tab
        // is opened (the advertisement carries this Mac's
        // name to the Wi-Fi).
        linkManager.startIfPinned()
        refreshSyncView()
        auth.refreshIfNeeded()
        checkForUpdate()
        // Corrupt-history notice (v2.21.1, audit §1.2): if
        // the store quarantined an unreadable history file
        // at load, say so once — a fresh start must never
        // be silent. Deferred a beat so the panel and menu
        // exist before the modal.
        if let warning = store.historyLoadWarning {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let alert = NSAlert()
                alert.messageText = "Clip history couldn't be read"
                alert.informativeText = warning
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }
        registerHotKeys()
        installKeyMonitor()

        // Track the app in front before ClipKeep activates
        // (v2.16.5): pasteBack hands focus back to it
        // explicitly before sending ⌘V, instead of trusting
        // that closing the panel reactivates it in time.
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastExternalApp = front
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
            self?.lastExternalApp = app
        }

        lastChangeCount = NSPasteboard.general.changeCount
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.pollClipboard()
            self?.checkClipboardForOTPCode()
            // Activation-policy safety net: explicit calls
            // at open/close make the menu bar appear and
            // vanish immediately; this half-second sweep
            // guarantees no missed orderOut path can leave
            // ClipKeep stuck regular (Dock icon + menus
            // with no UI) or stuck accessory (UI open, no
            // menus). The check itself is a few isVisible
            // reads — free at this cadence.
            self?.refreshActivationPolicy()
        }
        // Let the system coalesce the poll wakeup with other
        // work — half the interval, the most Timer asks for.
        timer?.tolerance = 0.25
        // Fresh timestamps (v2.11.0): the cards' relative times
        // ("39 minutes ago") otherwise only change when the list
        // rebuilds for another reason. Once a minute, if the
        // panel is open and key, update the labels in place
        // (perf audit F4 — this used to be a full refreshList
        // rebuild with scroll save/restore: a guaranteed hitch
        // per minute of panel-open time). The timer runs in the
        // default run-loop mode, so it cannot fire while a menu
        // is tracking or a modal is up, and the label walk
        // itself no-ops while the panel is hidden.
        timeRefreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self, self.panel != nil, self.panel.isVisible, self.panel.isKeyWindow else { return }
            self.refreshTimeLabels()
        }
        timeRefreshTimer?.tolerance = 0.25

        // Open the panel on launch (v2.14.0, Femi's Nov 18
        // Loom): clicking ClipKeep in the Apps grid launched it
        // into the menu bar only — from the desktop it looked
        // like nothing had happened. Launching the app now
        // shows the panel (and, on a fresh launch, the intro),
        // which is what clicking an app icon promises.
        probeStage("before-launch-open")
        openPanel()

        // Feed probe: a hidden self-test for clean-room
        // CI runs — see runFeedProbe. Inert unless the
        // launch arguments carry the flag.
        probeStage("after-launch-open")
        if feedProbeEnabled {
            runFeedProbe()
        }
    }

    // MARK: Feed probe (clean-room self-test)
    //
    // Launched with --feed-probe (the GitHub Actions
    // workflow_dispatch run does this on a fresh macOS
    // runner), the app seeds four known clips through the
    // same store.insert every capture funnels through,
    // closes and reopens the panel the way a user does,
    // then writes a state report and renders of the feed
    // to ~/clipkeep-probe/ and exits. It exists because
    // the Dec 2, 2026 blank feed could not be reproduced
    // or ruled out from source alone: this produces the
    // arranged-card evidence from a machine that has
    // never run ClipKeep, with no human in the loop.
    // Normal launches never take this path.
    var feedProbeDumped = false
    var filmFrames: [Data] = []
    var filmError: String?
    var filmBytes = 0

    func runFeedProbe() {
        probeStage("probe-entered")
        let now = Date().timeIntervalSince1970
        func seed(_ id: String, _ kind: String, _ text: String, _ age: TimeInterval) -> ClipItem {
            ClipItem(id: id, kind: kind, text: text, imageFile: nil,
                     createdAt: now - age, pinned: false, filePath: nil,
                     sourceApp: "Probe", sourceBundleID: "io.starterdev.clipkeep.probe",
                     ocrText: nil, board: nil, contentHash: nil)
        }
        store.insert(seed("probe-1", "text", "Probe clip one — plain text from the clean room.", 30))
        store.insert(seed("probe-2", "text", "https://example.com/probe", 20))
        store.insert(seed("probe-3", "text", "Second probe clip — a longer piece of text, so the card body has something to wrap across a couple of lines in the feed.", 10))
        store.insert(seed("probe-4", "color", "#E4572E", 0))
        // An image clip too — the blank feed on Femi's
        // Mac was image clips, so the probe covers the
        // image card path (thumbnail bind included).
        if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 48, pixelsHigh: 48,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                      isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 0, bitsPerPixel: 0) {
            NSColor.orange.setFill()
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSRect(x: 0, y: 0, width: 48, height: 48).fill()
            NSGraphicsContext.restoreGraphicsState()
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: store.imagesDir.appendingPathComponent("probe-image.png"))
            }
        }
        store.insert(ClipItem(id: "probe-5", kind: "image", text: nil, imageFile: "probe-image.png",
                              createdAt: now - 5, pinned: false, filePath: nil,
                              sourceApp: "Probe", sourceBundleID: "io.starterdev.clipkeep.probe",
                              ocrText: nil, board: nil, contentHash: "probe-image-hash"))
        probeStage("seeded")
        // The launch already opened the panel on an empty
        // store; close and reopen so the seeded feed goes
        // through the exact user open path.
        if panel.isVisible { togglePanel() }
        openPanel()
        probeStage("reopened")
        // The settings-open probe runs next (see
        // runSettingsProbe) and hands off to the film
        // sequence, which calls the dump when it
        // finishes; the timer is the backstop in case
        // either path stalls in the CI session.
        // writeFeedProbeReport runs at most once either way.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.runSettingsProbe()
        }
        let timer = Timer(timeInterval: 30.0, repeats: false) { [weak self] _ in
            self?.writeFeedProbeReport()
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    // Settings-open probe (Dec 9, 2026): exercises the
    // REAL showSettings() path in the clean room and
    // records whether the window actually became
    // visible, with a render of the window beside the
    // panel stills. Born from Femi's v2.25.0 report that
    // clicking Settings on his Mac showed no window at
    // all: if the window appears here, the open path is
    // sound in a clean environment and the fault lives
    // in his Mac's state; if it doesn't, the bug
    // reproduces in CI. Kept permanently, like the rest
    // of the probe — this is exactly the "works on my
    // machine" class of evidence the probe exists to
    // settle.
    var settingsProbeResult: String?

    func runSettingsProbe() {
        probeStage("settings-probe-open")
        showSettings()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self = self else { return }
            if let w = self.settingsWindow {
                let f = w.frame
                let menuTitles = NSApp.mainMenu?.items.map { $0.title }.joined(separator: "/") ?? "none"
                self.settingsProbeResult = "visible=\(w.isVisible) frame=(\(Int(f.origin.x)),\(Int(f.origin.y))) \(Int(f.size.width))x\(Int(f.size.height)) occlusion=\(w.occlusionState.rawValue) menu=\(menuTitles) policy=\(NSApp.activationPolicy().rawValue)"
            } else {
                self.settingsProbeResult = "settingsWindow is nil after showSettings()"
            }
            probeStage("settings-probe-checked")
            let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("clipkeep-probe")
            if let view = self.settingsWindow?.contentView, view.bounds.width > 0, view.bounds.height > 0,
               let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                if let data = rep.representation(using: .png, properties: [:]) {
                    try? data.write(to: dir.appendingPathComponent("settings-probe.png"))
                }
            }
            self.settingsWindow?.orderOut(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.runFilmSequence()
            }
        }
    }

    func writeFeedProbeReport() {
        guard !feedProbeDumped else { return }
        feedProbeDumped = true
        probeStage("dump")
        var lines: [String] = []
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        lines.append("ClipKeep feed probe — version \(version)")
        lines.append("store items: \(store.items.count)")
        let visible = visibleItems()
        lines.append("visible items: \(visible.count) (\(visible.map { $0.id }.joined(separator: ", ")))")
        lines.append("rendered card states: \(renderedCardStates.count)")
        if listStack != nil {
            let arranged = listStack.arrangedSubviews
            lines.append("arranged subviews: \(arranged.count)")
            for (i, view) in arranged.enumerated() {
                let f = view.frame
                lines.append("  [\(i)] id=\(view.identifier?.rawValue ?? "nil") frame=(\(Int(f.origin.x)),\(Int(f.origin.y)),\(Int(f.size.width))x\(Int(f.size.height))) alpha=\(String(format: "%.2f", view.alphaValue)) hidden=\(view.isHidden)")
            }
            lines.append("placement verified: \(feedPlacementVerified(arrangedIDs: arranged.map { $0.identifier?.rawValue ?? "" }, desiredIDs: visible.map { $0.id }))")
            lines.append("stack bounds: \(Int(listStack.bounds.width))x\(Int(listStack.bounds.height))")
        } else {
            lines.append("listStack is nil")
        }
        lines.append("panel visible: \(panel?.isVisible ?? false)")
        if let pf = panel?.frame {
            lines.append("panel frame: (\(Int(pf.origin.x)),\(Int(pf.origin.y))) \(Int(pf.size.width))x\(Int(pf.size.height))")
        }
        if let settingsProbeResult {
            lines.append("settings window: \(settingsProbeResult)")
        } else {
            lines.append("settings window: probe step did not run")
        }
        if let filmError {
            lines.append("film: failed — \(filmError)")
        } else if filmBytes > 0 {
            lines.append("film: panel.mp4, \(filmFrames.count) frames at 12 fps, \(filmBytes) bytes")
        } else {
            lines.append("film: not recorded")
        }
        let report = lines.joined(separator: "\n")
        print(report)
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("clipkeep-probe")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? report.write(to: dir.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
        func png(of view: NSView?) -> Data? {
            guard let view, view.bounds.width > 0, view.bounds.height > 0,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
            view.cacheDisplay(in: view.bounds, to: rep)
            return rep.representation(using: .png, properties: [:])
        }
        if listStack != nil, let data = png(of: listStack) {
            try? data.write(to: dir.appendingPathComponent("feed.png"))
        }
        if let data = png(of: panel?.contentView) {
            try? data.write(to: dir.appendingPathComponent("panel.png"))
        }
        probeStage("dump-written")
        exit(0)
    }

    // MARK: Feed probe film (Dec 4, 2026)
    //
    // The probe's stills come from rendering the panel's own
    // views (cacheDisplay) — no screen capture, no TCC — so a
    // recording is the same trick on a timer: play a short
    // scripted sequence (hold, scroll the feed out and back,
    // switch the filter pill to Text and back to All), grab a
    // frame at each beat, and encode the frames to panel.mp4
    // with AVAssetWriter. Motion is where a class of visual
    // bugs lives (the v2.15.1 indicator sweep, the v2.15.5
    // card-height swaps) that stills cannot catch. Any
    // failure lands in the report; the dump still runs.

    func runFilmSequence() {
        guard !feedProbeDumped else { return }
        guard panel?.contentView != nil, scrollView != nil else { writeFeedProbeReport(); return }
        probeStage("film-start")
        let maxX: CGFloat = {
            guard let doc = scrollView?.documentView else { return 0 }
            return max(0, doc.frame.width - (scrollView?.contentView.bounds.width ?? 0))
        }()
        var beats: [(delay: Double, action: () -> Void)] = []
        for _ in 0..<6 { beats.append((0.09, {})) }
        if maxX > 0 {
            for i in 1...16 {
                let x = maxX * CGFloat(i) / 16
                beats.append((0.07, { [weak self] in self?.scrollFeed(toX: x) }))
            }
            for _ in 0..<4 { beats.append((0.09, {})) }
            for i in stride(from: 15, through: 0, by: -1) {
                let x = maxX * CGFloat(i) / 16
                beats.append((0.07, { [weak self] in self?.scrollFeed(toX: x) }))
            }
        }
        beats.append((0.09, { [weak self] in
            self?.pillTabs.select(type: "text", animate: true)
            self?.filterChanged()
        }))
        for _ in 0..<10 { beats.append((0.09, {})) }
        beats.append((0.09, { [weak self] in
            self?.pillTabs.select(type: "all", animate: true)
            self?.filterChanged()
        }))
        for _ in 0..<12 { beats.append((0.09, {})) }

        func step(_ index: Int) {
            guard !feedProbeDumped else { return }
            if index >= beats.count { finishFilm(); return }
            beats[index].action()
            captureFilmFrame()
            DispatchQueue.main.asyncAfter(deadline: .now() + beats[index].delay) {
                step(index + 1)
            }
        }
        step(0)
    }

    private func scrollFeed(toX x: CGFloat) {
        guard let clip = scrollView?.contentView else { return }
        clip.scroll(to: NSPoint(x: x, y: clip.bounds.origin.y))
        scrollView?.reflectScrolledClipView(clip)
    }

    private func captureFilmFrame() {
        guard let view = panel?.contentView, view.bounds.width > 0,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        // Frames are stored as PNG data rather than the
        // rep's CGImage, so the encoder and the contact
        // sheet both decode the same standard image type
        // (orientation is settled in the encoder's draw —
        // see encodeFilm).
        if let data = rep.representation(using: .png, properties: [:]) {
            filmFrames.append(data)
        }
    }

    private func filmImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private func finishFilm() {
        probeStage("film-encode")
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("clipkeep-probe")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        writeFilmSheet(frames: filmFrames, to: dir.appendingPathComponent("film-sheet.png"))
        if filmFrames.isEmpty {
            filmError = "no frames captured"
        } else if let error = encodeFilm(frames: filmFrames, to: dir.appendingPathComponent("panel.mp4")) {
            filmError = error
        } else {
            let attrs = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("panel.mp4").path)
            filmBytes = (attrs?[.size] as? Int) ?? 0
        }
        probeStage("film-done")
        writeFeedProbeReport()
    }

    // Encode frames as an H.264 MP4 at a fixed 12 fps.
    // Returns nil on success, an error string on failure —
    // the film is evidence, never a reason to fail the probe.
    private func encodeFilm(frames: [Data], to url: URL, fps: Int32 = 12) -> String? {
        guard let firstData = frames.first, let first = filmImage(from: firstData) else { return "no frames" }
        let w = filmEvenDimension(first.width)
        let h = filmEvenDimension(first.height)
        guard w > 0, h > 0 else { return "bad frame size \(first.width)x\(first.height)" }
        try? FileManager.default.removeItem(at: url)
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        } catch { return "writer init: \(error.localizedDescription)" }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 2_500_000]
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h
        ])
        guard writer.canAdd(input) else { return "writer refused the input" }
        writer.add(input)
        guard writer.startWriting() else { return "start: \(writer.error?.localizedDescription ?? "unknown")" }
        writer.startSession(atSourceTime: .zero)
        var index: Int64 = 0
        for frameData in frames {
            guard let frame = filmImage(from: frameData) else { return "a frame failed to decode" }
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
            guard let pool = adaptor.pixelBufferPool else { return "no pixel buffer pool" }
            var raw: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &raw) == kCVReturnSuccess,
                  let buffer = raw else { return "pixel buffer allocation failed" }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer),
               let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                   space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                // No flip: drawing the frame as-is lands it
                // upright in the buffer (verified Dec 4, 2026
                // by extracting frames from the encoded film —
                // an earlier version flipped here and the film
                // came out upside down).
                ctx.draw(frame, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            if !adaptor.append(buffer, withPresentationTime: CMTime(value: index, timescale: fps)) {
                return "append: \(writer.error?.localizedDescription ?? "unknown")"
            }
            index += 1
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else {
            return "finish: \(writer.error?.localizedDescription ?? "status \(writer.status.rawValue)")"
        }
        return nil
    }

    // A 3×2 contact sheet of evenly-spread film frames — the
    // film's contents at a glance, and proof the frames are
    // the right way up without playing the video.
    private func writeFilmSheet(frames: [Data], to url: URL) {
        guard let firstData = frames.first, frames.count > 1,
              let first = filmImage(from: firstData) else { return }
        let picks = [0, frames.count / 5, 2 * frames.count / 5, 3 * frames.count / 5,
                     4 * frames.count / 5, frames.count - 1]
        let cellW = first.width / 2, cellH = first.height / 2
        guard cellW > 0, cellH > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: cellW * 3, pixelsHigh: cellH * 2,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        for (i, pick) in picks.enumerated() {
            guard let frame = filmImage(from: frames[min(pick, frames.count - 1)]) else { continue }
            let x = CGFloat(i % 3) * CGFloat(cellW)
            let y = CGFloat(1 - i / 3) * CGFloat(cellH)
            ctx.cgContext.draw(frame, in: CGRect(x: x, y: y, width: CGFloat(cellW), height: CGFloat(cellH)))
        }
        NSGraphicsContext.restoreGraphicsState()
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
    }


    // Clicking the app's icon (Apps grid, Finder, Dock) while
    // it is already running lands here: an accessory app has
    // no windows to restore, so without this the click did
    // nothing at all — the other half of Femi's Loom.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openPanel()
        return true
    }

    // MARK: Clipboard watching

    func pollClipboard() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChangeCount else { return }
        lastChangeCount = pb.changeCount
        guard !capturePaused else { return }
        guard pb.changeCount != selfWriteChangeCount else { return }

        // Respect password managers and other apps that mark copies
        // as concealed or transient — never record those.
        let types = pb.types ?? []
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        let autoGen = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")
        if types.contains(concealed) || types.contains(transient) || types.contains(autoGen) { return }

        // Where did this copy come from? (The frontmost app when the
        // change is seen — also what the exclusion list keys on.)
        let front = NSWorkspace.shared.frontmostApplication
        let sourceName = front?.localizedName
        let sourceBundle = front?.bundleIdentifier
        if let b = sourceBundle, store.excludedApps.contains(b) { return }

        let now = Date().timeIntervalSince1970

        // Files (copied in Finder) first — a file copy can also carry
        // a text filename, and the file is what the user means.
        if let urls = pb.readObjects(forClasses: [NSURL.self],
                                     options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let first = urls.first {
            if store.items.first?.kind == "file" && store.items.first?.filePath == first.path { return }
            let newItem = ClipItem(id: UUID().uuidString, kind: "file", text: nil, imageFile: nil,
                                   createdAt: now, pinned: false, filePath: first.path,
                                   sourceApp: sourceName, sourceBundleID: sourceBundle,
                                   ocrText: nil, board: nil, contentHash: nil)
            store.insert(newItem)
            noteSyncMutation(newItem.id)
            refreshList()
            noteCapture(newItem)
            return
        }

        // Images — OCR'd so their text is searchable. The poll
        // only snapshots the pasteboard's bytes, here on the
        // poll thread (the pasteboard is never read anywhere
        // else): which representation to capture from is
        // imageCaptureFormat's call, and the heavy work —
        // hashing, plus the TIFF→PNG transcode for copies
        // that offered nothing already encoded — happens in
        // captureImage, off this run loop (perf audit F2;
        // both used to run right here, freezing the UI for
        // the size of every copied image). The TIFF snapshot
        // falls back to the NSImage route so the branch fires
        // for exactly the pasteboards it always did.
        let pngData = pb.data(forType: .png)
        let jpegData = pb.data(forType: NSPasteboard.PasteboardType("public.jpeg"))
        let tiffData = pb.data(forType: .tiff)
            ?? (pb.readObjects(forClasses: [NSImage.self], options: nil)?.first as? NSImage)?.tiffRepresentation
        if let format = imageCaptureFormat(hasPNG: pngData != nil, hasJPEG: jpegData != nil, hasTIFF: tiffData != nil) {
            let snapshot = format == "png" ? pngData! : (format == "jpg" ? jpegData! : tiffData!)
            captureImage(snapshot: snapshot, format: format, capturedAt: now,
                         sourceName: sourceName, sourceBundle: sourceBundle)
            return
        }

        // Colours.
        if let item = pb.pasteboardItems?.first,
           let data = item.data(forType: .color),
           let color = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: data) {
            let hex = hexString(from: color)
            if store.items.first?.kind == "color" && store.items.first?.text == hex { return }
            let newItem = ClipItem(id: UUID().uuidString, kind: "color", text: hex, imageFile: nil,
                                   createdAt: now, pinned: false, filePath: nil,
                                   sourceApp: sourceName, sourceBundleID: sourceBundle,
                                   ocrText: nil, board: nil, contentHash: nil)
            store.insert(newItem)
            noteSyncMutation(newItem.id)
            refreshList()
            noteCapture(newItem)
            return
        }

        // Plain text — except a colour literal, which files as a
        // colour (the real .color payload above still wins when an
        // app provides one).
        if let text = pb.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let color = colorFromLiteral(text) {
                let hex = hexString(from: color)
                if store.items.first?.kind == "color" && store.items.first?.text == hex { return }
                let newItem = ClipItem(id: UUID().uuidString, kind: "color", text: hex, imageFile: nil,
                                       createdAt: now, pinned: false, filePath: nil,
                                       sourceApp: sourceName, sourceBundleID: sourceBundle,
                                       ocrText: nil, board: nil, contentHash: nil)
                store.insert(newItem)
                noteSyncMutation(newItem.id)
                refreshList()
                noteCapture(newItem)
                return
            }
            if store.items.first?.kind == "text" && store.items.first?.text == text { return }
            let newItem = ClipItem(id: UUID().uuidString, kind: "text", text: text,
                                   imageFile: nil, createdAt: now, pinned: false, filePath: nil,
                                   sourceApp: sourceName, sourceBundleID: sourceBundle,
                                   ocrText: nil, board: nil, contentHash: nil)
            store.insert(newItem)
            noteSyncMutation(newItem.id)
            refreshList()
            enrichLinkIfNeeded(newItem)
            noteCapture(newItem)
        }
    }

    // Image capture, back half (perf audit F2): runs on the
    // serial image pipeline, never on the poll's run loop.
    // Encoded bytes are hashed as they are; a TIFF snapshot
    // is transcoded to PNG first. A failed transcode drops
    // the clip silently — no partial insert, nothing left
    // in flight — exactly as the old synchronous failure
    // behaved. The pasteboard itself is never touched here:
    // everything works from the poll's snapshot.
    private func captureImage(snapshot: Data, format: String, capturedAt: Double,
                              sourceName: String?, sourceBundle: String?) {
        imagePipeline.async {
            let bytes: Data
            let ext: String
            if format == "tiff" {
                guard let rep = NSBitmapImageRep(data: snapshot),
                      let png = rep.representation(using: .png, properties: [:]) else { return }
                bytes = png
                ext = "png"
            } else {
                bytes = snapshot
                ext = format
            }
            let hash = fnvHash(bytes)
            DispatchQueue.main.async { [weak self] in
                self?.finishImageCapture(bytes: bytes, hash: hash, ext: ext,
                                         capturedAt: capturedAt,
                                         sourceName: sourceName, sourceBundle: sourceBundle)
            }
        }
    }

    // Image capture, front half: back on the main thread with
    // the final bytes and their hash. Everything from here is
    // the old poll-path code — the dedup check, the file
    // write, the insert, the OCR kick-off — unchanged except
    // that it lands a beat after the copy instead of inside
    // the poll, and the clip carries its capture time, so
    // insert() slots it below anything copied after it.
    private func finishImageCapture(bytes: Data, hash: String, ext: String, capturedAt: Double,
                                    sourceName: String?, sourceBundle: String?) {
        if store.items.first?.kind == "image" && store.items.first?.contentHash == hash { return }
        // OCR carry-over (the Nov 25 plan's rider): if these
        // exact pixels already live in the store, their
        // recognized text comes along with the fresh clip —
        // searchable at once, and OCR never runs twice for
        // the same image. (The insert below still removes
        // the old twin, as always, when it isn't pinned or
        // boarded; if its OCR hasn't landed yet the fresh
        // clip simply runs its own.)
        let carriedOCR = store.items.first(where: { $0.kind == "image" && $0.contentHash == hash })?.ocrText
        let name = UUID().uuidString + "." + ext
        let url = store.imagesDir.appendingPathComponent(name)
        guard (try? bytes.write(to: url)) != nil else { return }
        let id = UUID().uuidString
        let newItem = ClipItem(id: id, kind: "image", text: nil, imageFile: name,
                               createdAt: capturedAt, pinned: false, filePath: nil,
                               sourceApp: sourceName, sourceBundleID: sourceBundle,
                               ocrText: carriedOCR, board: nil, contentHash: hash)
        store.insert(newItem)
        noteSyncMutation(newItem.id)
        refreshList()
        noteCapture(newItem)
        guard carriedOCR == nil else { return }
        recognizeText(in: bytes) { [weak self] text in
            guard let self, let text,
                  let idx = self.store.items.firstIndex(where: { $0.id == id }) else { return }
            self.store.items[idx].ocrText = text
            // The recognized text is searchable from this
            // moment (perf audit F3): rebuild the clip's
            // cached haystack around it.
            self.store.items[idx].refreshSearchHaystack()
            // OCR arrival is a mutation like any
            // other: stamp it, so sync's
            // last-writer-wins ordering sees it.
            self.store.touch(id: id)
            self.store.save()
            self.noteSyncMutation(id)
            self.refreshList()
        }
    }

    // Every local mutation files its clip id with the sync
    // engine's outbox (the engine drains it only when
    // signed in with sync on); deletes file the id too —
    // at drain time the store's tombstone for it is what
    // gets pushed. The one exception lives in the engine:
    // a mutation to a SECRET clip files nothing (v2.20.0),
    // because a secret must never reach the wire.
    func noteSyncMutation(_ id: String) {
        syncEngine.enqueue(id)
        linkManager.noteLocalMutation(id)
    }

    // Style D on the capture path (v2.14.0): a clip captured
    // from another app flashes the menu bar "✓ Copied", and
    // its card as well when the panel is open. Until now the
    // flashes only fired for copies/pastes started inside
    // ClipKeep, so the v2.5.2 confirmation was invisible for
    // ordinary copies — which is why it could never be
    // confirmed on Femi's Mac. Self-writes never reach here
    // (the poller's changeCount guard returns first), and
    // deduped repeats return before inserting.
    func noteCapture(_ item: ClipItem) {
        flashMenuBar("✓ Copied")
        if panel.isVisible { flashCard(item) }
    }

    // On-device text recognition for image clips (Vision). Runs the
    // request off the main thread; the completion lands back on main.
    func recognizeText(in pngData: Data, completion: @escaping (String?) -> Void) {
        let request = VNRecognizeTextRequest { req, _ in
            let text = (req.results as? [VNRecognizedTextObservation])?
                .compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: "\n")
            let value = (text?.isEmpty == false) ? text : nil
            DispatchQueue.main.async { completion(value) }
        }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(data: pngData, options: [:])
        DispatchQueue.global(qos: .utility).async {
            try? handler.perform([request])
        }
    }

    // MARK: Paste back + Paste Stack

    func writeToPasteboard(_ item: ClipItem) {
        let pb = NSPasteboard.general
        pb.clearContents()
        switch item.kind {
        case "text":
            if let text = item.text { pb.setString(text, forType: .string) }
        case "image":
            if let url = store.imageURL(for: item), let img = NSImage(contentsOf: url) {
                pb.writeObjects([img])
            }
        case "file":
            if let path = item.filePath {
                pb.writeObjects([NSURL(fileURLWithPath: path)])
            }
        case "color":
            if let hex = item.text {
                if let color = colorFromHex(hex) { pb.writeObjects([color]) }
                pb.setString(hex, forType: .string)
            }
        default:
            break
        }
        selfWriteChangeCount = pb.changeCount
    }

    // Copy without pasting: the clip goes on the clipboard and the
    // panel stays open. The poller ignores the change because
    // writeToPasteboard records it as our own write.
    // A pending close-the-panel-after-copy, so a second copy
    // (or any other card click) within the beat cancels it —
    // copying several clips in a row keeps the panel up until
    // the last one.
    var copyDismissWorkItem: DispatchWorkItem?

    func copyBack(_ item: ClipItem, dismissPanel: Bool = false) {
        writeToPasteboard(item)
        flashCard(item)
        flashMenuBar("✓ Copied")
        if dismissPanel { scheduleCopyDismiss() }
    }

    // Close the panel shortly after a "take this clip" copy
    // (v2.14.1, Femi's request — a copy is an exit, like a
    // paste). The beat (0.45s) lets the card's "✓ Copied"
    // chip register before the panel goes; pasteBack uses
    // the same trick, shorter, because a ⌘V has to land.
    // Only the take-it copy passes dismissPanel: true (the
    // right-click Copy; double-click pastes since v2.16.3).
    // Variant copies
    // (Copy Text, RGB/HSL, Markdown) and Preview copies are
    // grabs, not exits, and leave the panel up.
    func scheduleCopyDismiss() {
        copyDismissWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.panel.orderOut(nil)
        }
        copyDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    func cancelCopyDismiss() {
        copyDismissWorkItem?.cancel()
        copyDismissWorkItem = nil
    }

    // Copy plain text only (an image clip's OCR text); the panel
    // stays open, like copyBack.
    func copyText(_ text: String, item: ClipItem? = nil) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        selfWriteChangeCount = pb.changeCount
        if let item { flashCard(item) }
        flashMenuBar("✓ Copied")
    }

    // MARK: Copy/paste confirmation (styles C + D, Femi's pick Nov 17)
    //
    // C — the card itself flashes: accent outline + a "✓ Copied"
    // chip, so the feedback lands where the eyes already are.
    // D — the menu-bar item flashes "✓ Copied" / "✓ Pasted" in
    // green: the universal fallback for actions with no card on
    // screen (Preview copies, Paste Stack). The old bottom pill
    // was retired in favour of these two.

    func cardView(for item: ClipItem) -> NSView? {
        listStack?.arrangedSubviews.first { $0.identifier?.rawValue == item.id }
    }

    // A card's header time label, tagged at build time in
    // rowView with timeLabelIdentifier.
    func timeLabel(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.identifier?.rawValue == Self.timeLabelIdentifier.rawValue { return field }
        for sub in view.subviews {
            if let found = timeLabel(in: sub) { return found }
        }
        return nil
    }

    // Perf audit F4: refresh the visible cards' relative-time
    // labels in place. The text comes from the very same
    // relativeTimeString a rebuild would call, so the strings
    // are identical by construction — only the delivery
    // changed: no views are torn down and the scroll position
    // is never disturbed. Cards carry their clip's id as
    // their identifier; a card whose clip has left the store
    // is skipped (the next rebuild removes it anyway). No-ops
    // while the panel is hidden.
    func refreshTimeLabels() {
        guard panel != nil, panel.isVisible, listStack != nil else { return }
        for card in listStack.arrangedSubviews {
            guard let id = card.identifier?.rawValue,
                  let item = store.items.first(where: { $0.id == id }),
                  let label = timeLabel(in: card) else { continue }
            let text = relativeTimeString(item.createdAt)
            if label.stringValue != text { label.stringValue = text }
        }
    }

    // Flashes the item's card if it is on screen; returns whether
    // it did, so paste can hold the panel for the flash. The chip
    // label matches the action ("✓ Copied" / "✓ Pasted") — until
    // v2.14.0 it was hardcoded "✓ Copied", so pastes flashed the
    // wrong word on the card.
    @discardableResult
    func flashCard(_ item: ClipItem, label: String = "✓ Copied") -> Bool {
        guard let card = cardView(for: item), let layer = card.layer else { return false }
        let oldBorder = layer.borderColor, oldWidth = layer.borderWidth
        layer.borderColor = currentTheme.accent.cgColor
        layer.borderWidth = 2.5
        let chip = NSTextField(labelWithString: label)
        chip.font = NSFont.systemFont(ofSize: 11, weight: .bold)
        chip.textColor = .white
        chip.alignment = .center
        chip.drawsBackground = true
        chip.backgroundColor = currentTheme.accent
        chip.wantsLayer = true
        chip.layer?.cornerRadius = 9
        chip.layer?.masksToBounds = true
        chip.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(chip)
        NSLayoutConstraint.activate([
            chip.topAnchor.constraint(equalTo: card.topAnchor, constant: 54),
            chip.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -8),
            chip.widthAnchor.constraint(equalToConstant: 76),
            chip.heightAnchor.constraint(equalToConstant: 18)
        ])
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.15) {
            chip.removeFromSuperview()
            // refreshList rebuilds cards wholesale; only restore
            // the border if this card is still on screen.
            if card.superview != nil {
                layer.borderColor = oldBorder
                layer.borderWidth = oldWidth
            }
        }
        return true
    }

    // The menu-bar item is an SF Symbol template image
    // (v2.11.0), not the 📋 emoji it was until now — the emoji
    // rendered in colour at text metrics and never matched the
    // native menu-bar icons around it. Paused dims the icon and
    // adds ⏸; the copy/paste flash swaps the image for green
    // text temporarily and restores through here.
    func refreshStatusItem() {
        guard let button = statusItem?.button else { return }
        if let img = menuBarIconImage() {
            button.image = img
        } else if let img = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "ClipKeep"),
           let configured = img.withSymbolConfiguration(
               NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)) {
            // Fallback only — the SF Symbol the logo replaced in v2.15.3.
            configured.isTemplate = true
            button.image = configured
        }
        button.imagePosition = .imageLeading
        button.title = capturePaused ? "⏸" : ""
        button.attributedTitle = NSAttributedString(string: button.title)
        button.alphaValue = capturePaused ? 0.45 : 1.0
    }

    // Menu-bar icon style (v2.15.3). Femi asked for the logo in
    // the menu bar; shown five treatments as mocks, he chose to
    // ship all five as options (••• menu → Menu Bar Icon, and
    // Settings → Appearance since v2.15.7) rather than pick one.
    // Default is the tight crop — the treatment
    // that stays legible at menu-bar size. The colour treatments
    // are rendered from the bundle's own app icon, so they can
    // never drift from the real logo; the glyph is drawn as a
    // template so it tints like a native menu-bar icon.
    // The five menu-bar icon treatments (v2.15.3), defined once
    // (v2.16.0): the ••• submenu and Settings → Appearance both
    // build from this list, so the two can never drift apart.
    static let menuBarIconStyles: [(title: String, id: String)] = [
        ("Logo", "logo"), ("Logo (tight crop)", "logoCrop"),
        ("Glyph (monochrome)", "glyph"), ("Logo (greyscale)", "grey"),
        ("Logo (greyscale, reversed)", "greyReversed")
    ]

    var menuBarIconStyle: String {
        UserDefaults.standard.string(forKey: "ClipKeepMenuBarIcon") ?? "logoCrop"
    }

    @objc func menuBarIconChosen(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        UserDefaults.standard.set(id, forKey: "ClipKeepMenuBarIcon")
        refreshStatusItem()
    }

    private var menuBarIconCache: [String: NSImage] = [:]
    func menuBarIconImage() -> NSImage? {
        let style = menuBarIconStyle
        if let cached = menuBarIconCache[style] { return cached }
        let size = NSSize(width: 18, height: 18)
        let image = style == "glyph" ? glyphMenuBarImage(size: size)
                                     : logoMenuBarImage(style: style, size: size)
        if let image { menuBarIconCache[style] = image }
        return image
    }

    private func logoMenuBarImage(style: String, size: NSSize) -> NSImage? {
        guard let appIcon = NSApp.applicationIconImage else { return nil }
        var source = appIcon
        var srcRect = NSRect(origin: .zero, size: appIcon.size)
        if style == "logoCrop" {
            // Centre 76% — the cards and pin fill the frame and
            // the icon's dark background mostly falls away (mock B).
            let inset = appIcon.size.width * 0.12
            srcRect = NSRect(x: inset, y: inset,
                             width: appIcon.size.width - 2 * inset,
                             height: appIcon.size.height - 2 * inset)
        } else if style == "grey" || style == "greyReversed" {
            guard let mono = greyscaleImage(appIcon, invert: style == "greyReversed") else { return nil }
            source = mono
            srcRect = NSRect(origin: .zero, size: mono.size)
        }
        let out = NSImage(size: size)
        out.lockFocus()
        let rect = NSRect(origin: .zero, size: size)
        NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).addClip()
        source.draw(in: rect, from: srcRect, operation: .copy, fraction: 1)
        out.unlockFocus()
        out.isTemplate = false
        return out
    }

    private func greyscaleImage(_ img: NSImage, invert: Bool) -> NSImage? {
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        var ci = CIImage(cgImage: cg).applyingFilter("CIPhotoEffectMono")
        if invert { ci = ci.applyingFilter("CIColorInvert") }
        guard let out = CIContext().createCGImage(ci, from: ci.extent) else { return nil }
        return NSImage(cgImage: out, size: img.size)
    }

    private func glyphMenuBarImage(size: NSSize) -> NSImage {
        // The stacked-cards mark as a one-colour template: back
        // card offset up-right, front card below-left, the pin a
        // filled dot on the front card's top-left corner (mock C).
        let img = NSImage(size: size, flipped: true) { rect in
            let s = rect.width / 18
            NSColor.black.setStroke()
            NSColor.black.setFill()
            let back = NSBezierPath(roundedRect: NSRect(x: 5.5 * s, y: 1.5 * s, width: 11.5 * s, height: 11.5 * s),
                                    xRadius: 2.6 * s, yRadius: 2.6 * s)
            back.lineWidth = 1.5 * s
            back.stroke()
            let front = NSBezierPath(roundedRect: NSRect(x: 1.5 * s, y: 5 * s, width: 11.5 * s, height: 11.5 * s),
                                     xRadius: 2.6 * s, yRadius: 2.6 * s)
            front.lineWidth = 1.5 * s
            front.stroke()
            NSBezierPath(ovalIn: NSRect(x: 0.6 * s, y: 4.1 * s, width: 3.4 * s, height: 3.4 * s)).fill()
            return true
        }
        img.isTemplate = true
        return img
    }

    private var menuFlashGeneration = 0
    func flashMenuBar(_ text: String) {
        guard let button = statusItem?.button else { return }
        menuFlashGeneration += 1
        let gen = menuFlashGeneration
        button.image = nil
        button.attributedTitle = NSAttributedString(string: text, attributes: [
            .foregroundColor: NSColor.systemGreen,
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold)
        ])
        button.title = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.menuFlashGeneration == gen else { return }
            self.refreshStatusItem()
        }
    }

    // The last app in front that wasn't ClipKeep itself
    // (v2.16.5) — pasteBack reactivates it explicitly before
    // sending ⌘V. Tracked from launch via
    // NSWorkspace.didActivateApplicationNotification.
    var lastExternalApp: NSRunningApplication?
    // Process-lifetime: the Accessibility explanation is
    // shown at most once per launch, never nagged.
    var pastePermissionPromptShown = false

    func pasteBack(_ item: ClipItem, fromStack: Bool = false) {
        // Snippets (roadmap #8): a snippet pastes its
        // RESOLVED text, never the raw template. With asked
        // placeholders outstanding, the fill-in sheet runs
        // first and its Paste button re-enters here with the
        // finished copy; with none, resolution is silent.
        // The resolved copy keeps the clip's id (the card
        // flash and the paste machinery key off it) and
        // drops the snippet flag, so the re-entry can't
        // loop. A secret is never a snippet (the flag is
        // cleared wherever a clip becomes one), so this
        // path never meets the secret expiry below.
        if item.isSnippet, let template = item.text {
            let asked = snippetAskedPlaceholders(template, myName: store.snippetName)
            if !asked.isEmpty {
                presentSnippetFillIn(item, asked: asked)
                return
            }
            var resolved = item
            resolved.isSnippet = false
            resolved.text = resolveSnippet(template, askedValues: [:], autos: snippetAutos(),
                                           configuredName: store.snippetName)
            pasteBack(resolved, fromStack: fromStack)
            return
        }
        writeToPasteboard(item)
        // v2.16.5: a paste is only "✓ Pasted" when the ⌘V
        // keystroke will actually be sent. macOS gates that
        // keystroke on Accessibility trust; without it the
        // old code skipped the keystroke silently and still
        // flashed "✓ Pasted" — Femi's Nov 21 Loom showed the
        // result: panel closes, nothing lands, no clue why.
        // Untrusted now flashes "✓ Copied" honestly and
        // surfaces the permission fix (once per launch).
        let trusted = AXIsProcessTrusted()
        let label = trusted ? "✓ Pasted" : "✓ Copied"
        // Style C's accepted trade-off: when the card is on
        // screen it flashes briefly before the panel closes
        // and the paste lands. The flash was 0.42s until
        // v2.12.0 — Femi reported the wait as lag between
        // clicks, so it's 0.18s now: still visible, but the
        // paste lands in about a quarter second. The Paste
        // Stack pastes instantly (its refresh would wipe the
        // flash anyway) and relies on the menu-bar flash.
        let flashed = fromStack ? false : flashCard(item, label: label)
        DispatchQueue.main.asyncAfter(deadline: .now() + (flashed ? 0.18 : 0)) { [weak self] in
            guard let self else { return }
            self.panel.orderOut(nil)
            // Menu-bar policy (Dec 11, 2026): drop back to
            // accessory BEFORE handing focus back, so the
            // previous app reactivates into a clean state
            // and the synthetic ⌘V (0.12s later) lands in
            // it, never in ClipKeep's own menus.
            self.refreshActivationPolicy()
            if trusted {
                // Hand focus back explicitly (v2.16.5): the
                // keystroke used to ride on the panel closing
                // reactivating the app underneath inside a
                // 0.08s window; if it hadn't, the ⌘V landed
                // in ClipKeep itself and vanished.
                self.lastExternalApp?.activate(options: [])
                self.simulatePaste()
                self.flashMenuBar("✓ Pasted")
            } else {
                self.flashMenuBar("✓ Copied")
                self.promptForPastePermission()
            }
            // The paste has been issued (v2.20.0): a secret
            // clip's one paste is also its last — see
            // expireSecretAfterPaste.
            self.expireSecretAfterPaste(item)
        }
    }

    // Secret auto-expire, after-paste leg (v2.20.0):
    // every item paste path — double-click, Enter, ⌘1–9,
    // the paste button, the context menu, the Paste Stack
    // — funnels through pasteBack, so expiring here covers
    // them all at the one point the paste has actually
    // been issued (clipboard written, ⌘V sent or the
    // honest-copy path taken; the clipboard keeps the
    // content either way, so a manual ⌘V still lands).
    // Copy-only actions never reach pasteBack and never
    // expire a clip. The deletion is a manual delete in
    // every respect — store.remove (tombstone + image
    // file), save, sync filing — and pinned/boarded
    // secrets are exempt: filing a secret away is an
    // explicit keep.
    func expireSecretAfterPaste(_ item: ClipItem) {
        // Decide on the LIVE item, not the caller's copy:
        // the flag and the keeper state that count are the
        // store's, at the moment the paste lands.
        guard let live = store.items.first(where: { $0.id == item.id }),
              ClipStore.secretExpiresAfterPaste(live, autoExpireEnabled: store.secretAutoExpireEnabled)
        else { return }
        store.remove(live)
        store.save()
        noteSyncMutation(live.id)
    }

    // Shown once per launch when a paste couldn't send its
    // ⌘V because macOS hasn't granted Accessibility. The
    // clip is already on the clipboard, so nothing is lost —
    // ⌘V pastes it manually this time.
    func promptForPastePermission() {
        guard !pastePermissionPromptShown else { return }
        pastePermissionPromptShown = true
        let alert = NSAlert()
        alert.messageText = "ClipKeep copied it — but macOS won't let it paste"
        alert.informativeText = "Your clip is on the clipboard, so pressing ⌘V pastes it this time. For double-click paste to work on its own, ClipKeep needs Accessibility permission. If ClipKeep is already listed and switched on, switch it off and on again — an app update can leave a stale entry."
        alert.addButton(withTitle: "Open Accessibility Settings")
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            // Register ClipKeep in the Accessibility list (and
            // let macOS show its own prompt), then open the
            // pane so the toggle is one click away.
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    // Paste plain text (an image clip's OCR text) the same way:
    // clipboard, panel away, ⌘V into the app underneath. Same
    // honesty rule as pasteBack (v2.16.5): no trust, no "✓
    // Pasted" claim — copy, explain, offer the settings.
    func pasteText(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        selfWriteChangeCount = pb.changeCount
        panel.orderOut(nil)
        refreshActivationPolicy()
        if AXIsProcessTrusted() {
            lastExternalApp?.activate(options: [])
            simulatePaste()
            flashMenuBar("✓ Pasted")
        } else {
            flashMenuBar("✓ Copied")
            promptForPastePermission()
        }
    }

    // The AUTO values for a snippet resolution, read at
    // paste time: the pasteboard string BEFORE this paste
    // overwrites it, the Settings name, now.
    func snippetAutos() -> [String: String] {
        snippetAutoValues(clipboardText: NSPasteboard.general.string(forType: .string) ?? "",
                          myName: store.snippetName, now: Date())
    }

    // The snippet fill-in sheet (roadmap #8): one field
    // per asked placeholder, a live preview under them,
    // Paste / Cancel. A small floating window in the
    // Preview window's shape rather than a sheet on the
    // borderless panel — the panel is a poor sheet parent
    // (it orders itself out on any paste), and this window
    // must survive until its own Paste lands. The autos
    // are captured when the sheet opens: the clipboard
    // value {clipboard} means is the one from that
    // moment, not from whenever Paste is finally pressed.
    var snippetSheetWindow: NSWindow?
    var snippetSheetItemID: String?
    var snippetSheetFields: [String: NSTextField] = [:]
    var snippetSheetPreviewLabel: NSTextField?
    var snippetSheetAutos: [String: String] = [:]

    func presentSnippetFillIn(_ item: ClipItem, asked: [String]) {
        snippetSheetAutos = snippetAutos()
        snippetSheetItemID = item.id
        snippetSheetFields = [:]
        if snippetSheetWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 300),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Snippet"
            window.appearance = NSAppearance(named: .aqua)
            window.isReleasedWhenClosed = false
            window.level = .floating   // above the panel, like Preview
            snippetSheetWindow = window
        }
        guard let window = snippetSheetWindow else { return }
        let content = NSView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -14)
        ])
        func fullWidth(_ v: NSView) { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        let headline = NSTextField(labelWithString: "Fill in the snippet")
        headline.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        stack.addArrangedSubview(headline)
        // Finalize round: each field starts from this
        // snippet's remembered answer for the placeholder,
        // else the default the template declares.
        let declaredDefaults = snippetPlaceholderDefaults(item.text ?? "")
        let remembered = store.rememberedSnippetAnswers(for: item.id)
        var firstField: NSTextField?
        for name in asked {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            let label = NSTextField(labelWithString: "\(name):")
            label.font = NSFont.systemFont(ofSize: 12)
            label.widthAnchor.constraint(equalToConstant: 110).isActive = true
            row.addArrangedSubview(label)
            let field = NSTextField()
            field.font = NSFont.systemFont(ofSize: 12.5)
            field.widthAnchor.constraint(equalToConstant: 290).isActive = true
            field.stringValue = snippetFieldPrefill(remembered: remembered[name],
                                                    declaredDefault: declaredDefaults[name])
            field.delegate = self
            row.addArrangedSubview(field)
            snippetSheetFields[name] = field
            if firstField == nil { firstField = field }
            stack.addArrangedSubview(row)
            fullWidth(row)
        }
        let previewCaption = NSTextField(labelWithString: "Preview")
        previewCaption.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        previewCaption.textColor = .secondaryLabelColor
        stack.addArrangedSubview(previewCaption)
        let preview = NSTextField(wrappingLabelWithString: "")
        preview.font = NSFont.systemFont(ofSize: 12)
        preview.preferredMaxLayoutWidth = 420
        snippetSheetPreviewLabel = preview
        stack.addArrangedSubview(preview)
        fullWidth(preview)
        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 8
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(snippetSheetCancelClicked))
        cancel.bezelStyle = .rounded
        buttons.addArrangedSubview(cancel)
        let paste = NSButton(title: "Paste", target: self, action: #selector(snippetSheetPasteClicked))
        paste.bezelStyle = .rounded
        paste.keyEquivalent = "\r"
        buttons.addArrangedSubview(paste)
        stack.addArrangedSubview(buttons)
        window.contentView = content
        updateSnippetSheetPreview()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let firstField { window.makeFirstResponder(firstField) }
    }

    func snippetSheetValues() -> [String: String] {
        var values: [String: String] = [:]
        for (name, field) in snippetSheetFields { values[name] = field.stringValue }
        return values
    }

    func updateSnippetSheetPreview() {
        guard let id = snippetSheetItemID,
              let item = store.items.first(where: { $0.id == id }),
              let template = item.text,
              let label = snippetSheetPreviewLabel else { return }
        // Finalize round: placeholders that will still be
        // literal in the pasted text are accented in the
        // preview, so what's missing is visible before
        // Paste, not discovered after it.
        let resolved = resolveSnippetAnnotated(template, askedValues: snippetSheetValues(),
                                               autos: snippetSheetAutos,
                                               configuredName: store.snippetName)
        let attributed = NSMutableAttributedString(string: resolved.text)
        attributed.addAttribute(.font, value: NSFont.systemFont(ofSize: 12),
                                range: NSRange(location: 0, length: (resolved.text as NSString).length))
        for span in resolved.unresolved {
            attributed.addAttribute(.foregroundColor, value: currentTheme.accent,
                                    range: NSRange(span, in: resolved.text))
        }
        label.attributedStringValue = attributed
    }

    @objc func snippetSheetPasteClicked() {
        guard let id = snippetSheetItemID,
              let item = store.items.first(where: { $0.id == id }),
              let template = item.text else {
            snippetSheetWindow?.orderOut(nil)
            return
        }
        // Finalize round: remember the values this paste
        // used — the field's text, or the declared default
        // when the field was left empty — so the next fill
        // of this snippet starts from them.
        let fields = snippetSheetValues()
        let declaredDefaults = snippetPlaceholderDefaults(template)
        var used: [String: String] = [:]
        for name in fields.keys {
            let value = snippetEffectiveAskedValue(fieldValue: fields[name],
                                                   declaredDefault: declaredDefaults[name])
            if !value.isEmpty { used[name] = value }
        }
        store.rememberSnippetAnswers(for: id, values: used)
        var resolved = item
        resolved.isSnippet = false
        resolved.text = resolveSnippet(template, askedValues: fields, autos: snippetSheetAutos,
                                       configuredName: store.snippetName)
        snippetSheetWindow?.orderOut(nil)
        pasteBack(resolved)
    }

    @objc func snippetSheetCancelClicked() {
        snippetSheetWindow?.orderOut(nil)
    }

    // If Accessibility is granted, press ⌘V in the app underneath
    // so the paste lands where the cursor is. Callers check trust
    // first (v2.16.5) and take the honest-copy path when it isn't
    // granted; this check stays as a final guard. The delay is
    // 0.12s (was 0.08) so the explicit reactivation in pasteBack
    // has a beat to land before the keystroke goes out.
    func simulatePaste() {
        if AXIsProcessTrusted() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                let src = CGEventSource(stateID: .combinedSessionState)
                let vKey: CGKeyCode = 9 // kVK_ANSI_V
                let down = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: true)
                down?.flags = .maskCommand
                down?.post(tap: .cghidEventTap)
                let up = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: false)
                up?.flags = .maskCommand
                up?.post(tap: .cghidEventTap)
            }
        }
    }

    func pasteNextFromStack() {
        while let firstID = stackIDs.first {
            stackIDs.removeFirst()
            if let item = store.items.first(where: { $0.id == firstID }) {
                pasteBack(item, fromStack: true)
                refreshList()
                return
            }
        }
        refreshList()
    }

    // MARK: Link previews

    var linkFetchesInFlight: Set<String> = []

    // Fetch a link clip's page title and preview image once, in the
    // background, and file them on the item. Runs when a link is
    // copied, and lazily when an unchecked link card is rendered.
    func enrichLinkIfNeeded(_ item: ClipItem) {
        guard isLinkItem(item), item.linkChecked != true,
              !linkFetchesInFlight.contains(item.id),
              let raw = item.text,
              let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        linkFetchesInFlight.insert(item.id)
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            guard let self else { return }
            var title: String?
            var imageURL: URL?
            // Perf audit F8: only the <head> meta is wanted,
            // so the body is capped at 256 KB before it becomes
            // a string — big pages no longer pay a full-page
            // conversion + regex scan per copied link.
            let body = data.map { cappedHTMLData($0) }
            if let body, let html = String(data: body, encoding: .utf8) ?? String(data: body, encoding: .isoLatin1) {
                title = self.metaContent(html, keys: ["og:title", "twitter:title"]) ?? self.pageTitle(html)
                if let ref = self.metaContent(html, keys: ["og:image", "twitter:image"]) {
                    imageURL = URL(string: ref, relativeTo: url)?.absoluteURL
                }
            }
            guard let imageURL else {
                self.finishLinkFetch(id: item.id, title: title, imageFile: nil)
                return
            }
            var imgRequest = URLRequest(url: imageURL)
            imgRequest.timeoutInterval = 8
            URLSession.shared.dataTask(with: imgRequest) { [weak self] imgData, _, _ in
                guard let self else { return }
                var imageFile: String?
                if let imgData, imgData.count <= 3_000_000, NSImage(data: imgData) != nil {
                    let name = "link-\(item.id).png"
                    try? imgData.write(to: self.store.imagesDir.appendingPathComponent(name))
                    imageFile = name
                }
                self.finishLinkFetch(id: item.id, title: title, imageFile: imageFile)
            }.resume()
        }.resume()
    }

    private func finishLinkFetch(id: String, title: String?, imageFile: String?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.linkFetchesInFlight.remove(id)
            guard let idx = self.store.items.firstIndex(where: { $0.id == id }) else { return }
            self.store.items[idx].linkChecked = true
            if let title, !title.isEmpty {
                let cleaned = cleanLinkTitle(title)
                if !cleaned.isEmpty { self.store.items[idx].linkTitle = cleaned }
            }
            if let imageFile { self.store.items[idx].linkImageFile = imageFile }
            // The fetched title rides the wire: stamp the
            // change and file it with the sync outbox.
            self.store.touch(id: id)
            self.store.save()
            self.noteSyncMutation(id)
            self.refreshList()
        }
    }

    private func metaContent(_ html: String, keys: [String]) -> String? {
        for key in keys {
            let patterns = [
                "<meta[^>]+(?:property|name)\\s*=\\s*[\"']\(key)[\"'][^>]*content\\s*=\\s*[\"']([^\"']+)[\"']",
                "<meta[^>]+content\\s*=\\s*[\"']([^\"']+)[\"'][^>]+(?:property|name)\\s*=\\s*[\"']\(key)[\"']"
            ]
            for pattern in patterns {
                if let value = firstCapture(html, pattern: pattern) { return decodeHTMLEntities(value) }
            }
        }
        return nil
    }

    private func pageTitle(_ html: String) -> String? {
        guard let value = firstCapture(html, pattern: "<title[^>]*>([^<]+)</title>") else { return nil }
        return decodeHTMLEntities(value)
    }

    private func firstCapture(_ string: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: string) else { return nil }
        let value = String(string[range]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func decodeHTMLEntities(_ string: String) -> String {
        var result = string
        for (entity, replacement) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&nbsp;", " ")] {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        return result
    }

    // MARK: Update checker + one-click install (v2.6.0)

    // The ClipKeep repo is private, so the app cannot read its
    // releases anonymously. A tiny public gist carries the latest
    // version instead; it is bumped as part of each release.
    static let updateFeedURL = "https://gist.githubusercontent.com/femisowems/114759138a0c643983d577960363096a/raw/clipkeep-version.json"
    // The feed may also carry "sha256" — the release zip's
    // SHA-256, published with each release since v2.6.1. When
    // present, the installer verifies the download against it
    // before swapping the bundle (inspection risk #3, closed
    // Nov 17). Absent = older feed, install proceeds unverified.
    var availableUpdate: (version: String, url: String, sha256: String?)?

    // The update strip (built in buildPanel): pinned under the
    // search row — the notice's home since the v2.6.0 overhaul
    // (placement approved Nov 17; pieces 1 + 4 picked: one-click
    // install with progress, and Later = snooze to tomorrow).
    var updateStrip: NSView!
    var updateStripLabel: NSTextField!
    var updateInstallButton: NSButton!
    var updateLaterButton: NSButton!
    var updateDismissButton: NSButton!
    var updateProgress: NSProgressIndicator!
    var updateProgressLabel: NSTextField!
    var updateStripHeight: NSLayoutConstraint!
    var tabsTopConstraint: NSLayoutConstraint!
    // Panel spacing (v2.15.0): the search row's top gap and
    // the feed's bottom gap are stored constraints so
    // centerPanelContent() can balance them by measurement.
    var panelTopConstraint: NSLayoutConstraint!
    var panelBottomConstraint: NSLayoutConstraint!
    var stackBarTopConstraint: NSLayoutConstraint!
    var stackBarZeroHeight: NSLayoutConstraint!
    var feedClipView: NSView!
    private var downloadTask: URLSessionDownloadTask?
    private var downloadSession: URLSession?
    private var pendingInstallVersion: String?
    private var pendingInstallSHA256: String?
    private var updateSnoozedUntil: Date {
        get { Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: "updateSnoozedUntil")) }
        set { UserDefaults.standard.set(newValue.timeIntervalSince1970, forKey: "updateSnoozedUntil") }
    }

    func checkForUpdate(manual: Bool = false) {
        guard let feed = URL(string: AppController.updateFeedURL) else { return }
        var request = URLRequest(url: feed)
        request.timeoutInterval = 6
        request.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            guard let self, let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  // "latest" is the canonical key; "version" is
                  // accepted too — a feed published with only the
                  // wrong key once broke checks silently (Nov 17).
                  let latest = (obj["latest"] as? String) ?? (obj["version"] as? String),
                  let url = obj["url"] as? String else { return }
            let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
            let sha = obj["sha256"] as? String
            DispatchQueue.main.async {
                var flashedUpToDate = false
                if latest.compare(current, options: .numeric) == .orderedDescending {
                    self.availableUpdate = (latest, url, sha)
                } else {
                    self.availableUpdate = nil
                    if manual { self.flashUpToDateStrip(); flashedUpToDate = true }
                }
                // The flash owns the strip until its own delayed
                // refresh restores it (v2.14.0): refreshing here
                // hid "✓ You're up to date" in the same runloop
                // turn, before a single frame could render — the
                // flash was unreachable, which is why a manual
                // check never showed anything.
                if !flashedUpToDate { self.refreshUpdateStrip() }
                self.refreshSettingsUpdateStatus()
            }
        }.resume()
    }

    private enum StripMode { case hidden, available, progress, message }
    private func setStripMode(_ mode: StripMode) {
        let show = mode != .hidden
        updateStrip.isHidden = !show
        updateStripHeight.constant = show ? 34 : 0
        // The tab-row gap is 8 in both states (v2.15.0): with
        // the strip hidden, search → tabs reads 12 (the strip's
        // own top gap) + 8 = 20; shown, the strip is content
        // sitting between them.
        tabsTopConstraint.constant = 8
        updateInstallButton.isHidden = mode != .available
        updateLaterButton.isHidden = mode != .available
        updateDismissButton.isHidden = mode != .available
        updateProgress.isHidden = mode != .progress
        updateProgressLabel.isHidden = mode != .progress
        // The strip is part of the centred stack (v2.15.0):
        // showing or hiding it re-balances the panel.
        centerPanelContent()
    }

    func refreshUpdateStrip() {
        guard updateStrip != nil else { return }
        updateStrip.layer?.backgroundColor = currentTheme.accent.withAlphaComponent(0.15).cgColor
        updateStripLabel.textColor = currentTheme.accent
        if downloadTask != nil { return } // the install flow owns the strip
        let dismissed = UserDefaults.standard.string(forKey: "dismissedUpdateVersion")
        if let upd = availableUpdate, dismissed != upd.version, Date() >= updateSnoozedUntil {
            updateStripLabel.stringValue = "ClipKeep \(upd.version) is available"
            setStripMode(.available)
        } else {
            setStripMode(.hidden)
        }
    }

    // A manual check that finds nothing still answers: the strip
    // flashes "up to date" instead of the old silent no-op.
    func flashUpToDateStrip() {
        guard updateStrip != nil else { return }
        updateStrip.layer?.backgroundColor = currentTheme.accent.withAlphaComponent(0.15).cgColor
        updateStripLabel.textColor = currentTheme.accent
        updateStripLabel.stringValue = "✓ You're up to date"
        setStripMode(.message)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            self?.refreshUpdateStrip()
        }
    }

    @objc func updateInstallClicked() {
        guard downloadTask == nil,
              let upd = availableUpdate, let url = URL(string: upd.url) else { return }
        pendingInstallVersion = upd.version
        pendingInstallSHA256 = upd.sha256
        updateStripLabel.stringValue = "Downloading \(upd.version)…"
        updateProgress.isIndeterminate = false
        updateProgress.doubleValue = 0
        updateProgressLabel.stringValue = ""
        setStripMode(.progress)
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
        downloadSession = session
        downloadTask = session.downloadTask(with: url)
        downloadTask?.resume()
    }

    @objc func updateLaterClicked() {
        updateSnoozedUntil = Date().addingTimeInterval(24 * 3600)
        refreshUpdateStrip()
    }

    @objc func updateDismissClicked() {
        if let upd = availableUpdate {
            UserDefaults.standard.set(upd.version, forKey: "dismissedUpdateVersion")
        }
        refreshUpdateStrip()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let pct = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        updateProgress.doubleValue = pct * 100
        updateProgressLabel.stringValue = "\(Int(pct * 100))%"
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let version = pendingInstallVersion ?? "update"
        updateStripLabel.stringValue = "Installing \(version)…"
        updateProgress.isIndeterminate = true
        updateProgressLabel.stringValue = ""
        do {
            try installDownloadedUpdate(zipAt: location, version: version, expectedSHA256: pendingInstallSHA256)
        } catch {
            installFailed(error.localizedDescription)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { installFailed(error.localizedDescription) }
        downloadTask = nil
        downloadSession = nil
    }

    private func installFailed(_ message: String) {
        downloadTask = nil
        updateProgress.isIndeterminate = false
        updateStripLabel.stringValue = "Update failed: \(message)"
        setStripMode(.message)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.downloadTask == nil else { return }
            if let upd = self.availableUpdate {
                self.updateStripLabel.stringValue = "ClipKeep \(upd.version) is available"
                self.setStripMode(.available)
            } else {
                self.refreshUpdateStrip()
            }
        }
    }

    // SHA-256 of a file via the system shasum tool — the app
    // already shells out to ditto for the unzip, so this adds no
    // new linked dependency. Lowercase hex, or nil on failure.
    private func sha256(ofFile url: URL) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        p.arguments = ["-a", "256", url.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let out = String(data: data, encoding: .utf8) else { return nil }
        return out.split(separator: " ").first.map(String.init)?.lowercased()
    }

    // The bundle-identity test (v2.21.1, audit C5), pure so
    // the suite can pin it: the staged bundle is the promised
    // update only when its bundle ID and short version both
    // match the feed's.
    static func updateBundleMatches(info: [String: Any]?, expectedVersion: String, expectedBundleID: String) -> Bool {
        guard let info else { return false }
        return (info["CFBundleIdentifier"] as? String) == expectedBundleID
            && (info["CFBundleShortVersionString"] as? String) == expectedVersion
    }

    // Replace the running app with the downloaded one: unzip to
    // a staging folder, then a detached script waits for this
    // process to exit, swaps the bundles (keeping a backup until
    // the new one is in place), and relaunches. When the feed
    // published a sha256 for this release, the download is
    // verified against it first and a mismatch (or a failed
    // verification) aborts the install before anything is
    // unzipped or swapped.
    private func installDownloadedUpdate(zipAt zipURL: URL, version: String, expectedSHA256: String?) throws {
        let fm = FileManager.default
        let stage = fm.temporaryDirectory.appendingPathComponent("clipkeep-update-\(version)")
        try? fm.removeItem(at: stage)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        // The download task's temp file vanishes when this
        // delegate returns, so move it into staging first.
        let stagedZip = stage.appendingPathComponent("update.zip")
        try fm.copyItem(at: zipURL, to: stagedZip)
        // The checksum is required, not optional (v2.21.1,
        // audit C5): every feed since v2.6.1 carries one, so
        // a feed without one is not a feed we install from.
        guard let expected = expectedSHA256, !expected.isEmpty else {
            throw NSError(domain: "ClipKeepUpdate", code: 4, userInfo: [NSLocalizedDescriptionKey: "the update feed didn't include a checksum — the download was discarded"])
        }
        guard let actual = sha256(ofFile: stagedZip), actual == expected.lowercased() else {
            throw NSError(domain: "ClipKeepUpdate", code: 3, userInfo: [NSLocalizedDescriptionKey: "checksum mismatch — the download was discarded"])
        }
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", stagedZip.path, stage.path]
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else {
            throw NSError(domain: "ClipKeepUpdate", code: 1, userInfo: [NSLocalizedDescriptionKey: "couldn't unzip the download"])
        }
        let newApp = stage.appendingPathComponent("ClipKeep.app")
        guard fm.fileExists(atPath: newApp.path) else {
            throw NSError(domain: "ClipKeepUpdate", code: 2, userInfo: [NSLocalizedDescriptionKey: "the download didn't contain the app"])
        }
        // Verify the bundle is the app the feed promised
        // (v2.21.1, audit C5): bundle ID and version must
        // match before anything is swapped — existence at
        // the extraction root was the only check before.
        let stagedInfo = (try? Data(contentsOf: newApp.appendingPathComponent("Contents/Info.plist")))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
        guard Self.updateBundleMatches(info: stagedInfo, expectedVersion: version,
                                       expectedBundleID: Bundle.main.bundleIdentifier ?? "io.starterdev.clipkeep") else {
            throw NSError(domain: "ClipKeepUpdate", code: 5, userInfo: [NSLocalizedDescriptionKey: "the download isn't the expected app — it was discarded"])
        }
        let current = Bundle.main.bundlePath
        let backup = current + ".bak"
        let script = """
        #!/bin/bash
        while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.3; done
        rm -rf "\(backup)"
        mv "\(current)" "\(backup)"
        if mv "\(newApp.path)" "\(current)"; then
          rm -rf "\(backup)"
          open "\(current)"
        else
          mv "\(backup)" "\(current)"
          open "\(current)"
        fi
        """
        let scriptURL = stage.appendingPathComponent("swap.sh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        let run = Process()
        run.executableURL = URL(fileURLWithPath: "/bin/bash")
        run.arguments = [scriptURL.path]
        try run.run()
        NSApp.terminate(nil)
    }

    // MARK: Preview / edit

    var previewWindow: NSWindow?
    var previewItemID: String?
    var previewTextView: NSTextView?

    @objc func previewClicked(_ sender: NSButton) {
        guard let item = item(for: sender) else { return }
        openPreview(for: item)
    }

    func openPreview(for item: ClipItem) {
        if previewWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 520),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .aqua)
            window.isReleasedWhenClosed = false
            window.minSize = NSSize(width: 420, height: 320)
            window.level = .floating   // above the panel (v2.13.0) — see buildSettingsWindow
            previewWindow = window
        }
        guard let window = previewWindow else { return }
        previewItemID = item.id
        window.title = "\(typeLabel(for: item)) — \(relativeTimeString(item.createdAt))"
        window.contentView = previewContent(for: item)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func previewContent(for item: ClipItem) -> NSView {
        let content = NSView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -14)
        ])
        func fullWidth(_ v: NSView) { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }

        switch item.kind {
        case "image":
            if let url = store.imageURL(for: item), let img = NSImage(contentsOf: url) {
                let iv = NSImageView(image: img)
                iv.imageScaling = .scaleProportionallyUpOrDown
                iv.translatesAutoresizingMaskIntoConstraints = false
                iv.heightAnchor.constraint(equalToConstant: 300).isActive = true
                stack.addArrangedSubview(iv)
                fullWidth(iv)
            }
            if let ocr = item.ocrText, !ocr.isEmpty {
                // Full OCR text: selectable, in its own scroll view
                // so a long result can't push the buttons off the
                // window. Copy Text / Paste as Text are in the
                // button row below.
                let scroll = NSScrollView()
                scroll.hasVerticalScroller = true
                scroll.borderType = .bezelBorder
                scroll.translatesAutoresizingMaskIntoConstraints = false
                scroll.heightAnchor.constraint(equalToConstant: 130).isActive = true
                let textView = NSTextView()
                textView.string = ocr
                textView.font = NSFont.systemFont(ofSize: 12)
                textView.isEditable = false
                textView.isSelectable = true
                textView.isRichText = false
                textView.minSize = NSSize(width: 0, height: 0)
                textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
                textView.isVerticallyResizable = true
                textView.isHorizontallyResizable = false
                textView.autoresizingMask = [.width]
                textView.textContainer?.widthTracksTextView = true
                scroll.documentView = textView
                stack.addArrangedSubview(scroll)
                fullWidth(scroll)
                let note = NSTextField(labelWithString: "Text found in this image — select it here, or use Copy Text / Paste as Text below.")
                note.font = NSFont.systemFont(ofSize: 11)
                note.textColor = .secondaryLabelColor
                stack.addArrangedSubview(note)
            }
        case "file":
            if let path = item.filePath {
                let icon = NSWorkspace.shared.icon(forFile: path)
                icon.size = NSSize(width: 64, height: 64)
                stack.addArrangedSubview(NSImageView(image: icon))
                let name = NSTextField(labelWithString: item.preview)
                name.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
                stack.addArrangedSubview(name)
                let pathLabel = NSTextField(wrappingLabelWithString: path)
                pathLabel.isSelectable = true
                pathLabel.font = NSFont.systemFont(ofSize: 12)
                pathLabel.textColor = .secondaryLabelColor
                stack.addArrangedSubview(pathLabel)
                fullWidth(pathLabel)
            }
        case "color":
            if let hex = item.text, let color = colorFromHex(hex) {
                let swatch = NSView()
                swatch.wantsLayer = true
                swatch.layer?.backgroundColor = color.cgColor
                swatch.layer?.cornerRadius = 10
                swatch.layer?.borderWidth = 1
                swatch.layer?.borderColor = NSColor.separatorColor.cgColor
                swatch.translatesAutoresizingMaskIntoConstraints = false
                swatch.heightAnchor.constraint(equalToConstant: 160).isActive = true
                stack.addArrangedSubview(swatch)
                fullWidth(swatch)
                let hexLabel = NSTextField(labelWithString: hex.uppercased())
                hexLabel.font = NSFont.monospacedSystemFont(ofSize: 16, weight: .medium)
                hexLabel.isSelectable = true
                stack.addArrangedSubview(hexLabel)
            }
        default:
            let scroll = NSScrollView()
            scroll.hasVerticalScroller = true
            scroll.borderType = .bezelBorder
            scroll.translatesAutoresizingMaskIntoConstraints = false
            scroll.heightAnchor.constraint(equalToConstant: 300).isActive = true
            let textView = NSTextView()
            textView.string = item.text ?? ""
            textView.font = NSFont.systemFont(ofSize: 13)
            textView.isRichText = false
            textView.isAutomaticQuoteSubstitutionEnabled = false
            textView.minSize = NSSize(width: 0, height: 0)
            textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            textView.isVerticallyResizable = true
            textView.isHorizontallyResizable = false
            textView.autoresizingMask = [.width]
            textView.textContainer?.widthTracksTextView = true
            scroll.documentView = textView
            previewTextView = textView
            stack.addArrangedSubview(scroll)
            fullWidth(scroll)
            let note = NSTextField(labelWithString: "Edit the text and Save, or Paste it as-is.")
            note.font = NSFont.systemFont(ofSize: 11)
            note.textColor = .secondaryLabelColor
            stack.addArrangedSubview(note)
            if item.isSnippet {
                // Snippet editor (roadmap #8): insert a
                // placeholder at the cursor. The four AUTO
                // names are one click each; Custom… asks for
                // a name and inserts it as an asked one.
                let chips = NSStackView()
                chips.orientation = .horizontal
                chips.spacing = 6
                for name in ["date", "time", "clipboard", "myName"] {
                    let chip = NSButton(title: "{\(name)}", target: self, action: #selector(previewInsertPlaceholder(_:)))
                    chip.bezelStyle = .rounded
                    chip.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
                    chip.identifier = NSUserInterfaceItemIdentifier(name)
                    chips.addArrangedSubview(chip)
                }
                let custom = NSButton(title: "Custom…", target: self, action: #selector(previewInsertCustomPlaceholder(_:)))
                custom.bezelStyle = .rounded
                custom.font = NSFont.systemFont(ofSize: 11)
                chips.addArrangedSubview(custom)
                stack.addArrangedSubview(chips)
                let chipNote = NSTextField(labelWithString: "Insert a placeholder at the cursor — {date}, {time}, {clipboard} and {myName} fill themselves when you paste; any other name asks. A Custom placeholder can carry a default, like {city:Toronto}.")
                chipNote.font = NSFont.systemFont(ofSize: 11)
                chipNote.textColor = .secondaryLabelColor
                stack.addArrangedSubview(chipNote)
            }
        }

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 8
        let paste = NSButton(title: "Paste", target: self, action: #selector(previewPasteClicked))
        paste.bezelStyle = .rounded
        buttons.addArrangedSubview(paste)
        let copy = NSButton(title: "Copy", target: self, action: #selector(previewCopyClicked))
        copy.bezelStyle = .rounded
        buttons.addArrangedSubview(copy)
        if item.kind == "file" {
            let reveal = NSButton(title: "Reveal in Finder", target: self, action: #selector(previewRevealClicked))
            reveal.bezelStyle = .rounded
            buttons.addArrangedSubview(reveal)
        }
        if item.kind == "image", let ocr = item.ocrText, !ocr.isEmpty {
            let copyTextBtn = NSButton(title: "Copy Text", target: self, action: #selector(previewCopyTextClicked))
            copyTextBtn.bezelStyle = .rounded
            buttons.addArrangedSubview(copyTextBtn)
            let pasteTextBtn = NSButton(title: "Paste as Text", target: self, action: #selector(previewPasteTextClicked))
            pasteTextBtn.bezelStyle = .rounded
            buttons.addArrangedSubview(pasteTextBtn)
        }
        if item.kind == "text" {
            let save = NSButton(title: "Save changes", target: self, action: #selector(previewSaveClicked))
            save.bezelStyle = .rounded
            buttons.addArrangedSubview(save)
        }
        stack.addArrangedSubview(buttons)
        return content
    }

    private func previewItem() -> ClipItem? {
        guard let id = previewItemID else { return nil }
        return store.items.first { $0.id == id }
    }

    @objc func previewPasteClicked() {
        guard let item = previewItem() else { return }
        previewWindow?.orderOut(nil)
        pasteBack(item)
    }

    @objc func previewCopyClicked() {
        guard let item = previewItem() else { return }
        copyBack(item)
    }

    @objc func previewCopyTextClicked() {
        guard let item = previewItem(), let ocr = item.ocrText else { return }
        copyText(ocr, item: item)
    }

    @objc func previewPasteTextClicked() {
        guard let item = previewItem(), let ocr = item.ocrText else { return }
        previewWindow?.orderOut(nil)
        pasteText(ocr)
    }

    @objc func previewRevealClicked() {
        guard let item = previewItem(), let path = item.filePath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    // Insert text into the Preview editor at the cursor
    // (roadmap #8), through the text view's own change
    // path so undo sees an ordinary edit.
    func insertIntoPreviewEditor(_ s: String) {
        guard let tv = previewTextView else { return }
        let range = tv.selectedRange()
        if tv.shouldChangeText(in: range, replacementString: s) {
            tv.replaceCharacters(in: range, with: s)
            tv.didChangeText()
        }
        previewWindow?.makeFirstResponder(tv)
    }

    @objc func previewInsertPlaceholder(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue else { return }
        insertIntoPreviewEditor("{\(name)}")
    }

    @objc func previewInsertCustomPlaceholder(_ sender: NSButton) {
        let alert = NSAlert()
        alert.messageText = "Custom placeholder"
        alert.informativeText = "Name it with letters, digits and underscores. You'll be asked for its value each time you paste this snippet — or give it a default, and the fill-in field starts with that."
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 58))
        let field = NSTextField(frame: NSRect(x: 0, y: 34, width: 240, height: 24))
        field.placeholderString = "Name — e.g. clientName"
        container.addSubview(field)
        let defaultField = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        defaultField.placeholderString = "Default (optional) — e.g. Toronto"
        container.addSubview(defaultField)
        alert.accessoryView = container
        alert.addButton(withTitle: "Insert")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultValue = defaultField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        // A default lives inside the braces, so it can't
        // carry braces of its own (the shared grammar).
        guard snippetPlaceholderNameIsValid(name),
              !defaultValue.contains("{"), !defaultValue.contains("}") else { return }
        insertIntoPreviewEditor(defaultValue.isEmpty ? "{\(name)}" : "{\(name):\(defaultValue)}")
    }

    @objc func previewSaveClicked() {
        guard let id = previewItemID, let textView = previewTextView,
              let idx = store.items.firstIndex(where: { $0.id == id }) else { return }
        let newText = textView.string
        guard newText != store.items[idx].text else { previewWindow?.orderOut(nil); return }
        let wasLink = isLinkItem(store.items[idx])
        let wasSecret = store.items[idx].isSecret
        store.items[idx].text = newText
        // The edit replaces what search matches (perf audit
        // F3): rebuild the haystack so the clip stops
        // matching its old text and starts matching the new.
        store.items[idx].refreshSearchHaystack()
        // The edit also re-runs secret detection (v2.20.0):
        // new text can make the clip a secret, or stop it
        // being one — gated by the Detect toggle (round 2).
        store.items[idx].refreshSecretFlag(detectionEnabled: store.secretDetectionEnabled)
        // The snippet invariant (roadmap #8): an edit that
        // makes the clip a secret unmarks it — a secret is
        // never a snippet.
        if store.items[idx].isSecret { store.items[idx].isSnippet = false }
        let becameSecret = store.items[idx].isSecret && !wasSecret
        store.touch(id: id)
        if wasLink {
            // The URL may have changed — drop the fetched preview
            // and fetch the new page afresh.
            if let name = store.items[idx].linkImageFile {
                try? FileManager.default.removeItem(at: store.imagesDir.appendingPathComponent(name))
            }
            store.items[idx].linkTitle = nil
            store.items[idx].linkImageFile = nil
            store.items[idx].linkChecked = nil
        }
        store.save()
        if becameSecret {
            // A clip that just became secret may already
            // live in the cloud from its pre-secret life:
            // file its remote deletion explicitly — the
            // ordinary filing path now skips secrets by
            // design (v2.20.0).
            syncEngine.enqueueRemoteDeletion(id)
        } else {
            noteSyncMutation(id)
        }
        refreshList()
        if let updated = store.items.first(where: { $0.id == id }) { enrichLinkIfNeeded(updated) }
        previewWindow?.orderOut(nil)
    }

    // MARK: Card context menu

    // MARK: Quick actions (roadmap #1, v2.8.0)
    //
    // Text transformations, reached from the card's right-click
    // Transform submenu. Each pastes the transformed text via
    // pasteText (panel closes, menu bar flashes as usual); Copy
    // as Markdown Link copies instead and stays, like Copy. The
    // submenu only offers transforms that apply: Pretty JSON
    // appears only when the text parses as JSON and printing it
    // changes it; Extract Links only when the text has a URL.
    // (The pure transforms themselves — extractURLs, prettyJSON,
    // trimmedText — are free functions in the Text helpers
    // section, so tests.swift can cover them.)

    @objc func menuTransformPlain(_ sender: NSMenuItem) { if let i = item(for: sender), let t = i.text { pasteText(t) } }
    @objc func menuTransformUpper(_ sender: NSMenuItem) { if let i = item(for: sender), let t = i.text { pasteText(t.uppercased()) } }
    @objc func menuTransformLower(_ sender: NSMenuItem) { if let i = item(for: sender), let t = i.text { pasteText(t.lowercased()) } }
    @objc func menuTransformTitle(_ sender: NSMenuItem) { if let i = item(for: sender), let t = i.text { pasteText(t.capitalized) } }
    @objc func menuTransformTrim(_ sender: NSMenuItem) { if let i = item(for: sender), let t = i.text { pasteText(trimmedText(t)) } }
    @objc func menuTransformJSON(_ sender: NSMenuItem) { if let i = item(for: sender), let t = i.text, let p = prettyJSON(t) { pasteText(p) } }
    @objc func menuTransformLinks(_ sender: NSMenuItem) { if let i = item(for: sender), let t = i.text { pasteText(extractURLs(t).joined(separator: "\n")) } }
    @objc func menuCopyMarkdown(_ sender: NSMenuItem) {
        if let i = item(for: sender), let t = i.text {
            let url = t.trimmingCharacters(in: .whitespacesAndNewlines)
            let title: String
            if let lt = i.linkTitle, !lt.isEmpty { title = cleanLinkTitle(lt) } else { title = url }
            copyText("[\(title)](\(url))", item: i)
        }
    }

    func cardMenu(for item: ClipItem) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
            mi.target = self
            mi.identifier = NSUserInterfaceItemIdentifier(item.id)
            menu.addItem(mi)
        }
        add("Paste", #selector(menuPaste(_:)))
        add("Copy", #selector(menuCopy(_:)))
        if item.isSecret {
            add(revealedSecretIDs.contains(item.id) ? "Hide secret" : "Reveal secret",
                #selector(menuToggleSecretReveal(_:)))
        }
        if item.kind == "image", let ocr = item.ocrText,
           !ocr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            add("Copy Text", #selector(menuCopyText(_:)))
            add("Paste as Text", #selector(menuPasteText(_:)))
        }
        if item.kind == "color" {
            add("Copy as RGB", #selector(menuCopyRGB(_:)))
            add("Copy as HSL", #selector(menuCopyHSL(_:)))
        }
        if item.kind == "text", let text = item.text, !text.isEmpty {
            let transformItem = NSMenuItem(title: "Transform", action: nil, keyEquivalent: "")
            let tsub = NSMenu()
            func tadd(_ title: String, _ action: Selector) {
                let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
                mi.target = self
                mi.identifier = NSUserInterfaceItemIdentifier(item.id)
                tsub.addItem(mi)
            }
            tadd("Paste as Plain Text", #selector(menuTransformPlain(_:)))
            tadd("Paste UPPERCASE", #selector(menuTransformUpper(_:)))
            tadd("Paste lowercase", #selector(menuTransformLower(_:)))
            tadd("Paste Title Case", #selector(menuTransformTitle(_:)))
            tadd("Paste Trimmed", #selector(menuTransformTrim(_:)))
            if prettyJSON(text) != nil { tadd("Paste Pretty JSON", #selector(menuTransformJSON(_:))) }
            if !extractURLs(text).isEmpty { tadd("Paste Extracted Links", #selector(menuTransformLinks(_:))) }
            transformItem.submenu = tsub
            menu.addItem(transformItem)
            if isLinkItem(item) {
                add("Copy as Markdown Link", #selector(menuCopyMarkdown(_:)))
            }
        }
        add("Preview / Edit…", #selector(menuPreview(_:)))
        menu.addItem(NSMenuItem.separator())
        add(item.pinned ? "Unpin" : "Pin", #selector(menuPin(_:)))
        // Snippets (roadmap #8): text clips only — a link
        // clip IS a text clip here, so it is covered — and
        // never a secret: secrets don't sync, and a
        // snippet's whole point is a template that travels
        // and gets pasted, not a masked one-shot.
        if item.kind == "text", !item.isSecret {
            add(item.isSnippet ? "Unmark as Snippet" : "Mark as Snippet", #selector(menuSnippet(_:)))
        }
        let boardItem = NSMenuItem(title: "Move to Board", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let none = NSMenuItem(title: "No board", action: #selector(boardChosen(_:)), keyEquivalent: "")
        none.target = self
        none.identifier = NSUserInterfaceItemIdentifier(item.id)
        none.representedObject = nil as String?
        sub.addItem(none)
        for name in store.boards {
            let mi = NSMenuItem(title: name, action: #selector(boardChosen(_:)), keyEquivalent: "")
            mi.target = self
            mi.identifier = NSUserInterfaceItemIdentifier(item.id)
            mi.representedObject = name
            sub.addItem(mi)
        }
        sub.addItem(NSMenuItem.separator())
        let newB = NSMenuItem(title: "New board…", action: #selector(newBoardChosen(_:)), keyEquivalent: "")
        newB.target = self
        newB.identifier = NSUserInterfaceItemIdentifier(item.id)
        sub.addItem(newB)
        boardItem.submenu = sub
        menu.addItem(boardItem)
        add("Add to Paste Stack", #selector(menuStack(_:)))
        menu.addItem(NSMenuItem.separator())
        add("Delete", #selector(menuDelete(_:)))
        return menu
    }

    // Secret reveal (v2.20.0 round 2): flip one clip's
    // membership in the session reveal set and rebuild —
    // the rebuild re-renders that card from the pure
    // secretDisplayPreview, masked or plain.
    func toggleSecretReveal(id: String) {
        if revealedSecretIDs.contains(id) {
            revealedSecretIDs.remove(id)
        } else {
            revealedSecretIDs.insert(id)
        }
        refreshList()
    }

    @objc func menuToggleSecretReveal(_ sender: NSMenuItem) { if let i = item(for: sender) { toggleSecretReveal(id: i.id) } }
    @objc func secretRevealClicked(_ sender: NSButton) { if let f = item(for: sender) { toggleSecretReveal(id: f.id) } }

    @objc func menuPaste(_ sender: NSMenuItem) { if let i = item(for: sender) { pasteBack(i) } }
    @objc func menuCopy(_ sender: NSMenuItem) { if let i = item(for: sender) { copyBack(i, dismissPanel: true) } }
    @objc func menuCopyText(_ sender: NSMenuItem) { if let i = item(for: sender), let ocr = i.ocrText { copyText(ocr, item: i) } }
    @objc func menuCopyRGB(_ sender: NSMenuItem) { if let i = item(for: sender), let hex = i.text, let c = colorFromHex(hex) { copyText(rgbString(from: c), item: i) } }
    @objc func menuCopyHSL(_ sender: NSMenuItem) { if let i = item(for: sender), let hex = i.text, let c = colorFromHex(hex) { copyText(hslString(from: c), item: i) } }
    @objc func menuPasteText(_ sender: NSMenuItem) { if let i = item(for: sender), let ocr = i.ocrText { pasteText(ocr) } }
    @objc func menuPreview(_ sender: NSMenuItem) { if let i = item(for: sender) { openPreview(for: i) } }
    @objc func menuPin(_ sender: NSMenuItem) { if let i = item(for: sender) { togglePin(id: i.id) } }
    @objc func menuSnippet(_ sender: NSMenuItem) { if let i = item(for: sender) { toggleSnippet(id: i.id) } }
    @objc func menuStack(_ sender: NSMenuItem) {
        if let f = item(for: sender), !stackIDs.contains(f.id) { stackIDs.append(f.id) }
        refreshList()
    }
    @objc func menuDelete(_ sender: NSMenuItem) {
        if let f = item(for: sender) { store.remove(f); store.save(); noteSyncMutation(f.id) }
        refreshList()
    }

    func togglePin(id: String) {
        guard let idx = store.items.firstIndex(where: { $0.id == id }) else { return }
        store.items[idx].pinned.toggle()
        store.touch(id: id)
        store.items.sort { a, b in
            if a.pinned != b.pinned { return a.pinned && !b.pinned }
            return a.createdAt > b.createdAt
        }
        store.save()
        noteSyncMutation(id)
        refreshList()
    }

    // Mark/unmark a clip as a snippet (roadmap #8): the
    // Pin pattern minus the re-sort — snippet-ness doesn't
    // order the feed, it only filters (the board popup's
    // Snippets view) and changes what Paste does. The
    // guard refuses to MARK a secret (the menu doesn't
    // offer it either); unmarking is always allowed. The
    // invariant "a secret is never a snippet" is enforced
    // where a clip can BECOME secret — edit save and the
    // sync wire mapping clear the flag there — so this
    // toggle never has to reason about it beyond the
    // marking refusal.
    func toggleSnippet(id: String) {
        guard let idx = store.items.firstIndex(where: { $0.id == id }) else { return }
        if store.items[idx].isSecret && !store.items[idx].isSnippet { return }
        store.items[idx].isSnippet.toggle()
        store.touch(id: id)
        store.save()
        noteSyncMutation(id)
        refreshList()
    }

    // MARK: Panel UI

    func buildPanel() {
        panel = BorderlessWindow(contentRect: defaultPanelFrame(),
                                 styleMask: [.borderless],
                                 backing: .buffered, defer: false)
        panel.title = "ClipKeep"
        // Fully borderless panel (v2.10.0, Femi's pick B from the
        // mock — supersedes v2.9.2's hidden chrome on a titled
        // window). No title bar at all: the ~28pt strip is
        // reclaimed (the search row's safe-area anchor collapses
        // to the top edge), and the app rounds its own corners on
        // the content layer below, since borderless windows are
        // square by default. BorderlessWindow restores key status
        // so search focus, the key monitor and click-away
        // auto-hide behave exactly as they did when titled. The
        // panel was never movable or resizable anyway (v2.9.1's
        // fixed frame), so nothing else is lost; the name lives
        // in the ••• menu header ("ClipKeep v…") and Settings.
        panel.hasShadow = true
        panel.appearance = NSAppearance(named: .aqua)   // Paste-style light look
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.isMovable = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        // The panel's frame is FIXED (v2.9.1, Femi's direction:
        // full screen width, always, non-negotiable). It is not
        // resizable (no .resizable in the mask), not movable, and
        // its size is pinned by applyFixedPanelFrame(), which runs
        // at the end of buildPanel and again on every show. Nothing
        // is persisted: earlier builds saved a validated frame to
        // UserDefaults, but a Stage Manager clamp (~87% width)
        // could still be saved whenever the height differed from
        // the default, and the panel then restored narrow forever
        // (Femi's Nov 17 Loom). A fixed frame has nothing to save.
        NotificationCenter.default.addObserver(self, selector: #selector(screenParametersChanged),
                                               name: NSApplication.didChangeScreenParametersNotification,
                                               object: nil)

        // Frosted vibrancy background (v2.3.1, Femi's pick from the
        // mock: Warm Tint). An NSVisualEffectView replaces the flat
        // light-grey layer: the desktop blurs through the panel,
        // and a translucent cream overlay gives it Paste's warmth.
        // The tint is added first, so every control sits above it.
        let content = NSVisualEffectView()
        content.material = .hudWindow
        content.blendingMode = .behindWindow
        content.state = .active
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.contentView = content
        // Rounded corners (v2.10.0): a borderless window is
        // square, so the effect view's layer rounds and clips
        // everything the panel draws; the window's shadow follows
        // the clipped shape. Radius 16 since v2.11.0 — 12 read
        // slightly tight at full-screen width, and current macOS
        // panels use the larger radius. The hairline edge border
        // is set in applyTheme, where the theme (and therefore
        // the right border colour) is known.
        content.wantsLayer = true
        content.layer?.cornerRadius = 16
        content.layer?.masksToBounds = true

        tintView = NSView()
        tintView.wantsLayer = true
        tintView.layer?.backgroundColor = NSColor(red: 0.98, green: 0.945, blue: 0.87, alpha: 0.45).cgColor
        tintView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(tintView)
        NSLayoutConstraint.activate([
            tintView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            tintView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            tintView.topAnchor.constraint(equalTo: content.topAnchor),
            tintView.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        searchField = NSSearchField()
        searchField.placeholderString = "Search history, apps, text inside images…"
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(searchField)

        // Pill tabs (v2.4.0 button overhaul): SF Symbol icon +
        // title + live count per type, accent indicator sliding
        // under the selection. Replaces the segmented control.
        pillTabs = PillTabsView(types: [
            (type: "all", title: "All", symbol: "square.grid.2x2"),
            (type: "text", title: "Text", symbol: "text.alignleft"),
            (type: "link", title: "Links", symbol: "link"),
            (type: "image", title: "Images", symbol: "photo"),
            (type: "file", title: "Files", symbol: "doc"),
            (type: "color", title: "Colours", symbol: "paintpalette")
        ])
        pillTabs.onChange = { [weak self] in self?.filterChanged() }
        // Reopen on the tab used last time (remembered across
        // relaunches); All on first run.
        let savedType = UserDefaults.standard.string(forKey: "ClipKeepTypeFilter") ?? "all"
        pillTabs.select(type: typeFilters.contains(savedType) ? savedType : "all", animate: false)
        content.addSubview(pillTabs)

        // The filter dropdowns sit borderless inside matching
        // ToolbarShells — one button system (v2.4.0).
        boardPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        boardPopup.isBordered = false
        boardPopup.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        boardPopup.target = self
        boardPopup.action = #selector(filterChanged)
        let boardShell = ToolbarShell(popup: boardPopup)
        content.addSubview(boardShell)

        appPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        appPopup.isBordered = false
        appPopup.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        appPopup.target = self
        appPopup.action = #selector(filterChanged)
        let appShell = ToolbarShell(popup: appPopup)
        content.addSubview(appShell)

        recencyPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        recencyPopup.isBordered = false
        recencyPopup.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        for (title, days) in [("All time", 0), ("Today", -1), ("Last 7 days", 7), ("Last 30 days", 30)] {
            let mi = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            mi.representedObject = days
            recencyPopup.menu?.addItem(mi)
        }
        recencyPopup.target = self
        recencyPopup.action = #selector(filterChanged)
        let recencyShell = ToolbarShell(popup: recencyPopup)
        content.addSubview(recencyShell)

        // Colours-only sort choice: recency (the default) or by
        // hue. Hidden on every other tab — refreshList toggles
        // its shell.
        sortPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        sortPopup.isBordered = false
        sortPopup.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        for (title, value) in [("Recent first", "recency"), ("Sort by hue", "hue")] {
            let mi = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            mi.representedObject = value
            sortPopup.menu?.addItem(mi)
        }
        if UserDefaults.standard.string(forKey: "ClipKeepColorSort") == "hue" {
            sortPopup.selectItem(at: 1)
        }
        sortPopup.target = self
        sortPopup.action = #selector(sortChanged)
        sortShell = ToolbarShell(popup: sortPopup)
        sortShell.isHidden = true
        content.addSubview(sortShell)
        toolbarShells = [boardShell, appShell, recencyShell, sortShell]

        // Second filter row: board / source app / recency / sort,
        // each in its toolbar shell.
        let filterBar = NSStackView(views: [boardShell, appShell, recencyShell, sortShell])
        filterBar.orientation = .horizontal
        filterBar.spacing = 8
        filterBar.heightAnchor.constraint(equalToConstant: 28).isActive = true
        filterBar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(filterBar)

        // Paste Stack bar (visible only while the stack has items).
        stackLabel = NSTextField(labelWithString: "")
        stackLabel.font = NSFont.systemFont(ofSize: 12)
        let pasteNextButton = NSButton(title: "Paste next", target: self, action: #selector(pasteNextClicked))
        pasteNextButton.bezelStyle = .rounded
        pasteNextButton.controlSize = .small
        let clearStackButton = NSButton(title: "Clear stack", target: self, action: #selector(clearStackClicked))
        clearStackButton.bezelStyle = .rounded
        clearStackButton.controlSize = .small
        stackBar = NSStackView(views: [stackLabel, pasteNextButton, clearStackButton])
        stackBar.orientation = .horizontal
        stackBar.spacing = 8
        stackBar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stackBar)

        scrollView = NSScrollView()
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = false
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scrollView)

        // Right-edge scroll fade (v2.11.0): a gradient overlay on
        // the feed's right edge, shown only while more cards sit
        // off-screen that way. PassthroughView — it never takes
        // clicks meant for the cards or the scroller beneath it.
        scrollFade = PassthroughView()
        scrollFade.wantsLayer = true
        let fadeGradient = CAGradientLayer()
        fadeGradient.startPoint = NSPoint(x: 0, y: 0.5)
        fadeGradient.endPoint = NSPoint(x: 1, y: 0.5)
        scrollFade.layer = fadeGradient
        scrollFade.translatesAutoresizingMaskIntoConstraints = false
        scrollFade.isHidden = true
        content.addSubview(scrollFade)
        NSLayoutConstraint.activate([
            scrollFade.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            scrollFade.topAnchor.constraint(equalTo: scrollView.topAnchor),
            scrollFade.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
            scrollFade.widthAnchor.constraint(equalToConstant: 56)
        ])
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrollPositionChanged),
                                               name: NSView.boundsDidChangeNotification,
                                               object: scrollView.contentView)

        // Flipped to match the document view — see FlippedStackView.
        listStack = FlippedStackView()
        listStack.orientation = .horizontal
        listStack.alignment = .top
        listStack.spacing = Self.spaceCardGap
        listStack.translatesAutoresizingMaskIntoConstraints = false

        let clipView = FlippedView()
        feedClipView = clipView
        // This opt-out was missing in every build up to 2.2.1: the
        // document view kept its autoresizing constraints and
        // fought the Auto Layout ones, and AppKit broke a
        // different constraint on each launch — the list came out
        // as a ~60pt strip, zero-height (empty panel), or
        // squished into a corner, while capture worked throughout.
        clipView.translatesAutoresizingMaskIntoConstraints = false
        clipView.addSubview(listStack)
        scrollView.documentView = clipView
        NSLayoutConstraint.activate([
            listStack.leadingAnchor.constraint(equalTo: clipView.leadingAnchor, constant: Self.spaceFeedInset),
            listStack.trailingAnchor.constraint(equalTo: clipView.trailingAnchor, constant: -Self.spaceFeedInset),
            listStack.topAnchor.constraint(equalTo: clipView.topAnchor, constant: Self.spaceFeedInset),
            // Equality, not ≤: the document view's height must be
            // driven by the stack's content height. With ≤ the
            // solver was free to collapse the document view to zero
            // height, and every row was clipped away — the panel
            // looked empty while the history on disk was full.
            listStack.bottomAnchor.constraint(equalTo: clipView.bottomAnchor, constant: -Self.spaceFeedInset),
            // Horizontal feed: the document view's WIDTH is driven
            // by the cards laid out along it. Its HEIGHT comes from
            // the tallest card, via the stack's top+bottom pins
            // above — deliberately NOT pinned to the viewport. With
            // the viewport pin, a tall panel left the card row
            // sitting low under a large empty area (still visible
            // in Femi's Nov 17 size Loom after v2.3.1). A flipped
            // document view shorter than the viewport anchors to
            // the top, so the cards hug the top and the frosted
            // background shows beneath them.
            clipView.widthAnchor.constraint(greaterThanOrEqualTo: scrollView.contentView.widthAnchor)
        ])

        // Designed empty state (v2.16.0, design C — Femi's pick
        // from the Nov 18 mocks): the app logo, the headline
        // "Your clipboard, remembered", and three getting-
        // started hint rows with keycap chips. refreshList
        // switches the content by mode — a tab/search view with
        // no matches swaps the headline and drops the hints.
        // Replaces the single grey label that stood here before.
        let emptyIcon = NSImageView()
        emptyIcon.image = NSApp.applicationIconImage
        emptyIcon.imageScaling = .scaleProportionallyUpOrDown
        emptyIcon.widthAnchor.constraint(equalToConstant: 60).isActive = true
        emptyIcon.heightAnchor.constraint(equalToConstant: 60).isActive = true

        emptyHeadline = NSTextField(labelWithString: "Your clipboard, remembered")
        emptyHeadline.font = NSFont.systemFont(ofSize: 17, weight: .semibold)
        emptyHeadline.textColor = .labelColor
        emptyHeadline.alignment = .center

        emptySubtext = NSTextField(labelWithString: "")
        emptySubtext.font = NSFont.systemFont(ofSize: 12.5)
        emptySubtext.textColor = .secondaryLabelColor
        emptySubtext.alignment = .center
        emptySubtext.maximumNumberOfLines = 3

        // One hint row: a fixed-width keycap chip + one line.
        func hintRow(_ chip: String, _ text: String) -> NSStackView {
            let chipLabel = NSTextField(labelWithString: chip)
            chipLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
            chipLabel.alignment = .center
            chipLabel.translatesAutoresizingMaskIntoConstraints = false
            let chipView = NSView()
            chipView.wantsLayer = true
            chipView.layer?.cornerRadius = 6
            chipView.translatesAutoresizingMaskIntoConstraints = false
            chipView.widthAnchor.constraint(equalToConstant: 64).isActive = true
            chipView.heightAnchor.constraint(equalToConstant: 24).isActive = true
            chipView.addSubview(chipLabel)
            chipLabel.centerXAnchor.constraint(equalTo: chipView.centerXAnchor).isActive = true
            chipLabel.centerYAnchor.constraint(equalTo: chipView.centerYAnchor).isActive = true
            emptyChips.append((view: chipView, label: chipLabel))
            let label = NSTextField(labelWithString: text)
            label.font = NSFont.systemFont(ofSize: 12.5)
            label.textColor = .secondaryLabelColor
            let row = NSStackView(views: [chipView, label])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 12
            return row
        }
        emptyHints = NSStackView(views: [
            hintRow("copy", "Anything you copy is kept here automatically"),
            hintRow("⌘⇧V", "Open ClipKeep from anywhere"),
            hintRow("⌘1–9", "Paste a recent clip straight back")
        ])
        emptyHints.orientation = .vertical
        emptyHints.alignment = .leading
        emptyHints.spacing = 10

        let emptyStack = NSStackView(views: [emptyIcon, emptyHeadline, emptySubtext, emptyHints])
        emptyStack.orientation = .vertical
        emptyStack.alignment = .centerX
        emptyStack.spacing = 12
        emptyStack.setCustomSpacing(16, after: emptyIcon)
        emptyStack.setCustomSpacing(18, after: emptyHeadline)
        emptyStateView = emptyStack
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(emptyStateView)

        // Paste-style overflow menu: everything that used to live
        // in a footer button row (pause, history limit, excluded
        // apps, clear, quit — plus the version) sits behind one
        // "•••" button beside the search field, leaving the panel
        // to the cards.
        overflowButton = HoverButton(frame: .zero)
        overflowButton.title = ""
        if let img = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "More actions") {
            overflowButton.image = img.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
        }
        overflowButton.imagePosition = .imageOnly
        overflowButton.target = self
        overflowButton.action = #selector(showOverflowMenu(_:))
        overflowButton.normalBG = NSColor(white: 1, alpha: 0.55)
        overflowButton.hoverBG = NSColor(white: 1, alpha: 0.85)
        overflowButton.pressedBG = NSColor(white: 0, alpha: 0.10)
        overflowButton.chromeCornerRadius = 16
        overflowButton.chromeBorderColor = NSColor(white: 0, alpha: 0.10)
        overflowButton.toolTip = "More actions"
        overflowButton.setAccessibilityLabel("More actions")
        overflowButton.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(overflowButton)

        // Account avatar (v2.18.0): the Sync view's tab, at
        // the right end of the search row, before the •••
        // button. Signed in it carries the account's initial
        // on brand orange; signed out, a greyed person glyph.
        // A status dot rides its corner (green = signed in and
        // sync on, grey = signed out or sync off, amber = auth
        // error) and a blue ring marks it while the Sync view
        // is open. refreshAvatarButton owns the states.
        avatarButton = HoverButton(frame: .zero)
        avatarButton.title = ""
        avatarButton.target = self
        avatarButton.action = #selector(avatarClicked)
        avatarButton.chromeCornerRadius = 16
        avatarButton.baseTint = .white
        // Fire on mouse-down (v2.18.1): the toggle is a tab
        // switch, and waiting for mouse-up read as lag (delay
        // finding F3). HoverButton's press chrome still runs;
        // only the action's timing moves.
        _ = avatarButton.sendAction(on: .leftMouseDown)
        avatarButton.toolTip = "Account & Sync"
        avatarButton.setAccessibilityLabel("Account and sync")
        avatarButton.translatesAutoresizingMaskIntoConstraints = false
        // The face lives on its own disc (v2.19.2): the
        // button's layer painted the signed-in initial as a
        // true circle but the signed-out wash as a wider
        // rounded rect — same button, two shapes (Femi's
        // screenshots, Nov 25). The disc is a separate view
        // pinned to a fixed 32×32 centre, so both states get
        // literally the same circle; the button keeps the
        // click, the open-state ring and the hover hook, with
        // its own background clear.
        avatarButton.normalBG = .clear
        avatarButton.hoverBG = .clear
        avatarButton.pressedBG = .clear
        avatarButton.onChromeRefresh = { [weak self] in self?.paintAvatarFace() }
        content.addSubview(avatarButton)

        avatarDisc = PassthroughView()
        avatarDisc.wantsLayer = true
        avatarDisc.layer?.cornerRadius = 16
        avatarDisc.translatesAutoresizingMaskIntoConstraints = false
        avatarButton.addSubview(avatarDisc)

        avatarGlyph = PassthroughImageView()
        avatarGlyph.image = NSImage(systemSymbolName: "person.fill", accessibilityDescription: "Account")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        avatarGlyph.contentTintColor = .white
        avatarGlyph.translatesAutoresizingMaskIntoConstraints = false
        avatarButton.addSubview(avatarGlyph)

        avatarInitial = PassthroughLabel(labelWithString: "")
        avatarInitial.font = NSFont.systemFont(ofSize: 13, weight: .bold)
        avatarInitial.textColor = .white
        avatarInitial.alignment = .center
        avatarInitial.translatesAutoresizingMaskIntoConstraints = false
        avatarButton.addSubview(avatarInitial)

        NSLayoutConstraint.activate([
            avatarDisc.centerXAnchor.constraint(equalTo: avatarButton.centerXAnchor),
            avatarDisc.centerYAnchor.constraint(equalTo: avatarButton.centerYAnchor),
            avatarDisc.widthAnchor.constraint(equalToConstant: 32),
            avatarDisc.heightAnchor.constraint(equalToConstant: 32),
            avatarGlyph.centerXAnchor.constraint(equalTo: avatarButton.centerXAnchor),
            avatarGlyph.centerYAnchor.constraint(equalTo: avatarButton.centerYAnchor),
            avatarInitial.centerXAnchor.constraint(equalTo: avatarButton.centerXAnchor),
            avatarInitial.centerYAnchor.constraint(equalTo: avatarButton.centerYAnchor)
        ])

        // The dot is a 10pt badge centred on the button's
        // corner arc (v2.18.1): at 10pt with its edge flush to
        // the button's corner, its centre sits ~5pt in — the
        // arc of the 32pt circle passes ~4.7pt in — so the
        // badge straddles the curve instead of denting it
        // (the "skewered" screenshot). Its ring colour is set
        // in refreshAvatarButton, keyed to the backdrop.
        avatarDot = PassthroughView()
        avatarDot.wantsLayer = true
        avatarDot.layer?.cornerRadius = 5
        avatarDot.layer?.borderWidth = 2
        avatarDot.translatesAutoresizingMaskIntoConstraints = false
        avatarButton.addSubview(avatarDot)
        NSLayoutConstraint.activate([
            avatarDot.trailingAnchor.constraint(equalTo: avatarButton.trailingAnchor),
            avatarDot.bottomAnchor.constraint(equalTo: avatarButton.bottomAnchor),
            avatarDot.widthAnchor.constraint(equalToConstant: 10),
            avatarDot.heightAnchor.constraint(equalToConstant: 10)
        ])

        // Update strip (v2.6.0): pinned under the search row.
        // Hidden (height 0) unless an update is available, an
        // install is running, or a transient message shows.
        updateStrip = NSView()
        updateStrip.wantsLayer = true
        updateStrip.layer?.cornerRadius = 9
        updateStrip.translatesAutoresizingMaskIntoConstraints = false
        updateStrip.isHidden = true
        content.addSubview(updateStrip)

        updateStripLabel = NSTextField(labelWithString: "")
        updateStripLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        updateStripLabel.translatesAutoresizingMaskIntoConstraints = false
        updateStrip.addSubview(updateStripLabel)

        updateInstallButton = NSButton(title: "Install", target: self, action: #selector(updateInstallClicked))
        updateInstallButton.bezelStyle = .rounded
        updateInstallButton.controlSize = .small
        updateInstallButton.translatesAutoresizingMaskIntoConstraints = false
        updateStrip.addSubview(updateInstallButton)

        updateLaterButton = NSButton(title: "Later", target: self, action: #selector(updateLaterClicked))
        updateLaterButton.bezelStyle = .inline
        updateLaterButton.isBordered = false
        updateLaterButton.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        updateLaterButton.translatesAutoresizingMaskIntoConstraints = false
        updateStrip.addSubview(updateLaterButton)

        updateDismissButton = NSButton(title: "✕", target: self, action: #selector(updateDismissClicked))
        updateDismissButton.bezelStyle = .inline
        updateDismissButton.isBordered = false
        updateDismissButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        updateDismissButton.toolTip = "Dismiss"
        updateDismissButton.setAccessibilityLabel("Dismiss")
        updateDismissButton.translatesAutoresizingMaskIntoConstraints = false
        updateStrip.addSubview(updateDismissButton)

        updateProgress = NSProgressIndicator()
        updateProgress.style = .bar
        updateProgress.isIndeterminate = false
        updateProgress.minValue = 0
        updateProgress.maxValue = 100
        updateProgress.translatesAutoresizingMaskIntoConstraints = false
        updateProgress.isHidden = true
        updateStrip.addSubview(updateProgress)

        updateProgressLabel = NSTextField(labelWithString: "")
        updateProgressLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        updateProgressLabel.translatesAutoresizingMaskIntoConstraints = false
        updateProgressLabel.isHidden = true
        updateStrip.addSubview(updateProgressLabel)

        NSLayoutConstraint.activate([
            // Borderless since v2.10.0, so the safe area starts at
            // the panel's top edge; the search row's top gap is
            // the stored panelTopConstraint (created below), not
            // part of this array. (On the old titled
            // full-size-content window this anchor kept the field
            // out from under the title bar.)
            searchField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.spaceMargin),
            searchField.trailingAnchor.constraint(equalTo: avatarButton.leadingAnchor, constant: -8),

            avatarButton.trailingAnchor.constraint(equalTo: overflowButton.leadingAnchor, constant: -8),
            avatarButton.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            avatarButton.widthAnchor.constraint(equalToConstant: 32),
            avatarButton.heightAnchor.constraint(equalToConstant: 32),

            overflowButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.spaceMargin),
            overflowButton.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            overflowButton.widthAnchor.constraint(equalToConstant: 32),
            overflowButton.heightAnchor.constraint(equalToConstant: 32),

            // The tab row and the filter row are centered as
            // groups (Femi's Nov 17 Loom: left-aligned, they sat
            // in the panel's left third with empty space to the
            // right). The leading floor keeps a narrow panel from
            // pushing them off the left edge.
            updateStrip.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 12),
            updateStrip.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.spaceMargin),
            updateStrip.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.spaceMargin),
            updateStripLabel.leadingAnchor.constraint(equalTo: updateStrip.leadingAnchor, constant: 12),
            updateStripLabel.centerYAnchor.constraint(equalTo: updateStrip.centerYAnchor),
            updateStripLabel.trailingAnchor.constraint(lessThanOrEqualTo: updateInstallButton.leadingAnchor, constant: -8),
            updateInstallButton.trailingAnchor.constraint(equalTo: updateLaterButton.leadingAnchor, constant: -6),
            updateInstallButton.centerYAnchor.constraint(equalTo: updateStrip.centerYAnchor),
            updateLaterButton.trailingAnchor.constraint(equalTo: updateDismissButton.leadingAnchor, constant: -4),
            updateLaterButton.centerYAnchor.constraint(equalTo: updateStrip.centerYAnchor),
            updateDismissButton.trailingAnchor.constraint(equalTo: updateStrip.trailingAnchor, constant: -8),
            updateDismissButton.centerYAnchor.constraint(equalTo: updateStrip.centerYAnchor),
            updateProgress.leadingAnchor.constraint(equalTo: updateStripLabel.trailingAnchor, constant: 10),
            updateProgress.centerYAnchor.constraint(equalTo: updateStrip.centerYAnchor),
            updateProgress.widthAnchor.constraint(equalToConstant: 130),
            updateProgressLabel.leadingAnchor.constraint(equalTo: updateProgress.trailingAnchor, constant: 8),
            updateProgressLabel.centerYAnchor.constraint(equalTo: updateStrip.centerYAnchor),
            pillTabs.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            pillTabs.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: Self.spaceMargin),
            pillTabs.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -Self.spaceMargin),

            filterBar.topAnchor.constraint(equalTo: pillTabs.bottomAnchor, constant: Self.spaceRowGap),
            filterBar.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            filterBar.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: Self.spaceMargin),
            filterBar.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -Self.spaceMargin),

            stackBar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.spaceMargin),
            stackBar.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -Self.spaceMargin),

            scrollView.topAnchor.constraint(equalTo: stackBar.bottomAnchor, constant: 12),
            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.spaceMargin - Self.spaceFeedInset),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -(Self.spaceMargin - Self.spaceFeedInset)),
            // Floors so the content's fitting size can never collapse
            // the window: in 2.0.x the old rows' fitting width was
            // ~60pt and AppKit's constraint-based window sizing shrank
            // the panel to a strip on the first layout pass.
            scrollView.widthAnchor.constraint(greaterThanOrEqualToConstant: 420),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 200),

            emptyStateView.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyStateView.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyStateView.widthAnchor.constraint(lessThanOrEqualTo: scrollView.widthAnchor, constant: -48)
        ])

        // Stored so the strip can open/close by changing two
        // constants: strip height 0/34, tab-row gap 8 (v2.15.0).
        updateStripHeight = updateStrip.heightAnchor.constraint(equalToConstant: 0)
        updateStripHeight.isActive = true
        tabsTopConstraint = pillTabs.topAnchor.constraint(equalTo: updateStrip.bottomAnchor, constant: 8)
        tabsTopConstraint.isActive = true

        // Stored for the vertical balancing (v2.15.0): the
        // search row's top gap and the feed's bottom gap start
        // at the margin and are then centred by measurement —
        // see centerPanelContent().
        panelTopConstraint = searchField.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor, constant: Self.spaceMargin)
        panelTopConstraint.isActive = true
        panelBottomConstraint = scrollView.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Self.spaceMargin)
        panelBottomConstraint.isActive = true

        // Stored for the Paste Stack collapse (v2.15.4): with an
        // empty stack the bar takes no height and no top gap, so
        // the feed starts 24pt below the filter row instead of
        // reserving ~44pt for a bar that isn't visible. The stack
        // starts empty, hence the collapsed initial state;
        // refreshList keeps both in sync with stackIDs.
        stackBarTopConstraint = stackBar.topAnchor.constraint(equalTo: filterBar.bottomAnchor, constant: 0)
        stackBarTopConstraint.isActive = true
        stackBarZeroHeight = stackBar.heightAnchor.constraint(equalToConstant: 0)
        stackBarZeroHeight.isActive = true

        // The Sync view (v2.18.0) is built last so it layers
        // above the feed it swaps with; it starts hidden.
        buildSyncView(in: content)

        // Apply the saved theme (Warm Tint on first run); this
        // also does the first refreshList with themed cards.
        let savedThemeID = UserDefaults.standard.string(forKey: "ClipKeepTheme") ?? "warm"
        applyTheme(panelThemes.first { $0.id == savedThemeID } ?? panelThemes[0], persist: false)
        applyFixedPanelFrame()
    }

    // MARK: Panel frame — fixed full-width strip (v2.9.1)

    // MARK: Panel spacing (v2.15.0 — "Roomy", Femi's pick C)

    // One home for the panel's spacing, so the feed, the
    // update strip and the empty state share one geometry and
    // a future tweak is a one-line edit. Picked from the
    // spacing mocks (Nov 18): margins 24, card gap 20, card
    // padding 16, looser rows — plus his balance rule, the gap
    // above the search row about equalling the gap below the
    // cards, which centerPanelContent() enforces by
    // measurement on top of these base values.
    static let spaceMargin: CGFloat = 24
    static let spaceCardGap: CGFloat = 20
    static let spaceCardPad: CGFloat = 16
    static let spaceRowGap: CGFloat = 16
    static let spaceFeedInset: CGFloat = 12

    // Balance the panel's vertical spacing (v2.15.0): measure
    // the gap above the search row and the gap below the
    // cards (the feed's visual bottom — the document's height
    // or the viewport's, whichever ends first), then shift
    // both stored constraints so the two gaps meet in the
    // middle. The target is clamped: with one short clip the
    // honest centre would float the search row mid-panel,
    // which reads as broken, not balanced. Called after every
    // list rebuild and strip change; converges in one pass
    // because the content span doesn't change when both
    // constraints move by the same delta.
    func centerPanelContent() {
        guard panel != nil, feedClipView != nil, searchField != nil,
              !listStack.arrangedSubviews.isEmpty,
              let content = panel.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let height = content.bounds.height
        guard height > 0 else { return }
        // Frames are in the content's (y-up) coordinates: the
        // search field's top edge is its maxY; the cards end at
        // the higher of the viewport's bottom and the point
        // the document's height reaches down from its top.
        let topGap = height - searchField.frame.maxY
        let cardsBottom = max(scrollView.frame.minY,
                              scrollView.frame.maxY - feedClipView.frame.height)
        let bottomGap = cardsBottom - content.bounds.minY
        var target = (topGap + bottomGap) / 2
        target = min(max(target, 18), 56)
        let delta = target - topGap
        guard abs(delta) >= 1 else { return }
        panelTopConstraint.constant += delta
        panelBottomConstraint.constant -= delta
    }

    // The default strip height. One constant, three jobs: the
    // panel's initial size, the no-screen fallback, and the one
    // fixed frame applyFixedPanelFrame() enforces. Before this
    // constant (Nov 17 sizing audit) the literal 520 was
    // hard-coded in four places that had to be changed together.
    private let defaultPanelHeight: CGFloat = 520

    // The one and only panel frame: full physical width,
    // defaultPanelHeight tall, sitting on the bottom of the main
    // screen's visible frame (above the Dock). Width and x come
    // from the screen's frame (edge to edge); only the bottom
    // anchor uses the visible frame, so the panel clears the Dock
    // but ignores side reservations like Stage Manager's strip —
    // V5 took the width from the visible frame and opened at ~87%
    // with the whole gap on the left.
    private func defaultPanelFrame() -> NSRect {
        if let screen = NSScreen.main {
            let f = screen.frame, vf = screen.visibleFrame
            // An auto-hidden Dock is NOT excluded from the visible
            // frame, so a bottom-anchored panel sits flush with
            // the screen's bottom edge and the Dock slides in over
            // its bottom strip — since v2.15.3 let a card fill the
            // feed, the tallest card's footer ended up a couple of
            // points from the Dock icons (v2.15.4). The lift (and
            // its clamp) lives in panelOriginY.
            let dock = UserDefaults(suiteName: "com.apple.dock")
            let y = panelOriginY(screenMinY: f.minY, screenMaxY: f.maxY,
                                 visibleMinY: vf.minY,
                                 dockOrientation: dock?.string(forKey: "orientation") ?? "bottom",
                                 dockAutohide: dock?.bool(forKey: "autohide") ?? false,
                                 dockTileSize: dock?.double(forKey: "tilesize") ?? 0,
                                 panelHeight: defaultPanelHeight)
            return NSRect(x: f.minX, y: y, width: f.width, height: defaultPanelHeight)
        }
        return NSRect(x: 0, y: 0, width: 1100, height: defaultPanelHeight)
    }

    // Enforce the fixed frame: pin min/max size to it and set it.
    // Runs at the end of buildPanel, on every show (togglePanel),
    // on display changes, and from Reset Panel Size. Correction
    // deliberately never happens synchronously inside
    // windowDidResize: a setFrame there triggers a layout pass
    // that can resize the window again, and that resize ->
    // setFrame -> layout loop is what made AppKit abort on
    // launch in v2.1.0.
    private func applyFixedPanelFrame() {
        let f = defaultPanelFrame()
        panel.minSize = f.size
        panel.maxSize = f.size
        if panel.frame != f { panel.setFrame(f, display: true) }
        if NSScreen.main == nil { panel.center() }
    }

    @objc private func screenParametersChanged() {
        // A different display has a different full width.
        if panel.isVisible { applyFixedPanelFrame() }
    }

    func windowDidResize(_ notification: Notification) {
        // Deliberately a no-op for the panel (see
        // applyFixedPanelFrame for why no setFrame happens here).
        // The fixed frame is re-applied in togglePanel before
        // every show, so a clamp the window server applies while
        // the panel is open cannot survive the next open.
    }

    // Paste behaviour: the panel is a guest. When it loses key
    // status — the user clicked another app, or activated one from
    // the Dock — it steps aside instead of floating over that app's
    // windows (the Nov 17 "can't open anything else" demo). It
    // stays open when one of our own auxiliary windows (Preview,
    // Excluded Apps) takes key, or while a modal alert is up:
    // those are part of using the panel, not leaving it.
    func windowDidResignKey(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, w === panel, panel.isVisible else { return }
        if NSApp.modalWindow != nil { return }
        if let key = NSApp.keyWindow, (key === previewWindow || key === exclusionsWindow || key === settingsWindow) { return }
        // The panel is stepping aside: revealed secrets
        // re-hide with it (v2.20.0 round 2).
        revealedSecretIDs.removeAll()
        panel.orderOut(nil)
        refreshActivationPolicy()
    }

    func controlTextDidChange(_ obj: Notification) {
        // The snippet fill-in fields (roadmap #8) share
        // this delegate for their live preview; divert them
        // before the search-field path below, which would
        // otherwise schedule a feed rebuild per keystroke
        // typed into the sheet.
        if let field = obj.object as? NSTextField,
           snippetSheetFields.values.contains(field) {
            updateSnippetSheetPreview()
            return
        }
        // Debounced (v2.18.1): refreshList is a full feed
        // rebuild, so typing rebuilt every card per
        // keystroke (delay finding F2). A burst of edits now
        // settles into one rebuild a beat after the last
        // keystroke; the rebuild reads the field's text when
        // it runs, so no keystroke is lost.
        searchDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refreshList() }
        searchDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        // The Settings name field (roadmap #8) writes
        // through when editing ends — Return, Tab, or a
        // click elsewhere — the one save point every exit
        // from the field passes. Every other field taking
        // this delegate (search, the snippet sheet) is
        // ignored here, as before.
        if let field = obj.object as? NSTextField, field === settingsNameField {
            store.snippetName = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    @objc func filterChanged() {
        // Remember the type tab across relaunches. The board/app
        // popups share this action; re-writing the current tab
        // when they change is harmless.
        UserDefaults.standard.set(pillTabs?.selectedType ?? "all",
                                  forKey: "ClipKeepTypeFilter")
        refreshList()
    }

    @objc func sortChanged() {
        UserDefaults.standard.set(sortPopup.selectedItem?.representedObject as? String ?? "recency",
                                  forKey: "ClipKeepColorSort")
        refreshList()
    }

    @objc func limitChosen(_ sender: NSMenuItem) {
        if let value = sender.representedObject as? Int {
            store.historyLimit = value
        }
        refreshList()
    }

    @objc func retentionChosen(_ sender: NSMenuItem) {
        if let value = sender.representedObject as? Int {
            store.retentionDays = value
        }
        refreshList()
    }

    // MARK: Themes

    // Repaint the whole panel in a theme: appearance (the dark
    // themes flip the panel to dark aqua so labels, fields, and
    // menus follow), the vibrancy tint, the pill tabs, the
    // toolbar shells, the overflow button, and — via a list
    // refresh — every card.
    func applyTheme(_ theme: PanelTheme, persist: Bool = true) {
        currentTheme = theme
        if persist {
            UserDefaults.standard.set(theme.id, forKey: "ClipKeepTheme")
        }
        panel?.appearance = NSAppearance(named: theme.dark ? .darkAqua : .aqua)
        // Panel edge (v2.11.0): a hairline border on the content
        // layer, keyed to the theme — white at low alpha on dark
        // themes, black on light ones. A borderless frosted panel
        // otherwise has no defined edge of its own: against a
        // busy or low-contrast wallpaper (Femi's Nov 18
        // screenshot) the outline, the bottom edge especially,
        // all but disappears into the desktop. Native popovers
        // draw the same hairline for the same reason.
        if let layer = panel?.contentView?.layer {
            layer.borderWidth = 1
            layer.borderColor = (theme.dark
                ? NSColor.white.withAlphaComponent(0.16)
                : NSColor.black.withAlphaComponent(0.12)).cgColor
        }
        // Reduce Transparency (••• menu) makes the theme tint
        // fully opaque, so the desktop stops showing through the
        // frosted panel.
        let solid = UserDefaults.standard.bool(forKey: "ClipKeepReduceTransparency")
        tintView?.layer?.backgroundColor = (solid ? theme.tint.withAlphaComponent(1)
                                                  : theme.tint).cgColor
        pillTabs?.applyTheme(theme)
        for shell in toolbarShells { shell.applyTheme(theme) }
        overflowButton?.normalBG = theme.fieldBG
        overflowButton?.hoverBG = theme.fieldHoverBG
        overflowButton?.pressedBG = theme.pressedWash
        overflowButton?.chromeBorderColor = theme.fieldBorder
        // Sync view cards + avatar (v2.18.0) follow the theme
        // like everything else in the panel.
        for card in syncCardViews {
            card.layer?.backgroundColor = theme.cardBG.cgColor
            card.layer?.borderColor = theme.cardBorder.cgColor
        }
        refreshAvatarButton()
        refreshSyncView()
        refreshUpdateStrip()
        // Every card repaints in a theme (F7 round 1):
        // card reuse must not keep a card painted in the
        // old theme's colours.
        feedForceFullRebuild = true
        refreshList()
    }

    @objc func themeChosen(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let theme = panelThemes.first(where: { $0.id == id }) else { return }
        applyTheme(theme)
    }

    @objc func toggleReduceTransparency() {
        let key = "ClipKeepReduceTransparency"
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: key), forKey: key)
        applyTheme(currentTheme, persist: false)
    }

    // MARK: Sync view (v2.18.0 — Hero Dashboard)

    // One card in the feed's language: themed surface, 14pt
    // radius, hairline border. Registered in syncCardViews
    // so applyTheme can restyle the set on a theme change.
    private func syncCard() -> NSView {
        let card = NSView()
        card.wantsLayer = true
        card.layer?.backgroundColor = currentTheme.cardBG.cgColor
        card.layer?.cornerRadius = 14
        card.layer?.borderWidth = 1
        card.layer?.borderColor = currentTheme.cardBorder.cgColor
        card.translatesAutoresizingMaskIntoConstraints = false
        syncCardViews.append(card)
        return card
    }

    private func syncCardTitle(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func syncBodyLabel(_ text: String, size: CGFloat = 12.5,
                               weight: NSFont.Weight = .regular,
                               color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: size, weight: weight)
        label.textColor = color
        return label
    }

    private func syncWrappingLabel(_ text: String, size: CGFloat = 11.5, maxWidth: CGFloat = 360) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = NSFont.systemFont(ofSize: size)
        label.textColor = .secondaryLabelColor
        label.preferredMaxLayoutWidth = maxWidth
        return label
    }

    // The Google sign-in button from the mocks, shared by
    // the panel card and the Settings tab. Text-only in
    // this skeleton: the provider glyph is brand artwork
    // the single-file build doesn't carry yet.
    private func socialButton(title: String, background: NSColor, foreground: NSColor,
                              bordered: Bool, action: Selector) -> NSButton {
        let button = HoverButton(frame: .zero)
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: foreground
        ])
        // Hover/pressed washes (v2.18.1): HoverButton paints
        // its layer from these, so the primary sign-in
        // controls answer the pointer instead of feeling dead
        // for a beat while the sheet or alert gathers itself.
        // The washes shift the rest colour toward the
        // foreground — that darkens the white Google
        // button. Identical at rest.
        button.normalBG = background
        button.hoverBG = background.blended(withFraction: 0.08, of: foreground) ?? background
        button.pressedBG = background.blended(withFraction: 0.16, of: foreground) ?? background
        button.chromeCornerRadius = 8
        if bordered {
            button.chromeBorderColor = NSColor(white: 0, alpha: 0.14)
        }
        button.target = self
        button.action = action
        button.heightAnchor.constraint(equalToConstant: 34).isActive = true
        return button
    }

    func accountDisplayName(_ identity: AuthIdentity?) -> String {
        guard let identity else { return "Not signed in" }
        return identity.name.isEmpty ? "ClipKeep account" : identity.name
    }

    func accountInitial(for identity: AuthIdentity) -> String {
        let source = identity.name.isEmpty ? identity.email : identity.name
        return source.first.map { String($0).uppercased() } ?? "?"
    }

    func buildSyncView(in content: NSView) {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.isHidden = true
        content.addSubview(container)
        syncView = container

        // Mode row: the ‹ Clips back link, the SYNC eyebrow,
        // and the esc keycap — the way back is never a guess.
        let back = NSButton(title: "‹ Clips", target: self, action: #selector(closeSyncViewClicked))
        back.bezelStyle = .inline
        back.isBordered = false
        back.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        back.contentTintColor = NSColor(red: 0, green: 0.478, blue: 1, alpha: 1)
        let eyebrow = NSTextField(labelWithString: "SYNC")
        eyebrow.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        eyebrow.textColor = .secondaryLabelColor
        // The esc keycap wears the empty state's hint-chip
        // styling (v2.18.1): same 6pt radius, 24pt height and
        // 11.5pt label; its colours are painted in
        // refreshSyncView, where the theme is at hand, the
        // way refreshList restyles the hint chips.
        let escLabel = NSTextField(labelWithString: "esc")
        escLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        escLabel.alignment = .center
        escLabel.translatesAutoresizingMaskIntoConstraints = false
        syncEscLabel = escLabel
        let escChip = NSView()
        escChip.wantsLayer = true
        escChip.layer?.cornerRadius = 6
        escChip.layer?.borderWidth = 1
        escChip.translatesAutoresizingMaskIntoConstraints = false
        escChip.addSubview(escLabel)
        syncEscChip = escChip
        NSLayoutConstraint.activate([
            escLabel.centerXAnchor.constraint(equalTo: escChip.centerXAnchor),
            escLabel.centerYAnchor.constraint(equalTo: escChip.centerYAnchor),
            escChip.widthAnchor.constraint(equalToConstant: 32),
            escChip.heightAnchor.constraint(equalToConstant: 24)
        ])
        let spacerA = NSView()
        let spacerB = NSView()
        spacerA.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacerB.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let modeRow = NSStackView(views: [back, spacerA, eyebrow, spacerB, escChip])
        modeRow.orientation = .horizontal
        modeRow.alignment = .centerY
        modeRow.distribution = .fill
        modeRow.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(modeRow)
        spacerA.widthAnchor.constraint(equalTo: spacerB.widthAnchor).isActive = true

        // Signed-in body: the hero card over three cards.
        let signedIn = NSView()
        signedIn.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(signedIn)
        syncSignedInView = signedIn

        let hero = syncCard()
        signedIn.addSubview(hero)
        heroRingView = NSView()
        heroRingView.wantsLayer = true
        heroRingView.layer?.cornerRadius = 22
        heroRingView.layer?.borderWidth = 2
        heroRingView.translatesAutoresizingMaskIntoConstraints = false
        hero.addSubview(heroRingView)
        heroGlyphView = NSImageView()
        heroGlyphView.translatesAutoresizingMaskIntoConstraints = false
        heroRingView.addSubview(heroGlyphView)
        heroStatusLabel = NSTextField(labelWithString: "")
        heroStatusLabel.font = NSFont.systemFont(ofSize: 19, weight: .semibold)
        heroDetailLabel = NSTextField(labelWithString: "")
        heroDetailLabel.font = NSFont.systemFont(ofSize: 12)
        heroDetailLabel.textColor = .secondaryLabelColor
        let heroText = NSStackView(views: [heroStatusLabel, heroDetailLabel])
        heroText.orientation = .vertical
        heroText.alignment = .leading
        heroText.spacing = 2
        heroText.translatesAutoresizingMaskIntoConstraints = false
        hero.addSubview(heroText)
        heroToggle = NSSwitch()
        heroToggle.target = self
        heroToggle.action = #selector(syncToggleChanged(_:))
        heroToggle.translatesAutoresizingMaskIntoConstraints = false
        hero.addSubview(heroToggle)
        heroSyncNowButton = NSButton(title: "Sync Now", target: self, action: #selector(syncNowClicked))
        heroSyncNowButton.bezelStyle = .rounded
        // The button is disabled until the engine exists;
        // the reason gets a tooltip (v2.18.1), not just a
        // code comment.
        heroSyncNowButton.toolTip = "Sync launches with ClipKeep Cloud"
        heroSyncNowButton.translatesAutoresizingMaskIntoConstraints = false
        hero.addSubview(heroSyncNowButton)
        NSLayoutConstraint.activate([
            heroRingView.leadingAnchor.constraint(equalTo: hero.leadingAnchor, constant: Self.spaceCardPad),
            heroRingView.centerYAnchor.constraint(equalTo: hero.centerYAnchor),
            heroRingView.widthAnchor.constraint(equalToConstant: 44),
            heroRingView.heightAnchor.constraint(equalToConstant: 44),
            heroGlyphView.centerXAnchor.constraint(equalTo: heroRingView.centerXAnchor),
            heroGlyphView.centerYAnchor.constraint(equalTo: heroRingView.centerYAnchor),
            heroGlyphView.widthAnchor.constraint(equalToConstant: 20),
            heroGlyphView.heightAnchor.constraint(equalToConstant: 20),
            heroText.leadingAnchor.constraint(equalTo: heroRingView.trailingAnchor, constant: 12),
            heroText.centerYAnchor.constraint(equalTo: hero.centerYAnchor),
            heroText.trailingAnchor.constraint(lessThanOrEqualTo: heroToggle.leadingAnchor, constant: -16),
            heroSyncNowButton.trailingAnchor.constraint(equalTo: hero.trailingAnchor, constant: -Self.spaceCardPad),
            heroSyncNowButton.centerYAnchor.constraint(equalTo: hero.centerYAnchor),
            heroToggle.trailingAnchor.constraint(equalTo: heroSyncNowButton.leadingAnchor, constant: -10),
            heroToggle.centerYAnchor.constraint(equalTo: hero.centerYAnchor)
        ])

        // Account card: identity, the Connect rows (explicit
        // linking while signed in — RESEARCH-NOTES §3), and
        // the account actions.
        let accountCard = syncCard()
        let accountStack = NSStackView()
        accountStack.orientation = .vertical
        accountStack.alignment = .leading
        accountStack.spacing = 7
        accountStack.translatesAutoresizingMaskIntoConstraints = false
        accountCard.addSubview(accountStack)
        accountStack.addArrangedSubview(syncCardTitle("ACCOUNT"))
        syncIdentityLabel = syncBodyLabel("", size: 13.5, weight: .semibold)
        accountStack.addArrangedSubview(syncIdentityLabel)
        syncEmailLabel = syncBodyLabel("", size: 11.5, color: .secondaryLabelColor)
        accountStack.addArrangedSubview(syncEmailLabel)
        let connectGoogle = NSButton(title: "Connect Google", target: self, action: #selector(signInGoogleClicked(_:)))
        connectGoogle.bezelStyle = .rounded
        connectGoogle.controlSize = .small
        accountStack.addArrangedSubview(connectGoogle)
        let signOut = NSButton(title: "Sign Out", target: self, action: #selector(signOutClicked))
        signOut.bezelStyle = .rounded
        signOut.controlSize = .small
        accountStack.addArrangedSubview(signOut)
        let deleteAccount = NSButton(title: "Delete Account…", target: self, action: #selector(deleteAccountClicked))
        deleteAccount.bezelStyle = .inline
        deleteAccount.isBordered = false
        deleteAccount.contentTintColor = .systemRed
        deleteAccount.font = NSFont.systemFont(ofSize: 12)
        accountStack.addArrangedSubview(deleteAccount)

        // Devices card: this Mac, and an honest empty line
        // for the rest until the sync engine exists.
        let devicesCard = syncCard()
        let devicesStack = NSStackView()
        devicesStack.orientation = .vertical
        devicesStack.alignment = .leading
        devicesStack.spacing = 7
        devicesStack.translatesAutoresizingMaskIntoConstraints = false
        devicesCard.addSubview(devicesStack)
        devicesStack.addArrangedSubview(syncCardTitle("DEVICES"))
        let deviceDot = NSView()
        deviceDot.wantsLayer = true
        deviceDot.layer?.cornerRadius = 4
        // Colour is state-driven in refreshSyncView
        // (v2.18.1) — it used to be painted green here and
        // stayed green with sync off or in an error state.
        deviceDot.layer?.backgroundColor = NSColor(white: 0.66, alpha: 1).cgColor
        deviceDot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        deviceDot.heightAnchor.constraint(equalToConstant: 8).isActive = true
        syncDeviceDot = deviceDot
        let deviceRow = NSStackView(views: [deviceDot,
                                            syncBodyLabel("This Mac", size: 12.5, weight: .medium),
                                            syncBodyLabel("this device", size: 11, color: .secondaryLabelColor)])
        deviceRow.orientation = .horizontal
        deviceRow.alignment = .centerY
        deviceRow.spacing = 8
        devicesStack.addArrangedSubview(deviceRow)
        devicesStack.addArrangedSubview(syncWrappingLabel("Other devices appear here once sync is running."))

        // Privacy & Data card: the promise, as a card.
        let privacyCard = syncCard()
        let privacyStack = NSStackView()
        privacyStack.orientation = .vertical
        privacyStack.alignment = .leading
        privacyStack.spacing = 7
        privacyStack.translatesAutoresizingMaskIntoConstraints = false
        privacyCard.addSubview(privacyStack)
        privacyStack.addArrangedSubview(syncCardTitle("PRIVACY & DATA"))
        let lockGlyph = NSImageView()
        lockGlyph.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)
        lockGlyph.contentTintColor = .secondaryLabelColor
        lockGlyph.widthAnchor.constraint(equalToConstant: 13).isActive = true
        lockGlyph.heightAnchor.constraint(equalToConstant: 13).isActive = true
        let promiseRow = NSStackView(views: [lockGlyph,
                                             syncBodyLabel("Sensitive clips never sync", size: 12.5, weight: .semibold)])
        promiseRow.orientation = .horizontal
        promiseRow.alignment = .centerY
        promiseRow.spacing = 6
        privacyStack.addArrangedSubview(promiseRow)
        privacyStack.addArrangedSubview(syncWrappingLabel("Clips marked sensitive and copies from password managers never leave this device."))

        // Stacks pin all four sides (v2.18.1), the invite
        // card's pattern: top-only pinning left the content
        // flush on each card's bottom edge, and with the row
        // top-aligned the three cards ended at three heights.
        for (card, stack) in [(accountCard, accountStack), (devicesCard, devicesStack), (privacyCard, privacyStack)] {
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: Self.spaceCardPad),
                stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -Self.spaceCardPad),
                stack.topAnchor.constraint(equalTo: card.topAnchor, constant: Self.spaceCardPad),
                stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -Self.spaceCardPad)
            ])
        }

        let cardsRow = NSStackView(views: [accountCard, devicesCard, privacyCard])
        cardsRow.orientation = .horizontal
        cardsRow.alignment = .height
        cardsRow.distribution = .fillEqually
        cardsRow.spacing = Self.spaceCardGap
        cardsRow.translatesAutoresizingMaskIntoConstraints = false
        signedIn.addSubview(cardsRow)

        // Signed-out body: the centred invitation card from
        // the mocks.
        let signedOut = NSView()
        signedOut.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(signedOut)
        syncSignedOutView = signedOut

        let inviteCard = syncCard()
        signedOut.addSubview(inviteCard)
        let invite = NSStackView()
        invite.orientation = .vertical
        invite.alignment = .leading
        invite.spacing = 10
        invite.translatesAutoresizingMaskIntoConstraints = false
        inviteCard.addSubview(invite)
        let headline = NSTextField(labelWithString: "Your clipboard, on every device")
        headline.font = NSFont.systemFont(ofSize: 16.5, weight: .semibold)
        invite.addArrangedSubview(headline)
        invite.addArrangedSubview(syncWrappingLabel("Sign in to sync this Mac's history with ClipKeep on Android, iOS and Web. Sensitive clips never sync.", size: 12, maxWidth: 416))
        let googleButton = socialButton(title: "Sign in with Google", background: .white,
                                        foreground: NSColor(white: 0.2, alpha: 1),
                                        bordered: true, action: #selector(signInGoogleClicked(_:)))
        invite.addArrangedSubview(googleButton)
        let lineA = NSView()
        lineA.wantsLayer = true
        lineA.layer?.backgroundColor = NSColor(white: 0, alpha: 0.12).cgColor
        lineA.heightAnchor.constraint(equalToConstant: 1).isActive = true
        lineA.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let lineB = NSView()
        lineB.wantsLayer = true
        lineB.layer?.backgroundColor = NSColor(white: 0, alpha: 0.12).cgColor
        lineB.heightAnchor.constraint(equalToConstant: 1).isActive = true
        lineB.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let orLabel = NSTextField(labelWithString: "or")
        orLabel.font = NSFont.systemFont(ofSize: 11)
        orLabel.textColor = .secondaryLabelColor
        let divider = NSStackView(views: [lineA, orLabel, lineB])
        divider.orientation = .horizontal
        divider.alignment = .centerY
        divider.distribution = .fill
        divider.spacing = 10
        invite.addArrangedSubview(divider)
        let emailField = NSTextField()
        emailField.placeholderString = "Email"
        emailField.font = NSFont.systemFont(ofSize: 12.5)
        emailField.widthAnchor.constraint(equalToConstant: 240).isActive = true
        syncEmailField = emailField
        // Return in the field is the button (v2.18.1): the
        // field's action fires on end editing and lands on
        // the same handler, which reads the field's value —
        // since v2.19.3, as the address the native code
        // flow sends to.
        emailField.target = self
        emailField.action = #selector(signInEmailClicked(_:))
        let emailButton = NSButton(title: "Email me a code", target: self, action: #selector(signInEmailClicked(_:)))
        emailButton.bezelStyle = .rounded
        syncEmailButton = emailButton
        let emailRow = NSStackView(views: [emailField, emailButton])
        emailRow.orientation = .horizontal
        emailRow.alignment = .centerY
        emailRow.spacing = 9
        invite.addArrangedSubview(emailRow)
        // Send-side errors (v2.19.3): a missing address, a
        // refused send — shown under the email row while
        // no code round trip is live.
        let emailError = NSTextField(wrappingLabelWithString: "")
        emailError.font = NSFont.systemFont(ofSize: 11.5)
        emailError.textColor = .systemRed
        emailError.preferredMaxLayoutWidth = 416
        emailError.isHidden = true
        syncEmailErrorLabel = emailError
        invite.addArrangedSubview(emailError)
        // Code entry (v2.19.3): appears once a code is on
        // its way, driven by refreshSyncView from
        // AuthManager's OTP phase. Built once here — the
        // refresh only toggles and relabels, so a typed
        // code survives the state changes around it.
        let otpLabel = NSTextField(wrappingLabelWithString: "")
        otpLabel.font = NSFont.systemFont(ofSize: 12)
        otpLabel.preferredMaxLayoutWidth = 416
        syncOTPLabel = otpLabel
        let otpField = NSTextField()
        otpField.placeholderString = "6-digit code"
        otpField.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        otpField.alignment = .center
        otpField.widthAnchor.constraint(equalToConstant: 130).isActive = true
        otpField.target = self
        otpField.action = #selector(syncOTPConfirmClicked(_:))
        syncOTPField = otpField
        let otpConfirm = NSButton(title: "Sign in", target: self, action: #selector(syncOTPConfirmClicked(_:)))
        otpConfirm.bezelStyle = .rounded
        syncOTPConfirmButton = otpConfirm
        let otpCodeRow = NSStackView(views: [otpField, otpConfirm])
        otpCodeRow.orientation = .horizontal
        otpCodeRow.alignment = .centerY
        otpCodeRow.spacing = 9
        let otpResend = NSButton(title: "Resend code", target: self, action: #selector(otpResendClicked))
        otpResend.bezelStyle = .inline
        otpResend.isBordered = false
        otpResend.font = NSFont.systemFont(ofSize: 11.5)
        otpResend.contentTintColor = .secondaryLabelColor
        syncOTPResendButton = otpResend
        let otpDifferent = NSButton(title: "Use a different email", target: self, action: #selector(otpCancelClicked))
        otpDifferent.bezelStyle = .inline
        otpDifferent.isBordered = false
        otpDifferent.font = NSFont.systemFont(ofSize: 11.5)
        otpDifferent.contentTintColor = .secondaryLabelColor
        let otpQuietRow = NSStackView(views: [otpResend, otpDifferent])
        otpQuietRow.orientation = .horizontal
        otpQuietRow.alignment = .centerY
        otpQuietRow.spacing = 14
        let otpError = NSTextField(wrappingLabelWithString: "")
        otpError.font = NSFont.systemFont(ofSize: 11.5)
        otpError.textColor = .systemRed
        otpError.preferredMaxLayoutWidth = 416
        otpError.isHidden = true
        syncOTPErrorLabel = otpError
        let otpBlock = NSStackView()
        otpBlock.orientation = .vertical
        otpBlock.alignment = .leading
        otpBlock.spacing = 8
        otpBlock.addArrangedSubview(otpLabel)
        otpBlock.addArrangedSubview(otpCodeRow)
        otpBlock.addArrangedSubview(otpQuietRow)
        otpBlock.addArrangedSubview(otpError)
        otpBlock.isHidden = true
        syncOTPBlock = otpBlock
        invite.addArrangedSubview(otpBlock)
        // Waiting row (v2.19.3): the web (Google) flow
        // leaves the app in a browser sheet — while it's
        // out, the card says where it went and offers the
        // way back.
        let waitingLabel = syncWrappingLabel("Finish signing in in the browser window that opened — macOS may ask to open it first; that's expected.", size: 11.5, maxWidth: 330)
        let waitingCancel = NSButton(title: "Cancel", target: self, action: #selector(cancelWebSignInClicked))
        waitingCancel.bezelStyle = .rounded
        waitingCancel.controlSize = .small
        let waitingRow = NSStackView(views: [waitingLabel, waitingCancel])
        waitingRow.orientation = .horizontal
        waitingRow.alignment = .centerY
        waitingRow.spacing = 9
        waitingRow.isHidden = true
        syncWaitingRow = waitingRow
        invite.addArrangedSubview(waitingRow)
        let lockSmall = NSImageView()
        lockSmall.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)
        lockSmall.contentTintColor = .secondaryLabelColor
        lockSmall.widthAnchor.constraint(equalToConstant: 11).isActive = true
        lockSmall.heightAnchor.constraint(equalToConstant: 11).isActive = true
        let reassuranceRow = NSStackView(views: [lockSmall,
                                                 syncBodyLabel("ClipKeep stays fully local if you never sign in", size: 11.5, color: .secondaryLabelColor)])
        reassuranceRow.orientation = .horizontal
        reassuranceRow.alignment = .centerY
        reassuranceRow.spacing = 6
        invite.addArrangedSubview(reassuranceRow)
        for view in [googleButton, divider, emailRow, emailError, otpBlock, waitingRow] as [NSView] {
            view.widthAnchor.constraint(equalTo: invite.widthAnchor).isActive = true
        }

        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.spaceMargin),
            container.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.spaceMargin),
            container.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 12),
            container.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Self.spaceMargin),

            modeRow.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            modeRow.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            modeRow.topAnchor.constraint(equalTo: container.topAnchor),

            signedIn.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            signedIn.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            signedIn.topAnchor.constraint(equalTo: modeRow.bottomAnchor, constant: 12),
            signedIn.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            signedOut.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            signedOut.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            signedOut.topAnchor.constraint(equalTo: modeRow.bottomAnchor, constant: 12),
            signedOut.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            hero.leadingAnchor.constraint(equalTo: signedIn.leadingAnchor),
            hero.trailingAnchor.constraint(equalTo: signedIn.trailingAnchor),
            hero.topAnchor.constraint(equalTo: signedIn.topAnchor),
            hero.heightAnchor.constraint(equalToConstant: 92),

            cardsRow.leadingAnchor.constraint(equalTo: signedIn.leadingAnchor),
            cardsRow.trailingAnchor.constraint(equalTo: signedIn.trailingAnchor),
            cardsRow.topAnchor.constraint(equalTo: hero.bottomAnchor, constant: Self.spaceCardGap),
            cardsRow.bottomAnchor.constraint(equalTo: signedIn.bottomAnchor),

            invite.leadingAnchor.constraint(equalTo: inviteCard.leadingAnchor, constant: 22),
            invite.trailingAnchor.constraint(equalTo: inviteCard.trailingAnchor, constant: -22),
            invite.topAnchor.constraint(equalTo: inviteCard.topAnchor, constant: 20),
            invite.bottomAnchor.constraint(equalTo: inviteCard.bottomAnchor, constant: -20),
            inviteCard.centerXAnchor.constraint(equalTo: signedOut.centerXAnchor),
            inviteCard.centerYAnchor.constraint(equalTo: signedOut.centerYAnchor),
            inviteCard.widthAnchor.constraint(equalToConstant: 460)
        ])

        // Warm render (v2.18.1): lay the view out now and let
        // its layer rasterize, so the first avatar click
        // doesn't pay the first composite of this whole
        // surface on the panel's full-width frost (delay
        // finding F3).
        container.wantsLayer = true
        container.layer?.shouldRasterize = true
        container.layer?.rasterizationScale = NSScreen.main?.backingScaleFactor ?? 2
        container.layoutSubtreeIfNeeded()
    }

    func refreshSyncView() {
        refreshAvatarButton()
        guard syncView != nil else { return }
        let identity = auth.session?.identity
        syncSignedInView.isHidden = identity == nil
        syncSignedOutView.isHidden = identity != nil

        // Hero states: auth errors first, then — signed in
        // with sync on — the engine's own state, with the
        // last-synced time in the detail line.
        let status: String
        let glyph: String
        let tint: NSColor
        var detail = "Sync launches with ClipKeep Cloud"
        var syncNowEnabled = false
        if case .error(let message) = auth.state {
            status = "Error"
            detail = message
            glyph = "exclamationmark.triangle.fill"
            tint = .systemOrange
        } else if identity != nil && syncEnabled {
            switch syncEngine.state {
            case .syncing:
                status = "Syncing…"
                detail = "Talking to ClipKeep Cloud"
                glyph = "arrow.triangle.2.circlepath"
                tint = .systemBlue
            case .offline:
                status = "Offline"
                detail = lastSyncDetail(prefix: "Will retry when you're back online")
                glyph = "wifi.slash"
                tint = .systemOrange
            case .signInExpired:
                status = "Sign-in expired"
                detail = "Sign in again to resume sync"
                glyph = "exclamationmark.triangle.fill"
                tint = .systemOrange
            case .idle:
                status = "Up to date"
                detail = lastSyncDetail(prefix: nil)
                glyph = "checkmark"
                tint = .systemGreen
            }
            syncNowEnabled = syncEngine.state != .syncing
        } else {
            status = "Sync off"
            glyph = "pause.fill"
            tint = .systemGray
        }
        heroStatusLabel.stringValue = status
        heroDetailLabel.stringValue = detail
        heroGlyphView.image = NSImage(systemSymbolName: glyph, accessibilityDescription: nil)
        heroGlyphView.contentTintColor = tint
        heroRingView.layer?.borderColor = tint.cgColor
        heroToggle.state = syncEnabled ? .on : .off
        heroSyncNowButton.isEnabled = syncNowEnabled

        // The Devices card dot mirrors the avatar dot's
        // state (v2.18.1) — painted once at build, it read
        // "happily syncing" even with sync off or in error.
        if case .error = auth.state {
            syncDeviceDot?.layer?.backgroundColor = NSColor.systemOrange.cgColor
        } else if identity != nil && syncEnabled {
            syncDeviceDot?.layer?.backgroundColor = NSColor.systemGreen.cgColor
        } else {
            syncDeviceDot?.layer?.backgroundColor = NSColor(white: 0.66, alpha: 1).cgColor
        }

        // The esc keycap follows the theme (v2.18.1) with
        // the same values refreshList paints on the empty
        // state's hint chips.
        syncEscChip?.layer?.backgroundColor = currentTheme.dark
            ? NSColor(white: 1, alpha: 0.10).cgColor
            : NSColor(white: 0, alpha: 0.06).cgColor
        syncEscChip?.layer?.borderColor = currentTheme.dark
            ? NSColor(white: 1, alpha: 0.14).cgColor
            : NSColor(white: 0, alpha: 0.10).cgColor
        syncEscLabel?.textColor = currentTheme.dark
            ? NSColor(white: 1, alpha: 0.85)
            : NSColor(white: 0, alpha: 0.75)

        syncIdentityLabel.stringValue = accountDisplayName(identity)
        syncEmailLabel.stringValue = identity?.email ?? ""

        // Native email code (v2.19.3): the send button's
        // state, the code block, both error lines and the
        // web flow's waiting row all read off AuthManager.
        // The block's label is set on the awaiting-code
        // transition and left alone while confirming (the
        // confirming phase carries no destination).
        let phase = auth.otpPhase
        syncEmailButton.title = phase == .sending ? "Sending…" : "Email me a code"
        syncEmailButton.isEnabled = phase != .sending && phase != .confirming
        switch phase {
        case .awaitingCode(_, let destination):
            syncOTPLabel.stringValue = "Enter the 6-digit code sent to \(destination)"
            syncOTPBlock.isHidden = false
        case .confirming:
            syncOTPBlock.isHidden = false
        case .idle, .sending:
            syncOTPBlock.isHidden = true
        }
        syncOTPConfirmButton.title = phase == .confirming ? "Signing in…" : "Sign in"
        syncOTPConfirmButton.isEnabled = phase != .confirming
        var otpAwaiting = false
        if case .awaitingCode = phase { otpAwaiting = true }
        syncOTPResendButton.isEnabled = otpAwaiting
        let otpErrorText = auth.otpError ?? ""
        syncOTPErrorLabel.stringValue = otpErrorText
        syncOTPErrorLabel.isHidden = otpErrorText.isEmpty || syncOTPBlock.isHidden
        syncEmailErrorLabel.stringValue = phase == .idle ? otpErrorText : ""
        syncEmailErrorLabel.isHidden = !(phase == .idle && !otpErrorText.isEmpty)
        syncWaitingRow.isHidden = auth.state != .signingIn
    }

    // The avatar's face (v2.19.2): one disc, both states —
    // see the construction note. Painted here and again from
    // the button's chrome hook whenever hover/press changes,
    // so the disc answers the pointer exactly as the button's
    // own painted chrome used to.
    func paintAvatarFace() {
        guard avatarDisc != nil, avatarButton != nil else { return }
        let hovering = avatarButton.isHoveringNow
        let pressing = avatarButton.isPressingNow
        if let identity = auth.session?.identity {
            let bg = pressing ? NSColor(red: 0.780, green: 0.275, blue: 0.140, alpha: 1)
                : hovering ? NSColor(red: 0.855, green: 0.310, blue: 0.160, alpha: 1)
                : NSColor(red: 0.894, green: 0.341, blue: 0.180, alpha: 1)   // #e4572e
            avatarDisc.layer?.backgroundColor = bg.cgColor
            avatarInitial.stringValue = accountInitial(for: identity)
            avatarInitial.isHidden = false
            avatarGlyph.isHidden = true
        } else {
            // Signed-out wash (v2.18.1): warm, theme-keyed —
            // flat grey read as a disabled control.
            let wash = currentTheme.dark
                ? NSColor(red: 0.42, green: 0.38, blue: 0.34, alpha: 1)
                : NSColor(red: 0.71, green: 0.65, blue: 0.58, alpha: 1)
            let bg = pressing ? (wash.blended(withFraction: 0.18, of: .black) ?? wash)
                : hovering ? (wash.blended(withFraction: 0.10, of: .black) ?? wash)
                : wash
            avatarDisc.layer?.backgroundColor = bg.cgColor
            avatarInitial.isHidden = true
            avatarGlyph.isHidden = false
        }
    }

    func refreshAvatarButton() {
        guard avatarButton != nil else { return }
        paintAvatarFace()
        avatarButton.chromeBorderColor = syncOpen ? NSColor(red: 0, green: 0.478, blue: 1, alpha: 1) : nil
        avatarButton.chromeBorderWidth = syncOpen ? 2 : 1
        avatarButton.refreshChrome()
        // Status badge (v2.18.1): ringed with the panel's own
        // backdrop — the theme tint over the frost, solid
        // under Reduce Transparency, mirroring applyTheme —
        // not cardBG, which painted a pale crescent against
        // the search row (the "skewered" screenshot). Signed
        // out, the badge goes hollow: backdrop fill, grey
        // ring — a deliberate "no sync" read, not a faint dot
        // lost on the button's fill.
        let solid = UserDefaults.standard.bool(forKey: "ClipKeepReduceTransparency")
        let backdrop = solid ? currentTheme.tint.withAlphaComponent(1) : currentTheme.tint
        if case .error = auth.state {
            avatarDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            avatarDot.layer?.borderColor = backdrop.cgColor
        } else if auth.session != nil && syncEnabled {
            avatarDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
            avatarDot.layer?.borderColor = backdrop.cgColor
        } else {
            avatarDot.layer?.backgroundColor = backdrop.cgColor
            avatarDot.layer?.borderColor = (currentTheme.dark
                ? NSColor(white: 0.85, alpha: 1)
                : NSColor(white: 0.45, alpha: 1)).cgColor
        }
    }

    func setSyncView(open: Bool) {
        syncOpen = open
        applySyncBodyVisibility()
        refreshSyncView()
        if open { auth.refreshIfNeeded() }
    }

    // The body swap: the Sync view and the feed chrome are
    // never visible at once. refreshList re-asserts this
    // after a rebuild (it manages the stack bar, sort shell
    // and empty state visibility itself), so a copy landing
    // while the Sync view is open can't resurrect the feed
    // underneath it.
    func applySyncBodyVisibility() {
        guard syncView != nil else { return }
        syncView.isHidden = !syncOpen
        pillTabs.isHidden = syncOpen
        for shell in toolbarShells { shell.isHidden = syncOpen }
        stackBar.isHidden = syncOpen || stackIDs.isEmpty
        scrollView.isHidden = syncOpen
        if syncOpen {
            scrollFade.isHidden = true
            emptyStateView.isHidden = true
            updateStrip.isHidden = true
        } else {
            sortShell.isHidden = (pillTabs?.selectedType ?? "all") != "color"
            emptyStateView.isHidden = !visibleItems().isEmpty
            updateScrollFade()
            refreshUpdateStrip()
        }
    }

    @objc func avatarClicked() {
        setSyncView(open: !syncOpen)
    }

    @objc func closeSyncViewClicked() {
        setSyncView(open: false)
    }

    @objc func syncToggleChanged(_ sender: NSSwitch) {
        auth.anchorWindow = sender.window
        syncEnabledChanged(sender.state == .on)
        sender.state = syncEnabled ? .on : .off
    }

    // The last-synced line for the Sync view + Settings,
    // from the engine's per-account record.
    func lastSyncDetail(prefix: String?) -> String {
        guard let last = syncEngine.displayLastSyncAt else {
            return prefix ?? "Not synced yet on this Mac"
        }
        let when = relativeTimeString(last)
        return prefix.map { "\($0) · Last synced \(when)" } ?? "Last synced \(when)"
    }

    @objc func syncNowClicked() {
        syncEngine.syncNow()
    }

    // Turning sync on while signed out prompts sign-in: the
    // toggle stays off and the sign-in path takes over (the
    // "aren't live yet" alert while accounts are off; the
    // hosted UI once configured).
    func syncEnabledChanged(_ on: Bool) {
        if on, auth.session == nil {
            // Signed out: the toggle just turns back off and
            // the sign-in card (already on screen in both
            // surfaces) does the asking. It used to launch the
            // hosted email sign-in here — the blank-window
            // flow the Nov 25 Loom showed — so v2.19.3 makes
            // the toggle launch nothing.
            syncEnabled = false
            refreshSyncView()
            refreshSettingsAccount()
            return
        }
        syncEnabled = on
        if on { syncEngine.syncNow() }
        refreshSyncView()
        refreshSettingsAccount()
    }

    @objc func signInGoogleClicked(_ sender: NSButton) {
        auth.anchorWindow = sender.window
        // The address typed on the invoking surface rides
        // along as a login hint (v2.19.3, mirroring the
        // email path's v2.18.1 treatment), so the hosted
        // UI pre-fills it instead of asking again. The
        // sender's window says which surface asked: the
        // Settings window or the panel.
        let field = (sender.window != nil && sender.window == settingsWindow)
            ? settingsEmailField : syncEmailField
        auth.signIn(provider: .google, loginHint: emailHint(from: field))
    }

    // The email path is native now (v2.19.3): the code is
    // requested and answered inside the app, no hosted UI.
    // The sender is the surface's "Email me a code" button
    // or its email field itself: Return in the field fires
    // the same action. (The Connect rows point at the
    // sign-in handlers directly since v2.18.1 — the
    // connect-prefixed duplicates were byte-identical.)
    @objc func signInEmailClicked(_ sender: NSControl) {
        auth.anchorWindow = sender.window
        auth.startEmailOTP(email: syncEmailField?.stringValue ?? "")
    }

    @objc func settingsEmailClicked(_ sender: NSControl) {
        auth.anchorWindow = sender.window
        auth.startEmailOTP(email: settingsEmailField?.stringValue ?? "")
    }

    @objc func syncOTPConfirmClicked(_ sender: NSControl) {
        auth.confirmEmailOTP(code: syncOTPField?.stringValue ?? "")
    }

    @objc func settingsOTPConfirmClicked(_ sender: NSControl) {
        auth.confirmEmailOTP(code: settingsOTPField?.stringValue ?? "")
    }

    // Resend starts a fresh challenge for the address the
    // current one was sent to — the phase carries it, so
    // both surfaces share the handler.
    @objc func otpResendClicked() {
        guard case .awaitingCode(let email, _) = auth.otpPhase else { return }
        auth.startEmailOTP(email: email)
    }

    // The panel's "Use a different email" and the Settings
    // tab's "Cancel" are the same way out.
    @objc func otpCancelClicked() {
        auth.cancelEmailOTP()
        syncOTPField?.stringValue = ""
        settingsOTPField?.stringValue = ""
    }

    // Clipboard code detection (v2.19.4, Femi's pick:
    // auto-fill AND auto-sign-in). While a sign-in code is
    // awaited, a freshly copied code fills both code fields
    // and submits itself — ClipKeep watches the clipboard
    // anyway; this puts that to work. The baseline is the
    // pasteboard's changeCount when the wait began, so a code
    // copied BEFORE the request can never fire it, and each
    // clipboard change is auto-tried at most once (a failed
    // attempt waits for a fresh copy, not a retry loop).
    private var otpClipboardBaseline: Int?
    private var otpClipboardTriedCount = 0

    func checkClipboardForOTPCode() {
        switch auth.otpPhase {
        case .awaitingCode:
            break
        case .confirming:
            return // an attempt is in flight; keep the baseline
        case .idle, .sending:
            otpClipboardBaseline = nil
            return
        }
        let pb = NSPasteboard.general
        guard let baseline = otpClipboardBaseline else {
            otpClipboardBaseline = pb.changeCount
            otpClipboardTriedCount = pb.changeCount
            return
        }
        let count = pb.changeCount
        guard count > baseline, count != otpClipboardTriedCount,
              count != selfWriteChangeCount else { return }
        // The capture path's privacy markers hold here too:
        // a concealed or transient copy is never read as a code.
        let types = pb.types ?? []
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        if types.contains(concealed) || types.contains(transient) { return }
        guard let code = otpCodeFromClipboard(pb.string(forType: .string)) else { return }
        otpClipboardTriedCount = count
        syncOTPField?.stringValue = code
        settingsOTPField?.stringValue = code
        auth.confirmEmailOTP(code: code)
    }

    @objc func cancelWebSignInClicked() {
        auth.cancelWebSignIn()
    }

    private func emailHint(from field: NSTextField?) -> String? {
        let trimmed = field?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    @objc func signOutClicked() {
        // The engine's account record survives sign-out
        // on purpose — mutations made while signed out
        // are filed against it for the next sign-in —
        // but whatever bookkeeping is still in memory
        // reaches disk first, so a quit inside the
        // persist debounce window loses nothing.
        syncEngine.persistCachedAccount()
        auth.signOut()
    }

    @objc func deleteAccountClicked() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Delete your ClipKeep account?"
        alert.informativeText = "This permanently deletes your account and everything synced to ClipKeep Cloud. Your local history on this Mac is not touched."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete Account")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        auth.deleteAccount { [weak self] subject in
            guard let self else { return }
            // The server has wiped the account; finish the
            // local half that lives outside AuthManager.
            // The engine's record for the account goes, so
            // no watermark or outbox survives it, and the
            // sync toggle turns off — a deleted account
            // must not leave sync armed for whoever signs
            // in next. AuthManager already cleared the
            // session and landed on signed-out, so the
            // refreshes just paint the final state.
            syncEngine.resetAccountState(for: subject)
            syncEnabled = false
            refreshSyncView()
            refreshSettingsAccount()
        }
    }

    func showAccountsNotLiveAlert() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Accounts aren't live yet"
        alert.informativeText = "Sign-in turns on when ClipKeep Cloud launches. ClipKeep stays fully local until then."
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    func showDeleteFailedAlert(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Your account was not deleted"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: Filtering + list rendering

    // nil = all boards, "__pinned" = the pinned group,
    // "__snippets" = the marked templates, else a board name.
    var boardFilter: String? {
        guard let item = boardPopup?.selectedItem else { return nil }
        return item.representedObject as? String
    }

    var appFilter: String? {
        guard let item = appPopup?.selectedItem else { return nil }
        return item.representedObject as? String
    }

    // nil = all time; -1 in the popup means "today" (start of day).
    var recencyCutoff: Double? {
        guard let days = recencyPopup?.selectedItem?.representedObject as? Int, days != 0 else { return nil }
        if days < 0 { return Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 }
        return Date().timeIntervalSince1970 - Double(days) * 86400
    }

    func rebuildBoardPopup() {
        guard boardPopup != nil else { return }
        // Perf audit F3: rebuild only when the contents —
        // boardPopupNames' list — changed since the last
        // build; the old code destroyed and rebuilt the
        // menu on every refresh. Skipping is safe for the
        // selection: the selection IS the filter (boardFilter
        // reads this popup), so an untouched menu keeps the
        // filter exactly as the user left it, and any change
        // that could strand the selection — a board renamed,
        // deleted, or first filed under — changes the list
        // and rebuilds. On the rebuilds that do happen, the
        // active filter is re-selected below, as before.
        let names = boardPopupNames(boards: store.boards, itemBoards: store.items.map { $0.board })
        guard names != lastBoardPopupNames else { return }
        lastBoardPopupNames = names
        let current = boardFilter
        boardPopup.removeAllItems()
        let allItem = NSMenuItem(title: "All boards", action: nil, keyEquivalent: "")
        allItem.representedObject = nil as String?
        boardPopup.menu?.addItem(allItem)
        let pinnedItem = NSMenuItem(title: "Pinned", action: nil, keyEquivalent: "")
        pinnedItem.representedObject = "__pinned"
        boardPopup.menu?.addItem(pinnedItem)
        // Snippets (roadmap #8): the same sentinel pattern
        // as Pinned — a pseudo-board the filter understands.
        let snippetsItem = NSMenuItem(title: "Snippets", action: nil, keyEquivalent: "")
        snippetsItem.representedObject = "__snippets"
        boardPopup.menu?.addItem(snippetsItem)
        for name in names {
            let menuItem = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            menuItem.representedObject = name
            boardPopup.menu?.addItem(menuItem)
        }
        if let current {
            if let idx = boardPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == current }) {
                boardPopup.selectItem(at: idx)
            }
        }
    }

    func rebuildAppPopup() {
        guard appPopup != nil else { return }
        // Perf audit F3: same change-only rule as the board
        // popup — the change signal is the SET of source
        // apps (appPopupNames' sorted list), so a first clip
        // from a new app rebuilds on the next refresh, while
        // edits that leave the set alone never touch the
        // menu. Selection handling mirrors rebuildBoardPopup.
        let apps = appPopupNames(sourceApps: store.items.map { $0.sourceApp })
        guard apps != lastAppPopupNames else { return }
        lastAppPopupNames = apps
        let current = appFilter
        appPopup.removeAllItems()
        let allItem = NSMenuItem(title: "All apps", action: nil, keyEquivalent: "")
        allItem.representedObject = nil as String?
        appPopup.menu?.addItem(allItem)
        for name in apps {
            let mi = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            mi.representedObject = name
            appPopup.menu?.addItem(mi)
        }
        if let current,
           let idx = appPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == current }) {
            appPopup.selectItem(at: idx)
        }
    }

    // The clips currently visible, in display order (pinned first in
    // the unfiltered view). Quick-paste numbers follow this order.
    // Sort key for the Colours tab's hue ordering: chromatic
    // colours first, ordered by hue; greys (and near-greys) last,
    // lightest first.
    func hueSortKey(_ item: ClipItem) -> (grey: Bool, hue: Double, light: Double) {
        guard let hex = item.text, let c = colorFromHex(hex)?.usingColorSpace(.sRGB) else {
            return (true, 0, 0)
        }
        let r = Double(c.redComponent), g = Double(c.greenComponent), b = Double(c.blueComponent)
        let maxV = max(r, g, b), minV = min(r, g, b)
        let l = (maxV + minV) / 2
        if maxV == minV { return (true, 0, l) }
        let d = maxV - minV
        let s = l > 0.5 ? d / (2 - maxV - minV) : d / (maxV + minV)
        if s < 0.08 { return (true, 0, l) }
        var h: Double
        if maxV == r { h = (g - b) / d + (g < b ? 6 : 0) }
        else if maxV == g { h = (b - r) / d + 2 }
        else { h = (r - g) / d + 4 }
        return (false, h * 60, l)
    }

    // How many clips a type tab holds across the whole history.
    // The pill badges get all six counts from pillTypeCounts'
    // single pass (perf audit F3); this per-type form remains
    // for the empty state's one "in this tab" count.
    func countForType(_ type: String) -> Int {
        switch type {
        case "link": return store.items.filter { isLinkItem($0) }.count
        case "text": return store.items.filter { $0.kind == "text" && !isLinkItem($0) }.count
        case "all": return store.items.count
        default: return store.items.filter { $0.kind == type }.count
        }
    }

    func visibleItems() -> [ClipItem] {
        let q = (searchField?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let type = pillTabs?.selectedType ?? "all"
        let board = boardFilter
        var result = store.items.filter { item in
            if type == "link" {
                if !isLinkItem(item) { return false }
            } else if type == "text" {
                if item.kind != "text" || isLinkItem(item) { return false }
            } else if type != "all" && item.kind != type { return false }
            if let board {
                if board == "__pinned" {
                    if !item.pinned { return false }
                } else if board == "__snippets" {
                    if !item.isSnippet { return false }
                } else if item.board != board { return false }
            }
            if let app = appFilter, item.sourceApp != app { return false }
            if let cutoff = recencyCutoff, item.createdAt < cutoff { return false }
            if !q.isEmpty {
                // The cached per-item haystack (perf audit
                // F3): the same four fields the uncached code
                // lowercased here on every rebuild, prepared
                // once when the clip's content last changed.
                // The ?? fallback derives it on the spot from
                // the same fields — identical results either
                // way; the cache only decides who pays for
                // the lowercasing, and how often.
                let haystack = item.searchHaystack
                    ?? makeSearchHaystack(text: item.text, ocrText: item.ocrText,
                                          sourceApp: item.sourceApp, filePath: item.filePath)
                if !searchHaystackMatches(haystack, query: q) { return false }
            }
            return true
        }
        if type == "color",
           UserDefaults.standard.string(forKey: "ClipKeepColorSort") == "hue" {
            result = result.sorted { a, b in
                let ka = hueSortKey(a), kb = hueSortKey(b)
                if ka.grey != kb.grey { return !ka.grey && kb.grey }
                if ka.hue != kb.hue { return ka.hue < kb.hue }
                return ka.light > kb.light
            }
        }
        if board == nil {
            let pinned = result.filter { $0.pinned }
            let rest = result.filter { !$0.pinned }
            result = pinned + rest
        }
        return result
    }

    @objc private func scrollPositionChanged() { updateScrollFade() }

    // The fade's colour and visibility (v2.11.0). The gradient
    // runs from clear to the theme tint at near-full strength —
    // the closest match to the panel's frosted background a flat
    // overlay can make, and the standard solid-background fade
    // reads fine over it. Visible only while the feed overflows
    // to the right and isn't scrolled to the end. Called from
    // refreshList and on every scroll; applyTheme reaches it
    // through refreshList, so the colour follows the theme.
    func updateScrollFade() {
        guard scrollView != nil, scrollFade != nil,
              let doc = scrollView.documentView else { return }
        if let gradient = scrollFade.layer as? CAGradientLayer {
            let edge = currentTheme.tint.withAlphaComponent(0.95)
            gradient.colors = [edge.withAlphaComponent(0).cgColor, edge.cgColor]
        }
        let clip = scrollView.contentView
        let maxOffset = doc.frame.width - clip.bounds.width
        let overflowing = maxOffset > 1
        let atEnd = clip.bounds.origin.x >= maxOffset - 1
        scrollFade.isHidden = !overflowing || atEnd
    }

    func refreshList(panelShowing: Bool = false) {
        guard listStack != nil else { return }
        // Drop stack entries whose clips are gone. The Paste
        // Stack is app state, not feed UI — the ⌃⌥⌘V hotkey
        // drains it while the panel is hidden — so the prune
        // stays ahead of the visibility gate below. Everything
        // after the gate is panel view work.
        stackIDs = stackIDs.filter { id in store.items.contains { $0.id == id } }
        // Perf audit F1: never rebuild an invisible feed. A
        // hidden call marks the feed dirty and returns; the
        // rebuild runs when the panel next opens (togglePanel
        // passes panelShowing, and even then only when dirty).
        // While the panel is visible — the Sync view included,
        // it is a mode of this same window — every call
        // rebuilds, byte-for-byte the old behaviour.
        let panelVisible = panel != nil && panel.isVisible
        guard feedShouldRebuild(panelVisible: panelVisible, panelShowing: panelShowing, dirty: feedDirty) else {
            feedDirty = true
            return
        }
        // v2.20.3: the dirty flag is consumed now, not at
        // the end of the rebuild. Held to the end, any
        // failure inside the rebuild left it set — and
        // because the show path rebuilds only when dirty,
        // the next open retried the identical work and
        // failed identically: the wedge half of the
        // Dec 2, 2026 blank-feed report. Consuming it up
        // front cannot lose a needed rebuild: while the
        // panel is visible every call rebuilds anyway,
        // and hidden mutations re-mark it via the guard
        // above. Placement itself is self-verifying now
        // (see placeCards).
        feedDirty = false
        rebuildBoardPopup()
        rebuildAppPopup()
        stackBar.isHidden = stackIDs.isEmpty
        if stackBarTopConstraint != nil {
            // v2.15.4: an empty stack also collapses the bar's
            // height and top gap (see buildPanel).
            stackBarTopConstraint.constant = stackIDs.isEmpty ? 0 : Self.spaceRowGap
            stackBarZeroHeight.isActive = stackIDs.isEmpty
        }
        if !stackIDs.isEmpty {
            stackLabel.stringValue = "Paste Stack: \(stackIDs.count) queued — ⌃⌥⌘V pastes the next one"
        }
        // The hue-sort popup only exists on the Colours tab.
        if sortShell != nil {
            sortShell.isHidden = (pillTabs?.selectedType ?? "all") != "color"
        }
        // Live counts on the pill badges — one pass over
        // the store for all six tabs (perf audit F3);
        // countForType's per-tab passes survive only for
        // the empty state's single "in this tab" count.
        if pillTabs != nil {
            pillTabs.setCounts(pillTypeCounts(for: store.items))
        }

        // The update notice no longer lives in the feed — it is
        // the strip under the search row (v2.6.0).

        let items = visibleItems()
        emptyStateView.isHidden = !items.isEmpty
        if items.isEmpty {
            // Say WHY the list is empty (v2.16.0: the designed
            // empty state — design C — fills the views; before,
            // a single grey label carried all three messages,
            // and the plain "copy something…" one also appeared
            // when filters were hiding a full history, which
            // read as lost data). Three modes: no history at all
            // gets the headline + getting-started hints; a tab
            // that has never held a clip says so in its own
            // terms; a search/filter with no matches says that.
            // The hint chips are restyled here, with the list,
            // so they always match the current theme.
            for chip in emptyChips {
                chip.view.layer?.backgroundColor = currentTheme.dark
                    ? NSColor(white: 1, alpha: 0.10).cgColor
                    : NSColor(white: 0, alpha: 0.06).cgColor
                chip.view.layer?.borderWidth = 1
                chip.view.layer?.borderColor = currentTheme.dark
                    ? NSColor(white: 1, alpha: 0.14).cgColor
                    : NSColor(white: 0, alpha: 0.10).cgColor
                chip.label.textColor = currentTheme.dark
                    ? NSColor(white: 1, alpha: 0.85)
                    : NSColor(white: 0, alpha: 0.75)
            }
            if store.items.isEmpty {
                emptyHeadline.stringValue = "Your clipboard, remembered"
                emptySubtext.isHidden = true
                emptyHints.isHidden = false
            } else {
                emptyHints.isHidden = true
                emptySubtext.isHidden = false
                // If the current tab has never held a clip, say so
                // in the tab's own terms instead of blaming filters.
                let type = pillTabs?.selectedType ?? "all"
                let inTab = countForType(type)
                let tabHints = ["text": "No text clips yet — copy some text and it will show up here.",
                                "link": "No links yet — copy a URL and it will show up here.",
                                "image": "No images yet — copy an image and it will show up here.",
                                "file": "No files yet — copy a file in Finder and it will show up here.",
                                "color": "No colours yet — copy a colour, or a #hex / rgb() string, and it will show up here."]
                if inTab == 0, let hint = tabHints[type] {
                    emptyHeadline.stringValue = "Nothing here yet"
                    emptySubtext.stringValue = hint + "\n\(store.items.count) clip\(store.items.count == 1 ? "" : "s") in history — the other tabs still show them."
                } else {
                    emptyHeadline.stringValue = "Nothing matches"
                    emptySubtext.stringValue = "\(store.items.count) clip\(store.items.count == 1 ? "" : "s") in history — clear the search or widen the filters to see them."
                }
            }
        }

        // Horizontal feed: no section headers — pinned clips
        // still come first and carry a 📌 on their card.
        // (visibleItems already orders pinned-first with no
        // board filter; the split keeps that order explicit
        // at the placement point, exactly as the addRow
        // loops it replaces did.)
        let ordered = boardFilter == nil
            ? items.filter { $0.pinned } + items.filter { !$0.pinned }
            : items
        placeCards(ordered)
        // Keyboard navigation (roadmap #2): keep the selection
        // on a visible clip — if the selected clip was filtered
        // out or deleted, fall back to the first visible one.
        if selectedItemID == nil || !items.contains(where: { $0.id == selectedItemID }) {
            selectedItemID = items.first?.id
        }
        applySelectionBorders()
        // The document view's width settles a beat after the
        // rebuild — check the fade now and once more next runloop.
        updateScrollFade()
        centerPanelContent()
        DispatchQueue.main.async { [weak self] in
            self?.updateScrollFade()
            self?.centerPanelContent()
        }
        // The Sync view owns the body while it's open
        // (v2.18.0): the visibility writes above (stack bar,
        // sort shell, empty state) must not resurrect the
        // feed underneath it.
        if syncOpen { applySyncBodyVisibility() }
    }

    // Deterministic height for a wrapping card label (v2.15.5).
    // AppKit's fitting height for these labels is not stable: on
    // some rebuilds it prices the text at a sliver width and the
    // card balloons to its line maximum — Femi's Nov 18 Loom shows
    // two identical 6-character clips swapping heights on every
    // filter toggle, re-rolled per rebuild. Measuring the string
    // directly at the label's real width (268) with a layout
    // manager takes the guesswork out: same inputs, same height,
    // every single rebuild.
    func cardLabelHeight(for text: String, font: NSFont, maxLines: Int) -> CGFloat {
        let storage = NSTextStorage(string: text, attributes: [.font: font])
        let container = NSTextContainer(size: NSSize(width: 268, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        var lines = 0
        var glyphIndex = 0
        while glyphIndex < layout.numberOfGlyphs {
            var lineRange = NSRange()
            layout.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: &lineRange)
            glyphIndex = NSMaxRange(lineRange)
            lines += 1
        }
        let clamped = min(maxLines, max(1, lines))
        return ceil(CGFloat(clamped) * layout.defaultLineHeight(for: font)) + 1
    }

    // Perf audit F7 round 1: place the visible cards,
    // reusing the views whose render key is unchanged
    // since the last placement. Until now every
    // refreshList rebuilt every card from scratch —
    // rowView's view allocation, constraint activation,
    // text measurement and icon lookup, times the whole
    // visible list, on every capture, delete, edit and
    // sync merge. Now the common cases (one clip
    // captured, one deleted, one edited, a sync page
    // merged) build only the cards that are new or
    // actually changed, move the rest, and tear down
    // only the ones that left.
    //
    // Interactions, deliberately:
    // - F1: this runs only after refreshList's
    //   visibility gate has passed, so hidden refreshes
    //   still defer wholesale; the diff simply spans
    //   however many changes accumulated while hidden.
    // - F4: kept cards keep their identifiers, so
    //   refreshTimeLabels finds their time labels
    //   exactly as before.
    // - F5: a kept image card is never re-bound — its
    //   pending thumbnail decode stays registered and
    //   paints when it lands, as it does today; a
    //   rebuilt card rebinds exactly as today. Reuse
    //   can only ever register FEWER waiters than the
    //   rebuild-everything path did.
    // - Secret reveal: the revealed flag is in the
    //   render key, so toggleSecretReveal's refreshList
    //   rebuilds exactly the one card it flipped.
    // - Theme: applyTheme sets feedForceFullRebuild;
    //   consumed here (after the gate), it tears the
    //   whole feed down and the placement builds fresh.
    // - v2.20.3: the placement below no longer shuffles
    //   views with detach + insert-at-index against the
    //   mutating stack (the Dec 2, 2026 blank-feed
    //   bisect's prime suspect). It builds the desired
    //   view list, reconciles the arrangement in one
    //   pass, and verifies the result — falling back to
    //   a full fresh build, logged, if the stack does
    //   not hold exactly the desired cards.
    func placeCards(_ ordered: [ClipItem]) {
        if feedForceFullRebuild {
            feedForceFullRebuild = false
            for view in listStack.arrangedSubviews {
                listStack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            renderedCardStates = []
        }
        let boards = store.boards
        let autoExpire = store.secretAutoExpireEnabled
        let newStates = ordered.enumerated().map { index, item in
            FeedCardState(id: item.id,
                          key: cardRenderKey(for: item,
                                             badge: index < 9 ? index + 1 : 0,
                                             revealed: revealedSecretIDs.contains(item.id),
                                             autoExpireEnabled: autoExpire,
                                             boards: boards))
        }
        let diff = feedCardDiff(old: renderedCardStates, new: newStates)
        var viewsByID: [String: NSView] = [:]
        for view in listStack.arrangedSubviews {
            if let id = view.identifier?.rawValue { viewsByID[id] = view }
        }
        // Build the desired view list first (v2.20.3): a
        // kept card contributes its existing view — no
        // construction, which is where F7's saving lives —
        // and only a new or changed card is built. A stale
        // view whose key changed is torn down here, before
        // the arrangement is touched.
        var desired: [NSView] = []
        desired.reserveCapacity(ordered.count)
        var builtRows: [NSView] = []
        for (index, item) in ordered.enumerated() {
            if diff.keep.contains(item.id), let kept = viewsByID[item.id] {
                desired.append(kept)
            } else {
                if let stale = viewsByID[item.id] {
                    listStack.removeArrangedSubview(stale)
                    stale.removeFromSuperview()
                    viewsByID[item.id] = nil
                }
                let built = makeCard(item, index: index)
                builtRows.append(built)
                desired.append(built)
            }
        }
        // Sweep whatever the new list no longer wants:
        // anything arranged that is not in the desired set
        // leaves the hierarchy. The stack holds cards and
        // nothing else, so an unidentified or unwanted
        // view is always safe to remove here.
        let desiredSet = Set(desired.map { ObjectIdentifier($0) })
        for view in listStack.arrangedSubviews {
            if desiredSet.contains(ObjectIdentifier(view)) { continue }
            listStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        // Reconcile the arrangement in one pass (v2.20.3):
        // if the arranged order already matches the
        // desired list, nothing moves; otherwise the
        // ARRANGEMENT (not the views) is rebuilt — detach
        // all, re-add in order. v2.20.1's placement instead
        // interleaved detach + insert-at-index against a
        // stack mutating underneath it; on Femi's Mac the
        // feed came up empty on every open of v2.20.1 and
        // v2.20.2 — counts and empty state correct, a full
        // relaunch no cure (Dec 2, 2026; Loom review 19) —
        // and that sequencing is the bisect's prime
        // suspect, so it is gone. Rebuilding an arrangement
        // costs no card construction, so F7's saving is
        // intact.
        let desiredIDs = ordered.map { $0.id }
        func arrangedIDs() -> [String] {
            listStack.arrangedSubviews.map { $0.identifier?.rawValue ?? "" }
        }
        if !feedPlacementVerified(arrangedIDs: arrangedIDs(), desiredIDs: desiredIDs) {
            for view in listStack.arrangedSubviews {
                listStack.removeArrangedSubview(view)
            }
            for view in desired {
                listStack.addArrangedSubview(view)
            }
        }
        // Postcondition (v2.20.3): the stack must now hold
        // exactly the desired cards, in order. If it does
        // not — whatever AppKit just did — this refresh
        // falls back to building every card fresh, the
        // pre-F7 behaviour, and logs the moment, so the
        // root cause can be named from Console evidence
        // instead of another silent blank feed. A bad
        // placement can now cost one slower refresh,
        // never an empty panel.
        if !feedPlacementVerified(arrangedIDs: arrangedIDs(), desiredIDs: desiredIDs) {
            NSLog("ClipKeep: feed placement self-heal fired (wanted \(desiredIDs.count) cards)")
            for view in listStack.arrangedSubviews {
                listStack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            for (index, item) in ordered.enumerated() {
                let fresh = makeCard(item, index: index)
                listStack.addArrangedSubview(fresh)
                applyCardHeightCap(fresh)
            }
        }
        // Height caps for this refresh's new cards (see
        // makeCard): applied only now, with the cards
        // arranged in the stack — and skipped for any
        // card the self-heal fallback above just replaced
        // (the fallback caps its own as it adds them).
        for row in builtRows where listStack.arrangedSubviews.contains(row) {
            applyCardHeightCap(row)
        }
        // Uniform heights last (v2.21.0): every arranged
        // card — kept, built, or self-healed — takes the
        // one feed height.
        applyUniformCardHeights()
        renderedCardStates = newStates
    }

    // One fresh card, built and constrained — the
    // placement above decides where it goes.
    //
    // The height cap is NOT applied here. It anchors the
    // card to the scroll view's clip view, and activating
    // a constraint whose anchors have no common ancestor
    // raises NSGenericException. placeCards builds cards
    // BEFORE arranging them (F7's build-first shape), so
    // a card here is still detached: from v2.20.1 to
    // v2.20.3 this activation threw on the first card of
    // every refresh, AppKit swallowed the exception, the
    // rebuild unwound, and the feed came up blank on
    // every open — counts and empty state correct, tabs
    // with no clips unaffected (the Dec 2, 2026
    // blank-feed root cause, proven by the clean-room CI
    // probe: "Unable to activate constraint with anchors
    // purge-pin.height and NSClipView.height because
    // they have no common ancestor"). The pre-F7 addRow
    // added the row to the stack first, which is why it
    // worked. The cap lives in applyCardHeightCap now,
    // called once the card is arranged.
    func makeCard(_ item: ClipItem, index: Int) -> NSView {
        let row = rowView(for: item, index: index)
        // Fixed-width cards in the horizontal feed. Height is the
        // card's own natural height — the old heightAnchor pin to
        // the stack stretched cards to full panel height and left
        // them mostly blank inside (the other mood in the demo).
        row.widthAnchor.constraint(equalToConstant: 300).isActive = true
        // Card borders are owned by applySelectionBorders —
        // one outline, for the selection only (v2.13.0).
        return row
    }

    // The card height cap (v2.11.0): natural height gets
    // a hard cap — in Femi's Nov 18 screenshot, two cards
    // ballooned to ~1.5× the tallest honest card, empty
    // in the middle, footers sunk to the bottom, while
    // their neighbours stayed compact. Honest heights
    // top out around 285pt (image cards), so the cap
    // sits just above that; the wrapping labels also
    // carry preferredMaxLayoutWidth now (see rowView),
    // which keeps their fitting heights honest in the
    // first place. v2.15.3: the fixed 312 cap became the
    // feed's own height — the clip view's height minus
    // the feed insets — so a card may use every point
    // the panel has, the document can never be taller
    // than the viewport (no vertical scroll, ever), and
    // the anti-balloon guard still holds.
    //
    // Call ONLY with the card already arranged in the
    // feed: the constraint anchors the card to the clip
    // view, and activating it while the card is detached
    // raises (see makeCard).
    func applyCardHeightCap(_ row: NSView) {
        row.heightAnchor.constraint(lessThanOrEqualTo: scrollView.contentView.heightAnchor,
                                    constant: -2 * Self.spaceFeedInset).isActive = true
    }

    // Uniform card heights (v2.21.0, visual audit V1):
    // every card in the feed takes the tallest card's
    // natural height, so the row reads as one clean line
    // of cards — footers aligned along the bottom —
    // instead of each card ending wherever its content
    // did, the short ones over a void. The card layout
    // already pins the footer to the card's bottom and
    // the body to its top, so a stretched card just
    // breathes in the middle, exactly like the tall
    // cards always have.
    //
    // Called at the end of placeCards, with every card
    // arranged: the pins are per-card constants (no
    // cross-view anchors, so the detached-card exception
    // that caused the blank feed cannot recur), but the
    // natural heights are only honest once the kept
    // cards sit in the stack beside the new ones. The
    // previous pass's pins come off BEFORE measuring, so
    // a kept card's fitting height is its natural one,
    // never last refresh's uniform target — the target
    // can shrink as well as grow. The ≤ cap from
    // applyCardHeightCap stays as the outer guard; the
    // target is already capped by the same feed height.
    func applyUniformCardHeights() {
        for pin in uniformCardHeightConstraints { pin.isActive = false }
        uniformCardHeightConstraints.removeAll()
        let cards = listStack.arrangedSubviews
        guard cards.count > 1 else { return }
        let cap = scrollView.contentView.bounds.height - 2 * Self.spaceFeedInset
        guard let target = uniformCardHeightTarget(naturalHeights: cards.map { $0.fittingSize.height },
                                                   cap: cap) else { return }
        for card in cards {
            let pin = card.heightAnchor.constraint(equalToConstant: target)
            pin.isActive = true
            uniformCardHeightConstraints.append(pin)
        }
    }

    func sectionLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    func timeString(_ ts: Double) -> String {
        let f = DateFormatter()
        f.dateFormat = "MMM d, h:mm a"
        return f.string(from: Date(timeIntervalSince1970: ts))
    }

    // MARK: Paste-style cards

    /// Identifier tagging each card's header time label, so
    /// the 60-second refresh (perf audit F4) can find the
    /// labels and update them in place instead of rebuilding
    /// the whole feed to move "39 minutes ago" one minute on.
    static let timeLabelIdentifier = NSUserInterfaceItemIdentifier("clipTimeLabel")

    static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f
    }()

    func relativeTimeString(_ ts: Double) -> String {
        if relativeTimeIsJustNow(ts: ts, now: Date().timeIntervalSince1970) { return "just now" }
        return AppController.relativeFormatter.localizedString(for: Date(timeIntervalSince1970: ts), relativeTo: Date())
    }

    func isLinkItem(_ item: ClipItem) -> Bool {
        clipIsLink(kind: item.kind, text: item.text)
    }

    func bandColor(for item: ClipItem) -> NSColor {
        if item.kind == "color", let hex = item.text, let c = colorFromHex(hex) { return c }
        // Links get their own teal — they used to share Text's
        // green, so the two card types read as one (Nov 17).
        if isLinkItem(item) { return NSColor(red: 0.0, green: 0.6, blue: 0.65, alpha: 1) }
        switch item.kind {
        case "file":
            return NSColor(red: 0.0, green: 0.478, blue: 1.0, alpha: 1)
        case "image":
            return NSColor(red: 0.686, green: 0.322, blue: 0.871, alpha: 1)
        default:
            // Text cards take their colour from the source app, like Paste's.
            let palette: [NSColor] = [
                NSColor(red: 1.0, green: 0.584, blue: 0.0, alpha: 1),
                NSColor(red: 0.0, green: 0.478, blue: 1.0, alpha: 1),
                NSColor(red: 1.0, green: 0.231, blue: 0.188, alpha: 1),
                NSColor(red: 0.196, green: 0.678, blue: 0.902, alpha: 1),
                NSColor(red: 0.345, green: 0.337, blue: 0.839, alpha: 1),
                NSColor(red: 1.0, green: 0.176, blue: 0.333, alpha: 1),
                NSColor(red: 0.204, green: 0.780, blue: 0.349, alpha: 1),
                NSColor(red: 0.686, green: 0.322, blue: 0.871, alpha: 1)
            ]
            let key = item.sourceBundleID ?? item.sourceApp ?? ""
            if key.isEmpty { return palette[0] }
            let sum = key.unicodeScalars.reduce(0) { $0 + Int($1.value) }
            return palette[sum % palette.count]
        }
    }

    func onBandTextColor(for band: NSColor) -> NSColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        (band.usingColorSpace(.sRGB) ?? band).getRed(&r, green: &g, blue: &b, alpha: &a)
        return bandPrefersDarkText(r: r, g: g, b: b) ? NSColor(white: 0.16, alpha: 1) : .white
    }

    func typeLabel(for item: ClipItem) -> String {
        if isLinkItem(item) { return "Link" }
        switch item.kind {
        case "image": return "Image"
        case "file": return "File"
        case "color": return "Colour"
        default: return "Text"
        }
    }

    func sourceAppIcon(for item: ClipItem) -> NSImage? {
        guard let bundleID = item.sourceBundleID,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 24, height: 24)
        return icon
    }

    // MARK: Card thumbnails (v2.12.0 lag fix; perf audit F5)
    //
    // Card surfaces used to decode the full-size image file on
    // every rebuild — NSImage(contentsOf:) in rowView, and again
    // in footerText just to read the dimensions. With an
    // image-heavy history, every panel open and every click paid
    // several full screenshot decodes. Since v2.12.0 each file is
    // decoded once, downsampled to card size (552px ≈ 276pt at
    // 2x), and cached; dimensions come from the image source's
    // properties without decoding pixels at all. Image files are
    // write-once with UUID names, so a name-keyed cache can't go
    // stale. Full originals are still used where fidelity
    // matters: pasteboard writes and the Preview window.
    //
    // F5 (Nov 28, 2026): the cache is now an NSCache charged by
    // decoded bytes (thumbnailCacheBudgetBytes) instead of a
    // dictionary that wiped itself entirely at 300 entries —
    // eviction is gradual and system-managed, so no rebuild
    // re-decodes every visible image card at once. And a cache
    // miss no longer decodes on the caller's thread: the decode
    // runs on thumbnailQueue and the image is set into the card
    // when it lands (bindThumbnail), so a first paint over an
    // image-heavy history shows the empty tile for a beat
    // instead of blocking the panel.
    var thumbnailCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = thumbnailCacheBudgetBytes
        return cache
    }()
    var imageDimsCache: [String: NSSize] = [:]
    private let thumbnailQueue = DispatchQueue(label: "io.starterdev.clipkeep.thumbnails",
                                               qos: .userInitiated, attributes: .concurrent)
    private var thumbnailLoads = ThumbnailLoadBookkeeping()
    // File name -> completions waiting for that file's decode
    // to land. Main thread only, like thumbnailLoads.
    private var thumbnailWaiters: [String: [(NSImage) -> Void]] = [:]

    // The decode itself, unchanged from the pre-F5
    // cardThumbnail: source properties for the dimensions, a
    // 552px CGImageSource thumbnail for the pixels, and a
    // plain NSImage read as the fallback. Touches no app
    // state, so it can run on thumbnailQueue; the caller
    // files the results into the caches on the main thread.
    private static func decodeThumbnailFile(at url: URL) -> (image: NSImage?, dims: NSSize?) {
        var dims: NSSize?
        var result: NSImage?
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
            if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let w = props[kCGImagePropertyPixelWidth] as? Int,
               let h = props[kCGImagePropertyPixelHeight] as? Int {
                dims = NSSize(width: w, height: h)
            }
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 552
            ] as CFDictionary) {
                result = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
        if result == nil { result = NSImage(contentsOf: url) }
        return (result, dims)
    }

    // The NSCache cost of a decoded thumbnail: its pixel
    // size × 4 (thumbnailByteCost). The representation's
    // pixels are the decoded size; an image with no
    // representation falls back to its point size.
    private func thumbnailCost(of image: NSImage) -> Int {
        if let rep = image.representations.first {
            return thumbnailByteCost(width: rep.pixelsWide, height: rep.pixelsHigh)
        }
        return thumbnailByteCost(width: Int(image.size.width), height: Int(image.size.height))
    }

    // Points iv at the thumbnail for name. On a cache hit the
    // image is set synchronously and returned, exactly as the
    // old cardThumbnail behaved. On a miss the view keeps the
    // empty tile it already shows for a not-yet-available
    // image, a background decode starts (or joins the one in
    // flight for the same file), and when it lands the image
    // is set — but only if iv is still tagged for this file:
    // the view is tagged with the file name it was built for
    // (the F4 card-identifier pattern), and cards are torn
    // down and rebuilt constantly, so a late decode must
    // never paint into a card that has moved on to another
    // clip. onLoad fires (main thread) when the image is set
    // late, so a caller can add image-dependent extras at the
    // moment the picture appears; on a hit the caller already
    // has the image from the return value.
    @discardableResult
    func bindThumbnail(forFile name: String, to iv: NSImageView,
                       onLoad: ((NSImage) -> Void)? = nil) -> NSImage? {
        if let cached = thumbnailCache.object(forKey: name as NSString) {
            iv.image = cached
            return cached
        }
        iv.identifier = NSUserInterfaceItemIdentifier(name)
        thumbnailWaiters[name, default: []].append { [weak iv] img in
            guard let iv, iv.identifier?.rawValue == name else { return }
            iv.image = img
            onLoad?(img)
        }
        guard thumbnailLoads.begin(name) else { return nil }
        let url = store.imagesDir.appendingPathComponent(name)
        thumbnailQueue.async { [weak self] in
            let decoded = Self.decodeThumbnailFile(at: url)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.thumbnailLoads.finish(name)
                let waiters = self.thumbnailWaiters.removeValue(forKey: name) ?? []
                if let dims = decoded.dims { self.imageDimsCache[name] = dims }
                guard let image = decoded.image else { return }
                self.thumbnailCache.setObject(image, forKey: name as NSString,
                                              cost: self.thumbnailCost(of: image))
                for waiter in waiters { waiter(image) }
            }
        }
        return nil
    }

    func imageDimensions(forFile name: String) -> NSSize? {
        if let cached = imageDimsCache[name] { return cached }
        // Properties only: reading the header never decodes
        // pixels, so this stays on the caller's thread — F5
        // moved the pixel decode off it, not this. (Pre-F5
        // this rode in on cardThumbnail's decode; the answer
        // is the same, since the old code also took the
        // dimensions from these properties and nothing else.)
        let url = store.imagesDir.appendingPathComponent(name)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let size = NSSize(width: w, height: h)
        imageDimsCache[name] = size
        return size
    }

    func footerText(for item: ClipItem) -> String {
        if isLinkItem(item), let raw = item.text,
           let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           let host = url.host {
            return host
        }
        switch item.kind {
        case "image":
            if let name = item.imageFile, let dims = imageDimensions(forFile: name) {
                // The label names the stored bytes' real
                // format (perf audit F2: JPEG copies now stay
                // JPEG instead of being transcoded to PNG).
                let format = (name as NSString).pathExtension.uppercased()
                return "\(format.isEmpty ? "PNG" : format) · \(Int(dims.width)) × \(Int(dims.height))"
            }
            return "Image"
        case "file":
            if let path = item.filePath,
               let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               let size = attrs[.size] as? NSNumber {
                return ByteCountFormatter.string(fromByteCount: size.int64Value, countStyle: .file)
            }
            return item.preview
        case "color":
            return (item.text ?? "").uppercased()
        default:
            let n = (item.text ?? "").count
            return n == 1 ? "1 character" : "\(n) characters"
        }
    }

    // Card hover lift (v2.11.0, from Femi's polish picks): the
    // card's shadow deepens and spreads while the cursor is over
    // it — the feed's only "this is clickable" signal before the
    // click itself. Shadow only: the selection border and the
    // copy/paste flash both work through the border and are
    // untouched by this.
    func setCardHover(_ card: NSView, hovering: Bool) {
        guard let layer = card.layer else { return }
        let toOpacity: Float = hovering ? 0.18 : 0.08
        let toRadius: CGFloat = hovering ? 12 : 6
        let opacityAnim = CABasicAnimation(keyPath: "shadowOpacity")
        opacityAnim.fromValue = layer.presentation()?.shadowOpacity ?? layer.shadowOpacity
        opacityAnim.toValue = toOpacity
        opacityAnim.duration = 0.15
        layer.add(opacityAnim, forKey: "shadowOpacity")
        let radiusAnim = CABasicAnimation(keyPath: "shadowRadius")
        radiusAnim.fromValue = layer.presentation()?.shadowRadius ?? layer.shadowRadius
        radiusAnim.toValue = toRadius
        radiusAnim.duration = 0.15
        layer.add(radiusAnim, forKey: "shadowRadius")
        layer.shadowOpacity = toOpacity
        layer.shadowRadius = toRadius
        // Hover wash (Nov 18, Femi's hover Loom): the shadow
        // lift alone did not read on the frosted panel — at
        // 0:38 in his recording a hovered card looked
        // untouched. Blend the theme's hover wash into the
        // card's own background as well (black 6% on Warm,
        // white 10% on the dark themes — the wash colour's
        // alpha is the blend fraction), animated on the same
        // 0.15s beat, so hover registers at a glance in every
        // theme. The copy/paste flash uses the border + a
        // chip, so the two never fight.
        if let wash = currentTheme.hoverWash.usingColorSpace(.sRGB),
           let base = currentTheme.cardBG.usingColorSpace(.sRGB) {
            let washColour = NSColor(red: wash.redComponent, green: wash.greenComponent,
                                     blue: wash.blueComponent, alpha: 1)
            let target = base.blended(withFraction: hovering ? wash.alphaComponent : 0,
                                           of: washColour) ?? base
            let bgAnim = CABasicAnimation(keyPath: "backgroundColor")
            bgAnim.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
            bgAnim.toValue = target.cgColor
            bgAnim.duration = 0.15
            layer.add(bgAnim, forKey: "backgroundColor")
            layer.backgroundColor = target.cgColor
        }
    }

    // Card footer actions are icon buttons (v2.4.0 button
    // overhaul): pin, stack, delete as SF Symbols with hover
    // washes. Delete is the danger variant — it washes red on
    // hover so the destructive action reads as one; a pinned
    // clip's pin stays accent-filled.
    func cardIconButton(symbol: String, action: Selector, id: String, tip: String,
                        danger: Bool = false, active: Bool = false) -> HoverButton {
        let b = HoverButton(frame: .zero)
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tip) {
            b.image = img.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
        }
        b.imagePosition = .imageOnly
        b.target = self
        b.action = action
        // Legibility (v2.11.0): the footer glyphs were the
        // faintest thing on the card at secondaryLabelColor.
        // The tint is the THEME's own static colour, never a
        // derived system colour: labelColor.withAlphaComponent
        // (the v2.11.0 code) resolves the dynamic colour in
        // the APP's appearance at build time — on a dark-mode
        // Mac it bakes white, which then draws white-on-white
        // on Warm Tint's cards and the footer icons vanish
        // (Femi's Loom, Nov 18). The pinned state keeps the
        // accent, delete keeps its red hover.
        b.baseTint = active ? currentTheme.accent : currentTheme.iconTint
        b.hoverBG = currentTheme.hoverWash
        b.pressedBG = currentTheme.pressedWash
        if danger {
            b.hoverTint = .systemRed
            b.hoverBG = NSColor.systemRed.withAlphaComponent(0.12)
        }
        b.toolTip = tip
        b.identifier = NSUserInterfaceItemIdentifier(id)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    func rowView(for item: ClipItem, index: Int) -> NSView {
        let band = bandColor(for: item)
        let onBand = onBandTextColor(for: band)
        // Secret masking (v2.20.0 round 2): everything this
        // card renders for the clip's text goes through
        // displayPreview — the fixed mask while the clip is
        // masked, its ordinary preview once revealed (or
        // for any non-secret clip). The real text is never
        // handed to a label, a tooltip or a height
        // measurement while masked.
        let secretRevealed = item.isSecret && revealedSecretIDs.contains(item.id)
        let displayPreview = secretDisplayPreview(for: item, revealed: secretRevealed)

        let card = NSView()
        card.identifier = NSUserInterfaceItemIdentifier(item.id)
        card.wantsLayer = true
        card.layer?.backgroundColor = currentTheme.cardBG.cgColor
        card.layer?.cornerRadius = 14
        card.layer?.borderWidth = 1
        card.layer?.borderColor = currentTheme.cardBorder.cgColor
        card.layer?.shadowColor = NSColor.black.cgColor
        card.layer?.shadowOpacity = 0.08
        card.layer?.shadowRadius = 6
        card.layer?.shadowOffset = NSSize(width: 0, height: -2)
        card.translatesAutoresizingMaskIntoConstraints = false

        // Header band: type + relative time on the left, source-app badge right.
        let header = NSView()
        header.wantsLayer = true
        header.layer?.backgroundColor = band.cgColor
        header.layer?.cornerRadius = 14
        header.layer?.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        header.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(header)

        let typeText = NSTextField(labelWithString: typeLabel(for: item))
        typeText.font = NSFont.systemFont(ofSize: 12.5, weight: .bold)
        typeText.textColor = onBand
        typeText.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(typeText)

        let timeText = NSTextField(labelWithString: relativeTimeString(item.createdAt))
        timeText.identifier = Self.timeLabelIdentifier
        timeText.font = NSFont.systemFont(ofSize: 10.5)
        timeText.textColor = onBand.withAlphaComponent(0.85)
        timeText.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(timeText)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: card.topAnchor),
            header.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 46),
            typeText.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: Self.spaceCardPad),
            typeText.topAnchor.constraint(equalTo: header.topAnchor, constant: 6),
            timeText.leadingAnchor.constraint(equalTo: typeText.leadingAnchor),
            timeText.topAnchor.constraint(equalTo: typeText.bottomAnchor, constant: 1)
        ])

        var lastInHeader: NSLayoutXAxisAnchor = typeText.trailingAnchor
        if index < 9 {
            let badge = NSTextField(labelWithString: "⌘\(index + 1)")
            badge.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
            badge.textColor = onBand.withAlphaComponent(0.8)
            badge.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(badge)
            NSLayoutConstraint.activate([
                badge.leadingAnchor.constraint(equalTo: lastInHeader, constant: 8),
                badge.centerYAnchor.constraint(equalTo: typeText.centerYAnchor)
            ])
            lastInHeader = badge.trailingAnchor
        }
        if item.pinned {
            // SF Symbol, not the 📌 emoji (v2.11.0 icon pass) —
            // same reasoning as the menu-bar item: the emoji sat
            // at a different weight and baseline than everything
            // around it.
            let pinMark = NSImageView()
            if let img = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "Pinned") {
                pinMark.image = img.withSymbolConfiguration(
                    NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
            }
            pinMark.contentTintColor = onBand
            pinMark.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(pinMark)
            NSLayoutConstraint.activate([
                pinMark.leadingAnchor.constraint(equalTo: lastInHeader, constant: 8),
                pinMark.centerYAnchor.constraint(equalTo: typeText.centerYAnchor),
                pinMark.widthAnchor.constraint(equalToConstant: 12),
                pinMark.heightAnchor.constraint(equalToConstant: 12)
            ])
            lastInHeader = pinMark.trailingAnchor
        }
        if item.isSecret {
            // The secret marker (v2.20.0 round 2): a lock
            // glyph + "Secret", in the header beside the
            // type label, in the band's own colours — the
            // card says what it is even while its text is
            // masked. The glyph flips to an open lock while
            // the clip is revealed for this session.
            let lockMark = NSImageView()
            if let img = NSImage(systemSymbolName: secretRevealed ? "lock.open.fill" : "lock.fill",
                                 accessibilityDescription: "Secret") {
                lockMark.image = img.withSymbolConfiguration(
                    NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
            }
            lockMark.contentTintColor = onBand
            lockMark.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(lockMark)
            let secretText = NSTextField(labelWithString: "Secret")
            secretText.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
            secretText.textColor = onBand.withAlphaComponent(0.85)
            secretText.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(secretText)
            NSLayoutConstraint.activate([
                lockMark.leadingAnchor.constraint(equalTo: lastInHeader, constant: 8),
                lockMark.centerYAnchor.constraint(equalTo: typeText.centerYAnchor),
                lockMark.widthAnchor.constraint(equalToConstant: 12),
                lockMark.heightAnchor.constraint(equalToConstant: 12),
                secretText.leadingAnchor.constraint(equalTo: lockMark.trailingAnchor, constant: 3),
                secretText.centerYAnchor.constraint(equalTo: typeText.centerYAnchor)
            ])
            lastInHeader = secretText.trailingAnchor
        }
        if item.isSnippet {
            // The snippet marker (roadmap #8): the same
            // glyph + word shape as the secret marker, so
            // the header's vocabulary stays consistent — a
            // card says it is a template before you paste
            // it and meet the fill-in sheet.
            let braceMark = NSImageView()
            if let img = NSImage(systemSymbolName: "curlybraces", accessibilityDescription: "Snippet") {
                braceMark.image = img.withSymbolConfiguration(
                    NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
            }
            braceMark.contentTintColor = onBand
            braceMark.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(braceMark)
            let snippetText = NSTextField(labelWithString: "Snippet")
            snippetText.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
            snippetText.textColor = onBand.withAlphaComponent(0.85)
            snippetText.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(snippetText)
            NSLayoutConstraint.activate([
                braceMark.leadingAnchor.constraint(equalTo: lastInHeader, constant: 8),
                braceMark.centerYAnchor.constraint(equalTo: typeText.centerYAnchor),
                braceMark.widthAnchor.constraint(equalToConstant: 12),
                braceMark.heightAnchor.constraint(equalToConstant: 12),
                snippetText.leadingAnchor.constraint(equalTo: braceMark.trailingAnchor, constant: 3),
                snippetText.centerYAnchor.constraint(equalTo: typeText.centerYAnchor)
            ])
            lastInHeader = snippetText.trailingAnchor
        }
        var appBadgeLeading: NSLayoutXAxisAnchor? = nil
        if let icon = sourceAppIcon(for: item) {
            let badgeBox = NSView()
            badgeBox.wantsLayer = true
            badgeBox.layer?.backgroundColor = NSColor.white.cgColor
            badgeBox.layer?.cornerRadius = 8
            badgeBox.layer?.shadowColor = NSColor.black.cgColor
            badgeBox.layer?.shadowOpacity = 0.15
            badgeBox.layer?.shadowRadius = 3
            badgeBox.layer?.shadowOffset = NSSize(width: 0, height: -1)
            badgeBox.translatesAutoresizingMaskIntoConstraints = false
            let iv = NSImageView(image: icon)
            iv.translatesAutoresizingMaskIntoConstraints = false
            badgeBox.addSubview(iv)
            header.addSubview(badgeBox)
            appBadgeLeading = badgeBox.leadingAnchor
            NSLayoutConstraint.activate([
                badgeBox.widthAnchor.constraint(equalToConstant: 32),
                badgeBox.heightAnchor.constraint(equalToConstant: 32),
                badgeBox.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -Self.spaceCardPad),
                badgeBox.centerYAnchor.constraint(equalTo: header.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 24),
                iv.heightAnchor.constraint(equalToConstant: 24),
                iv.centerXAnchor.constraint(equalTo: badgeBox.centerXAnchor),
                iv.centerYAnchor.constraint(equalTo: badgeBox.centerYAnchor)
            ])
        }

        // Body: the clip itself, Paste-style.
        let body = NSStackView()
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 8
        body.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(body)

        func fullWidth(_ v: NSView) {
            v.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        }

        switch item.kind {
        case "image":
            let iv = NSImageView()
            // OCR text no longer prints on the card — the wrapping
            // label grew to the full text and swamped it. The card
            // shows a "Contains text" chip + one-line teaser; the
            // full text lives in Preview. No text → just the
            // picture; the dimensions live in the footer either
            // way (v2.21.0 — they used to ALSO sit under the
            // picture, printed twice).
            let ocrText = item.ocrText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var loadedThumb: NSImage?
            if let name = item.imageFile {
                // Perf audit F5: a cache miss no longer decodes
                // on this thread — the tile below stays empty
                // for a beat and bindThumbnail sets the image
                // when the background decode lands.
                // v2.21.0 (visual audit V7): whichever way the
                // picture arrives, it is re-rendered aspect-FILL
                // at the tile's exact size (268 × 150 — the body
                // width and the tile height below), so the tile
                // shows the picture edge to edge instead of
                // letterboxed in grey.
                loadedThumb = bindThumbnail(forFile: name, to: iv) { [weak iv] img in
                    guard let iv else { return }
                    iv.image = aspectFillImage(img, targetWidth: 268, targetHeight: 150)
                }
                if let thumb = loadedThumb {
                    iv.image = aspectFillImage(thumb, targetWidth: 268, targetHeight: 150)
                }
            }
            // A pulled image clip whose bytes aren't local
            // yet renders as the empty tile above; rendering
            // it is what asks the engine to fetch them.
            if item.imageFile == nil {
                syncEngine.fetchImageIfNeeded(item)
            }
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.wantsLayer = true
            iv.layer?.cornerRadius = 8
            iv.layer?.masksToBounds = true
            iv.layer?.backgroundColor = NSColor(white: 0.95, alpha: 1).cgColor
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.heightAnchor.constraint(equalToConstant: 150).isActive = true
            body.addArrangedSubview(iv)
            fullWidth(iv)
            if !ocrText.isEmpty {
                let metaRow = NSStackView()
                metaRow.orientation = .horizontal
                metaRow.alignment = .centerY
                metaRow.spacing = 6
                let chip = NSView()
                chip.wantsLayer = true
                chip.layer?.backgroundColor = currentTheme.trackBG.cgColor
                chip.layer?.cornerRadius = 6
                chip.translatesAutoresizingMaskIntoConstraints = false
                let chipLabel = NSTextField(labelWithString: "Contains text")
                chipLabel.font = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
                chipLabel.textColor = .secondaryLabelColor
                chipLabel.translatesAutoresizingMaskIntoConstraints = false
                chip.addSubview(chipLabel)
                NSLayoutConstraint.activate([
                    chipLabel.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 6),
                    chipLabel.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -6),
                    chipLabel.topAnchor.constraint(equalTo: chip.topAnchor, constant: 2),
                    chipLabel.bottomAnchor.constraint(equalTo: chip.bottomAnchor, constant: -2)
                ])
                metaRow.addArrangedSubview(chip)
                let teaser = NSTextField(labelWithString: String(ocrText.split(separator: "\n").first ?? ""))
                teaser.font = NSFont.systemFont(ofSize: 11)
                teaser.textColor = .secondaryLabelColor
                teaser.lineBreakMode = .byTruncatingTail
                teaser.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                metaRow.addArrangedSubview(teaser)
                body.addArrangedSubview(metaRow)
                fullWidth(metaRow)
            }
        case "file":
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 10
            if let path = item.filePath {
                let icon = NSWorkspace.shared.icon(forFile: path)
                icon.size = NSSize(width: 34, height: 34)
                row.addArrangedSubview(NSImageView(image: icon))
            }
            let texts = NSStackView()
            texts.orientation = .vertical
            texts.alignment = .leading
            texts.spacing = 1
            let name = NSTextField(labelWithString: item.preview)
            name.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
            name.textColor = .labelColor
            name.lineBreakMode = .byTruncatingTail
            texts.addArrangedSubview(name)
            if let path = item.filePath {
                let p = NSTextField(labelWithString: (path as NSString).deletingLastPathComponent)
                p.font = NSFont.systemFont(ofSize: 11)
                p.textColor = .secondaryLabelColor
                p.lineBreakMode = .byTruncatingMiddle
                texts.addArrangedSubview(p)
                p.widthAnchor.constraint(lessThanOrEqualTo: texts.widthAnchor).isActive = true
            }
            row.addArrangedSubview(texts)
            body.addArrangedSubview(row)
            fullWidth(row)
        case "color":
            if let hex = item.text, let color = colorFromHex(hex) {
                let swatch = NSView()
                swatch.wantsLayer = true
                swatch.layer?.backgroundColor = color.cgColor
                swatch.layer?.cornerRadius = 8
                swatch.layer?.borderWidth = 1
                swatch.layer?.borderColor = NSColor.separatorColor.cgColor
                swatch.translatesAutoresizingMaskIntoConstraints = false
                swatch.heightAnchor.constraint(equalToConstant: 54).isActive = true
                body.addArrangedSubview(swatch)
                fullWidth(swatch)
            }
        default:
            if isLinkItem(item) {
                enrichLinkIfNeeded(item)
                if let name = item.linkImageFile {
                    let iv = NSImageView()
                    // Perf audit F5: sets the image now on a
                    // cache hit, or when the background decode
                    // lands on a miss (the tile shows its empty
                    // state meanwhile, as it always has for an
                    // image that isn't available yet).
                    bindThumbnail(forFile: name, to: iv)
                    iv.imageScaling = .scaleProportionallyUpOrDown
                    iv.wantsLayer = true
                    iv.layer?.cornerRadius = 8
                    iv.layer?.masksToBounds = true
                    iv.layer?.backgroundColor = NSColor(white: 0.95, alpha: 1).cgColor
                    iv.translatesAutoresizingMaskIntoConstraints = false
                    iv.heightAnchor.constraint(equalToConstant: 120).isActive = true
                    body.addArrangedSubview(iv)
                    fullWidth(iv)
                }
                if let title = item.linkTitle, !title.isEmpty {
                    // Decoded at display time as well as fetch
                    // time (v2.13.0): clips captured before
                    // v2.11.0 still carry the raw entity in
                    // their stored title (&#8211; on Femi's
                    // Nov 18 panel screenshot).
                    let t = NSTextField(wrappingLabelWithString: cleanLinkTitle(title))
                    t.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
                    t.textColor = .labelColor
                    t.maximumNumberOfLines = 2
                    t.lineBreakMode = .byWordWrapping
                    // Wrapping labels inside the horizontal feed
                    // need their layout width up front (268 = card
                    // 300 − 32 insets, the card padding since
                    // v2.15.0): without it, the fitting
                    // pass can price the label at a sliver width
                    // and its "height" balloons — the cavern cards
                    // in Femi's Nov 18 screenshot.
                    t.preferredMaxLayoutWidth = 268
                    // Same treatment as the text label (v2.15.5):
                    // exact height from the string, ≤38 cap as a
                    // guard (the title wraps to at most 2 lines).
                    t.heightAnchor.constraint(lessThanOrEqualToConstant: 38).isActive = true
                    t.heightAnchor.constraint(equalToConstant: cardLabelHeight(for: cleanLinkTitle(title), font: NSFont.systemFont(ofSize: 12.5, weight: .semibold), maxLines: 2)).isActive = true
                    body.addArrangedSubview(t)
                    fullWidth(t)
                }
                let u = NSTextField(labelWithString: displayPreview)
                u.font = NSFont.systemFont(ofSize: 11.5)
                u.textColor = .secondaryLabelColor
                u.lineBreakMode = .byTruncatingMiddle
                body.addArrangedSubview(u)
                fullWidth(u)
            } else {
                let label = NSTextField(wrappingLabelWithString: displayPreview)
                label.font = NSFont.systemFont(ofSize: 13)
                label.textColor = .labelColor
                label.maximumNumberOfLines = 5
                label.lineBreakMode = .byWordWrapping
                label.preferredMaxLayoutWidth = 268   // see the link-title note above
                // Height is set exactly, from the string itself
                // (v2.15.5, see cardLabelHeight): the label
                // wraps at 5 lines, and AppKit's fitting
                // height for it proved unstable — the "cavern
                // cards" (identical 6-character clips rendering
                // at different heights, Nov 18). The ≤88 cap stays
                // as a guard; the exact height does the real work.
                // The line-break mode must stay .byWordWrapping
                // (v2.16.1): with .byTruncatingTail the cell
                // truncated each hard line instead of wrapping,
                // so the display never matched the measured
                // height — Femi's Nov 19 screenshot showed
                // 248/194/96-character clips as one truncated
                // line each inside 5/4/2-line-tall cards.
                label.heightAnchor.constraint(lessThanOrEqualToConstant: 88).isActive = true
                label.heightAnchor.constraint(equalToConstant: cardLabelHeight(for: displayPreview, font: NSFont.systemFont(ofSize: 13), maxLines: 5)).isActive = true
                body.addArrangedSubview(label)
                fullWidth(label)
            }
        }

        // Footer: actions left and right, Paste-style metadata centred.
        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(footer)

        let pin = cardIconButton(symbol: item.pinned ? "pin.fill" : "pin", action: #selector(pinClicked(_:)), id: item.id, tip: item.pinned ? "Unpin" : "Pin", active: item.pinned)
        footer.addSubview(pin)

        let boardButton = NSPopUpButton(frame: .zero, pullsDown: true)
        boardButton.isBordered = false
        boardButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        boardButton.contentTintColor = .secondaryLabelColor
        boardButton.toolTip = "Move to a pinboard"
        boardButton.identifier = NSUserInterfaceItemIdentifier(item.id)
        boardButton.translatesAutoresizingMaskIntoConstraints = false
        let headerItem = NSMenuItem(title: item.board ?? "Board", action: nil, keyEquivalent: "")
        boardButton.menu?.addItem(headerItem)
        let noneItem = NSMenuItem(title: "No board", action: #selector(boardChosen(_:)), keyEquivalent: "")
        noneItem.target = self
        noneItem.identifier = NSUserInterfaceItemIdentifier(item.id)
        noneItem.representedObject = nil as String?
        boardButton.menu?.addItem(noneItem)
        for name in store.boards {
            let menuItem = NSMenuItem(title: name, action: #selector(boardChosen(_:)), keyEquivalent: "")
            menuItem.target = self
            menuItem.identifier = NSUserInterfaceItemIdentifier(item.id)
            menuItem.representedObject = name
            boardButton.menu?.addItem(menuItem)
        }
        let newItem = NSMenuItem(title: "New board…", action: #selector(newBoardChosen(_:)), keyEquivalent: "")
        newItem.target = self
        newItem.identifier = NSUserInterfaceItemIdentifier(item.id)
        boardButton.menu?.addItem(newItem)
        footer.addSubview(boardButton)

        let stack = cardIconButton(symbol: "square.stack.3d.up", action: #selector(stackClicked(_:)), id: item.id, tip: "Add to the Paste Stack")
        footer.addSubview(stack)
        let del = cardIconButton(symbol: "trash", action: #selector(deleteClicked(_:)), id: item.id, tip: "Delete this clip", danger: true)
        footer.addSubview(del)

        // The reveal toggle (v2.20.0 round 2): secret cards
        // only, in the footer's trailing action group. The
        // eye flips with the state — open eye offers the
        // reveal, slashed eye offers the re-hide.
        var revealButton: HoverButton? = nil
        if item.isSecret {
            let reveal = cardIconButton(symbol: secretRevealed ? "eye.slash" : "eye",
                                        action: #selector(secretRevealClicked(_:)), id: item.id,
                                        tip: secretRevealed ? "Hide secret" : "Reveal secret")
            footer.addSubview(reveal)
            revealButton = reveal
        }

        // A secret's footer names it and its fate instead
        // of the character count (v2.20.0 round 2) — the
        // count would leak the masked text's length.
        let meta = NSTextField(labelWithString: secretFooterHint(isSecret: item.isSecret,
                                                                 autoExpireEnabled: store.secretAutoExpireEnabled)
                                                ?? footerText(for: item))
        meta.font = NSFont.systemFont(ofSize: 11)
        meta.textColor = .secondaryLabelColor
        meta.alignment = .center
        meta.lineBreakMode = .byTruncatingTail
        // The metadata yields first when the footer is tight —
        // until v2.11.0 the board popup was the one squeezed,
        // down to "Bo…" (Femi's Nov 18 screenshot).
        // v2.21.0 (visual audit V4): the label used to be
        // pinned to the footer's centre AND bounded on both
        // sides — the centre pin meant its width could never
        // exceed twice the SHORTER side's clearance (~56pt),
        // so "120 characters" truncated to "120 charact…"
        // despite free space on the other side. The label
        // now spans the whole middle region between the
        // board popup and the action group, and its centred
        // alignment centres the text inside that span.
        meta.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        meta.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(meta)

        // Invisible click target over header + body. Click
        // model (v2.16.3, Femi's calls): a single click
        // selects the card; a double-click PASTES the clip
        // into the app underneath (v2.13.0 pasted too;
        // v2.14.0 switched double-click to copy-only at his
        // word then, and on Nov 21, 2026 he asked for the
        // paste back — copying and then pasting separately
        // was friction). Copy-only lives on the right-click
        // menu's Copy, which still closes the panel once
        // the flash lands (v2.14.1). Pasting also lives on
        // Enter, ⌘1–9 and the card's paste button. The
        // Settings toggle makes a single click paste
        // instead; the wiring reads it live, no rebuild
        // needed.
        let click = ClickView()
        click.identifier = NSUserInterfaceItemIdentifier(item.id)
        click.onClick = { [weak self] clickCount in
            guard let self else { return }
            self.cancelCopyDismiss()
            if self.pasteOnSingleClick {
                self.pasteBack(item)
            } else if clickCount >= 2 {
                self.pasteBack(item)
            } else {
                self.selectedItemID = item.id
                self.applySelectionBorders()
            }
        }
        click.onHover = { [weak self] hovering in self?.setCardHover(card, hovering: hovering) }
        click.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(click)

        // Preview / edit button in the header — added after the click
        // overlay so the overlay does not swallow its clicks.
        let previewBtn = NSButton()
        if let img = NSImage(systemSymbolName: "eye", accessibilityDescription: "Preview") {
            previewBtn.image = img.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        }
        previewBtn.bezelStyle = .inline
        previewBtn.isBordered = false
        previewBtn.contentTintColor = onBand
        previewBtn.toolTip = "Preview / Edit"
        previewBtn.target = self
        previewBtn.action = #selector(previewClicked(_:))
        previewBtn.identifier = NSUserInterfaceItemIdentifier(item.id)
        previewBtn.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(previewBtn)

        let menu = cardMenu(for: item)
        card.menu = menu
        click.menu = menu
        footer.menu = menu

        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: header.bottomAnchor, constant: Self.spaceCardPad),
            body.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: Self.spaceCardPad),
            body.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -Self.spaceCardPad),

            footer.topAnchor.constraint(equalTo: body.bottomAnchor, constant: 8),
            footer.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            footer.heightAnchor.constraint(equalToConstant: 32),
            footer.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),

            click.topAnchor.constraint(equalTo: card.topAnchor),
            click.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            click.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            click.bottomAnchor.constraint(equalTo: footer.topAnchor),

            previewBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            previewBtn.trailingAnchor.constraint(equalTo: appBadgeLeading ?? header.trailingAnchor, constant: appBadgeLeading == nil ? -Self.spaceCardPad : -6),
            previewBtn.widthAnchor.constraint(equalToConstant: 26),
            previewBtn.heightAnchor.constraint(equalToConstant: 26),

            pin.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: Self.spaceCardPad),
            pin.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            pin.widthAnchor.constraint(equalToConstant: 28),
            pin.heightAnchor.constraint(equalToConstant: 28),
            boardButton.leadingAnchor.constraint(equalTo: pin.trailingAnchor, constant: 8),
            boardButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            del.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -Self.spaceCardPad),
            del.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            del.widthAnchor.constraint(equalToConstant: 28),
            del.heightAnchor.constraint(equalToConstant: 28),
            stack.trailingAnchor.constraint(equalTo: del.leadingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            stack.widthAnchor.constraint(equalToConstant: 28),
            stack.heightAnchor.constraint(equalToConstant: 28),
            meta.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            meta.leadingAnchor.constraint(equalTo: boardButton.trailingAnchor, constant: 8),
            meta.trailingAnchor.constraint(equalTo: revealButton?.leadingAnchor ?? stack.leadingAnchor, constant: -8)
        ])
        if let revealButton {
            NSLayoutConstraint.activate([
                revealButton.trailingAnchor.constraint(equalTo: stack.leadingAnchor, constant: -4),
                revealButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
                revealButton.widthAnchor.constraint(equalToConstant: 28),
                revealButton.heightAnchor.constraint(equalToConstant: 28)
            ])
        }

        return card
    }

    // MARK: Actions

    func item(for sender: NSButton) -> ClipItem? {
        guard let id = sender.identifier?.rawValue else { return nil }
        return store.items.first { $0.id == id }
    }

    func item(for menuItem: NSMenuItem) -> ClipItem? {
        guard let id = menuItem.identifier?.rawValue else { return nil }
        return store.items.first { $0.id == id }
    }

    @objc func itemClicked(_ sender: NSButton) {
        guard let item = item(for: sender) else { return }
        pasteBack(item)
    }

    @objc func pinClicked(_ sender: NSButton) {
        guard let found = item(for: sender) else { return }
        togglePin(id: found.id)
    }

    @objc func boardChosen(_ sender: NSMenuItem) {
        guard let found = item(for: sender),
              let idx = store.items.firstIndex(where: { $0.id == found.id }) else { return }
        store.items[idx].board = sender.representedObject as? String
        store.touch(id: found.id)
        store.save()
        noteSyncMutation(found.id)
        refreshList()
    }

    @objc func newBoardChosen(_ sender: NSMenuItem) {
        guard let found = item(for: sender) else { return }
        let alert = NSAlert()
        alert.messageText = "New pinboard"
        alert.informativeText = "Name the board — the clip will be filed on it, and boarded clips never expire."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = "e.g. Snippets"
        alert.accessoryView = field
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        panel.makeKeyAndOrderFront(nil)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if !store.boards.contains(name) {
            store.boards = store.boards + [name]
        }
        if let idx = store.items.firstIndex(where: { $0.id == found.id }) {
            store.items[idx].board = name
            store.touch(id: found.id)
            store.save()
            noteSyncMutation(found.id)
        }
        refreshList()
    }

    @objc func stackClicked(_ sender: NSButton) {
        guard let found = item(for: sender) else { return }
        if !stackIDs.contains(found.id) {
            stackIDs.append(found.id)
        }
        refreshList()
    }

    @objc func pasteNextClicked() {
        pasteNextFromStack()
    }

    @objc func clearStackClicked() {
        stackIDs.removeAll()
        refreshList()
    }

    @objc func deleteClicked(_ sender: NSButton) {
        guard let found = item(for: sender) else { return }
        store.remove(found)
        store.save()
        noteSyncMutation(found.id)
        refreshList()
    }

    @objc func clearHistory() {
        // Confirmation (v2.15.5): this deletes every unpinned
        // clip and its image files, irreversibly, and it sits one
        // click away in Settings and the ••• menu — one stray
        // click used to wipe the history with no way back.
        let alert = NSAlert()
        alert.messageText = "Clear history?"
        alert.informativeText = "All unpinned clips will be deleted, including their image files. Pinned and boarded clips are kept. This can't be undone."
        alert.addButton(withTitle: "Clear History")
        alert.addButton(withTitle: "Cancel")
        if panel.isVisible { panel.makeKeyAndOrderFront(nil) }
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        store.clearHistory()
        // The clear tombstoned everything it removed: file
        // them all with the outbox so the deletions sync.
        for stone in store.tombstones { noteSyncMutation(stone.id) }
        refreshList()
    }

    @objc func togglePause() {
        capturePaused.toggle()
        refreshStatusItem()
    }

    // The panel's "•••" menu (built fresh on every click, so the
    // Pause/Resume label is always right). Grouped slim since
    // v2.26.0: daily actions only — set-once preferences (History
    // Limit, Theme, Menu Bar Icon, Reduce Transparency, Reset
    // Panel Size) live in Settings, and Excluded Apps / Clear
    // History live in the ClipKeep app menu.
    @objc func showOverflowMenu(_ sender: NSButton) {
        guard let event = NSApp.currentEvent else { return }
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
            mi.target = self
            menu.addItem(mi)
        }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        if !version.isEmpty {
            let header = NSMenuItem(title: "ClipKeep v\(version)", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
        }
        add(capturePaused ? "Resume Capture" : "Pause Capture", #selector(togglePause))
        add("Protected…", #selector(showProtected))
        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        add("Check for Updates…", #selector(checkForUpdateClicked))
        menu.addItem(.separator())
        add("Quit ClipKeep", #selector(quitApp))
        NSMenu.popUpContextMenu(menu, with: event, for: sender)
    }

    @objc func quitApp() {
        NSApp.terminate(nil)
    }

    @objc func resetPanelSize() {
        // The frame is fixed since v2.9.1, so this simply
        // re-applies it. (It also used to clear the retired
        // saved-frame key; v2.16.0 removed that plumbing — the
        // stale V3–V6 keys are purged at launch instead.)
        applyFixedPanelFrame()
    }

    // MARK: Excluded apps

    @objc func showExclusions() {
        if exclusionsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 320),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Excluded apps — copies from these are never recorded"
            window.isReleasedWhenClosed = false
            window.level = .floating   // above the panel (v2.13.0) — see buildSettingsWindow
            // Same collapse guard as the Settings window (Nov
            // 18): fixed-size window + a scroll view with no
            // minimum size anywhere in its sizing chain.
            window.contentMinSize = NSSize(width: 400, height: 320)
            window.contentMaxSize = NSSize(width: 400, height: 320)
            let content = NSView()
            window.contentView = content

            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 6
            stack.translatesAutoresizingMaskIntoConstraints = false
            let scroll = NSScrollView()
            scroll.hasVerticalScroller = true
            scroll.borderType = .bezelBorder
            scroll.translatesAutoresizingMaskIntoConstraints = false
            // FlippedView, not a plain NSView (v2.12.0): in a
            // non-flipped document view the top-pinned stack
            // renders from the bottom — the list opened scrolled
            // to the wrong end with rows clipped, the same bug
            // class as the panel feed's v2.2.1 strip bug. The
            // bottom constraint is an equality so the document
            // is exactly as tall as its content.
            let clipView = FlippedView()
            clipView.addSubview(stack)
            scroll.documentView = clipView
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: clipView.leadingAnchor, constant: 8),
                stack.trailingAnchor.constraint(equalTo: clipView.trailingAnchor, constant: -8),
                stack.topAnchor.constraint(equalTo: clipView.topAnchor, constant: 8),
                stack.bottomAnchor.constraint(equalTo: clipView.bottomAnchor, constant: -8),
                clipView.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
            ])
            content.addSubview(scroll)

            let addButton = NSButton(title: "Add app…", target: self, action: #selector(addExcludedApp))
            addButton.bezelStyle = .rounded
            addButton.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(addButton)

            let note = NSTextField(labelWithString: "Password managers are already skipped automatically (concealed copies).")
            note.font = NSFont.systemFont(ofSize: 11)
            note.textColor = .secondaryLabelColor
            note.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(note)

            NSLayoutConstraint.activate([
                scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
                scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
                scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
                scroll.bottomAnchor.constraint(equalTo: addButton.topAnchor, constant: -8),
                // Floors, matching the Settings tab (Nov 18).
                scroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 320),
                scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
                addButton.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
                addButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
                note.leadingAnchor.constraint(equalTo: addButton.trailingAnchor, constant: 10),
                note.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
                note.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -10)
            ])

            exclusionsWindow = window
            exclusionsStack = stack
        }
        refreshExclusionsList()
        exclusionsWindow?.center()
        exclusionsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func appName(forBundleID bundleID: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path)
        }
        return bundleID
    }

    // One excluded-app row, shared by the standalone window
    // and the Settings tab so the two lists can never drift
    // apart: the app's own icon (Nov 18 — the rows were bare
    // name + Remove, the only list in the app with no icons),
    // its name, and Remove.
    func exclusionRow(for bundleID: String) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .centerY
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let iconView = NSImageView()
            iconView.image = NSWorkspace.shared.icon(forFile: url.path)
            iconView.imageScaling = .scaleProportionallyUpOrDown
            iconView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                iconView.widthAnchor.constraint(equalToConstant: 16),
                iconView.heightAnchor.constraint(equalToConstant: 16)
            ])
            row.addArrangedSubview(iconView)
        }
        let label = NSTextField(labelWithString: appName(forBundleID: bundleID))
        let remove = NSButton(title: "Remove", target: self, action: #selector(removeExcludedApp(_:)))
        remove.bezelStyle = .rounded
        remove.controlSize = .small
        remove.identifier = NSUserInterfaceItemIdentifier(bundleID)
        row.addArrangedSubview(label)
        row.addArrangedSubview(remove)
        return row
    }

    func refreshExclusionsList() {
        guard let stack = exclusionsStack else { return }
        for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() }
        if store.excludedApps.isEmpty {
            let label = NSTextField(labelWithString: "No apps excluded yet.")
            label.textColor = .secondaryLabelColor
            stack.addArrangedSubview(label)
        }
        for bundleID in store.excludedApps {
            stack.addArrangedSubview(exclusionRow(for: bundleID))
        }
    }

    @objc func addExcludedApp() {
        let open = NSOpenPanel()
        open.allowedContentTypes = [UTType.applicationBundle]
        open.allowsMultipleSelection = true
        open.canChooseDirectories = false
        open.canChooseFiles = true
        open.prompt = "Exclude"
        guard open.runModal() == .OK else { return }
        var excluded = store.excludedApps
        for url in open.urls {
            if let bundleID = Bundle(url: url)?.bundleIdentifier, !excluded.contains(bundleID) {
                excluded.append(bundleID)
            }
        }
        store.excludedApps = excluded
        refreshExclusionsList()
        refreshSettingsExclusionsList()
    }

    @objc func removeExcludedApp(_ sender: NSButton) {
        guard let bundleID = sender.identifier?.rawValue else { return }
        store.excludedApps = store.excludedApps.filter { $0 != bundleID }
        refreshExclusionsList()
        refreshSettingsExclusionsList()
    }

    // MARK: Protected rooms — the gated view
    //
    // One window, two states. Locked, it shows only that
    // the vault exists and how much it holds — no titles,
    // no text, nothing decrypted. Unlocked (the passphrase
    // opened the check value, or a held record when no
    // check value exists yet), the two rooms list their
    // clips decrypted: text readable and copyable (the
    // clipboard clears itself about a minute later, the
    // phone's rule), private images rendered in memory,
    // private video played and documents opened from a
    // protected temp directory on explicit request.
    // Deleting removes the clip locally and files its
    // tombstone push with the sync engine. Closing the
    // window — or five idle minutes — relocks and wipes
    // every decrypted byte from memory and disk (see
    // protectedRelock).

    @objc func showProtected() {
        if protectedWindow == nil { buildProtectedWindow() }
        // While locked, any protected temp directory on
        // disk is a leftover from a crash or force-quit —
        // the live session's directory exists only while
        // unlocked. Sweep it before anything is shown.
        if protectedKey == nil { protectedSweepStaleTempDirs() }
        protectedStore.purgeExpiredSensitive()
        refreshProtectedList()
        protectedWindow?.center()
        protectedWindow?.makeKeyAndOrderFront(nil)
        refreshActivationPolicy()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func buildProtectedWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 480),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Protected"
        // Keep the window out of screenshots and screen
        // sharing/recordings. macOS has no FLAG_SECURE
        // equivalent — this excludes the window from
        // capture APIs, nothing stops a camera — but it
        // is the strongest posture the platform offers.
        window.sharingType = .none
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.contentMinSize = NSSize(width: 560, height: 480)
        window.contentMaxSize = NSSize(width: 560, height: 480)
        window.delegate = self
        let content = NSView()
        window.contentView = content

        let status = NSTextField(labelWithString: "")
        status.font = NSFont.systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(status)
        protectedStatusLabel = status

        let passField = NSSecureTextField()
        passField.placeholderString = "Vault passphrase"
        passField.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(passField)
        protectedPassField = passField

        let unlock = NSButton(title: "Unlock", target: self, action: #selector(protectedUnlockClicked))
        unlock.bezelStyle = .rounded
        unlock.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(unlock)
        protectedUnlockButton = unlock

        let lock = NSButton(title: "Lock", target: self, action: #selector(protectedLockClicked))
        lock.bezelStyle = .rounded
        lock.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(lock)
        protectedLockButton = lock

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let clipView = FlippedView()
        clipView.addSubview(stack)
        scroll.documentView = clipView
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: clipView.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: clipView.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: clipView.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: clipView.bottomAnchor, constant: -8),
            clipView.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
        ])
        content.addSubview(scroll)
        protectedListStack = stack

        NSLayoutConstraint.activate([
            status.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            status.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            passField.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 8),
            passField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            unlock.leadingAnchor.constraint(equalTo: passField.trailingAnchor, constant: 8),
            unlock.centerYAnchor.constraint(equalTo: passField.centerYAnchor),
            lock.leadingAnchor.constraint(equalTo: unlock.trailingAnchor, constant: 8),
            lock.centerYAnchor.constraint(equalTo: passField.centerYAnchor),
            lock.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: passField.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12)
        ])
        protectedWindow = window
    }

    @objc func protectedUnlockClicked() {
        guard let pass = protectedPassField?.stringValue, !pass.isEmpty else { return }
        protectedStore.purgeExpiredSensitive()
        var key: Data?
        if let check = protectedStore.check {
            key = vaultVerifyCheck(passphrase: pass, check: check)
        } else if let any = protectedStore.clips.first {
            // A vault the phone created, opened here for
            // the first time: verify against a real record,
            // then mint the local check value from its salt
            // so later unlocks need no clips at all.
            key = vaultVerifyAgainstRecord(passphrase: pass, envelope: any.envelope)
            if key != nil, let salt = Data(base64Encoded: any.envelope.kdfSalt),
               let made = vaultMakeCheck(passphrase: pass, salt: salt,
                                         iterations: any.envelope.iter,
                                         nonce: vaultRandomBytes(12)) {
                protectedStore.setCheck(made.check)
            }
        } else {
            // No check value and no clips: this passphrase
            // SETS the vault — a fresh salt and check value
            // are created for it.
            if let made = vaultMakeCheck(passphrase: pass, salt: vaultRandomBytes(16),
                                         iterations: vaultDefaultIterations,
                                         nonce: vaultRandomBytes(12)) {
                protectedStore.setCheck(made.check)
                key = made.key
            }
        }
        guard let unlockedKey = key else {
            protectedStatusLabel?.stringValue = "That passphrase didn't unlock the vault."
            return
        }
        protectedKey = unlockedKey
        protectedSessionGeneration += 1
        VaultKeychain.save(unlockedKey)
        protectedPassField?.stringValue = ""
        protectedResetIdleTimer()
        refreshProtectedList()
    }

    @objc func protectedLockClicked() {
        protectedRelock()
    }

    // The one relock path — Lock button, window close,
    // idle timeout: the key goes (memory and Keychain),
    // decrypted media is wiped, in-flight fetches are
    // invalidated, and the list falls back to counts only.
    func protectedRelock() {
        protectedSessionGeneration += 1
        protectedKey = nil
        VaultKeychain.clear()
        protectedPassField?.stringValue = ""
        protectedIdleTimer?.invalidate()
        protectedIdleTimer = nil
        protectedCleanupMedia()
        refreshProtectedList()
    }

    // Wipe every decrypted-media trace: players paused
    // and released, rendered views dropped, the temp
    // directory (video/document plaintext) deleted whole.
    func protectedCleanupMedia() {
        for player in protectedPlayers.values { player.pause() }
        protectedPlayers = [:]
        protectedMediaViews = [:]
        protectedTempFiles = [:]
        protectedMediaErrors = [:]
        protectedMediaLoading = []
        if let dir = protectedTempDir {
            try? FileManager.default.removeItem(at: dir)
            protectedTempDir = nil
        }
    }

    // Five idle minutes relocks the vault. Reset by
    // unlocking and by every action inside the window.
    func protectedResetIdleTimer() {
        protectedIdleTimer?.invalidate()
        protectedIdleTimer = nil
        guard protectedKey != nil else { return }
        protectedIdleTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: false) { [weak self] _ in
            self?.protectedRelock()
        }
    }

    // Crash leftovers: protected temp directories from a
    // session that never got to clean up. Only called
    // while locked, when none of them can be live.
    func protectedSweepStaleTempDirs() {
        let tmp = FileManager.default.temporaryDirectory
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: tmp, includingPropertiesForKeys: nil) else { return }
        for entry in entries where entry.lastPathComponent.hasPrefix("ClipKeepProtected-") {
            try? FileManager.default.removeItem(at: entry)
        }
    }

    // The session's protected temp directory, created on
    // first use: per-user temp location, 0700, random
    // name. Video/document plaintext lives here and
    // nowhere else, and only until relock deletes it.
    func protectedEnsureTempDir() -> URL? {
        if let dir = protectedTempDir { return dir }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClipKeepProtected-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        protectedTempDir = dir
        return dir
    }

    // Write decrypted bytes to a fresh 0600 temp file
    // under a random name — never the clip's real name,
    // which is itself decrypted content. The extension
    // is sanitised (protectedSafeExtension) so the
    // default app / AVFoundation still recognise it.
    func protectedWriteTempFile(_ data: Data, ext: String) -> URL? {
        guard let dir = protectedEnsureTempDir() else { return nil }
        let url = dir.appendingPathComponent("\(UUID().uuidString).\(ext)")
        let created = FileManager.default.createFile(
            atPath: url.path, contents: data,
            attributes: [.posixPermissions: 0o600])
        return created ? url : nil
    }

    func refreshProtectedList() {
        guard let stack = protectedListStack else { return }
        for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() }
        let clips = protectedStore.clips
        let sensitiveCount = clips.filter { $0.room == "sensitive" }.count
        let privateCount = clips.count - sensitiveCount
        protectedUnlockButton?.isHidden = protectedKey != nil
        protectedPassField?.isHidden = protectedKey != nil
        protectedLockButton?.isHidden = protectedKey == nil
        guard let key = protectedKey else {
            protectedStatusLabel?.stringValue = clips.isEmpty
                ? "Locked. The vault is empty — set a passphrase to create it, or clips protected on your phone will appear here once they sync."
                : "Locked. \(clips.count) protected clips (\(sensitiveCount) sensitive, \(privateCount) private). Enter the vault passphrase to view them."
            let label = NSTextField(labelWithString: "Nothing is shown while the vault is locked.")
            label.textColor = .secondaryLabelColor
            stack.addArrangedSubview(label)
            return
        }
        protectedStatusLabel?.stringValue = "Unlocked. Sensitive clips expire 24 hours after they were created; closing this window, or five idle minutes, locks the vault again."
        if clips.isEmpty {
            let label = NSTextField(labelWithString: "The vault is empty.")
            label.textColor = .secondaryLabelColor
            stack.addArrangedSubview(label)
            return
        }
        for room in ["sensitive", "private"] {
            let roomClips = clips.filter { $0.room == room }
            if roomClips.isEmpty { continue }
            let header = NSTextField(labelWithString: room == "sensitive" ? "Sensitive" : "Private")
            header.font = NSFont.boldSystemFont(ofSize: 13)
            stack.addArrangedSubview(header)
            for clip in roomClips {
                stack.addArrangedSubview(protectedRow(for: clip, key: key))
            }
        }
    }

    // One unlocked row: what the clip is, decrypted —
    // Copy / Delete, and for private media a View / Play
    // / Open action with the rendered media (or its
    // honest sealed/error state) below. An envelope that
    // won't open under the unlocked key (a vault whose
    // clips came from a different passphrase) shows as
    // undecryptable rather than pretending to be empty.
    private func protectedRow(for clip: ProtectedClip, key: Data) -> NSStackView {
        let container = NSStackView()
        container.orientation = .vertical
        container.spacing = 6
        container.alignment = .leading
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .centerY
        let content = vaultDecryptContent(envelope: clip.envelope, key: key)
        let label = NSTextField(labelWithString: protectedRowTitle(clip: clip, content: content))
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 2
        row.addArrangedSubview(label)
        if content?.text != nil {
            // The text itself is re-decrypted in the action,
            // never stored on the view.
            let copy = NSButton(title: "Copy", target: self, action: #selector(protectedCopyClicked(_:)))
            copy.bezelStyle = .rounded
            copy.controlSize = .small
            copy.identifier = NSUserInterfaceItemIdentifier(clip.id)
            row.addArrangedSubview(copy)
        }
        let mediaKind = protectedMediaKind(kind: clip.kind, content: content,
                                           blobExt: clip.envelope.blob?.ext)
        if content != nil, mediaKind != .none, clip.envelope.blob != nil,
           protectedMediaViews[clip.id] == nil {
            let title = mediaKind == .image ? "View" : mediaKind == .video ? "Play" : "Open"
            let action = NSButton(title: title, target: self,
                                  action: #selector(protectedMediaClicked(_:)))
            action.bezelStyle = .rounded
            action.controlSize = .small
            action.identifier = NSUserInterfaceItemIdentifier(clip.id)
            action.isEnabled = !protectedMediaLoading.contains(clip.id)
            row.addArrangedSubview(action)
        }
        let delete = NSButton(title: "Delete", target: self, action: #selector(protectedDeleteClicked(_:)))
        delete.bezelStyle = .rounded
        delete.controlSize = .small
        delete.identifier = NSUserInterfaceItemIdentifier(clip.id)
        row.addArrangedSubview(delete)
        container.addArrangedSubview(row)
        if let mediaView = protectedMediaViews[clip.id] {
            container.addArrangedSubview(mediaView)
            if protectedPlayers[clip.id] != nil {
                let playing = (protectedPlayers[clip.id]?.rate ?? 0) != 0
                let toggle = NSButton(title: playing ? "Pause" : "Play", target: self,
                                      action: #selector(protectedPlayPauseClicked(_:)))
                toggle.bezelStyle = .rounded
                toggle.controlSize = .small
                toggle.identifier = NSUserInterfaceItemIdentifier(clip.id)
                container.addArrangedSubview(toggle)
            }
        } else if protectedMediaLoading.contains(clip.id) {
            container.addArrangedSubview(protectedMediaNote("Downloading and decrypting…"))
        } else if let error = protectedMediaErrors[clip.id] {
            container.addArrangedSubview(protectedMediaNote(error))
        } else if content != nil, mediaKind != .none, clip.envelope.blob == nil {
            container.addArrangedSubview(protectedMediaNote(
                "🔒 Sealed — this clip's bytes haven't synced to this Mac yet."))
        }
        return container
    }

    private func protectedMediaNote(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 2
        return label
    }

    private func protectedRowTitle(clip: ProtectedClip, content: ProtectedContent?) -> String {
        guard let content else { return "🔒 Couldn't decrypt this clip" }
        if let text = content.text {
            let oneLine = text.replacingOccurrences(of: "\n", with: " ")
            return oneLine.count > 140 ? String(oneLine.prefix(140)) + "…" : oneLine
        }
        let mediaKind = protectedMediaKind(kind: clip.kind, content: content,
                                           blobExt: clip.envelope.blob?.ext)
        if mediaKind != .none {
            let name = content.name ?? content.file?.name ?? content.image?.file ?? "clip"
            let label = mediaKind == .image ? "Image" : mediaKind == .video ? "Video" : "Document"
            var title = "\(label) — \(name)"
            if let width = content.image?.width, let height = content.image?.height {
                title += " (\(width)×\(height))"
            }
            if let duration = content.duration, duration > 0 {
                title += " · \(Int(duration.rounded()))s"
            }
            if let size = content.file?.size {
                title += " (\(size) bytes)"
            }
            return title
        }
        if let ocr = content.ocrText, !ocr.isEmpty {
            return ocr.count > 140 ? String(ocr.prefix(140)) + "…" : ocr
        }
        return "\(clip.kind) clip"
    }

    // View / Play / Open a private media clip: download
    // the ciphertext by its digest address, verify the
    // digest, decrypt under the unlocked key, verify the
    // plaintext digest the content carries, and only
    // then render. Images stay in memory; video and
    // documents go to the protected temp directory
    // (AVFoundation and other apps need a file) and are
    // deleted on relock. Every failure lands as an
    // honest sealed/error note on the row — never a
    // crash, never a plaintext fallback.
    @objc func protectedMediaClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue, let key = protectedKey,
              let clip = protectedStore.clipsByID[id],
              let blob = clip.envelope.blob,
              let content = vaultDecryptContent(envelope: clip.envelope, key: key)
        else { return }
        protectedResetIdleTimer()
        // A document already decrypted this session just
        // reopens — no second download, no second copy.
        if let existing = protectedTempFiles[id],
           protectedMediaViews[id] == nil,
           FileManager.default.fileExists(atPath: existing.path) {
            if !NSWorkspace.shared.open(existing) {
                protectedMediaErrors[id] = "Couldn't open this document in its default app."
                refreshProtectedList()
            }
            return
        }
        guard !protectedMediaLoading.contains(id) else { return }
        protectedMediaLoading.insert(id)
        protectedMediaErrors.removeValue(forKey: id)
        refreshProtectedList()
        let generation = protectedSessionGeneration
        syncEngine.fetchProtectedBlob(blob) { [weak self] result in
            guard let self, generation == self.protectedSessionGeneration,
                  let currentKey = self.protectedKey else { return }
            self.protectedMediaLoading.remove(id)
            switch result {
            case .notUploaded:
                self.protectedMediaErrors[id] =
                    "🔒 Sealed — this clip's bytes haven't finished syncing yet. Try again in a bit."
            case .corrupt:
                self.protectedMediaErrors[id] =
                    "The downloaded bytes don't match this clip's digest, so they weren't decrypted."
            case .unavailable:
                self.protectedMediaErrors[id] =
                    "Couldn't download this clip's bytes — check you're signed in with sync on, then try again."
            case .bytes(let ciphertext):
                guard let plaintext = vaultDecryptBlob(blob: blob, key: currentKey,
                                                       ciphertext: ciphertext) else {
                    self.protectedMediaErrors[id] =
                        "Couldn't decrypt this clip's bytes under the unlocked key."
                    break
                }
                guard protectedPlaintextDigestMatches(content: content, plaintext: plaintext) else {
                    self.protectedMediaErrors[id] =
                        "The decrypted bytes don't match this clip's digest, so they weren't shown."
                    break
                }
                self.protectedPresentMedia(id: id, clip: clip, content: content,
                                           plaintext: plaintext)
            }
            self.refreshProtectedList()
        }
    }

    // Render verified plaintext by kind. Called only
    // with bytes that passed the ciphertext digest, the
    // GCM tag and the plaintext digest.
    private func protectedPresentMedia(id: String, clip: ProtectedClip,
                                       content: ProtectedContent, plaintext: Data) {
        let mediaKind = protectedMediaKind(kind: clip.kind, content: content,
                                           blobExt: clip.envelope.blob?.ext)
        switch mediaKind {
        case .image:
            guard let image = NSImage(data: plaintext) else {
                protectedMediaErrors[id] = "This clip's bytes decrypted but aren't a readable image."
                return
            }
            let view = NSImageView()
            view.image = image
            view.imageScaling = .scaleProportionallyUpOrDown
            view.imageAlignment = .alignCenter
            view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                view.widthAnchor.constraint(equalToConstant: 500),
                view.heightAnchor.constraint(equalToConstant: 240)
            ])
            protectedMediaViews[id] = view
        case .video:
            let ext = protectedMediaExtension(content: content, fallback: "mp4")
            guard let url = protectedWriteTempFile(plaintext, ext: ext) else {
                protectedMediaErrors[id] = "Couldn't prepare this video for playback."
                return
            }
            protectedTempFiles[id] = url
            let player = AVPlayer(url: url)
            let view = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 280))
            view.wantsLayer = true
            view.layer?.backgroundColor = NSColor.black.cgColor
            let playerLayer = AVPlayerLayer(player: player)
            playerLayer.frame = view.bounds
            playerLayer.videoGravity = .resizeAspect
            playerLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            view.layer?.addSublayer(playerLayer)
            view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                view.widthAnchor.constraint(equalToConstant: 500),
                view.heightAnchor.constraint(equalToConstant: 280)
            ])
            protectedPlayers[id] = player
            protectedMediaViews[id] = view
            player.play()
        case .document, .none:
            let ext = protectedMediaExtension(content: content, fallback: "bin")
            guard let url = protectedWriteTempFile(plaintext, ext: ext) else {
                protectedMediaErrors[id] = "Couldn't prepare this document to open."
                return
            }
            protectedTempFiles[id] = url
            if !NSWorkspace.shared.open(url) {
                protectedMediaErrors[id] = "Couldn't open this document in its default app."
            }
        }
    }

    @objc func protectedPlayPauseClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let player = protectedPlayers[id] else { return }
        protectedResetIdleTimer()
        if player.rate == 0 { player.play() } else { player.pause() }
        refreshProtectedList()
    }

    // Copy a protected text clip, mirroring the phone:
    // the clipboard clears itself about 60 seconds later
    // — but only if nothing newer has replaced it since.
    @objc func protectedCopyClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue, let key = protectedKey,
              let clip = protectedStore.clipsByID[id],
              let text = vaultDecryptContent(envelope: clip.envelope, key: key)?.text else { return }
        protectedResetIdleTimer()
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        selfWriteChangeCount = pb.changeCount
        let writtenChangeCount = pb.changeCount
        protectedClipboardClearWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard NSPasteboard.general.changeCount == writtenChangeCount else { return }
            NSPasteboard.general.clearContents()
            self?.selfWriteChangeCount = NSPasteboard.general.changeCount
        }
        protectedClipboardClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: work)
        flashMenuBar("✓ Copied")
    }

    @objc func protectedDeleteClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        protectedResetIdleTimer()
        // Any decrypted rendering of this clip goes now,
        // temp file included — not at the next relock.
        protectedPlayers[id]?.pause()
        protectedPlayers.removeValue(forKey: id)
        protectedMediaViews.removeValue(forKey: id)
        if let temp = protectedTempFiles.removeValue(forKey: id) {
            try? FileManager.default.removeItem(at: temp)
        }
        protectedMediaErrors.removeValue(forKey: id)
        protectedStore.deleteLocally(id: id, at: Date().timeIntervalSince1970)
        syncEngine.noteProtectedDeletion()
        refreshProtectedList()
    }

    // MARK: Settings

    // One Settings window (roadmap #14, v2.7.0) gathering what
    // used to live only in the ••• menu: General (pause, history
    // limit, panel size, clear history), Appearance (theme,
    // menu bar icon, Reduce Transparency), Updates (version,
    // check now, status),
    // and Excluded Apps (the same list the standalone window
    // edits — both views write the one store list). Every control
    // calls the existing actions/keys, so the menus and Settings
    // can never disagree. Modelled on StayAwake's tabbed
    // Settings, which Femi approved Nov 15. Fixed size, not
    // persisted — same trade-off as the other auxiliary windows.
    @objc func showSettings() {
        if settingsWindow == nil { buildSettingsWindow() }
        syncSettingsControls()
        settingsWindow?.center()
        settingsWindow?.makeKeyAndOrderFront(nil)
        refreshActivationPolicy()
        NSApp.activate(ignoringOtherApps: true)
    }

    // Settings live-sync (v2.16.0): the controls used to refresh
    // only when the window was (re)opened, so changing pause,
    // theme, the menu-bar icon or Reduce Transparency from a
    // menu while Settings sat open left it showing stale values
    // until it was closed and reopened. Re-sync whenever the
    // window becomes key — clicking back into it is exactly
    // when a stale value would be read. (The Settings window
    // shares this delegate with the panel; the panel's own
    // delegate methods guard on the window's identity, and so
    // does this one.)
    // Protected rooms: closing the Protected window
    // relocks the vault — the in-memory key goes, and so
    // does its Keychain copy and every decrypted media
    // byte, so the next open always starts at the
    // passphrase field.
    func windowWillClose(_ notification: Notification) {
        // Menu-bar policy: the closing window still
        // reports visible inside willClose, so re-check
        // on the next runloop turn, once it is gone.
        DispatchQueue.main.async { [weak self] in
            self?.refreshActivationPolicy()
        }
        guard let window = notification.object as? NSWindow,
              window === protectedWindow else { return }
        protectedRelock()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window === settingsWindow else { return }
        syncSettingsControls()
    }

    private func settingsStack(in view: NSView) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 16),
            // Equality, not ≤ (Nov 18): with an inequality the
            // stack's width is ambiguous at measure time, and
            // the Updates tab's wrapping note label came out
            // one line tall with its text clipped mid-sentence
            // (Femi's Loom) despite empty space below it.
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16)
        ])
        return stack
    }

    // Refined Tabs redesign (Dec 8, 2026 — the adopted
    // mockups in the Settings design Space): section headers
    // with dividers, aligned label/control rows, NSSwitch
    // toggles on General, and Appearance as a Visual Gallery
    // (theme preview tiles + a menu-bar icon strip), with
    // the Layered K teal as the window's accent. Presentation
    // only — every control still calls the same action and
    // writes the same key it did before the rebuild.
    static let settingsTeal = NSColor(red: 0.220, green: 0.478, blue: 0.435, alpha: 1)

    private func settingsSectionHeader(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.attributedStringValue = NSAttributedString(
            string: title.uppercased(),
            attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                         .foregroundColor: Self.settingsTeal,
                         .kern: 0.6])
        return label
    }

    // Inserts the hairline under a section header straight
    // into the stack and returns it (for custom spacing).
    // The width constraint activates only AFTER the line is
    // inside the stack's hierarchy: activating it against a
    // not-yet-inserted view throws NSGenericException
    // ("no common ancestor") — the v2.25.0 bug that killed
    // buildSettingsWindow at the General tab's first divider
    // and left Settings never opening (Dec 9, 2026).
    @discardableResult
    private func addSettingsDivider(to stack: NSStackView) -> NSView {
        let line = NSView()
        line.wantsLayer = true
        line.layer?.backgroundColor = NSColor.separatorColor.cgColor
        line.translatesAutoresizingMaskIntoConstraints = false
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        stack.addArrangedSubview(line)
        line.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return line
    }

    // One full-width Settings row: the label in the leading
    // column, the control in the trailing column, a flexible
    // spacer between — the alignment the Refined Tabs
    // mockups draw, shared by the switch rows, the popup
    // rows and the Snippets name field.
    @discardableResult
    private func addSettingsRow(label text: String, control: NSControl, to stack: NSStackView) -> NSView {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = NSFont.systemFont(ofSize: 12.5)
        label.preferredMaxLayoutWidth = 400
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [label, spacer, control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        // Insert before pinning the width — the same
        // no-common-ancestor trap as the dividers.
        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return row
    }

    // A miniature panel in a theme's own palette, for the
    // Visual Gallery tiles: the tint composited over the
    // base it meets on screen, a search field, and three
    // clip cards carrying the accent — all drawn from the
    // theme's stored colours, so a tile can never drift
    // from the panel it previews.
    private func themePreviewImage(for theme: PanelTheme) -> NSImage {
        let size = NSSize(width: 104, height: 68)
        return NSImage(size: size, flipped: true) { rect in
            NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).addClip()
            (theme.dark ? NSColor.black : NSColor.white).setFill()
            rect.fill()
            theme.tint.setFill()
            rect.fill()
            // Search field.
            let field = NSBezierPath(roundedRect: NSRect(x: 8, y: 7, width: rect.width - 16, height: 13),
                                     xRadius: 6.5, yRadius: 6.5)
            theme.fieldBG.setFill()
            field.fill()
            theme.fieldBorder.setStroke()
            field.lineWidth = 1
            field.stroke()
            theme.accent.setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.width - 17, y: 10.5, width: 6, height: 6)).fill()
            // Three clip cards: accent bar over two text lines.
            let cardW: CGFloat = 27
            for i in 0..<3 {
                let x = 8 + CGFloat(i) * (cardW + 3.5)
                let card = NSBezierPath(roundedRect: NSRect(x: x, y: 28, width: cardW, height: 32),
                                        xRadius: 4, yRadius: 4)
                theme.cardBG.setFill()
                card.fill()
                theme.cardBorder.setStroke()
                card.lineWidth = 1
                card.stroke()
                theme.accent.setFill()
                NSRect(x: x + 4, y: 33, width: cardW - 8, height: 3).fill()
                theme.iconTint.withAlphaComponent(0.45).setFill()
                NSRect(x: x + 4, y: 41, width: cardW - 8, height: 2.5).fill()
                NSRect(x: x + 4, y: 47, width: cardW - 12, height: 2.5).fill()
            }
            return true
        }
    }

    // One menu-bar icon treatment at menu-bar size, for the
    // Appearance strip: the same renderers the status item
    // uses, asked for a specific style instead of the
    // current one.
    private func settingsMenuBarIconImage(forStyle id: String) -> NSImage? {
        let size = NSSize(width: 18, height: 18)
        return id == "glyph" ? glyphMenuBarImage(size: size)
                             : logoMenuBarImage(style: id, size: size)
    }

    private func buildSettingsWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 540),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "ClipKeep Settings"
        window.isReleasedWhenClosed = false
        window.delegate = self
        // Above the panel (v2.13.0, Femi's screenshot): the
        // panel floats (.floating), so a normal-level window
        // opens UNDER it wherever they overlap — Settings,
        // Preview and Excluded Apps all float at the panel's
        // level, and ordering front then puts them on top.
        window.level = .floating
        // Pin the content size (Nov 18, Femi's Loom): the
        // window is fixed-size, so AppKit takes its size from
        // the selected tab's fitting size — and the Excluded
        // Apps tab's fitting size collapses (its scroll view's
        // content width is defined circularly, with no minimum
        // anywhere). Selecting that tab shrank the whole
        // window to a narrow black strip with every control
        // clipped. Min = max = the intended size, so no tab
        // can resize the window. (520×540 since the Refined
        // Tabs rebuild — the sectioned General tab is taller
        // than the old single column.)
        window.contentMinSize = NSSize(width: 520, height: 540)
        window.contentMaxSize = NSSize(width: 520, height: 540)
        let tabs = NSTabView()
        window.contentView = tabs

        // General — Refined Tabs sections (Capture,
        // History, Secret clips, Snippets): the same
        // controls in the same order with the same actions;
        // the four checkboxes are NSSwitch toggles now, and
        // every labelled control sits in an aligned row
        // (label leading, control trailing).
        let general = NSView()
        let g = settingsStack(in: general)
        g.spacing = 8
        let captureHeader = settingsSectionHeader("Capture")
        g.addArrangedSubview(captureHeader)
        g.setCustomSpacing(4, after: captureHeader)
        let captureDivider = addSettingsDivider(to: g)
        g.setCustomSpacing(10, after: captureDivider)
        let pause = NSSwitch()
        pause.target = self
        pause.action = #selector(settingsPauseToggled(_:))
        settingsPauseSwitch = pause
        addSettingsRow(label: "Pause capture (stop recording new copies)", control: pause, to: g)
        let clickPref = NSSwitch()
        clickPref.target = self
        clickPref.action = #selector(settingsClickToggled(_:))
        settingsClickSwitch = clickPref
        let clickRow = addSettingsRow(label: "Paste on single click (off = double-click pastes)", control: clickPref, to: g)
        g.setCustomSpacing(22, after: clickRow)
        let historyHeader = settingsSectionHeader("History")
        g.addArrangedSubview(historyHeader)
        g.setCustomSpacing(4, after: historyHeader)
        let historyDivider = addSettingsDivider(to: g)
        g.setCustomSpacing(10, after: historyDivider)
        let limitPopup = NSPopUpButton()
        limitPopup.addItems(withTitles: ["200 clips", "500 clips", "1000 clips", "No limit"])
        for (i, value) in [200, 500, 1000, 0].enumerated() {
            limitPopup.item(at: i)?.representedObject = value
        }
        limitPopup.target = self
        limitPopup.action = #selector(settingsLimitChanged(_:))
        settingsLimitPopup = limitPopup
        addSettingsRow(label: "History limit:", control: limitPopup, to: g)
        // Keep-for period (v2.19.0): the time-based companion
        // to the history limit, same row shape and wiring.
        let retentionPopup = NSPopUpButton()
        retentionPopup.addItems(withTitles: ["Forever", "7 days", "30 days", "90 days", "180 days", "1 year"])
        for (i, value) in [0, 7, 30, 90, 180, 365].enumerated() {
            retentionPopup.item(at: i)?.representedObject = value
        }
        retentionPopup.target = self
        retentionPopup.action = #selector(settingsRetentionChanged(_:))
        settingsRetentionPopup = retentionPopup
        addSettingsRow(label: "Keep clips for:", control: retentionPopup, to: g)
        // Storage readout + one-off purge (v2.19.0): how much
        // history there is and what it costs on disk, kept
        // current by syncSettingsControls, and a button that
        // runs the retention sweep on demand.
        let storageLabel = NSTextField(labelWithString: "")
        storageLabel.font = NSFont.systemFont(ofSize: 12)
        storageLabel.textColor = .secondaryLabelColor
        settingsStorageLabel = storageLabel
        g.addArrangedSubview(storageLabel)
        let purge = NSButton(title: "Purge Older Clips", target: self, action: #selector(purgeOlderClips))
        purge.bezelStyle = .rounded
        settingsPurgeButton = purge
        g.addArrangedSubview(purge)
        g.setCustomSpacing(22, after: purge)
        // Secret clips (v2.20.0 round 2): the two toggles
        // the detector's plumbing reads — Detect gates the
        // flag points, Auto-expire gates the two expiry
        // paths. Neither toggle touches existing flags.
        let secretHeader = settingsSectionHeader("Secret clips")
        g.addArrangedSubview(secretHeader)
        g.setCustomSpacing(4, after: secretHeader)
        let secretDivider = addSettingsDivider(to: g)
        g.setCustomSpacing(10, after: secretDivider)
        let secretDetect = NSSwitch()
        secretDetect.target = self
        secretDetect.action = #selector(settingsSecretDetectionToggled(_:))
        settingsSecretDetectionSwitch = secretDetect
        addSettingsRow(label: "Detect secret clips", control: secretDetect, to: g)
        let secretExpire = NSSwitch()
        secretExpire.target = self
        secretExpire.action = #selector(settingsSecretAutoExpireToggled(_:))
        settingsSecretAutoExpireSwitch = secretExpire
        let expireRow = addSettingsRow(label: "Auto-expire secret clips", control: secretExpire, to: g)
        g.setCustomSpacing(22, after: expireRow)
        // Snippets (roadmap #8): the name {myName} fills
        // with. Written through by controlTextDidEndEditing
        // (see the delegate methods) — no action wiring, so
        // every exit from the field saves.
        let snippetHeader = settingsSectionHeader("Snippets")
        g.addArrangedSubview(snippetHeader)
        g.setCustomSpacing(4, after: snippetHeader)
        let snippetDivider = addSettingsDivider(to: g)
        g.setCustomSpacing(10, after: snippetDivider)
        let nameField = NSTextField()
        nameField.placeholderString = "Fills the {myName} placeholder"
        nameField.font = NSFont.systemFont(ofSize: 12.5)
        nameField.widthAnchor.constraint(equalToConstant: 240).isActive = true
        nameField.delegate = self
        settingsNameField = nameField
        let nameRow = addSettingsRow(label: "Your name:", control: nameField, to: g)
        g.setCustomSpacing(14, after: nameRow)
        let reset = NSButton(title: "Reset Panel Size", target: self, action: #selector(resetPanelSize))
        reset.bezelStyle = .rounded
        let clear = NSButton(title: "Clear History", target: self, action: #selector(clearHistory))
        clear.bezelStyle = .rounded
        let generalButtons = NSStackView(views: [reset, clear])
        generalButtons.orientation = .horizontal
        generalButtons.spacing = 8
        g.addArrangedSubview(generalButtons)
        let gItem = NSTabViewItem()
        gItem.label = "General"
        gItem.view = general
        tabs.addTabViewItem(gItem)

        // Appearance — Visual Gallery (the adopted Dec 8
        // mockup style): the theme is picked from live
        // miniature panel previews and the menu-bar icon
        // from a menu-bar strip, replacing the popup and
        // radio pickers. Same actions and keys underneath —
        // tile clicks route through themeChosen, strip
        // clicks through menuBarIconChosen.
        let appearance = NSView()
        let a = settingsStack(in: appearance)
        a.spacing = 8
        let themeHeader = settingsSectionHeader("Panel theme")
        a.addArrangedSubview(themeHeader)
        a.setCustomSpacing(4, after: themeHeader)
        let themeDivider = addSettingsDivider(to: a)
        a.setCustomSpacing(10, after: themeDivider)
        // One tile per theme: a preview button (ringed in
        // teal when its theme is current — see
        // refreshSettingsThemeTiles) over the theme's name.
        let tilesRow = NSStackView()
        tilesRow.orientation = .horizontal
        tilesRow.alignment = .top
        tilesRow.spacing = 12
        settingsThemeTiles = []
        for theme in panelThemes {
            let tile = NSStackView()
            tile.orientation = .vertical
            tile.alignment = .centerX
            tile.spacing = 5
            let button = NSButton()
            button.image = themePreviewImage(for: theme)
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleNone
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 8
            button.layer?.borderWidth = 1
            button.layer?.borderColor = NSColor.separatorColor.cgColor
            button.identifier = NSUserInterfaceItemIdentifier(theme.id)
            button.target = self
            button.action = #selector(settingsThemeTileClicked(_:))
            button.toolTip = theme.name
            settingsThemeTiles.append(button)
            tile.addArrangedSubview(button)
            let name = NSTextField(labelWithString: theme.name)
            name.font = NSFont.systemFont(ofSize: 11)
            name.alignment = .center
            tile.addArrangedSubview(name)
            tilesRow.addArrangedSubview(tile)
        }
        a.addArrangedSubview(tilesRow)
        a.setCustomSpacing(22, after: tilesRow)
        let iconHeader = settingsSectionHeader("Menu bar icon")
        a.addArrangedSubview(iconHeader)
        a.setCustomSpacing(4, after: iconHeader)
        let iconDivider = addSettingsDivider(to: a)
        a.setCustomSpacing(10, after: iconDivider)
        // The strip: a dark menu-bar bar holding the five
        // treatments at menu-bar size in the shared list's
        // order, the current one's name at the left and a
        // teal backdrop on the selected icon (see
        // refreshSettingsIconStrip). The same five
        // treatments as ••• → Menu Bar Icon, from the one
        // shared list (unified in v2.16.0).
        let strip = NSView()
        strip.wantsLayer = true
        strip.layer?.backgroundColor = NSColor(white: 0.10, alpha: 1).cgColor
        strip.layer?.cornerRadius = 9
        strip.heightAnchor.constraint(equalToConstant: 40).isActive = true
        let stripStack = NSStackView()
        stripStack.orientation = .horizontal
        stripStack.alignment = .centerY
        stripStack.spacing = 4
        stripStack.translatesAutoresizingMaskIntoConstraints = false
        strip.addSubview(stripStack)
        NSLayoutConstraint.activate([
            stripStack.leadingAnchor.constraint(equalTo: strip.leadingAnchor, constant: 12),
            stripStack.trailingAnchor.constraint(equalTo: strip.trailingAnchor, constant: -12),
            stripStack.centerYAnchor.constraint(equalTo: strip.centerYAnchor)
        ])
        let iconName = NSTextField(labelWithString: "")
        iconName.font = NSFont.systemFont(ofSize: 12)
        iconName.textColor = .white
        iconName.widthAnchor.constraint(equalToConstant: 168).isActive = true
        settingsIconNameLabel = iconName
        stripStack.addArrangedSubview(iconName)
        settingsIconButtons = []
        for style in Self.menuBarIconStyles {
            let b = NSButton()
            b.image = settingsMenuBarIconImage(forStyle: style.id)
            b.imagePosition = .imageOnly
            b.imageScaling = .scaleNone
            b.isBordered = false
            b.wantsLayer = true
            b.layer?.cornerRadius = 6
            b.contentTintColor = .white
            b.identifier = NSUserInterfaceItemIdentifier(style.id)
            b.target = self
            b.action = #selector(settingsIconStripClicked(_:))
            b.toolTip = style.title
            b.widthAnchor.constraint(equalToConstant: 30).isActive = true
            b.heightAnchor.constraint(equalToConstant: 30).isActive = true
            settingsIconButtons.append(b)
            stripStack.addArrangedSubview(b)
        }
        a.addArrangedSubview(strip)
        // Width activates only once the strip is inside the
        // tab stack's hierarchy (the same no-common-ancestor
        // trap as the dividers — Dec 9, 2026).
        strip.widthAnchor.constraint(equalTo: a.widthAnchor).isActive = true
        a.setCustomSpacing(16, after: strip)
        let rt = NSButton(checkboxWithTitle: "Reduce Transparency (solid panel background)", target: self, action: #selector(settingsRTToggled(_:)))
        settingsRTCheckbox = rt
        a.addArrangedSubview(rt)
        let aItem = NSTabViewItem()
        aItem.label = "Appearance"
        aItem.view = appearance
        tabs.addTabViewItem(aItem)

        // Updates
        let updates = NSView()
        let u = settingsStack(in: updates)
        let updatesHeader = settingsSectionHeader("Updates")
        u.addArrangedSubview(updatesHeader)
        u.setCustomSpacing(4, after: updatesHeader)
        let updatesDivider = addSettingsDivider(to: u)
        u.setCustomSpacing(10, after: updatesDivider)
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let versionLabel = NSTextField(labelWithString: "ClipKeep v\(version)")
        versionLabel.font = NSFont.boldSystemFont(ofSize: 13)
        u.addArrangedSubview(versionLabel)
        let status = NSTextField(wrappingLabelWithString: "")
        status.preferredMaxLayoutWidth = 440
        settingsUpdateStatus = status
        u.addArrangedSubview(status)
        let check = NSButton(title: "Check for Updates…", target: self, action: #selector(checkForUpdateClicked))
        check.bezelStyle = .rounded
        u.addArrangedSubview(check)
        let note = NSTextField(wrappingLabelWithString: "Updates are checked against a small public version feed. Since v2.6.1, downloads are verified against the feed's SHA-256 checksum before installing.")
        note.font = NSFont.systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = 440
        u.addArrangedSubview(note)
        let uItem = NSTabViewItem()
        uItem.label = "Updates"
        uItem.view = updates
        tabs.addTabViewItem(uItem)

        // Excluded Apps — same list layout as the standalone window.
        let excluded = NSView()
        let eStack = NSStackView()
        eStack.orientation = .vertical
        eStack.alignment = .leading
        eStack.spacing = 6
        eStack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        // Flipped document view + sizing equality — same fix as
        // the standalone window above (v2.12.0); this tab copied
        // the broken construction, so the list rendered from the
        // bottom here too.
        let clipView = FlippedView()
        clipView.addSubview(eStack)
        scroll.documentView = clipView
        NSLayoutConstraint.activate([
            eStack.leadingAnchor.constraint(equalTo: clipView.leadingAnchor, constant: 8),
            eStack.trailingAnchor.constraint(equalTo: clipView.trailingAnchor, constant: -8),
            eStack.topAnchor.constraint(equalTo: clipView.topAnchor, constant: 8),
            eStack.bottomAnchor.constraint(equalTo: clipView.bottomAnchor, constant: -8),
            clipView.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
        ])
        excluded.addSubview(scroll)
        let addButton = NSButton(title: "Add app…", target: self, action: #selector(addExcludedApp))
        addButton.bezelStyle = .rounded
        addButton.translatesAutoresizingMaskIntoConstraints = false
        excluded.addSubview(addButton)
        let eNote = NSTextField(labelWithString: "Copies from these apps are never recorded.")
        eNote.font = NSFont.systemFont(ofSize: 11)
        eNote.textColor = .secondaryLabelColor
        eNote.translatesAutoresizingMaskIntoConstraints = false
        excluded.addSubview(eNote)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: excluded.topAnchor, constant: 16),
            scroll.leadingAnchor.constraint(equalTo: excluded.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: excluded.trailingAnchor, constant: -16),
            scroll.bottomAnchor.constraint(equalTo: addButton.topAnchor, constant: -8),
            // Floors so this tab's fitting size can never
            // collapse (see the window pin in buildSettingsWindow).
            scroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 440),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),
            addButton.leadingAnchor.constraint(equalTo: excluded.leadingAnchor, constant: 16),
            addButton.bottomAnchor.constraint(equalTo: excluded.bottomAnchor, constant: -16),
            eNote.leadingAnchor.constraint(equalTo: addButton.trailingAnchor, constant: 10),
            eNote.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
            eNote.trailingAnchor.constraint(lessThanOrEqualTo: excluded.trailingAnchor, constant: -16)
        ])
        settingsExclusionsStack = eStack
        let eItem = NSTabViewItem()
        eItem.label = "Excluded Apps"
        eItem.view = excluded
        tabs.addTabViewItem(eItem)

        // Account (v2.18.0) — the Form design: the same
        // sign-in controls and identity rows the panel's Sync
        // view carries, wired to the one AuthManager.
        // Signed-out and signed-in are two stacked containers;
        // refreshSettingsAccount swaps them.
        let account = NSView()
        let acct = settingsStack(in: account)

        let acctOut = NSStackView()
        acctOut.orientation = .vertical
        acctOut.alignment = .leading
        acctOut.spacing = 10
        let acctHeadline = NSTextField(labelWithString: "ClipKeep Account")
        acctHeadline.font = NSFont.boldSystemFont(ofSize: 13)
        acctOut.addArrangedSubview(acctHeadline)
        addSettingsDivider(to: acctOut)
        let acctExplainer = NSTextField(wrappingLabelWithString: "Sign in to sync your clipboard history across this Mac, Android, iOS and Web. Sensitive clips never sync — and signed out, ClipKeep stays fully local.")
        acctExplainer.font = NSFont.systemFont(ofSize: 12)
        acctExplainer.textColor = .secondaryLabelColor
        acctExplainer.preferredMaxLayoutWidth = 440
        acctOut.addArrangedSubview(acctExplainer)
        let acctGoogle = socialButton(title: "Sign in with Google", background: .white,
                                      foreground: NSColor(white: 0.2, alpha: 1),
                                      bordered: true, action: #selector(signInGoogleClicked(_:)))
        acctOut.addArrangedSubview(acctGoogle)
        let acctEmailField = NSTextField()
        acctEmailField.placeholderString = "Email"
        acctEmailField.font = NSFont.systemFont(ofSize: 12.5)
        acctEmailField.widthAnchor.constraint(equalToConstant: 220).isActive = true
        settingsEmailField = acctEmailField
        // Return in the field is the button (v2.18.1), same
        // as the panel's field.
        acctEmailField.target = self
        acctEmailField.action = #selector(settingsEmailClicked(_:))
        let acctEmailButton = NSButton(title: "Email me a code", target: self, action: #selector(settingsEmailClicked(_:)))
        acctEmailButton.bezelStyle = .rounded
        settingsEmailButton = acctEmailButton
        let acctEmailRow = NSStackView(views: [acctEmailField, acctEmailButton])
        acctEmailRow.orientation = .horizontal
        acctEmailRow.alignment = .centerY
        acctEmailRow.spacing = 8
        acctOut.addArrangedSubview(acctEmailRow)
        // Native email code (v2.19.3): the panel card's
        // flow in compact form — a send error line, then
        // the code block while a round trip is live.
        let acctEmailError = NSTextField(wrappingLabelWithString: "")
        acctEmailError.font = NSFont.systemFont(ofSize: 11.5)
        acctEmailError.textColor = .systemRed
        acctEmailError.preferredMaxLayoutWidth = 440
        acctEmailError.isHidden = true
        settingsEmailErrorLabel = acctEmailError
        acctOut.addArrangedSubview(acctEmailError)
        let acctOTPLabel = NSTextField(wrappingLabelWithString: "")
        acctOTPLabel.font = NSFont.systemFont(ofSize: 12)
        acctOTPLabel.preferredMaxLayoutWidth = 440
        settingsOTPLabel = acctOTPLabel
        let acctOTPField = NSTextField()
        acctOTPField.placeholderString = "6-digit code"
        acctOTPField.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        acctOTPField.alignment = .center
        acctOTPField.widthAnchor.constraint(equalToConstant: 120).isActive = true
        acctOTPField.target = self
        acctOTPField.action = #selector(settingsOTPConfirmClicked(_:))
        settingsOTPField = acctOTPField
        let acctOTPConfirm = NSButton(title: "Sign in", target: self, action: #selector(settingsOTPConfirmClicked(_:)))
        acctOTPConfirm.bezelStyle = .rounded
        settingsOTPConfirmButton = acctOTPConfirm
        let acctOTPCodeRow = NSStackView(views: [acctOTPField, acctOTPConfirm])
        acctOTPCodeRow.orientation = .horizontal
        acctOTPCodeRow.alignment = .centerY
        acctOTPCodeRow.spacing = 8
        let acctOTPResend = NSButton(title: "Resend", target: self, action: #selector(otpResendClicked))
        acctOTPResend.bezelStyle = .rounded
        acctOTPResend.controlSize = .small
        settingsOTPResendButton = acctOTPResend
        let acctOTPCancel = NSButton(title: "Cancel", target: self, action: #selector(otpCancelClicked))
        acctOTPCancel.bezelStyle = .rounded
        acctOTPCancel.controlSize = .small
        let acctOTPQuietRow = NSStackView(views: [acctOTPResend, acctOTPCancel])
        acctOTPQuietRow.orientation = .horizontal
        acctOTPQuietRow.alignment = .centerY
        acctOTPQuietRow.spacing = 8
        let acctOTPError = NSTextField(wrappingLabelWithString: "")
        acctOTPError.font = NSFont.systemFont(ofSize: 11.5)
        acctOTPError.textColor = .systemRed
        acctOTPError.preferredMaxLayoutWidth = 440
        acctOTPError.isHidden = true
        settingsOTPErrorLabel = acctOTPError
        let acctOTPBlock = NSStackView()
        acctOTPBlock.orientation = .vertical
        acctOTPBlock.alignment = .leading
        acctOTPBlock.spacing = 8
        acctOTPBlock.addArrangedSubview(acctOTPLabel)
        acctOTPBlock.addArrangedSubview(acctOTPCodeRow)
        acctOTPBlock.addArrangedSubview(acctOTPQuietRow)
        acctOTPBlock.addArrangedSubview(acctOTPError)
        acctOTPBlock.isHidden = true
        settingsOTPBlock = acctOTPBlock
        acctOut.addArrangedSubview(acctOTPBlock)
        let acctReassurance = NSTextField(labelWithString: "ClipKeep stays fully local if you never sign in.")
        acctReassurance.font = NSFont.systemFont(ofSize: 11)
        acctReassurance.textColor = .secondaryLabelColor
        acctOut.addArrangedSubview(acctReassurance)
        acct.addArrangedSubview(acctOut)
        settingsAccountSignedOutView = acctOut

        let acctIn = NSStackView()
        acctIn.orientation = .vertical
        acctIn.alignment = .leading
        acctIn.spacing = 10
        let acctAvatar = NSView()
        acctAvatar.wantsLayer = true
        acctAvatar.layer?.cornerRadius = 18
        acctAvatar.layer?.backgroundColor = NSColor(red: 0.894, green: 0.341, blue: 0.180, alpha: 1).cgColor
        acctAvatar.widthAnchor.constraint(equalToConstant: 36).isActive = true
        acctAvatar.heightAnchor.constraint(equalToConstant: 36).isActive = true
        let acctAvatarLabel = NSTextField(labelWithString: "")
        acctAvatarLabel.font = NSFont.systemFont(ofSize: 15, weight: .bold)
        acctAvatarLabel.textColor = .white
        acctAvatarLabel.alignment = .center
        acctAvatarLabel.translatesAutoresizingMaskIntoConstraints = false
        acctAvatar.addSubview(acctAvatarLabel)
        NSLayoutConstraint.activate([
            acctAvatarLabel.centerXAnchor.constraint(equalTo: acctAvatar.centerXAnchor),
            acctAvatarLabel.centerYAnchor.constraint(equalTo: acctAvatar.centerYAnchor)
        ])
        settingsAccountAvatarLabel = acctAvatarLabel
        let acctName = NSTextField(labelWithString: "")
        acctName.font = NSFont.boldSystemFont(ofSize: 13)
        settingsAccountNameLabel = acctName
        let acctEmail = NSTextField(labelWithString: "")
        acctEmail.font = NSFont.systemFont(ofSize: 11.5)
        acctEmail.textColor = .secondaryLabelColor
        settingsAccountEmailLabel = acctEmail
        let acctIdentityText = NSStackView(views: [acctName, acctEmail])
        acctIdentityText.orientation = .vertical
        acctIdentityText.alignment = .leading
        acctIdentityText.spacing = 1
        let acctHeader = NSStackView(views: [acctAvatar, acctIdentityText])
        acctHeader.orientation = .horizontal
        acctHeader.alignment = .centerY
        acctHeader.spacing = 10
        acctIn.addArrangedSubview(acctHeader)
        addSettingsDivider(to: acctIn)
        let acctSync = NSButton(checkboxWithTitle: "Sync history across devices", target: self, action: #selector(settingsSyncToggled(_:)))
        settingsSyncCheckbox = acctSync
        acctIn.addArrangedSubview(acctSync)
        let acctStatusLabel = NSTextField(labelWithString: "")
        settingsSyncStatusLabel = acctStatusLabel
        let acctStatusRow = NSStackView(views: [NSTextField(labelWithString: "Sync status:"), acctStatusLabel])
        acctStatusRow.orientation = .horizontal
        acctStatusRow.spacing = 8
        acctIn.addArrangedSubview(acctStatusRow)
        acctIn.addArrangedSubview(NSTextField(labelWithString: "Devices: This Mac (this device)"))
        let acctConnectGoogle = NSButton(title: "Connect Google", target: self, action: #selector(signInGoogleClicked(_:)))
        acctConnectGoogle.bezelStyle = .rounded
        let acctConnectRow = NSStackView(views: [acctConnectGoogle])
        acctConnectRow.orientation = .horizontal
        acctConnectRow.spacing = 8
        acctIn.addArrangedSubview(acctConnectRow)
        let acctSignOut = NSButton(title: "Sign Out", target: self, action: #selector(signOutClicked))
        acctSignOut.bezelStyle = .rounded
        acctIn.addArrangedSubview(acctSignOut)
        let acctDelete = NSButton(title: "Delete Account…", target: self, action: #selector(deleteAccountClicked))
        // Delete wears the panel's treatment (v2.18.1):
        // borderless red text on its own row, not a rounded
        // button inviting a stray click beside Sign Out.
        acctDelete.bezelStyle = .inline
        acctDelete.isBordered = false
        acctDelete.contentTintColor = .systemRed
        acctDelete.font = NSFont.systemFont(ofSize: 12)
        acctIn.addArrangedSubview(acctDelete)
        acctIn.setCustomSpacing(16, after: acctSignOut)
        acct.addArrangedSubview(acctIn)
        settingsAccountSignedInView = acctIn

        // The social button spans the tab's content width.
        acctGoogle.widthAnchor.constraint(equalTo: acctOut.widthAnchor).isActive = true

        let acctItem = NSTabViewItem()
        acctItem.label = "Account"
        acctItem.view = account
        tabs.addTabViewItem(acctItem)

        // Linked Devices (device linking v1): pair over
        // the local Wi-Fi, no account. The tab's content
        // is rebuilt by refreshLinkedDevices() from the
        // link manager's state.
        let linkedScroll = NSScrollView()
        linkedScroll.hasVerticalScroller = true
        linkedScroll.drawsBackground = false
        let linked = NSView()
        linked.translatesAutoresizingMaskIntoConstraints = false
        linkedScroll.documentView = linked
        NSLayoutConstraint.activate([
            linked.widthAnchor.constraint(equalTo: linkedScroll.widthAnchor),
            linked.topAnchor.constraint(equalTo: linkedScroll.topAnchor),
        ])
        let linkStack = settingsStack(in: linked)
        linkStack.bottomAnchor.constraint(
            equalTo: linked.bottomAnchor, constant: -16).isActive = true
        settingsLinkStack = linkStack
        let linkItem = NSTabViewItem()
        linkItem.label = "Linked Devices"
        linkItem.view = linkedScroll
        tabs.addTabViewItem(linkItem)

        settingsWindow = window
        refreshLinkedDevices()
    }

    func syncSettingsControls() {
        settingsPauseSwitch?.state = capturePaused ? .on : .off
        settingsClickSwitch?.state = pasteOnSingleClick ? .on : .off
        settingsSecretDetectionSwitch?.state = store.secretDetectionEnabled ? .on : .off
        settingsSecretAutoExpireSwitch?.state = store.secretAutoExpireEnabled ? .on : .off
        // Don't clobber an in-progress edit: the sync runs
        // when the window becomes key, which is also the
        // moment a half-typed name would be read.
        if let nameField = settingsNameField, nameField.currentEditor() == nil {
            nameField.stringValue = store.snippetName
        }
        if let popup = settingsLimitPopup {
            for i in 0..<popup.numberOfItems where (popup.item(at: i)?.representedObject as? Int) == store.historyLimit {
                popup.selectItem(at: i)
            }
        }
        if let popup = settingsRetentionPopup {
            for i in 0..<popup.numberOfItems where (popup.item(at: i)?.representedObject as? Int) == store.retentionDays {
                popup.selectItem(at: i)
            }
        }
        if let label = settingsStorageLabel {
            label.stringValue = storageSummaryText()
        }
        refreshPurgeButton()
        refreshSettingsThemeTiles()
        refreshSettingsIconStrip()
        settingsRTCheckbox?.state = UserDefaults.standard.bool(forKey: "ClipKeepReduceTransparency") ? .on : .off
        refreshSettingsUpdateStatus()
        refreshSettingsExclusionsList()
        refreshSettingsAccount()
        refreshLinkedDevices()
    }

    // Selection states for the Visual Gallery controls,
    // refreshed from the same sources of truth the old
    // popup/radios read (currentTheme / menuBarIconStyle),
    // so a change made from a menu shows here on the next
    // sync (showSettings / windowDidBecomeKey).
    private func refreshSettingsThemeTiles() {
        for button in settingsThemeTiles {
            let selected = button.identifier?.rawValue == currentTheme.id
            button.layer?.borderColor = (selected ? Self.settingsTeal : NSColor.separatorColor).cgColor
            button.layer?.borderWidth = selected ? 2 : 1
        }
    }

    private func refreshSettingsIconStrip() {
        let current = menuBarIconStyle
        for button in settingsIconButtons {
            let selected = button.identifier?.rawValue == current
            button.layer?.backgroundColor = selected
                ? Self.settingsTeal.withAlphaComponent(0.35).cgColor
                : NSColor.clear.cgColor
            button.layer?.borderColor = selected ? Self.settingsTeal.cgColor : NSColor.clear.cgColor
            button.layer?.borderWidth = selected ? 1 : 0
        }
        settingsIconNameLabel?.stringValue =
            Self.menuBarIconStyles.first(where: { $0.id == current })?.title ?? ""
    }

    // The Account tab mirrors the one AuthManager (v2.18.0):
    // signed-out shows the sign-in controls, signed-in the
    // identity, the sync toggle (the same ClipKeepSyncEnabled
    // key the panel's hero switch writes), status, devices,
    // the Connect rows and the account actions.
    func refreshSettingsAccount() {
        guard let out = settingsAccountSignedOutView, let inn = settingsAccountSignedInView else { return }
        let identity = auth.session?.identity
        out.isHidden = identity != nil
        inn.isHidden = identity == nil
        if let identity {
            settingsAccountAvatarLabel?.stringValue = accountInitial(for: identity)
            settingsAccountNameLabel?.stringValue = accountDisplayName(identity)
            settingsAccountEmailLabel?.stringValue = identity.email
        }
        settingsSyncCheckbox?.state = syncEnabled ? .on : .off
        settingsSyncStatusLabel?.stringValue = syncStatusText()

        // Native email code (v2.19.3), mirroring the panel
        // card's refresh: same phase, same copy, compact
        // rows. The label is set on the awaiting-code
        // transition only — confirming carries no
        // destination to re-read it from.
        let phase = auth.otpPhase
        settingsEmailButton?.title = phase == .sending ? "Sending…" : "Email me a code"
        settingsEmailButton?.isEnabled = phase != .sending && phase != .confirming
        switch phase {
        case .awaitingCode(_, let destination):
            settingsOTPLabel?.stringValue = "Enter the 6-digit code sent to \(destination)"
            settingsOTPBlock?.isHidden = false
        case .confirming:
            settingsOTPBlock?.isHidden = false
        case .idle, .sending:
            settingsOTPBlock?.isHidden = true
        }
        settingsOTPConfirmButton?.title = phase == .confirming ? "Signing in…" : "Sign in"
        settingsOTPConfirmButton?.isEnabled = phase != .confirming
        var otpAwaiting = false
        if case .awaitingCode = phase { otpAwaiting = true }
        settingsOTPResendButton?.isEnabled = otpAwaiting
        let otpErrorText = auth.otpError ?? ""
        settingsOTPErrorLabel?.stringValue = otpErrorText
        settingsOTPErrorLabel?.isHidden = otpErrorText.isEmpty || (settingsOTPBlock?.isHidden ?? true)
        settingsEmailErrorLabel?.stringValue = phase == .idle ? otpErrorText : ""
        settingsEmailErrorLabel?.isHidden = !(phase == .idle && !otpErrorText.isEmpty)
    }

    func syncStatusText() -> String {
        if case .error(let message) = auth.state { return "Error — \(message)" }
        guard auth.session != nil else { return "Not signed in" }
        guard syncEnabled else { return "Signed in — sync off" }
        switch syncEngine.state {
        case .syncing: return "Syncing…"
        case .offline: return "Offline — will retry"
        case .signInExpired: return "Sign-in expired — sign in again to resume sync"
        case .idle:
            if let last = syncEngine.displayLastSyncAt {
                return "Up to date — last synced \(relativeTimeString(last))"
            }
            return "Signed in — not synced yet"
        }
    }

    @objc func settingsSyncToggled(_ sender: NSButton) {
        auth.anchorWindow = sender.window
        syncEnabledChanged(sender.state == .on)
        sender.state = syncEnabled ? .on : .off
    }

    func refreshSettingsUpdateStatus() {
        guard let label = settingsUpdateStatus else { return }
        if let upd = availableUpdate {
            label.stringValue = "ClipKeep \(upd.version) is available — open the panel and use Install in the update strip."
        } else if Date() < updateSnoozedUntil {
            let f = DateFormatter()
            f.dateStyle = .medium
            f.timeStyle = .short
            label.stringValue = "Update notices are snoozed until \(f.string(from: updateSnoozedUntil))."
        } else {
            label.stringValue = "No update is waiting. ClipKeep checks at launch; you can check again any time."
        }
    }

    func refreshSettingsExclusionsList() {
        guard let stack = settingsExclusionsStack else { return }
        for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() }
        if store.excludedApps.isEmpty {
            let label = NSTextField(labelWithString: "No apps excluded yet.")
            label.textColor = .secondaryLabelColor
            stack.addArrangedSubview(label)
        }
        for bundleID in store.excludedApps {
            stack.addArrangedSubview(exclusionRow(for: bundleID))
        }
    }

    @objc func settingsPauseToggled(_ sender: NSSwitch) {
        if (sender.state == .on) != capturePaused { togglePause() }
        sender.state = capturePaused ? .on : .off
    }

    @objc func settingsLimitChanged(_ sender: NSPopUpButton) {
        if let mi = sender.selectedItem { limitChosen(mi) }
    }

    @objc func settingsRetentionChanged(_ sender: NSPopUpButton) {
        if let mi = sender.selectedItem { retentionChosen(mi) }
        // Picking a period trims immediately, so the storage
        // line and the purge button follow in the same beat.
        settingsStorageLabel?.stringValue = storageSummaryText()
        refreshPurgeButton()
    }

    // The purge only has meaning against a period: at
    // Forever it disables and its tooltip says why (v2.19.0).
    func refreshPurgeButton() {
        guard let purge = settingsPurgeButton else { return }
        purge.isEnabled = store.retentionDays > 0
        purge.toolTip = store.retentionDays > 0
            ? "Delete unpinned, unboarded clips older than the keep-for period, now"
            : "Choose a keep-for period above to purge clips by age"
    }

    // The Settings storage line (v2.19.0): clip count plus
    // the history store's on-disk size.
    func storageSummaryText() -> String {
        let count = store.items.count
        let size = ByteCountFormatter.string(fromByteCount: store.diskUsageBytes, countStyle: .file)
        return "History: \(count) clip\(count == 1 ? "" : "s") · \(size) on disk"
    }

    @objc func purgeOlderClips() {
        let days = store.retentionDays
        let removed = store.purgePastRetention()
        if removed > 0 {
            for stone in store.tombstones { noteSyncMutation(stone.id) }
        }
        refreshList()
        syncSettingsControls()
        // The readout reports the outcome, so the click never
        // feels dead (the v2.18.1 lesson); the next Settings
        // sync restores the plain summary.
        if let label = settingsStorageLabel {
            label.stringValue = removed > 0
                ? "Purged \(removed) clip\(removed == 1 ? "" : "s") older than \(days) days — \(storageSummaryText())"
                : "Nothing older than \(days) days to purge — \(storageSummaryText())"
        }
    }

    // Visual Gallery actions: a tile or strip click routes
    // through the very handlers the old popup and the •••
    // menu use — the fabricated menu item carries the id in
    // representedObject, exactly as theirs do — so applying
    // a theme or an icon can never drift between surfaces.
    @objc func settingsThemeTileClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        let item = NSMenuItem()
        item.representedObject = id
        themeChosen(item)
        refreshSettingsThemeTiles()
    }

    @objc func settingsIconStripClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        let item = NSMenuItem()
        item.representedObject = id
        menuBarIconChosen(item)
        refreshSettingsIconStrip()
    }

    @objc func settingsRTToggled(_ sender: NSButton) {
        let key = "ClipKeepReduceTransparency"
        if (sender.state == .on) != UserDefaults.standard.bool(forKey: key) { toggleReduceTransparency() }
        sender.state = UserDefaults.standard.bool(forKey: key) ? .on : .off
    }

    @objc func settingsClickToggled(_ sender: NSSwitch) {
        UserDefaults.standard.set(sender.state == .on, forKey: "ClipKeepPasteOnSingleClick")
    }

    // Secret clips toggles (v2.20.0 round 2): plain
    // UserDefaults writes through the store's properties,
    // exactly like the other General controls. Flipping
    // Detect changes only future flag evaluations —
    // existing flags are untouched either way.
    @objc func settingsSecretDetectionToggled(_ sender: NSSwitch) {
        store.secretDetectionEnabled = sender.state == .on
    }

    @objc func settingsSecretAutoExpireToggled(_ sender: NSSwitch) {
        store.secretAutoExpireEnabled = sender.state == .on
    }

    // Flush any debounced history save before the process goes
    // (v2.12.0) — quitting inside the 0.25s window, including
    // the updater's swap-and-relaunch, must lose nothing. The
    // sync engine's debounced state persist (F6) flushes on
    // the same principle.
    func applicationWillTerminate(_ notification: Notification) {
        store.saveNow()
        syncEngine.persistCachedAccount()
        // No decrypted media outlives the process: the
        // protected temp directory goes with it.
        protectedCleanupMedia()
    }


    // MARK: Application menu bar + activation policy
    //
    // Dec 11, 2026 (Femi's ask): "When ClipKeep is open,
    // [the menu bar] doesn't show up." ClipKeep launches
    // as an accessory app — menu-bar icon only, no Dock
    // icon, and macOS never shows its application menus,
    // even while the panel is key. The fix is the
    // standard menu-bar-app pattern: a real NSApp.mainMenu
    // built at launch, plus an activation policy that
    // follows the UI — .regular while any ClipKeep window
    // is open (menu bar + Dock icon show, ClipKeep is the
    // active app), .accessory the moment the last window
    // closes (back to a quiet menu-bar guest).
    //
    // Paste safety: the panel already activated ClipKeep
    // before this change, and pasteBack/pasteText hand
    // focus back explicitly (lastExternalApp.activate)
    // before the synthetic ⌘V fires 0.12s later. The
    // policy drop is ordered into that same sequence —
    // orderOut, refreshActivationPolicy, activate
    // previous app, ⌘V — so the keystroke still lands in
    // the app underneath. The one visible trade-off:
    // ClipKeep's Dock icon appears while its UI is open
    // and disappears when it closes. That is inseparable
    // from .regular, which is the only policy macOS
    // shows application menus for.
    var mainMenuThemeItems: [NSMenuItem] = []
    var mainMenuPauseItem: NSMenuItem?
    var mainMenuReduceTransparencyItem: NSMenuItem?
    var mainMenuSyncNowItem: NSMenuItem?
    var mainMenuPastePlainItem: NSMenuItem?
    var mainMenuKindFilterItems: [NSMenuItem] = []

    func refreshActivationPolicy() {
        let uiOpen = (panel != nil && panel.isVisible)
            || settingsWindow?.isVisible == true
            || protectedWindow?.isVisible == true
            || previewWindow?.isVisible == true
            || exclusionsWindow?.isVisible == true
            || snippetSheetWindow?.isVisible == true
            || NSApp.modalWindow != nil
        let desired: NSApplication.ActivationPolicy = uiOpen ? .regular : .accessory
        if NSApp.activationPolicy() != desired {
            NSApp.setActivationPolicy(desired)
        }
    }

    func installMainMenu() {
        let mainMenu = NSMenu()
        func topMenu(_ title: String) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            menu.delegate = self
            item.submenu = menu
            mainMenu.addItem(item)
            return menu
        }
        @discardableResult func add(_ menu: NSMenu, _ title: String, _ action: Selector?,
                  key: String = "", target: AnyObject? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = target
            menu.addItem(item)
            return item
        }

        // ClipKeep menu. About/Settings/Updates/Hide/Quit
        // mirror every other Mac app; Pause Capture sits
        // here too because it is an app-level switch.
        let appMenu = topMenu("ClipKeep")
        add(appMenu, "About ClipKeep", #selector(showAbout), target: self)
        appMenu.addItem(.separator())
        add(appMenu, "Settings…", #selector(showSettings), key: ",", target: self)
        add(appMenu, "Check for Updates…", #selector(checkForUpdateClicked), target: self)
        appMenu.addItem(.separator())
        // Sync Now: the same action as the Sync view's
        // button; greyed unless signed in with sync on
        // (validateMenuItem), so it never promises a sync
        // that cannot run.
        mainMenuSyncNowItem = add(appMenu, "Sync Now", #selector(syncNowClicked), target: self)
        appMenu.addItem(.separator())
        mainMenuPauseItem = add(appMenu, "Pause Capture", #selector(togglePause), target: self)
        add(appMenu, "Excluded Apps…", #selector(showExclusions), target: self)
        add(appMenu, "Clear History…", #selector(clearHistory), target: self)
        appMenu.addItem(.separator())
        // Services: the HIG-standard submenu, populated by
        // AppKit from the user's Services preferences.
        let servicesItem = add(appMenu, "Services", nil)
        let servicesMenu = NSMenu(title: "Services")
        servicesItem.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(.separator())
        add(appMenu, "Hide ClipKeep", #selector(NSApplication.hide(_:)), key: "h")
        let hideOthers = add(appMenu, "Hide Others",
                             #selector(NSApplication.hideOtherApplications(_:)), key: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        add(appMenu, "Show All", #selector(NSApplication.unhideAllApplications(_:)))
        appMenu.addItem(.separator())
        add(appMenu, "Quit ClipKeep", #selector(quitApp), key: "q", target: self)

        // Edit menu: nil-target standard selectors, so
        // they route through the responder chain to
        // whichever text field is editing (panel search,
        // Settings fields, Protected passphrase, snippet
        // fill-in) and grey out when nothing can take them.
        let editMenu = topMenu("Edit")
        add(editMenu, "Undo", Selector(("undo:")), key: "z")
        let redo = add(editMenu, "Redo", Selector(("redo:")), key: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        add(editMenu, "Cut", #selector(NSText.cut(_:)), key: "x")
        add(editMenu, "Copy", #selector(NSText.copy(_:)), key: "c")
        add(editMenu, "Paste", #selector(NSText.paste(_:)), key: "v")
        add(editMenu, "Select All", #selector(NSText.selectAll(_:)), key: "a")
        editMenu.addItem(.separator())
        // Paste Selected Clip as Plain Text: the Transform
        // menu's Plain, promoted for the keyboard. ⌥⇧⌘V —
        // ⇧⌘V alone is the global panel hotkey. Enabled
        // only while the panel is open with a text clip
        // selected (validateMenuItem).
        mainMenuPastePlainItem = add(editMenu, "Paste Selected Clip as Plain Text",
                                     #selector(pasteSelectedClipAsPlainText), key: "v", target: self)
        mainMenuPastePlainItem?.keyEquivalentModifierMask = [.command, .shift, .option]
        editMenu.addItem(.separator())
        add(editMenu, "Find…", #selector(focusPanelSearch), key: "f", target: self)

        // View menu: the panel's own appearance controls,
        // calling the same actions as the ••• menu and
        // Settings so the three can never disagree.
        let viewMenu = topMenu("View")
        let themeItem = add(viewMenu, "Theme", nil)
        let themeMenu = NSMenu(title: "Theme")
        themeMenu.delegate = self
        mainMenuThemeItems = panelThemes.map { theme in
            let item = NSMenuItem(title: theme.name, action: #selector(themeChosen(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = theme.id
            themeMenu.addItem(item)
            return item
        }
        themeItem.submenu = themeMenu
        mainMenuReduceTransparencyItem = add(viewMenu, "Reduce Transparency",
                                             #selector(toggleReduceTransparency), target: self)
        viewMenu.addItem(.separator())
        // Kind filter: the pill tabs, mirrored — same type
        // values, same titles, checkmark on the active
        // one. Choosing here drives the pills (and the
        // remembered filter); choosing a pill moves the
        // checkmark, via menuNeedsUpdate.
        let filterItem = add(viewMenu, "Show", nil)
        let filterMenu = NSMenu(title: "Show")
        filterMenu.delegate = self
        mainMenuKindFilterItems = [
            ("all", "All"), ("text", "Text"), ("link", "Links"),
            ("image", "Images"), ("file", "Files"), ("color", "Colours")
        ].map { type, title in
            let item = NSMenuItem(title: title, action: #selector(kindFilterChosen(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = type
            filterMenu.addItem(item)
            return item
        }
        filterItem.submenu = filterMenu
        viewMenu.addItem(.separator())
        add(viewMenu, "Show ClipKeep Panel", #selector(openPanel), target: self)

        // Window menu: registered as NSApp.windowsMenu so
        // AppKit appends the open-window list itself.
        let windowMenu = topMenu("Window")
        add(windowMenu, "Minimize", #selector(NSWindow.performMiniaturize(_:)), key: "m")
        add(windowMenu, "Zoom", #selector(NSWindow.performZoom(_:)))
        windowMenu.addItem(.separator())
        add(windowMenu, "Protected…", #selector(showProtected), target: self)
        windowMenu.addItem(.separator())
        add(windowMenu, "Close Window", #selector(NSWindow.performClose(_:)), key: "w")
        NSApp.windowsMenu = windowMenu

        // Help menu: registered as NSApp.helpMenu.
        let helpMenu = topMenu("Help")
        add(helpMenu, "ClipKeep Website", #selector(openClipKeepWebsite), target: self)
        add(helpMenu, "Privacy Policy", #selector(openPrivacyPolicy), target: self)
        helpMenu.addItem(.separator())
        add(helpMenu, "Send Feedback…", #selector(sendFeedback), target: self)
        NSApp.helpMenu = helpMenu

        NSApp.mainMenu = mainMenu
    }

    // Live state for the menus: theme checkmark, Pause/
    // Resume wording, Reduce Transparency checkmark —
    // refreshed as each menu opens, the same rule the
    // ••• menu follows by rebuilding on every click.
    func menuNeedsUpdate(_ menu: NSMenu) {
        for item in mainMenuThemeItems {
            item.state = (item.representedObject as? String) == currentTheme.id ? .on : .off
        }
        mainMenuPauseItem?.title = capturePaused ? "Resume Capture" : "Pause Capture"
        mainMenuReduceTransparencyItem?.state =
            UserDefaults.standard.bool(forKey: "ClipKeepReduceTransparency") ? .on : .off
        let activeType = pillTabs?.selectedType ?? "all"
        for item in mainMenuKindFilterItems {
            item.state = (item.representedObject as? String) == activeType ? .on : .off
        }
    }

    // Enablement for the two state-dependent items.
    // AppKit asks the target, so this covers every item
    // aimed at self; anything not named stays enabled.
    // The nil-target Edit items validate through the
    // responder chain and never reach here.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(syncNowClicked):
            return syncEnabled && auth.session != nil
        case #selector(pasteSelectedClipAsPlainText):
            guard panel != nil, panel.isVisible, let item = selectedItem() else { return false }
            return item.kind == "text" && !(item.text ?? "").isEmpty
        default:
            return true
        }
    }

    // The Transform menu's Plain for the selected clip:
    // paste its text with no formatting, exactly as
    // menuTransformPlain does for a right-clicked card.
    @objc func pasteSelectedClipAsPlainText() {
        guard let item = selectedItem(), item.kind == "text", let text = item.text, !text.isEmpty else { return }
        pasteText(text)
    }

    // View → Show: drive the pill tabs, then run the
    // same filterChanged a pill click runs (remembered
    // filter + feed rebuild), so menu and pills can
    // never disagree.
    @objc func kindFilterChosen(_ sender: NSMenuItem) {
        guard let type = sender.representedObject as? String else { return }
        pillTabs?.select(type: type, animate: true)
        filterChanged()
    }

    @objc func showAbout() {
        refreshActivationPolicy()
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    @objc func focusPanelSearch() {
        if !panel.isVisible { togglePanel() }
        panel.makeFirstResponder(searchField)
    }

    @objc func openClipKeepWebsite() {
        if let url = URL(string: "https://clipkeep.starterdev.com") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func openPrivacyPolicy() {
        if let url = URL(string: "https://clipkeep.starterdev.com/privacy") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func sendFeedback() {
        if let url = URL(string: "mailto:clipkeep@starterdev.com?subject=ClipKeep%20feedback") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Panel toggle + hotkeys

    @objc func statusItemClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showStatusMenu()
        } else {
            togglePanel()
        }
    }

    // Right-click menu for the menu-bar icon: quit the app, pause
    // or resume capture, or check for updates — without opening
    // the panel first.
    func showStatusMenu() {
        guard let button = statusItem.button, let event = NSApp.currentEvent else { return }
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
            mi.target = self
            menu.addItem(mi)
        }
        add("Open ClipKeep", #selector(openPanel))
        add(capturePaused ? "Resume Capture" : "Pause Capture", #selector(togglePause))
        add("Check for Updates…", #selector(checkForUpdateClicked))
        add("Settings…", #selector(showSettings))
        add("Protected…", #selector(showProtected))
        menu.addItem(.separator())
        add("Quit ClipKeep", #selector(quitApp))
        NSMenu.popUpContextMenu(menu, with: event, for: button)
    }

    @objc func openPanel() {
        if panel.isVisible {
            // Re-pin the fixed frame before fronting
            // (v2.20.2): a panel that reports visible but
            // sits off-screen would otherwise be fronted
            // invisibly forever — this makes the menu's
            // Open self-healing.
            applyFixedPanelFrame()
            panel.makeKeyAndOrderFront(nil)
            refreshActivationPolicy()
            NSApp.activate(ignoringOtherApps: true)
        } else {
            togglePanel()
        }
    }

    @objc func checkForUpdateClicked() {
        checkForUpdate(manual: true)
    }

    @objc func togglePanel() {
        if panel.isVisible {
            // Reveal state dies with the panel session
            // (v2.20.0 round 2).
            revealedSecretIDs.removeAll()
            panel.orderOut(nil)
            refreshActivationPolicy()
        } else {
            // Defensive, same rule: a new session starts
            // fully masked, before the feed rebuilds.
            revealedSecretIDs.removeAll()
            // Reopening always lands on the feed (v2.18.0):
            // the Sync view is a mode, not a place the panel
            // remembers being in.
            if syncOpen { setSyncView(open: false) }
            // v2.20.2: the window orders front BEFORE the
            // feed rebuild. Until now refreshList ran first,
            // so anything that went wrong inside a rebuild
            // on a real history — an AppKit exception, which
            // AppKit then swallows during event dispatch —
            // ate the open whole: the app stayed alive, the
            // menu and Settings kept working, and the panel
            // simply never appeared (Femi's Dec 1, 2026
            // report). With the window up first, the rebuild
            // runs on screen — the condition the v2.15.6
            // note below says always rendered correctly —
            // and the worst a rebuild can do is leave the
            // feed stale, never invisible. The F1 gate
            // passes via panelVisible now that the panel is
            // on screen (panelShowing still covers the call
            // if the visible flag has not landed yet).
            applyFixedPanelFrame()
            probeStage("toggle-after-frame")
            panel.makeKeyAndOrderFront(nil)
            probeStage("toggle-after-front")
            refreshList(panelShowing: true)
            probeStage("toggle-after-refresh")
            // Stage Manager can clamp the frame as the panel
            // appears in its stage; if it did, re-apply the fixed
            // frame once, asynchronously (never synchronously from
            // inside windowDidResize — see applyFixedPanelFrame).
            DispatchQueue.main.async { [weak self] in
                guard let self, self.panel.isVisible else { return }
                if self.panel.frame != self.defaultPanelFrame() {
                    self.applyFixedPanelFrame()
                }
                // First-show rebuild (v2.15.6): on the FIRST
                // open after a launch the rows were once built
                // and measured against frames that didn't exist
                // yet — Femi's Nov 18 screenshot showed the
                // result: unselected cards with the header band
                // pushed ~62pt down and the row stretched, while
                // every later rebuild (filter toggles) rendered
                // fine. Since v2.20.2 the refreshList above runs
                // with the window already on screen, so this
                // second rebuild is a settle pass kept for
                // safety; v2.18.1 gates it to the first open
                // only — on later opens the identical second
                // rebuild was pure delay (finding F1). If
                // first-open cards ever render mis-measured
                // again, this gate is the first suspect.
                if !self.hasShownPanelOnce {
                    self.hasShownPanelOnce = true
                    self.refreshList()
                }
            }
            refreshActivationPolicy()
            NSApp.activate(ignoringOtherApps: true)
            // v2.16.4: the panel opens with the FEED holding
            // focus, not the search field — Femi reported the
            // search field grabbing focus on open fought the
            // double-click paste (v2.16.3). Nothing is lost:
            // typing still jumps to search via the key
            // monitor, and ⌘F focuses the field explicitly.
            panel.makeFirstResponder(scrollView)
            playIntroIfNeeded()
            // Opening the panel is a sync trigger when the
            // last cycle is stale (the engine decides).
            syncEngine.notePanelOpened()
            probeStage("toggle-exit")
        }
    }

    // MARK: Launch intro (v2.13.0, Femi's pick A)
    //
    // A branded beat on the FIRST panel open after a launch —
    // and only there. Quitting and relaunching gets the intro;
    // ordinary reopens stay instant, because a menu-bar app's
    // panel is opened dozens of times a day and an intro on
    // every open would be a tax, not a flourish. The overlay
    // carries the app icon, the name and the version over the
    // panel's own frost, holds briefly while the cards stagger
    // in beneath it, then crossfades away. Any click or
    // keypress skips it. Reduce Transparency drops the stagger
    // and shortens the hold. Process-lifetime state only —
    // nothing is persisted.
    var introPlayedThisLaunch = false
    var introOverlay: NSView?
    var introWorkItems: [DispatchWorkItem] = []

    func playIntroIfNeeded() {
        guard !introPlayedThisLaunch else { return }
        introPlayedThisLaunch = true
        guard let host = panel.contentView else { return }
        let reduce = UserDefaults.standard.bool(forKey: "ClipKeepReduceTransparency")

        let overlay = NSVisualEffectView()
        overlay.material = .hudWindow
        overlay.blendingMode = .withinWindow
        overlay.state = .active
        overlay.translatesAutoresizingMaskIntoConstraints = false
        // The theme tint over the frost, matching the panel the
        // intro reveals (tintView carries the current theme's).
        let tint = NSView()
        tint.wantsLayer = true
        tint.layer?.backgroundColor = tintView.layer?.backgroundColor
        tint.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(tint)

        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(icon)
        let name = NSTextField(labelWithString: "ClipKeep")
        name.font = NSFont.systemFont(ofSize: 30, weight: .semibold)
        name.textColor = .labelColor
        name.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(name)
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let ver = NSTextField(labelWithString: version.isEmpty ? "" : "v\(version)")
        ver.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        ver.textColor = .secondaryLabelColor
        ver.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(ver)

        // A full-size click layer on top: any click skips.
        let skip = ClickView()
        skip.onClick = { [weak self] _ in self?.dismissIntro() }
        skip.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(skip)

        NSLayoutConstraint.activate([
            tint.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            tint.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
            tint.topAnchor.constraint(equalTo: overlay.topAnchor),
            tint.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            icon.widthAnchor.constraint(equalToConstant: 92),
            icon.heightAnchor.constraint(equalToConstant: 92),
            icon.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: overlay.centerYAnchor, constant: -34),
            name.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            name.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 12),
            ver.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            ver.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 3),
            skip.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            skip.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
            skip.topAnchor.constraint(equalTo: overlay.topAnchor),
            skip.bottomAnchor.constraint(equalTo: overlay.bottomAnchor)
        ])
        host.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: host.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: host.bottomAnchor)
        ])
        introOverlay = overlay

        // The cards stagger in beneath the overlay as it lifts.
        if !reduce {
            for (i, card) in (listStack?.arrangedSubviews ?? []).enumerated() {
                card.alphaValue = 0
                let work = DispatchWorkItem { [weak card] in
                    guard let card else { return }
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.3
                        card.animator().alphaValue = 1
                    }
                }
                introWorkItems.append(work)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45 + Double(min(i, 10)) * 0.05, execute: work)
            }
        }
        let dismiss = DispatchWorkItem { [weak self] in self?.dismissIntro() }
        introWorkItems.append(dismiss)
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduce ? 0.7 : 1.15), execute: dismiss)
    }

    func dismissIntro() {
        guard let overlay = introOverlay else { return }
        introOverlay = nil
        for work in introWorkItems { work.cancel() }
        introWorkItems.removeAll()
        // Any card still mid-stagger lands fully visible.
        for card in listStack?.arrangedSubviews ?? [] { card.alphaValue = 1 }
        if UserDefaults.standard.bool(forKey: "ClipKeepReduceTransparency") {
            overlay.removeFromSuperview()
        } else {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.35
                overlay.animator().alphaValue = 0
            }, completionHandler: { overlay.removeFromSuperview() })
        }
    }

    // MARK: Keyboard navigation (roadmap #2, v2.9.0)
    //
    // A selection rides the horizontal feed, drawn as the theme
    // accent outline — the only outline in the feed (v2.13.0:
    // the first card's separate "current clip" outline was
    // retired; selection wins). Keys are
    // handled in the local monitor below, alongside the existing
    // Esc / ⌘F / ⌘1–9 handling: ↑/↓ always move the selection
    // (they mean nothing in a one-line search field), ←/→ and ⌫
    // join them only while the search is empty so text editing
    // keeps its keys, Enter pastes, Space previews, and typing
    // a printable character with the search unfocused jumps
    // focus to the search field.
    var selectedItemID: String?

    func selectedItem() -> ClipItem? {
        guard let id = selectedItemID else { return nil }
        return visibleItems().first { $0.id == id }
    }

    func applySelectionBorders() {
        guard let stack = listStack else { return }
        // One outline only (v2.13.0, Femi's call from his
        // Nov 18 keyboard-nav Loom): the outline always means
        // the selection. Until now the first card also kept a
        // permanent blue "current clip" outline, so two
        // near-identical outlines sat in the feed meaning
        // different things. The current clip is identified by
        // its position and its ⌘1 badge instead.
        for card in stack.arrangedSubviews {
            guard let layer = card.layer else { continue }
            if card.identifier?.rawValue == selectedItemID {
                layer.borderColor = currentTheme.accent.cgColor
                layer.borderWidth = 2.5
            } else {
                layer.borderColor = currentTheme.cardBorder.cgColor
                layer.borderWidth = 1
            }
        }
    }

    func moveSelection(by delta: Int) {
        let items = visibleItems()
        guard !items.isEmpty else { return }
        let current = items.firstIndex { $0.id == selectedItemID } ?? 0
        let next = min(max(current + delta, 0), items.count - 1)
        selectedItemID = items[next].id
        applySelectionBorders()
        if let card = cardView(for: items[next]) {
            card.scrollToVisible(card.bounds)
        }
    }

    func deleteSelected() {
        guard let item = selectedItem() else { return }
        store.remove(item)
        store.save()
        refreshList()
    }

    // ⌘1–⌘9 quick-paste while the panel is open: pastes the nth
    // visible clip, matching the number badges on the rows.
    func installKeyMonitor() {
        let digitCodes: [UInt16: Int] = [18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9]
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isVisible, self.panel.isKeyWindow else { return event }
            // While the launch intro is up, any key skips it
            // (v2.13.0) — and is consumed, so the keypress that
            // dismisses the intro doesn't also act on the feed.
            if self.introOverlay != nil {
                self.dismissIntro()
                return nil
            }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // Esc in the Sync view returns to the feed first
            // (v2.18.0) — before the clear-search/close chain
            // below. While the Sync view is open the feed is
            // otherwise inert: every other key passes through
            // untouched (the invitation card's email field
            // needs its keystrokes, and the hidden feed must
            // not navigate, paste or delete behind the view).
            if self.syncOpen {
                if event.keyCode == 53, mods.isEmpty {
                    self.setSyncView(open: false)
                    return nil
                }
                return event
            }
            // Esc: clear a non-empty search first; only an Esc
            // with an already-empty search closes the panel.
            if event.keyCode == 53, mods.isEmpty {
                if !(self.searchField?.stringValue ?? "").isEmpty {
                    self.searchField.stringValue = ""
                    self.refreshList()
                } else {
                    self.panel.orderOut(nil)
                }
                return nil
            }
            // ⌘F jumps to the search field.
            if mods.contains(.command), !mods.contains(.shift),
               !mods.contains(.control), !mods.contains(.option),
               event.keyCode == 3 {
                self.panel.makeFirstResponder(self.searchField)
                return nil
            }
            // Keyboard navigation (roadmap #2) — plain keys
            // only; anything with ⌘/⌃/⌥ falls through to the
            // quick-paste digits and the system.
            if !mods.contains(.command), !mods.contains(.control), !mods.contains(.option) {
                let searching = !(self.searchField?.stringValue ?? "").isEmpty
                switch event.keyCode {
                case 126: // ↑
                    self.moveSelection(by: -1)
                    return nil
                case 125: // ↓
                    self.moveSelection(by: 1)
                    return nil
                case 123 where !searching: // ←
                    self.moveSelection(by: -1)
                    return nil
                case 124 where !searching: // →
                    self.moveSelection(by: 1)
                    return nil
                case 36, 76: // Return / keypad Enter pastes the selection
                    if let item = self.selectedItem() { self.pasteBack(item) }
                    return nil
                case 49 where !searching: // Space previews the selection
                    if let item = self.selectedItem() { self.openPreview(for: item) }
                    return nil
                case 51 where !searching, 117 where !searching: // ⌫ / forward delete — the where is repeated per pattern: a single trailing where binds only to the last pattern (the CI warning), which left ⌫ ungated while searching
                    self.deleteSelected()
                    return nil
                default:
                    break
                }
                // Typing with the search unfocused jumps to it:
                // focus the field, append the character, refilter.
                if self.panel.firstResponder !== self.searchField?.currentEditor(),
                   let chars = event.characters, !chars.isEmpty,
                   chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
                    self.panel.makeFirstResponder(self.searchField)
                    self.searchField.stringValue += chars
                    self.refreshList()
                    return nil
                }
            }
            guard mods.contains(.command),
                  let n = digitCodes[event.keyCode] else { return event }
            let items = self.visibleItems()
            guard items.count >= n else { return event }
            self.pasteBack(items[n - 1])
            return nil
        }
    }

    func registerHotKeys() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        let handlerStatus = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hkID = EventHotKeyID()
            if let ev = event {
                _ = GetEventParameter(ev, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                      MemoryLayout<EventHotKeyID>.size, nil, &hkID)
            }
            if hkID.id == 2 {
                AppController.shared.pasteNextFromStack()
            } else {
                AppController.shared.togglePanel()
            }
            return noErr
        }, 1, &eventType, nil, nil)

        let panelHotKey = EventHotKeyID(signature: OSType(0x434B5054), id: 1) // 'CKPT'
        let panelStatus = RegisterEventHotKey(UInt32(kVK_ANSI_V), UInt32(cmdKey | shiftKey),
                            panelHotKey, GetApplicationEventTarget(), 0, &hotKeyRef)

        let stackHotKey = EventHotKeyID(signature: OSType(0x434B5053), id: 2) // 'CKPS'
        let stackStatus = RegisterEventHotKey(UInt32(kVK_ANSI_V), UInt32(cmdKey | optionKey | controlKey),
                            stackHotKey, GetApplicationEventTarget(), 0, &stackHotKeyRef)

        // Check the results (v2.16.0): these used to be ignored,
        // so a failed registration — another app already owning
        // ⌘⇧V system-wide is the realistic cause — left the
        // shortcut silently dead, with nothing anywhere to say
        // why. Log it, and tell the user once, after launch
        // settles. A failed handler install kills both hotkeys;
        // a failed registration kills only its own.
        if handlerStatus != noErr || panelStatus != noErr || stackStatus != noErr {
            NSLog("ClipKeep: hot key registration failed (handler \(handlerStatus), panel \(panelStatus), stack \(stackStatus))")
            var failed: [String] = []
            if handlerStatus != noErr || panelStatus != noErr { failed.append("⌘⇧V (open ClipKeep)") }
            if handlerStatus != noErr || stackStatus != noErr { failed.append("⌃⌥⌘V (paste the next stack clip)") }
            let names = failed.joined(separator: " and ")
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "A ClipKeep shortcut couldn't be registered"
                alert.informativeText = "macOS refused \(names) — another app may already be using it. You can still open ClipKeep from its menu bar icon."
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }
    }
}

// MARK: - Linked Devices settings UI
//
// Settings → Linked Devices. The tab is rebuilt from
// DeviceLinkManager's state on every change; the copy
// is the protocol's honest copy verbatim where the
// spec gives it.

extension AppController {
    private func linkLabel(_ text: String, size: CGFloat = 12,
                           bold: Bool = false, secondary: Bool = false) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = bold ? NSFont.boldSystemFont(ofSize: size)
                          : NSFont.systemFont(ofSize: size)
        if secondary { label.textColor = .secondaryLabelColor }
        label.preferredMaxLayoutWidth = 460
        return label
    }

    private func linkButton(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        return button
    }

    func refreshLinkedDevices() {
        guard let stack = settingsLinkStack else { return }
        // Don't rebuild under a half-typed code: discovery
        // updates arrive on their own schedule and would
        // steal the field's focus mid-entry.
        if case .idle = linkManager.uiState,
           settingsLinkCodeField?.currentEditor() != nil {
            return
        }
        // Opening the tab is what turns discovery on when
        // nothing is pinned yet.
        if settingsWindow?.isVisible == true { linkManager.start() }
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        stack.addArrangedSubview(linkLabel(
            "Link a device — no account, stays on your Wi-Fi.", size: 13, bold: true))
        stack.addArrangedSubview(linkLabel(
            "Both devices must be on the same Wi-Fi. Clips go directly between them — nothing is stored in ClipKeep's cloud, and there's no backup. Cloud sync stays available separately.",
            secondary: true))
        stack.addArrangedSubview(linkLabel(
            "Other people on this Wi-Fi can see this device's name (\(linkManager.deviceName)).",
            size: 11.5, secondary: true))
        if linkManager.listenerFailed {
            stack.addArrangedSubview(linkLabel(
                "ClipKeep couldn't start listening on this Wi-Fi. Check System Settings → Privacy & Security → Local Network, and allow ClipKeep."))
        }

        switch linkManager.uiState {
        case .idle:
            addLinkEntryChoices(to: stack)
        case .showingCode(let display, let secondsLeft):
            let codeLabel = linkLabel(display, size: 28, bold: true)
            codeLabel.font = NSFont.monospacedSystemFont(ofSize: 28, weight: .bold)
            stack.addArrangedSubview(codeLabel)
            if let qr = linkQRCodeImage(payload: linkQRPayload(
                code: linkNormalizeCode(display),
                deviceID: linkManager.identity.deviceID)) {
                let imageView = NSImageView(image: qr)
                imageView.widthAnchor.constraint(equalToConstant: 160).isActive = true
                imageView.heightAnchor.constraint(equalToConstant: 160).isActive = true
                stack.addArrangedSubview(imageView)
            }
            stack.addArrangedSubview(linkLabel(
                "On the other device, open Settings → Linked Devices and enter this code, or scan the QR code. This Mac is listening on port \(linkManager.listeningPort) if you need to type its address instead.",
                secondary: true))
            stack.addArrangedSubview(linkLabel(
                "Code expires in \(secondsLeft / 60):\(String(format: "%02d", secondsLeft % 60)).",
                secondary: true))
            stack.addArrangedSubview(linkButton(
                "Cancel", action: #selector(linkCancelCodeClicked)))
        case .connecting(let peerName):
            stack.addArrangedSubview(linkLabel("Connecting to \(peerName)…"))
            stack.addArrangedSubview(linkButton(
                "Cancel", action: #selector(linkDisconnectClicked)))
        case .awaitingConfirm(let words, let peerName):
            stack.addArrangedSubview(linkLabel(
                "Check these words match on \(peerName):", bold: true))
            let wordsLabel = linkLabel(words.joined(separator: "  "), size: 18, bold: true)
            stack.addArrangedSubview(wordsLabel)
            stack.addArrangedSubview(linkLabel(
                "Only confirm if the same four words show on both devices. If they don't match, someone else on this Wi-Fi may be in between — reject and try again.",
                secondary: true))
            let row = NSStackView(views: [
                linkButton("Words match — link", action: #selector(linkConfirmClicked)),
                linkButton("Reject", action: #selector(linkRejectClicked)),
            ])
            row.orientation = .horizontal
            row.spacing = 8
            stack.addArrangedSubview(row)
        case .syncing(let peerName):
            stack.addArrangedSubview(linkLabel("Syncing with \(peerName)…"))
        case .message(let text), .error(let text):
            stack.addArrangedSubview(linkLabel(text))
            addLinkEntryChoices(to: stack)
        }

        // Linked devices list.
        if !linkManager.pinnedPeers.isEmpty {
            stack.addArrangedSubview(linkLabel("Linked devices", size: 13, bold: true))
            for peer in linkManager.pinnedPeers {
                let lastSync = peer.lastSync.map {
                    "Last synced \(linkRelativeTime($0))"
                } ?? "Not synced yet"
                let connected = linkManager.activePeerDeviceID == peer.deviceID
                stack.addArrangedSubview(linkLabel(
                    "\(peer.name) (\(peer.platform)) — \(connected ? "connected now" : lastSync)"))
                let syncButton = linkButton("Sync now",
                                            action: #selector(linkSyncNowClicked(_:)))
                syncButton.identifier = NSUserInterfaceItemIdentifier(peer.deviceID)
                let unpairButton = linkButton("Unpair…",
                                              action: #selector(linkUnpairClicked(_:)))
                unpairButton.identifier = NSUserInterfaceItemIdentifier(peer.deviceID)
                let row = NSStackView(views: [syncButton, unpairButton])
                row.orientation = .horizontal
                row.spacing = 8
                stack.addArrangedSubview(row)
            }
            stack.addArrangedSubview(linkLabel(
                "Unpairing stops future sync. Clips already on the other device stay there.",
                size: 11.5, secondary: true))
        }
    }

    private func addLinkEntryChoices(to stack: NSStackView) {
        let showButton = linkButton("Show a code on this Mac",
                                    action: #selector(linkShowCodeClicked))
        stack.addArrangedSubview(showButton)
        stack.addArrangedSubview(linkLabel(
            "Or enter the code shown on the other device:", bold: true))

        // Discovered devices to connect to.
        let candidates = linkManager.discovered.filter {
            linkManager.peerStore.peer(deviceID: $0.deviceID) == nil
        }
        if candidates.isEmpty {
            stack.addArrangedSubview(linkLabel(
                "No other ClipKeep devices found on this Wi-Fi yet. Open ClipKeep on the other device and show a code there, or type its address below.",
                secondary: true))
        } else {
            for peer in candidates {
                let selected = settingsLinkSelectedPeerID == peer.deviceID
                let button = linkButton(
                    "\(selected ? "●" : "○") \(peer.name) (\(peer.platform))",
                    action: #selector(linkSelectPeerClicked(_:)))
                button.identifier = NSUserInterfaceItemIdentifier(peer.deviceID)
                stack.addArrangedSubview(button)
            }
            if settingsLinkSelectedPeerID == nil, candidates.count == 1 {
                settingsLinkSelectedPeerID = candidates[0].deviceID
            }
        }

        let codeField = NSTextField()
        codeField.placeholderString = "XXXX-XXXX"
        codeField.font = NSFont.monospacedSystemFont(ofSize: 15, weight: .semibold)
        codeField.alignment = .center
        codeField.widthAnchor.constraint(equalToConstant: 150).isActive = true
        codeField.target = self
        codeField.action = #selector(linkConnectClicked)
        // Preserve a half-typed code across rebuilds.
        codeField.stringValue = settingsLinkCodeField?.stringValue ?? ""
        settingsLinkCodeField = codeField
        let connectRow = NSStackView(views: [
            codeField,
            linkButton("Link", action: #selector(linkConnectClicked)),
        ])
        connectRow.orientation = .horizontal
        connectRow.spacing = 8
        stack.addArrangedSubview(connectRow)

        let manualField = NSTextField()
        manualField.placeholderString = "Address, e.g. 192.168.1.20:\(linkDefaultPort)"
        manualField.widthAnchor.constraint(equalToConstant: 220).isActive = true
        manualField.stringValue = settingsLinkManualField?.stringValue ?? ""
        settingsLinkManualField = manualField
        let manualRow = NSStackView(views: [
            manualField,
            linkButton("Link by address", action: #selector(linkManualConnectClicked)),
        ])
        manualRow.orientation = .horizontal
        manualRow.spacing = 8
        stack.addArrangedSubview(manualRow)
        stack.addArrangedSubview(linkLabel(
            "Use the address only if the device doesn't appear above — some Wi-Fi networks block discovery. The other device shows its port with its code.",
            size: 11.5, secondary: true))
    }

    private func linkRelativeTime(_ timestamp: Double) -> String {
        let seconds = Date().timeIntervalSince1970 - timestamp
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min ago" }
        if seconds < 86_400 { return "\(Int(seconds / 3600)) hr ago" }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: Date(timeIntervalSince1970: timestamp))
    }

    @objc func linkShowCodeClicked() {
        linkManager.showPairingCode()
    }

    @objc func linkCancelCodeClicked() {
        linkManager.cancelPairingCode()
        refreshLinkedDevices()
    }

    @objc func linkDisconnectClicked() {
        linkManager.disconnect()
        refreshLinkedDevices()
    }

    @objc func linkSelectPeerClicked(_ sender: NSButton) {
        settingsLinkSelectedPeerID = sender.identifier?.rawValue
        refreshLinkedDevices()
    }

    @objc func linkConnectClicked() {
        let code = settingsLinkCodeField?.stringValue ?? ""
        guard linkNormalizeCode(code).count == 8 else {
            linkManager.reportUIError("Enter the 8-character code shown on the other device.")
            return
        }
        guard let selected = settingsLinkSelectedPeerID,
              let peer = linkManager.discovered.first(where: { $0.deviceID == selected })
        else {
            linkManager.reportUIError("That device isn't on this Wi-Fi any more. Check both devices are on the same Wi-Fi, with ClipKeep open on both.")
            return
        }
        linkManager.connect(to: peer, enteredCode: code)
    }

    @objc func linkManualConnectClicked() {
        let code = settingsLinkCodeField?.stringValue ?? ""
        guard linkNormalizeCode(code).count == 8 else {
            linkManager.reportUIError("Enter the 8-character code shown on the other device.")
            return
        }
        let address = (settingsLinkManualField?.stringValue ?? "")
            .trimmingCharacters(in: .whitespaces)
        let parts = address.split(separator: ":", maxSplits: 1)
        guard let host = parts.first, !host.isEmpty else {
            linkManager.reportUIError("Type the other device's address, like 192.168.1.20:\(linkDefaultPort).")
            return
        }
        let port = parts.count > 1 ? UInt16(parts[1]) ?? linkDefaultPort
                                   : linkDefaultPort
        linkManager.connectManual(host: String(host), port: port, enteredCode: code)
    }

    @objc func linkConfirmClicked() {
        linkManager.confirmPairing()
    }

    @objc func linkRejectClicked() {
        linkManager.rejectPairing()
    }

    @objc func linkSyncNowClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let peer = linkManager.peerStore.peer(deviceID: id) else { return }
        linkManager.syncNow(peer: peer)
    }

    @objc func linkUnpairClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let peer = linkManager.peerStore.peer(deviceID: id) else { return }
        let alert = NSAlert()
        alert.messageText = "Unpair \(peer.name)?"
        alert.informativeText = "Unpairing stops future sync. Clips already on the other device stay there."
        alert.addButton(withTitle: "Unpair")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            linkManager.unpair(peer: peer)
        }
    }
}

extension DeviceLinkManager {
    func reportUIError(_ text: String) {
        uiState = .error(text)
    }
}

// MARK: - Main
//
// The app entry. run-tests.sh builds the test runner from a
// copy of this file with everything from this MARK line to
// the end stripped out, so the entry never reaches the test
// compile (tests.swift supplies its own @main). Keep this
// section LAST in the file.
let delegate = AppController.shared
let app = NSApplication.shared
app.delegate = delegate
app.run()
