// Video file metadata for the picker list: thumbnail, duration, resolution.
// Loaded in the background one file at a time (an 8K HEVC frame takes a
// noticeable time to decode); results are cached for the session.
//
// ResumeStore — per-file playback position memory (UserDefaults).
// FormatStore — per-file memory of a manually chosen format.

import AVFoundation

enum FormatHelpers {
    static func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let clamped = min(seconds, Double(Int.max / 2))
        let total = Int(clamped.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s)
                     : String(format: "%d:%02d", m, s)
    }
}

enum VideoFileFilter {
    static let supportedExtensions: Set<String> = ["mp4", "m4v", "mov"]

    static func isVideoFile(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    static func siblingVideos(around url: URL) throws -> [URL] {
        let dir = url.deletingLastPathComponent()
        let items = try FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        return items
            .filter { isVideoFile($0) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}

final class VideoMetaCache {
    struct Meta {
        var thumb: CGImage?
        var durationS: Double?
        var dims: CGSize?
    }

    private static let maxCacheEntries = 200

    private var cache: [String: Meta] = [:]
    private var cacheOrder: [String] = []
    private var queued = Set<String>()
    private var queue: [URL] = []
    private var activeTask: Task<Void, Never>?
    private var activeKey: String?
    var onUpdate: (() -> Void)?

    private static func key(for url: URL) -> String {
        url.standardizedFileURL.path
    }

    func meta(for url: URL) -> Meta? {
        cache[Self.key(for: url)]
    }

    // Queue a file for loading (repeated calls are ignored)
    func request(_ url: URL) {
        guard url.isFileURL else { return }
        let k = Self.key(for: url)
        guard cache[k] == nil, !queued.contains(k), activeKey != k else { return }
        queued.insert(k)
        queue.append(url)
        pump()
    }

    // Drop the queue and cancel any active thumbnail decode so decoding never competes with playback.
    func cancelPending() {
        for url in queue {
            queued.remove(Self.key(for: url))
        }
        queue.removeAll()
        activeTask?.cancel()
        activeTask = nil
        activeKey = nil
    }

    private func insertCache(_ meta: Meta, forKey key: String) {
        if cache[key] == nil {
            cacheOrder.append(key)
            while cacheOrder.count > Self.maxCacheEntries {
                let oldest = cacheOrder.removeFirst()
                cache.removeValue(forKey: oldest)
            }
        }
        cache[key] = meta
    }

    private func pump() {
        guard activeTask == nil, !queue.isEmpty else { return }
        let url = queue.removeFirst()
        let key = Self.key(for: url)
        queued.remove(key)
        activeKey = key

        activeTask = Task.detached(priority: .utility) { [weak self] in
            guard !Task.isCancelled else { return }
            let asset = AVURLAsset(url: url)
            let duration = (try? await asset.load(.duration))?.seconds
            var dims: CGSize?
            if !Task.isCancelled, let track = try? await asset.loadTracks(withMediaType: .video).first {
                dims = try? await track.load(.naturalSize)
            }

            var thumb: CGImage?
            if !Task.isCancelled {
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 256, height: 256)
                gen.requestedTimeToleranceBefore = .positiveInfinity
                gen.requestedTimeToleranceAfter = .positiveInfinity
                let targetSec = min(20, (duration ?? 20) * 0.15)
                let t = CMTime(seconds: targetSec.isFinite ? max(0, targetSec) : 0, preferredTimescale: 600)
                thumb = try? await gen.image(at: t).image

                // For SBS video (aspect >= 1.9) take only the left eye
                if let th = thumb, let d = dims, d.height > 0, d.width / d.height > 1.9 {
                    thumb = th.cropping(
                        to: CGRect(x: 0, y: 0, width: th.width / 2, height: th.height)) ?? th
                }
            }

            let cancelled = Task.isCancelled
            let meta = Meta(thumb: thumb, durationS: duration, dims: dims)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if !cancelled {
                    // Only cache if at least one metadata field loaded; transient I/O errors remain retryable
                    if meta.thumb != nil || meta.durationS != nil || meta.dims != nil {
                        self.insertCache(meta, forKey: key)
                    }
                    self.activeTask = nil
                    self.activeKey = nil
                    self.onUpdate?()
                    self.pump()
                } else if self.activeKey == key {
                    self.activeTask = nil
                    self.activeKey = nil
                    self.pump()
                }
            }
        }
    }
}

private func storeFileKey(for url: URL) -> String {
    url.isFileURL ? url.resolvingSymlinksInPath().standardizedFileURL.path : url.absoluteString
}

private func lookupWithLegacyFallback<T>(_ dict: [String: T], url: URL) -> T? {
    if let val = dict[storeFileKey(for: url)] { return val }
    if url.isFileURL {
        let std = url.standardizedFileURL.path
        if let val = dict[std] { return val }
        if let val = dict[url.path] { return val }
    }
    return nil
}

// MARK: - Playback position memory

enum ResumeStore {
    private static let key = "resumePositions"
    private static let lock = NSLock()

    // In-memory cache: position() is called from list drawing every frame,
    // and reading the plist from UserDefaults each time is costly
    private static var cache: [String: Double] =
        (UserDefaults.standard.dictionary(forKey: key) as? [String: Double]) ?? [:]

    static var allPositions: [String: Double] {
        lock.lock()
        defer { lock.unlock() }
        return cache
    }

    static func position(for url: URL) -> Double? {
        guard url.isFileURL else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return lookupWithLegacyFallback(cache, url: url)
    }

    // nil — remove the entry (file watched to the end)
    static func set(_ pos: Double?, for url: URL) {
        guard url.isFileURL else { return }
        if let pos, !pos.isFinite { return }
        lock.lock()
        let k = storeFileKey(for: url)
        cache[k] = pos
        if url.path != k { cache.removeValue(forKey: url.path) }
        let snapshot = cache
        lock.unlock()
        UserDefaults.standard.set(snapshot, forKey: key)
        PlayerBridgeSync.syncState()
    }
}

// MARK: - Watched & duration memory

enum WatchedStore {
    private static let watchedKey = "watchedFiles"
    private static let durationKey = "fileDurations"
    private static let lock = NSLock()

