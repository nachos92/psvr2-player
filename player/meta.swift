// Video file metadata for the picker list: thumbnail, duration, resolution.
// Loaded in the background one file at a time (an 8K HEVC frame takes a
// noticeable time to decode); results are cached for the session.
//
// ResumeStore — per-file playback position memory (UserDefaults).
// FormatStore — per-file memory of a manually chosen format.

import AVFoundation

final class VideoMetaCache {
    struct Meta {
        var thumb: CGImage?
        var durationS: Double?
        var dims: CGSize?
    }

    private var cache: [String: Meta] = [:]
    private var queued = Set<String>()
    private var queue: [URL] = []
    private var busy = false
    var onUpdate: (() -> Void)?

    func meta(for url: URL) -> Meta? { cache[url.path] }

    // Queue a file for loading (repeated calls are ignored)
    func request(_ url: URL) {
        guard url.isFileURL else { return }
        let key = url.path
        guard cache[key] == nil, !queued.contains(key) else { return }
        queued.insert(key)
        queue.append(url)
        pump()
    }

    // Drop the queue (list closed / folder changed): thumbnail decoding must
    // not compete with playback. Visible rows will be queued again on the
    // next redraw
    func cancelPending() {
        for url in queue {
            queued.remove(url.path)
        }
        queue.removeAll()
    }

    private func pump() {
        guard !busy, !queue.isEmpty else { return }
        let url = queue.removeFirst()
        busy = true

        Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: url)
            let duration = (try? await asset.load(.duration))?.seconds
            var dims: CGSize?
            if let track = try? await asset.loadTracks(withMediaType: .video).first {
                dims = try? await track.load(.naturalSize)
            }

            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 256, height: 256)
            gen.requestedTimeToleranceBefore = .positiveInfinity
            gen.requestedTimeToleranceAfter = .positiveInfinity
            let t = CMTime(seconds: min(20, (duration ?? 20) * 0.15), preferredTimescale: 600)
            var thumb = try? await gen.image(at: t).image

            // For SBS video (aspect ≥ 1.9) take only the left eye
            if let th = thumb, let d = dims, d.height > 0, d.width / d.height > 1.9 {
                thumb = th.cropping(
                    to: CGRect(x: 0, y: 0, width: th.width / 2, height: th.height)) ?? th
            }

            let meta = Meta(thumb: thumb, durationS: duration, dims: dims)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.cache[url.path] = meta
                self.busy = false
                self.onUpdate?()
                self.pump()
            }
        }
    }
}

// MARK: - Playback position memory

enum ResumeStore {
    private static let key = "resumePositions"

    // In-memory cache: position() is called from list drawing every frame,
    // and reading the plist from UserDefaults each time is costly
    private static var cache: [String: Double] =
        (UserDefaults.standard.dictionary(forKey: key) as? [String: Double]) ?? [:]

    static var allPositions: [String: Double] { cache }

    static func position(for url: URL) -> Double? {
        guard url.isFileURL else { return nil }
        return cache[url.path]
    }

    // nil — remove the entry (file watched to the end)
    static func set(_ pos: Double?, for url: URL) {
        guard url.isFileURL else { return }
        cache[url.path] = pos
        UserDefaults.standard.set(cache, forKey: key)
        PlayerBridgeSync.syncState()
    }
}

// MARK: - Watched & duration memory

enum WatchedStore {
    private static let watchedKey = "watchedFiles"
    private static let durationKey = "fileDurations"

    private static var watchedCache: [String: Bool] =
        (UserDefaults.standard.dictionary(forKey: watchedKey) as? [String: Bool]) ?? [:]
    private static var durationCache: [String: Double] =
        (UserDefaults.standard.dictionary(forKey: durationKey) as? [String: Double]) ?? [:]

    static var allWatched: [String: Bool] { watchedCache }
    static var allDurations: [String: Double] { durationCache }

    static func isWatched(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        return watchedCache[url.path] == true
    }

    static func setWatched(_ watched: Bool, for url: URL) {
        guard url.isFileURL else { return }
        if watched {
            watchedCache[url.path] = true
        } else {
            watchedCache[url.path] = nil
        }
        UserDefaults.standard.set(watchedCache, forKey: watchedKey)
        PlayerBridgeSync.syncState()
    }

    static func setDuration(_ duration: Double, for url: URL) {
        guard url.isFileURL, duration.isFinite, duration > 0 else { return }
        if let existing = durationCache[url.path], abs(existing - duration) < 1.0 { return }
        durationCache[url.path] = duration
        UserDefaults.standard.set(durationCache, forKey: durationKey)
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
        let norm = value > 1.0 ? value / 100.0 : value
        return max(0.20, min(1.0, (norm * 100).rounded() / 100))
    }

    static var current: Float {
        get {
            guard let raw = UserDefaults.standard.object(forKey: key) as? Float else {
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

// MARK: - Manual format memory

// The format the user picked by hand for a file (projection, stereo layout,
// fisheye FOV, flip, depth, zoom, pitch, spatial audio). Takes priority over PlaybackConfig.detect
enum FormatStore {
    private static let key = "fileFormats"

    private static var cache: [String: [String: Double]] =
        (UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Double]]) ?? [:]

    static var allFormats: [String: [String: Double]] { cache }

    static func config(for url: URL) -> PlaybackConfig? {
        guard url.isFileURL,
              let e = cache[url.path],
              let projection = e["projection"].flatMap({ Projection(rawValue: Int32($0)) }),
              let stereo = e["stereo"].flatMap({ StereoLayout(rawValue: Int32($0)) }) else { return nil }
        var cfg = PlaybackConfig()
        cfg.projection = projection
        cfg.stereo = stereo
        cfg.fisheyeFovDeg = Float(e["fov"] ?? 190)
        cfg.flipV = (e["flip"] ?? 1) < 0 ? -1 : 1
        cfg.depth = Float(max(-0.1, min(0.1, e["depth"] ?? 0)))
        cfg.zoom = Float(max(1.0, min(2.0, e["zoom"] ?? 1.0)))
        cfg.pitchDeg = Float(max(-60.0, min(60.0, e["pitch_deg"] ?? 0.0)))
        cfg.spatialAudio = (e["spatial_audio"] ?? 0.0) > 0.5
        return cfg
    }

    // nil — forget the entry (the format is back to what detection gives)
    static func set(_ cfg: PlaybackConfig?, for url: URL) {
        guard url.isFileURL else { return }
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
            ]
            cache[url.path] = entry
        } else {
            cache[url.path] = nil
        }
        UserDefaults.standard.set(cache, forKey: key)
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
}

// MARK: - In-headset favorites, ratings & bookmarks memory

enum LibraryFeedbackStore {
    private static let favKey = "libraryFavorites"
    private static let ratingKey = "libraryRatings"
    private static let bookmarksKey = "libraryBookmarks"
    private static let updatedKey = "libraryFeedbackUpdatedAt"

    private static var favCache: [String: Bool] =
        (UserDefaults.standard.dictionary(forKey: favKey) as? [String: Bool]) ?? [:]
    private static var ratingCache: [String: Int] =
        (UserDefaults.standard.dictionary(forKey: ratingKey) as? [String: Int]) ?? [:]
    private static var bookmarkCache: [String: [[String: Any]]] =
        (UserDefaults.standard.dictionary(forKey: bookmarksKey) as? [String: [[String: Any]]]) ?? [:]
    private static var updatedCache: [String: Double] =
        (UserDefaults.standard.dictionary(forKey: updatedKey) as? [String: Double]) ?? [:]

    static var allFavorites: [String: Bool] { favCache }
    static var allRatings: [String: Int] { ratingCache }
    static var allBookmarks: [String: [[String: Any]]] { bookmarkCache }
    static var allUpdatedAt: [String: Double] { updatedCache }

    private static func key(for url: URL) -> String {
        url.isFileURL ? url.path : url.absoluteString
    }

    static func isFavorite(for url: URL) -> Bool {
        favCache[key(for: url)] == true
    }

    static func setFavorite(_ fav: Bool, for url: URL, fromHeadset: Bool = true) {
        let k = key(for: url)
        favCache[k] = fav
        UserDefaults.standard.set(favCache, forKey: favKey)
        if fromHeadset {
            updatedCache[k] = Date().timeIntervalSince1970
            UserDefaults.standard.set(updatedCache, forKey: updatedKey)
            PlayerBridgeSync.syncState()
        }
    }

    static func rating(for url: URL) -> Int {
        ratingCache[key(for: url)] ?? 0
    }

    static func setRating(_ rating: Int, for url: URL, fromHeadset: Bool = true) {
        let k = key(for: url)
        ratingCache[k] = max(0, min(5, rating))
        UserDefaults.standard.set(ratingCache, forKey: ratingKey)
        if fromHeadset {
            updatedCache[k] = Date().timeIntervalSince1970
            UserDefaults.standard.set(updatedCache, forKey: updatedKey)
            PlayerBridgeSync.syncState()
        }
    }