    private static var watchedCache: [String: Bool] =
        (UserDefaults.standard.dictionary(forKey: watchedKey) as? [String: Bool]) ?? [:]
    private static var durationCache: [String: Double] =
        (UserDefaults.standard.dictionary(forKey: durationKey) as? [String: Double]) ?? [:]

    static var allWatched: [String: Bool] {
        lock.lock()
        defer { lock.unlock() }
        return watchedCache
    }

    static var allDurations: [String: Double] {
        lock.lock()
        defer { lock.unlock() }
        return durationCache
    }

    static func isWatched(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        lock.lock()
        defer { lock.unlock() }
        return lookupWithLegacyFallback(watchedCache, url: url) == true
    }

    static func setWatched(_ watched: Bool, for url: URL) {
        guard url.isFileURL else { return }
        lock.lock()
        let k = storeFileKey(for: url)
        if watched {
            watchedCache[k] = true
        } else {
            watchedCache[k] = nil
        }
        if url.path != k { watchedCache.removeValue(forKey: url.path) }
        let snapshot = watchedCache
        lock.unlock()
        UserDefaults.standard.set(snapshot, forKey: watchedKey)
        PlayerBridgeSync.syncState()
    }

    static func setDuration(_ duration: Double, for url: URL) {
        guard url.isFileURL, duration.isFinite, duration > 0 else { return }
        lock.lock()
        let k = storeFileKey(for: url)
        if let existing = lookupWithLegacyFallback(durationCache, url: url), abs(existing - duration) < 1.0 {
            lock.unlock()
            return
        }
        durationCache[k] = duration
        if url.path != k { durationCache.removeValue(forKey: url.path) }
        let snapshot = durationCache
        lock.unlock()
        UserDefaults.standard.set(snapshot, forKey: durationKey)
        PlayerBridgeSync.syncState()
    }
}

// MARK: - Audio output target

enum AudioTarget: String {
    case headset = "headset"
    case mac = "mac"

    var label: String {
        switch self {
        case .headset: return "PSVR2 Headset"
        case .mac: return "Mac Default"
        }
    }
}

enum AudioTargetStore {
    private static let key = "audioTarget"
    static var current: AudioTarget {
        get {
            let raw = UserDefaults.standard.string(forKey: key) ?? "headset"
            return AudioTarget(rawValue: raw) ?? .headset
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
            PlayerBridgeSync.syncState()
        }
    }
}

// MARK: - Fn button behavior (PS5 vs Classic)

enum FnButtonMode: String {
    case ps5 = "ps5"         // 1x: Passthrough (like PS5), 2x: Recenter, Long: Full Recenter
    case classic = "classic" // 1x: Recenter, 2x: Passthrough, Long: Full Recenter

    var label: String {
        switch self {
        case .ps5: return "PS5 (1× Cam · 2× Recenter)"
        case .classic: return "Classic (1× Recenter · 2× Cam)"
        }
    }

    var shortLabel: String {
        switch self {
        case .ps5: return "PS5 (1× Cam)"
        case .classic: return "Classic (2× Cam)"
        }
    }
}

enum FnButtonModeStore {
    private static let key = "fnButtonMode"
    static var current: FnButtonMode {
        get {
            let raw = UserDefaults.standard.string(forKey: key) ?? "ps5"
            return FnButtonMode(rawValue: raw) ?? .ps5
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
            PlayerBridgeSync.syncState()
        }
    }

    @discardableResult
    static func toggle() -> FnButtonMode {
        let next: FnButtonMode = current == .ps5 ? .classic : .ps5
        current = next
        return next
    }
}

// MARK: - Ctrl Peek Passthrough Opacity

enum PeekOpacityStore {
    private static let key = "ctrlPeekOpacity"
    static let defaultValue: Float = 0.75

    static func clamp(_ value: Float) -> Float {
        guard value.isFinite else { return defaultValue }
        // Accept both normalized 0.2..1.0 and integer-percent 20..100 inputs.
        let norm = value >= 2.0 ? value / 100.0 : value
        return max(0.20, min(1.0, (norm * 100).rounded() / 100))
    }

    static var current: Float {
        get {
            guard let raw = (UserDefaults.standard.object(forKey: key) as? NSNumber)?.floatValue else {
                return defaultValue
            }
            return clamp(raw)
        }
        set {
            UserDefaults.standard.set(clamp(newValue), forKey: key)
            PlayerBridgeSync.syncState()
        }
    }
}

// MARK: - Unplayable Video Store

enum UnplayableStore {
    private static let key = "unplayableVideos"
    private static let lock = NSLock()

    private static func fileFingerprint(for url: URL) -> (size: Int64, mtime: Double)? {
        guard url.isFileURL else { return nil }
        let path = url.standardizedFileURL.path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? -1
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return (size, mtime)
    }

    static func reasonIfMarkedUnplayable(for url: URL) -> String? {
        let k = PlayerBridgeSync.canonicalKey(for: url)
        lock.lock()
        defer { lock.unlock() }
        var dict = UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Any]] ?? [:]
        guard let entry = dict[k], let reason = entry["reason"] as? String else { return nil }
        if url.isFileURL {
            guard let fp = fileFingerprint(for: url) else {
                dict.removeValue(forKey: k)
                UserDefaults.standard.set(dict, forKey: key)
                return nil
            }
            let savedSize = (entry["size"] as? NSNumber)?.int64Value ?? -1
            let savedMtime = (entry["mtime"] as? NSNumber)?.doubleValue ?? 0
            if savedSize != fp.size || abs(savedMtime - fp.mtime) > 1.0 {
                dict.removeValue(forKey: k)
                UserDefaults.standard.set(dict, forKey: key)
                return nil
            }
        }
        return reason
    }

    static func markUnplayable(_ url: URL, reason: String) {
        let k = PlayerBridgeSync.canonicalKey(for: url)
        var entry: [String: Any] = [
            "reason": reason,
            "markedAt": Date().timeIntervalSince1970,
        ]
        if let fp = fileFingerprint(for: url) {
            entry["size"] = fp.size
            entry["mtime"] = fp.mtime
        }
        lock.lock()
        var dict = UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Any]] ?? [:]
        dict[k] = entry
        UserDefaults.standard.set(dict, forKey: key)
        lock.unlock()
    }

    static func clear(for url: URL) {
        let k = PlayerBridgeSync.canonicalKey(for: url)
        lock.lock()
        var dict = UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Any]] ?? [:]
        if dict.removeValue(forKey: k) != nil {
            UserDefaults.standard.set(dict, forKey: key)
        }
        lock.unlock()
    }
}

// MARK: - Sweet-Spot Contrast Adaptive Sharpening

enum SharpnessMode: Int, CaseIterable {
    case off = 0
    case low = 1
    case medium = 2
    case high = 3

    var strength: Float {
        switch self {
        case .off: return 0.0
        case .low: return 0.45
        case .medium: return 0.78
        case .high: return 1.0
        }
    }

    var label: String {
        switch self {
        case .off: return "OFF"
        case .low: return "Low"
        case .medium: return "Med"
        case .high: return "High"
        }
    }

    var next: SharpnessMode {
        let all = Self.allCases
        return all[(rawValue + 1) % all.count]
    }
}

enum SharpnessStore {
    private static let key = "sweetSpotSharpness"

    static var current: SharpnessMode {
        get {
            guard let raw = UserDefaults.standard.object(forKey: key) as? NSNumber else {
                return .medium
            }
            return SharpnessMode(rawValue: raw.intValue) ?? .medium
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }

    @discardableResult
    static func cycle() -> SharpnessMode {
        let next = current.next
        current = next
        return next
    }
}

// MARK: - Theater Ambilight / Anti-Glare Glow (Cinema 2D & Multi-Wall)

enum AmbilightStore {
    private static let key = "theaterAmbilight"

    static var enabled: Bool {
        get {
            guard let obj = UserDefaults.standard.object(forKey: key) as? NSNumber else {
                return true
            }
            return obj.boolValue
        }
        set {
            UserDefaults.standard.set(newValue, forKey: key)
        }
    }

    @discardableResult
    static func toggle() -> Bool {
        let next = !enabled
        enabled = next
        return next
    }
}

// MARK: - Manual format memory

// The format the user picked by hand for a file (projection, stereo layout,
// fisheye FOV, flip, depth, zoom, pitch, spatial audio). Takes priority over PlaybackConfig.detect
enum FormatStore {
    private static let key = "fileFormats"
    private static let lock = NSLock()

    private static var cache: [String: [String: Double]] =
        (UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Double]]) ?? [:]

    static var allFormats: [String: [String: Double]] {
        lock.lock()
        defer { lock.unlock() }
        return cache
    }

    static func config(for url: URL) -> PlaybackConfig? {
        guard url.isFileURL else { return nil }
        lock.lock()
        let entry = lookupWithLegacyFallback(cache, url: url)
        lock.unlock()
        guard let e = entry,
              let projRaw = e["projection"], projRaw.isFinite,
              let stereoRaw = e["stereo"], stereoRaw.isFinite,
              let projection = Projection(rawValue: Int32(projRaw)),
              let stereo = StereoLayout(rawValue: Int32(stereoRaw)) else { return nil }
        var cfg = PlaybackConfig()
        cfg.projection = projection
        cfg.stereo = stereo
        if let fov = e["fov"], fov.isFinite { cfg.fisheyeFovDeg = Float(fov) }
        cfg.flipV = (e["flip"] ?? 1) < 0 ? -1 : 1
        if let depth = e["depth"], depth.isFinite { cfg.depth = Float(depth) }
        if let zoom = e["zoom"], zoom.isFinite { cfg.zoom = Float(zoom) }
        if let pitch = e["pitch_deg"], pitch.isFinite { cfg.pitchDeg = Float(pitch) }
        cfg.spatialAudio = (e["spatial_audio"] ?? 0.0) > 0.5
        if let bl = e["black_level"], bl.isFinite { cfg.blackLevel = Float(bl) }
        if let gm = e["gamma"], gm.isFinite { cfg.gamma = Float(gm) }
        if let sat = e["saturation"], sat.isFinite { cfg.saturation = Float(sat) }
        return cfg
    }

    // nil — forget the entry (the format is back to what detection gives)
    static func set(_ cfg: PlaybackConfig?, for url: URL) {
        guard url.isFileURL else { return }
        lock.lock()
        let k = storeFileKey(for: url)
        if let cfg {
            let entry: [String: Double] = [
                "projection": Double(cfg.projection.rawValue),
                "stereo": Double(cfg.stereo.rawValue),
                "fov": Double(cfg.fisheyeFovDeg),
                "flip": Double(cfg.flipV),
                "depth": Double(cfg.depth),
                "zoom": Double(cfg.zoom),
                "pitch_deg": Double(cfg.pitchDeg),
                "spatial_audio": cfg.spatialAudio ? 1.0 : 0.0,
                "black_level": Double(cfg.blackLevel),
                "gamma": Double(cfg.gamma),
                "saturation": Double(cfg.saturation),
            ]
            cache[k] = entry
        } else {
            cache[k] = nil
        }
        if url.path != k { cache.removeValue(forKey: url.path) }
        let snapshot = cache
        lock.unlock()
        UserDefaults.standard.set(snapshot, forKey: key)
        PlayerBridgeSync.syncState()
    }
}

// MARK: - Chapters, bookmarks, ratings & playlist types

struct ChapterMarker: Equatable {
    var time: Double
    var label: String
    var isBookmark: Bool = false
}

struct PlaylistEntry {
    var url: URL
    var title: String
    var projection: Projection?
    var stereo: StereoLayout?
    var fisheyeFovDeg: Float?
    var flipV: Float?
    var depth: Float?
    var zoom: Float?
    var pitchDeg: Float?
    var spatialAudio: Bool?
    var chapters: [ChapterMarker] = []
    var bookmarks: [ChapterMarker] = []
    var favorite: Bool = false
    var rating: Int = 0
    var tags: [String] = []
    var startPaused: Bool?
}

// MARK: - In-headset favorites, ratings, tags & bookmarks memory

enum LibraryFeedbackStore {
    private static let favKey = "libraryFavorites"
    private static let ratingKey = "libraryRatings"
    private static let bookmarksKey = "libraryBookmarks"
    private static let tagsKey = "libraryTags"
    private static let catalogTagsKey = "libraryCatalogTags"
    private static let updatedKey = "libraryFeedbackUpdatedAt"
    private static let lock = NSLock()