    static func bookmarks(for url: URL) -> [ChapterMarker] {
        let k = key(for: url)
        guard let rawList = bookmarkCache[k] else { return [] }
        return rawList.compactMap { item in
            guard let t = item["time"] as? Double, t >= 0 else { return nil }
            let lbl = (item["label"] as? String) ?? "Bookmark"
            return ChapterMarker(time: t, label: lbl, isBookmark: true)
        }.sorted { $0.time < $1.time }
    }

    static func setBookmarks(_ list: [ChapterMarker], for url: URL, fromHeadset: Bool = true) {
        let k = key(for: url)
        let raw: [[String: Any]] = list.sorted { $0.time < $1.time }.map {
            ["time": ($0.time * 100).rounded() / 100, "label": $0.label]
        }
        bookmarkCache[k] = raw
        UserDefaults.standard.set(bookmarkCache, forKey: bookmarksKey)
        if fromHeadset {
            updatedCache[k] = Date().timeIntervalSince1970
            UserDefaults.standard.set(updatedCache, forKey: updatedKey)
            PlayerBridgeSync.syncState()
        }
    }

    static func addBookmark(at time: Double, label: String, for url: URL) -> [ChapterMarker] {
        var current = bookmarks(for: url)
        current.append(ChapterMarker(time: max(0, time), label: label, isBookmark: true))
        setBookmarks(current, for: url, fromHeadset: true)
        return bookmarks(for: url)
    }

    // Seed from VM launch payload only if the headset does not have newer unsynced edits
    static func seedFromLaunch(url: URL, favorite: Bool?, rating: Int?, bookmarks: [ChapterMarker]) {
        let k = key(for: url)
        if let favorite {
            favCache[k] = favorite
            UserDefaults.standard.set(favCache, forKey: favKey)
        }
        if let rating {
            ratingCache[k] = max(0, min(5, rating))
            UserDefaults.standard.set(ratingCache, forKey: ratingKey)
        }
        if !bookmarks.isEmpty || bookmarkCache[k] == nil {
            let raw: [[String: Any]] = bookmarks.sorted { $0.time < $1.time }.map {
                ["time": ($0.time * 100).rounded() / 100, "label": $0.label]
            }
            bookmarkCache[k] = raw
            UserDefaults.standard.set(bookmarkCache, forKey: bookmarksKey)
        }
    }
}

// MARK: - VM / CLI JSON Bridge Sync

enum PlayerBridgeSync {
    struct LaunchOverride {
        var launchID: String?
        var targetURL: URL?
        var streamURL: URL?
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
        var playlist: [PlaylistEntry] = []
        var autoNext: Bool = false
    }

    struct RemoteCommand {
        var cmdID: String?
        var action: String
        var value: Any?
    }