    private static var favCache: [String: Bool] =
        (UserDefaults.standard.dictionary(forKey: favKey) as? [String: Bool]) ?? [:]
    private static var ratingCache: [String: Int] =
        (UserDefaults.standard.dictionary(forKey: ratingKey) as? [String: Int]) ?? [:]
    private static var bookmarkCache: [String: [[String: Any]]] =
        (UserDefaults.standard.dictionary(forKey: bookmarksKey) as? [String: [[String: Any]]]) ?? [:]
    private static var tagsCache: [String: [String]] =
        (UserDefaults.standard.dictionary(forKey: tagsKey) as? [String: [String]]) ?? [:]
    private static var catalogTagsCache: [String] =
        UserDefaults.standard.stringArray(forKey: catalogTagsKey) ?? []
    private static var updatedCache: [String: Double] =
        (UserDefaults.standard.dictionary(forKey: updatedKey) as? [String: Double]) ?? [:]
    private static var sessionEditedKeys = Set<String>()

    static var allFavorites: [String: Bool] {
        lock.lock(); defer { lock.unlock() }; return favCache
    }
    static var allRatings: [String: Int] {
        lock.lock(); defer { lock.unlock() }; return ratingCache
    }
    static var allBookmarks: [String: [[String: Any]]] {
        lock.lock(); defer { lock.unlock() }; return bookmarkCache
    }
    static var allTags: [String: [String]] {
        lock.lock(); defer { lock.unlock() }; return tagsCache
    }
    static var catalogTags: [String] {
        lock.lock(); defer { lock.unlock() }; return catalogTagsCache
    }
    static var allUpdatedAt: [String: Double] {
        lock.lock(); defer { lock.unlock() }; return updatedCache
    }

    static func normalizeTags(_ raw: [String]) -> [String] {
        var result: [String] = []
        for item in raw {
            let trimmed = String(item.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
            guard !trimmed.isEmpty else { continue }
            if !result.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                result.append(trimmed)
            }
        }
        return result
    }

    static func setCatalogTags(_ raw: [String]) {
        let normalized = normalizeTags(raw)
        lock.lock()
        guard catalogTagsCache != normalized else {
            lock.unlock()
            return
        }
        catalogTagsCache = normalized
        lock.unlock()
        UserDefaults.standard.set(normalized, forKey: catalogTagsKey)
    }

    static func tags(for url: URL) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lookupWithLegacyFallback(tagsCache, url: url) ?? []
    }

    static func hasTag(_ tag: String, for url: URL) -> Bool {
        let clean = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        return tags(for: url).contains { $0.caseInsensitiveCompare(clean) == .orderedSame }
    }

    static func setTags(_ raw: [String], for url: URL, fromHeadset: Bool = true) {
        let k = storeFileKey(for: url)
        let normalized = normalizeTags(raw)
        lock.lock()
        // Keep empty array [] under key k so state.json explicitly conveys tag clearing to the catalog DB
        tagsCache[k] = normalized
        removeLegacyKeys(from: &tagsCache, url: url, canonicalKey: k)
        let tagsSnap = tagsCache
        var updSnap: [String: Double]?
        if fromHeadset {
            sessionEditedKeys.insert(k)
            updatedCache[k] = Date().timeIntervalSince1970
            removeLegacyKeys(from: &updatedCache, url: url, canonicalKey: k)
            updSnap = updatedCache
        }
        lock.unlock()
        UserDefaults.standard.set(tagsSnap, forKey: tagsKey)
        if let updSnap {
            UserDefaults.standard.set(updSnap, forKey: updatedKey)
            PlayerBridgeSync.syncState()
        }
    }

    @discardableResult
    static func toggleTag(_ tag: String, for url: URL) -> (selected: Bool, tags: [String]) {
        let clean = String(tag.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        guard !clean.isEmpty else { return (false, tags(for: url)) }
        var current = tags(for: url)
        let selected: Bool
        if let idx = current.firstIndex(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) {
            current.remove(at: idx)
            selected = false
        } else {
            current.append(clean)
            selected = true
        }
        setTags(current, for: url, fromHeadset: true)
        return (selected, tags(for: url))
    }

    // Ordered tag candidates for the side columns: catalog's most-frequent tags first
    // (or frequency-derived fallback from playlist/local history), followed by any extra
    // tags already assigned to the active video so they remain visible and deselectable.
    static func availableCatalogTags(for url: URL?, playlist: [PlaylistEntry] = []) -> [String] {
        var ordered = catalogTags
        if ordered.isEmpty {
            var counts: [String: (canonical: String, count: Int)] = [:]
            for entry in playlist {
                for t in entry.tags {
                    let clean = String(t.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
                    guard !clean.isEmpty else { continue }
                    let lower = clean.lowercased()
                    if let cur = counts[lower] {
                        counts[lower] = (cur.canonical, cur.count + 1)
                    } else {
                        counts[lower] = (clean, 1)
                    }
                }
            }
            for (_, list) in allTags {
                for t in list {
                    let clean = String(t.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
                    guard !clean.isEmpty else { continue }
                    let lower = clean.lowercased()
                    if let cur = counts[lower] {
                        counts[lower] = (cur.canonical, cur.count + 1)
                    } else {
                        counts[lower] = (clean, 1)
                    }
                }
            }
            ordered = counts.values
                .sorted {
                    if $0.count != $1.count { return $0.count > $1.count }
                    return $0.canonical.localizedCaseInsensitiveCompare($1.canonical) == .orderedAscending
                }
                .map(\.canonical)
        }
        if let url {
            for active in tags(for: url) {
                if !ordered.contains(where: { $0.caseInsensitiveCompare(active) == .orderedSame }) {
                    ordered.append(active)
                }
            }
        }
        return ordered
    }

    private static func serializeBookmarks(_ list: [ChapterMarker]) -> [[String: Any]] {
        list.filter { $0.time.isFinite && $0.time >= 0 }
            .sorted { $0.time < $1.time }
            .map { ["time": ($0.time * 100).rounded() / 100, "label": $0.label] }
    }

    private static func removeLegacyKeys<T>(from dict: inout [String: T], url: URL, canonicalKey k: String) {
        guard url.isFileURL else { return }
        let std = url.standardizedFileURL.path
        if std != k { dict.removeValue(forKey: std) }
        if url.path != k { dict.removeValue(forKey: url.path) }
    }

    static func isFavorite(for url: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return lookupWithLegacyFallback(favCache, url: url) == true
    }

    static func setFavorite(_ fav: Bool, for url: URL, fromHeadset: Bool = true) {
        let k = storeFileKey(for: url)
        lock.lock()
        favCache[k] = fav
        removeLegacyKeys(from: &favCache, url: url, canonicalKey: k)
        let favSnap = favCache
        var updSnap: [String: Double]?
        if fromHeadset {
            sessionEditedKeys.insert(k)
            updatedCache[k] = Date().timeIntervalSince1970
            removeLegacyKeys(from: &updatedCache, url: url, canonicalKey: k)
            updSnap = updatedCache
        }
        lock.unlock()
        UserDefaults.standard.set(favSnap, forKey: favKey)
        if let updSnap {
            UserDefaults.standard.set(updSnap, forKey: updatedKey)
            PlayerBridgeSync.syncState()
        }
    }

    static func rating(for url: URL) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return lookupWithLegacyFallback(ratingCache, url: url) ?? 0
    }

    static func setRating(_ rating: Int, for url: URL, fromHeadset: Bool = true) {
        let k = storeFileKey(for: url)
        lock.lock()
        ratingCache[k] = max(0, min(5, rating))
        removeLegacyKeys(from: &ratingCache, url: url, canonicalKey: k)
        let ratingSnap = ratingCache
        var updSnap: [String: Double]?
        if fromHeadset {
            sessionEditedKeys.insert(k)
            updatedCache[k] = Date().timeIntervalSince1970
            removeLegacyKeys(from: &updatedCache, url: url, canonicalKey: k)
            updSnap = updatedCache
        }
        lock.unlock()
        UserDefaults.standard.set(ratingSnap, forKey: ratingKey)
        if let updSnap {
            UserDefaults.standard.set(updSnap, forKey: updatedKey)
            PlayerBridgeSync.syncState()
        }
    }

    static func bookmarks(for url: URL) -> [ChapterMarker] {
        lock.lock()
        let rawList = lookupWithLegacyFallback(bookmarkCache, url: url)
        lock.unlock()
        guard let rawList else { return [] }
        return rawList.compactMap { item in
            guard let t = item["time"] as? Double, t.isFinite, t >= 0 else { return nil }
            let lbl = (item["label"] as? String) ?? "Bookmark"
            return ChapterMarker(time: t, label: lbl, isBookmark: true)
        }.sorted { $0.time < $1.time }
    }

    static func setBookmarks(_ list: [ChapterMarker], for url: URL, fromHeadset: Bool = true) {
        let k = storeFileKey(for: url)
        let raw = serializeBookmarks(list)
        lock.lock()
        bookmarkCache[k] = raw
        removeLegacyKeys(from: &bookmarkCache, url: url, canonicalKey: k)
        let bmSnap = bookmarkCache
        var updSnap: [String: Double]?
        if fromHeadset {
            sessionEditedKeys.insert(k)
            updatedCache[k] = Date().timeIntervalSince1970
            removeLegacyKeys(from: &updatedCache, url: url, canonicalKey: k)
            updSnap = updatedCache
        }
        lock.unlock()
        UserDefaults.standard.set(bmSnap, forKey: bookmarksKey)
        if let updSnap {
            UserDefaults.standard.set(updSnap, forKey: updatedKey)
            PlayerBridgeSync.syncState()
        }
    }

    static func addBookmark(at time: Double, label: String, for url: URL) -> [ChapterMarker] {
        guard time.isFinite else { return bookmarks(for: url) }
        var current = bookmarks(for: url)
        current.append(ChapterMarker(time: max(0, time), label: label, isBookmark: true))
        setBookmarks(current, for: url, fromHeadset: true)
        return bookmarks(for: url)
    }

    static func removeBookmark(at time: Double, label: String, for url: URL) -> [ChapterMarker] {
        var current = bookmarks(for: url)
        if let idx = current.firstIndex(where: { abs($0.time - time) < 0.05 && $0.label == label }) {
            current.remove(at: idx)
            setBookmarks(current, for: url, fromHeadset: true)
        }
        return bookmarks(for: url)
    }

    // Seed from VM launch payload only if the headset does not have newer unsynced edits
    static func seedFromLaunch(url: URL,
                               favorite: Bool?,
                               rating: Int?,
                               bookmarks: [ChapterMarker],
                               tags: [String]? = nil,
                               isExternalLaunch: Bool = true) {
        let k = storeFileKey(for: url)
        lock.lock()
        let hasHeadsetEdit = sessionEditedKeys.contains(k) || lookupWithLegacyFallback(updatedCache, url: url) != nil
        if hasHeadsetEdit {
            // Never clobber an in-headset edit during internal playlist navigation or with an unrated default (0/false).
            if !isExternalLaunch || sessionEditedKeys.contains(k) {
                lock.unlock()
                return
            }
        }
        var favSnap: [String: Bool]?
        var ratingSnap: [String: Int]?
        var bmSnap: [String: [[String: Any]]]?
        var tagsSnap: [String: [String]]?
        if let favorite {
            let existingFav = lookupWithLegacyFallback(favCache, url: url)
            if !hasHeadsetEdit || favorite || existingFav == nil {
                favCache[k] = favorite
                removeLegacyKeys(from: &favCache, url: url, canonicalKey: k)
                favSnap = favCache
            }
        }
        if let rating {
            let clamped = max(0, min(5, rating))
            let existingRating = lookupWithLegacyFallback(ratingCache, url: url) ?? 0
            if !hasHeadsetEdit || clamped > 0 || existingRating == 0 {
                ratingCache[k] = clamped
                removeLegacyKeys(from: &ratingCache, url: url, canonicalKey: k)
                ratingSnap = ratingCache
            }
        }
        if !bookmarks.isEmpty || (!hasHeadsetEdit && lookupWithLegacyFallback(bookmarkCache, url: url) == nil) {
            bookmarkCache[k] = serializeBookmarks(bookmarks)
            removeLegacyKeys(from: &bookmarkCache, url: url, canonicalKey: k)
            bmSnap = bookmarkCache
        }
        if let tags {
            let normalized = normalizeTags(tags)
            let existingTags = lookupWithLegacyFallback(tagsCache, url: url)
            if !hasHeadsetEdit || !normalized.isEmpty || existingTags == nil {
                tagsCache[k] = normalized
                removeLegacyKeys(from: &tagsCache, url: url, canonicalKey: k)
                tagsSnap = tagsCache
            }
        }
        lock.unlock()
        if let favSnap { UserDefaults.standard.set(favSnap, forKey: favKey) }
        if let ratingSnap { UserDefaults.standard.set(ratingSnap, forKey: ratingKey) }
        if let bmSnap { UserDefaults.standard.set(bmSnap, forKey: bookmarksKey) }
        if let tagsSnap { UserDefaults.standard.set(tagsSnap, forKey: tagsKey) }
    }
}

// MARK: - VM / CLI JSON Bridge Sync

enum PlayerBridgeSync {
    struct LaunchOverride {
        var launchID: String?
        var targetURL: URL?
        var streamURL: URL?
        var targetFileURL: URL?
        var rawFileURL: URL?
        var title: String?
        var audioTarget: AudioTarget?
        var peekOpacity: Float?
        var projection: Projection?
        var stereo: StereoLayout?
        var fisheyeFovDeg: Float?
        var flipV: Float?
        var depth: Float?
        var zoom: Float?
        var pitchDeg: Float?
        var spatialAudio: Bool?
        var resumeSeconds: Double?
        var resetResume: Bool = false
        var chapters: [ChapterMarker] = []
        var bookmarks: [ChapterMarker] = []
        var favorite: Bool?
        var rating: Int?
        var tags: [String]?
        var catalogTags: [String]?
        var playlist: [PlaylistEntry] = []
        var autoNext: Bool = false
        var startPaused: Bool?

        var candidateKeys: Set<String> {
            var keys = Set<String>()
            for u in [targetURL, streamURL, targetFileURL, rawFileURL].compactMap({ $0 }) {
                keys.insert(PlayerBridgeSync.canonicalKey(for: u))
            }
            return keys
        }

        func matches(_ url: URL) -> Bool {
            candidateKeys.contains(PlayerBridgeSync.canonicalKey(for: url))
        }
    }

    static func canonicalKey(for url: URL) -> String {
        url.isFileURL ? url.resolvingSymlinksInPath().standardizedFileURL.path : url.absoluteString
    }

    struct RemoteCommand {
        var cmdID: String?
        var action: String
        var value: Any?
    }

    private static let syncQueue = DispatchQueue(label: "local.psvr2player.bridge", qos: .utility)
    private static let nowPlayingLock = NSLock()
    private static var lastNowPlaying: [String: Any] = [:]
    private static var pendingSyncWork: DispatchWorkItem?

    static var bridgeDirectory: URL {
        if let envDir = ProcessInfo.processInfo.environment["PSVR2_BRIDGE_DIR"], !envDir.isEmpty {
            return URL(fileURLWithPath: envDir, isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("PSVR2Player", isDirectory: true)
    }

    static func syncState(nowPlaying: [String: Any]? = nil) {
        nowPlayingLock.lock()
        if let nowPlaying {
            lastNowPlaying = nowPlaying
        }
        let npSnapshot = lastNowPlaying
        nowPlayingLock.unlock()

        var snapshot: [String: Any] = [
            "audio_target": AudioTargetStore.current.rawValue,
            "fn_mode": FnButtonModeStore.current.rawValue,
            "peek_opacity": Double(PeekOpacityStore.current),
            "resume_positions": ResumeStore.allPositions,
            "watched": WatchedStore.allWatched,
            "durations": WatchedStore.allDurations,
            "formats": FormatStore.allFormats,
            "favorites": LibraryFeedbackStore.allFavorites,
            "ratings": LibraryFeedbackStore.allRatings,
            "bookmarks": LibraryFeedbackStore.allBookmarks,
            "tags": LibraryFeedbackStore.allTags,
            "feedback_updated_at": LibraryFeedbackStore.allUpdatedAt,
            "updated_at": Date().timeIntervalSince1970,
        ]
        if !npSnapshot.isEmpty {
            snapshot["now_playing"] = npSnapshot
        }

        // Coalesce bursty back-to-back store updates (e.g. duration + resume on the same tick).
        let delay: DispatchTimeInterval = (nowPlaying != nil) ? .milliseconds(0) : .milliseconds(50)
        syncQueue.async {
            pendingSyncWork?.cancel()
            let work = DispatchWorkItem {
                writeStateSnapshot(snapshot)
            }
            pendingSyncWork = work
            if nowPlaying != nil {
                work.perform()
            } else {
                syncQueue.asyncAfter(deadline: .now() + delay, execute: work)
            }
        }
    }

    private static func writeStateSnapshot(_ snapshot: [String: Any]) {
        let dir = bridgeDirectory
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            print("[bridge] cannot create state directory: \(error.localizedDescription)")
            return
        }
        let stateURL = dir.appendingPathComponent("state.json")
        let tmpURL = dir.appendingPathComponent("state.tmp")
        do {
            let data = try JSONSerialization.data(withJSONObject: snapshot, options: [.prettyPrinted])
            try data.write(to: tmpURL, options: .atomic)
            if FileManager.default.fileExists(atPath: stateURL.path) {
                _ = try FileManager.default.replaceItemAt(stateURL, withItemAt: tmpURL)
            } else {
                try FileManager.default.moveItem(at: tmpURL, to: stateURL)
            }
        } catch {
            print("[bridge] state write failed: \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: tmpURL)
        }
    }

    private static func validStreamURL(_ str: String) -> URL? {
        guard !str.isEmpty,
              let url = URL(string: str),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    private static func parseMarkers(_ rawList: Any?, isBookmark: Bool) -> [ChapterMarker] {
        guard let arr = rawList as? [[String: Any]] else { return [] }
        return arr.compactMap { item in
            guard let t = (item["time"] as? NSNumber)?.doubleValue,
                  t.isFinite, t >= 0, t <= 86400 * 7 else { return nil }
            let lbl = (item["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return ChapterMarker(time: t, label: lbl.isEmpty ? "Marker" : lbl, isBookmark: isBookmark)
        }.sorted { $0.time < $1.time }
    }

    private static func finiteDouble(_ raw: Any?) -> Double? {
        guard let d = (raw as? NSNumber)?.doubleValue, d.isFinite else { return nil }
        return d
    }

    private static func parseFormatDict(_ fmt: [String: Any]) -> (
        projection: Projection?,
        stereo: StereoLayout?,
        fov: Float?,
        flip: Float?,
        depth: Float?,
        zoom: Float?,
        pitchDeg: Float?,
        spatialAudio: Bool?
    ) {
        let proj = (fmt["projection"] as? Int).flatMap { Projection(rawValue: Int32($0)) }
        let stereo = (fmt["stereo"] as? Int).flatMap { StereoLayout(rawValue: Int32($0)) }
        let fov = finiteDouble(fmt["fov"]).map { Float(max(80.0, min(280.0, $0))) }
        let flip: Float? = finiteDouble(fmt["flip"]).map { $0 < 0 ? -1 : 1 }
        let depth = finiteDouble(fmt["depth"]).map { Float(max(-0.1, min(0.1, $0))) }
        let zoom = finiteDouble(fmt["zoom"]).map { Float(max(1.0, min(2.0, $0))) }
        let pitchDeg = finiteDouble(fmt["pitch_deg"]).map { Float(max(-60.0, min(60.0, $0))) }
        let spatial = fmt["spatial_audio"] as? Bool
        return (proj, stereo, fov, flip, depth, zoom, pitchDeg, spatial)
    }

    static func parseTagArray(_ raw: Any?) -> [String]? {
        guard let arr = raw as? [Any] else { return nil }
        var extracted: [String] = []
        for item in arr {
            if let s = item as? String {
                extracted.append(s)
            } else if let dict = item as? [String: Any],
                      let s = (dict["name"] as? String) ?? (dict["tag"] as? String) {
                extracted.append(s)
            }
        }
        return LibraryFeedbackStore.normalizeTags(extracted)
    }

    private static func parseOverride(from raw: [String: Any]) -> LaunchOverride {
        var ov = LaunchOverride()
        ov.launchID = raw["launch_id"] as? String
        ov.title = raw["title"] as? String
        if let audioStr = raw["audio_target"] as? String, let target = AudioTarget(rawValue: audioStr) {
            ov.audioTarget = target
        }
        if let peekRaw = (raw["peek_opacity"] as? NSNumber)?.floatValue, peekRaw.isFinite {
            ov.peekOpacity = PeekOpacityStore.clamp(peekRaw)
        }
        if let targetPath = raw["target_file"] as? String, !targetPath.isEmpty {
            ov.targetFileURL = URL(fileURLWithPath: targetPath)
        }
        if let rawPath = raw["raw_file"] as? String, !rawPath.isEmpty {
            ov.rawFileURL = URL(fileURLWithPath: rawPath)
        }
        if let sUrlStr = raw["stream_url"] as? String, let sUrl = validStreamURL(sUrlStr) {
            ov.streamURL = sUrl
            ov.targetURL = sUrl
        } else if let targetFile = ov.targetFileURL {
            ov.targetURL = targetFile
        } else if let rawFile = ov.rawFileURL {
            ov.targetURL = rawFile
        }

        if let fmt = raw["vr_format"] as? [String: Any] {
            let parsed = parseFormatDict(fmt)
            ov.projection = parsed.projection
            ov.stereo = parsed.stereo
            ov.fisheyeFovDeg = parsed.fov
            ov.flipV = parsed.flip
            ov.depth = parsed.depth
            ov.zoom = parsed.zoom
            ov.pitchDeg = parsed.pitchDeg
            ov.spatialAudio = parsed.spatialAudio
        }
        if let reset = raw["reset_resume"] as? Bool, reset {
            ov.resetResume = true
        } else if let resSec = (raw["resume_seconds"] as? NSNumber)?.doubleValue,
                  resSec.isFinite, resSec >= 0, resSec <= 86400 * 7 {
            ov.resumeSeconds = resSec
        }
        ov.chapters = parseMarkers(raw["chapters"], isBookmark: false)
        ov.bookmarks = parseMarkers(raw["bookmarks"], isBookmark: true)
        ov.favorite = raw["favorite"] as? Bool
        if let rating = raw["rating"] as? Int {
            ov.rating = max(0, min(5, rating))
        }
        ov.tags = parseTagArray(raw["tags"])
        ov.catalogTags = parseTagArray(raw["catalog_tags"])
        ov.autoNext = (raw["auto_next"] as? Bool) ?? false
        ov.startPaused = raw["start_paused"] as? Bool

        if let pl = raw["playlist"] as? [[String: Any]] {
            ov.playlist = pl.compactMap { entry in
                let entryURL: URL?
                if let sUrl = entry["stream_url"] as? String, let u = validStreamURL(sUrl) {
                    entryURL = u
                } else if let p = entry["path"] as? String, !p.isEmpty {
                    entryURL = URL(fileURLWithPath: p)
                } else {
                    entryURL = nil
                }
                guard let u = entryURL else { return nil }
                let title = (entry["title"] as? String) ?? u.lastPathComponent
                var pe = PlaylistEntry(url: u, title: title)
                if let fmt = entry["vr_format"] as? [String: Any] {
                    let parsed = parseFormatDict(fmt)
                    pe.projection = parsed.projection
                    pe.stereo = parsed.stereo
                    pe.fisheyeFovDeg = parsed.fov
                    pe.flipV = parsed.flip
                    pe.depth = parsed.depth
                    pe.zoom = parsed.zoom
                    pe.pitchDeg = parsed.pitchDeg
                    pe.spatialAudio = parsed.spatialAudio
                }
                pe.chapters = parseMarkers(entry["chapters"], isBookmark: false)
                pe.bookmarks = parseMarkers(entry["bookmarks"], isBookmark: true)
                pe.favorite = (entry["favorite"] as? Bool) ?? false
                pe.rating = max(0, min(5, (entry["rating"] as? Int) ?? 0))
                pe.tags = parseTagArray(entry["tags"]) ?? []
                pe.startPaused = entry["start_paused"] as? Bool
                return pe
            }
        }
        return ov
    }

    // Atomically claims a bridge JSON file by moving it before reading so writers cannot race deletion.
    private static func claimAndReadJSON(named filename: String) -> [String: Any]? {
        let srcURL = bridgeDirectory.appendingPathComponent(filename)
        let claimedURL = bridgeDirectory.appendingPathComponent("\(filename).\(UUID().uuidString).claimed")
        do {
            try FileManager.default.moveItem(at: srcURL, to: claimedURL)
        } catch let err as NSError where err.domain == NSCocoaErrorDomain && err.code == NSFileNoSuchFileError {
            return nil
        } catch {
            print("[bridge] failed to claim \(filename): \(error.localizedDescription)")
            return nil
        }
        defer { try? FileManager.default.removeItem(at: claimedURL) }

        // Retry once after a short delay in case a non-atomic writer has not finished flushing.
        for attempt in 0..<2 {
            do {
                let data = try Data(contentsOf: claimedURL)
                if data.isEmpty && attempt == 0 {
                    Thread.sleep(forTimeInterval: 0.01)
                    continue
                }
                guard let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    print("[bridge] \(filename) is not a JSON object")
                    return nil
                }
                return raw
            } catch {
                if attempt == 0 {
                    Thread.sleep(forTimeInterval: 0.01)
                    continue
                }
                print("[bridge] failed to parse \(filename): \(error.localizedDescription)")
                return nil
            }
        }
        return nil
    }

    static func consumeLaunchOverride(for url: URL) -> LaunchOverride? {
        guard let raw = claimAndReadJSON(named: "vm_launch.json") else { return nil }
        let ov = parseOverride(from: raw)
        if ov.matches(url) {
            return ov
        }

        // Non-matching stale launch file: already claimed/removed so live polling won't hijack CLI/Finder open,
        // while still honoring audio_target preference if present.
        var audioOnly = LaunchOverride()
        audioOnly.audioTarget = ov.audioTarget
        return audioOnly
    }

    // Consumes any pending launch request (including stream URLs or remote open while running)
    static func pollPendingLaunch() -> LaunchOverride? {
        guard let raw = claimAndReadJSON(named: "vm_launch.json") else { return nil }
        let ov = parseOverride(from: raw)
        guard ov.targetURL != nil else {
            print("[bridge] ignoring vm_launch.json without valid target/stream URL")
            return nil
        }
        return ov
    }

    // Consumes any pending live remote command sent by VM or CLI (`vm_command.json`)
    static func pollPendingCommand() -> RemoteCommand? {
        guard let raw = claimAndReadJSON(named: "vm_command.json") else { return nil }
        guard let action = raw["action"] as? String, !action.isEmpty else {
            print("[bridge] ignoring vm_command.json without action")
            return nil
        }
        return RemoteCommand(
            cmdID: raw["cmd_id"] as? String,
            action: action,
            value: raw["value"]
        )
    }

    // Consumes an optional standalone catalog_tags.json update dropped into the bridge directory
    static func pollPendingCatalogTags() -> [String]? {
        let srcURL = bridgeDirectory.appendingPathComponent("catalog_tags.json")
        let claimedURL = bridgeDirectory.appendingPathComponent("catalog_tags.json.\(UUID().uuidString).claimed")
        do {
            try FileManager.default.moveItem(at: srcURL, to: claimedURL)
        } catch {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: claimedURL) }
        guard let data = try? Data(contentsOf: claimedURL),
              let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        if let dict = json as? [String: Any] {
            return parseTagArray(dict["catalog_tags"] ?? dict["tags"])
        }
        return parseTagArray(json)
    }
}

// MARK: - Sidecar Subtitles (.srt / .vtt)

struct SubtitleCue: Equatable {
    let start: Double
    let end: Double
    let text: String
}

enum SubtitleTrack {
    static func loadSidecar(for videoURL: URL) -> [SubtitleCue] {
        guard videoURL.isFileURL else { return [] }
        let dir = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent
        let candidates = [
            dir.appendingPathComponent("\(stem).srt"),
            dir.appendingPathComponent("\(stem).vtt"),
            dir.appendingPathComponent("\(stem).it.srt"),
            dir.appendingPathComponent("\(stem).en.srt"),
            dir.appendingPathComponent("\(stem).it.vtt"),
            dir.appendingPathComponent("\(stem).en.vtt"),
        ]
        for subURL in candidates where FileManager.default.fileExists(atPath: subURL.path) {
            if let raw = try? String(contentsOf: subURL, encoding: .utf8) {
                let cues = parse(raw)
                if !cues.isEmpty {
                    print("[sub] loaded \(cues.count) cues from \(subURL.lastPathComponent)")
                    return cues
                }
            }
        }
        return []
    }

    static func activeCue(in cues: [SubtitleCue], at time: Double) -> String? {
        guard !cues.isEmpty, time.isFinite else { return nil }
        var lo = 0
        var hi = cues.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let c = cues[mid]
            if time < c.start {
                hi = mid - 1
            } else if time > c.end {
                lo = mid + 1
            } else {
                return c.text
            }
        }
        return nil
    }

    static func parse(_ raw: String) -> [SubtitleCue] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []
        for block in blocks {
            let lines = block
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !lines.isEmpty else { continue }
            if lines[0].uppercased().hasPrefix("WEBVTT") || lines[0].uppercased().hasPrefix("NOTE") {
                continue
            }
            // Find the timestamp line ("HH:MM:SS,mmm --> HH:MM:SS,mmm" or "MM:SS.mmm --> ...")
            guard let arrowIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timeParts = lines[arrowIdx].components(separatedBy: "-->")
            guard timeParts.count >= 2,
                  let start = parseTimestamp(timeParts[0]),
                  let end = parseTimestamp(timeParts[1].components(separatedBy: .whitespaces).first { !$0.isEmpty } ?? ""),
                  end > start else { continue }
            let bodyLines = lines[(arrowIdx + 1)...]
                .joined(separator: "\n")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bodyLines.isEmpty else { continue }
            cues.append(SubtitleCue(start: start, end: end, text: bodyLines))
        }
        return cues.sorted { $0.start < $1.start }
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        let parts = clean.components(separatedBy: ":")
        if parts.count == 3,
           let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) {
            return h * 3600 + m * 60 + s
        }
        if parts.count == 2,
           let m = Double(parts[0]), let s = Double(parts[1]) {
            return m * 60 + s
        }
        return nil
    }
}