    private static let syncQueue = DispatchQueue(label: "local.psvr2player.bridge", qos: .utility)
    private static let nowPlayingLock = NSLock()
    private static var lastNowPlaying: [String: Any] = [:]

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
            "feedback_updated_at": LibraryFeedbackStore.allUpdatedAt,
            "updated_at": Date().timeIntervalSince1970,
        ]
        if !npSnapshot.isEmpty {
            snapshot["now_playing"] = npSnapshot
        }
        syncQueue.async {
            let dir = bridgeDirectory
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let stateURL = dir.appendingPathComponent("state.json")
            let tmpURL = dir.appendingPathComponent("state.tmp")
            guard let data = try? JSONSerialization.data(withJSONObject: snapshot, options: [.prettyPrinted]) else { return }
            do {
                try data.write(to: tmpURL, options: .atomic)
                if FileManager.default.fileExists(atPath: stateURL.path) {
                    _ = try? FileManager.default.replaceItemAt(stateURL, withItemAt: tmpURL)
                } else {
                    try FileManager.default.moveItem(at: tmpURL, to: stateURL)
                }
            } catch {
                try? FileManager.default.removeItem(at: tmpURL)
            }
        }
    }

    private static func parseMarkers(_ rawList: Any?, isBookmark: Bool) -> [ChapterMarker] {
        guard let arr = rawList as? [[String: Any]] else { return [] }
        return arr.compactMap { item in
            guard let t = item["time"] as? Double, t >= 0 else { return nil }
            let lbl = (item["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return ChapterMarker(time: t, label: lbl.isEmpty ? "Marker" : lbl, isBookmark: isBookmark)
        }.sorted { $0.time < $1.time }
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
        let fov = (fmt["fov"] as? Double).map { Float($0) }
        let flip: Float? = (fmt["flip"] as? Double).map { $0 < 0 ? -1 : 1 }
        let depth = (fmt["depth"] as? Double).map { Float(max(-0.1, min(0.1, $0))) }
        let zoom = (fmt["zoom"] as? Double).map { Float(max(1.0, min(2.0, $0))) }
        let pitchDeg = (fmt["pitch_deg"] as? Double).map { Float(max(-60.0, min(60.0, $0))) }
        let spatial = fmt["spatial_audio"] as? Bool
        return (proj, stereo, fov, flip, depth, zoom, pitchDeg, spatial)
    }

    private static func parseOverride(from raw: [String: Any]) -> LaunchOverride {
        var ov = LaunchOverride()
        ov.launchID = raw["launch_id"] as? String
        ov.title = raw["title"] as? String
        if let audioStr = raw["audio_target"] as? String, let target = AudioTarget(rawValue: audioStr) {
            ov.audioTarget = target
        }
        if let peekRaw = raw["peek_opacity"] as? Double {
            ov.peekOpacity = PeekOpacityStore.clamp(Float(peekRaw))
        } else if let peekRawInt = raw["peek_opacity"] as? Int {
            ov.peekOpacity = PeekOpacityStore.clamp(Float(peekRawInt))
        }
        if let sUrlStr = raw["stream_url"] as? String, let sUrl = URL(string: sUrlStr) {
            ov.streamURL = sUrl
            ov.targetURL = sUrl
        } else if let targetPath = raw["target_file"] as? String, !targetPath.isEmpty {
            ov.targetURL = URL(fileURLWithPath: targetPath)
        } else if let rawPath = raw["raw_file"] as? String, !rawPath.isEmpty {
            ov.targetURL = URL(fileURLWithPath: rawPath)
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
        } else if let resSec = raw["resume_seconds"] as? Double {
            ov.resumeSeconds = resSec
        }
        ov.chapters = parseMarkers(raw["chapters"], isBookmark: false)
        ov.bookmarks = parseMarkers(raw["bookmarks"], isBookmark: true)
        ov.favorite = raw["favorite"] as? Bool
        ov.rating = raw["rating"] as? Int
        ov.autoNext = (raw["auto_next"] as? Bool) ?? false

        if let pl = raw["playlist"] as? [[String: Any]] {
            ov.playlist = pl.compactMap { entry in
                let entryURL: URL?
                if let sUrl = entry["stream_url"] as? String, !sUrl.isEmpty, let u = URL(string: sUrl) {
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
                pe.rating = (entry["rating"] as? Int) ?? 0
                return pe
            }
        }
        return ov
    }

    static func consumeLaunchOverride(for url: URL) -> LaunchOverride? {
        let launchURL = bridgeDirectory.appendingPathComponent("vm_launch.json")
        guard let data = try? Data(contentsOf: launchURL),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let ov = parseOverride(from: raw)
        let targetStd = (raw["target_file"] as? String).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0).standardizedFileURL.path }
        let rawStd = (raw["raw_file"] as? String).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0).standardizedFileURL.path }
        let streamStr = raw["stream_url"] as? String
        let matchesFile = url.isFileURL && (url.standardizedFileURL.path == targetStd || url.standardizedFileURL.path == rawStd)
        let matchesStream = !url.isFileURL && url.absoluteString == streamStr

        if matchesFile || matchesStream {
            try? FileManager.default.removeItem(at: launchURL)
            return ov
        }

        // Non-matching stale launch file: remove it so live timer polling does not hijack CLI/Finder open,
        // while still honoring audio_target preference if present.
        try? FileManager.default.removeItem(at: launchURL)
        var audioOnly = LaunchOverride()
        audioOnly.audioTarget = ov.audioTarget
        return audioOnly
    }

    // Consumes any pending launch request (including stream URLs or remote open while running)
    static func pollPendingLaunch() -> LaunchOverride? {
        let launchURL = bridgeDirectory.appendingPathComponent("vm_launch.json")
        guard FileManager.default.fileExists(atPath: launchURL.path),
              let data = try? Data(contentsOf: launchURL),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let ov = parseOverride(from: raw)
        guard ov.targetURL != nil else { return nil }
        try? FileManager.default.removeItem(at: launchURL)
        return ov
    }

    // Consumes any pending live remote command sent by VM or CLI (`vm_command.json`)
    static func pollPendingCommand() -> RemoteCommand? {
        let cmdURL = bridgeDirectory.appendingPathComponent("vm_command.json")
        guard FileManager.default.fileExists(atPath: cmdURL.path),
              let data = try? Data(contentsOf: cmdURL),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let action = raw["action"] as? String, !action.isEmpty else {
            return nil
        }
        try? FileManager.default.removeItem(at: cmdURL)
        return RemoteCommand(
            cmdID: raw["cmd_id"] as? String,
            action: action,
            value: raw["value"]
        )
    }
}
