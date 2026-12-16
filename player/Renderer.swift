// Metal rendering pipeline, frame pacing, and per-frame headset state machines.

import AppKit
import AVFoundation
import Metal
import MetalKit
import simd

// Shared between the CVDisplayLink thread and the main thread
final class FramePacer {
    private let lock = NSLock()
    private var pending = false
    private var outputHostTime: UInt64 = 0
    private static let timebase: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) * 1e-9
    }()

    // Display link thread. true — no draw is queued yet, queue one
    func vsync(outputHostTime: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        self.outputHostTime = outputHostTime
        if pending { return false }
        pending = true
        return true
    }

    // Main thread, right before drawing: the time (CACurrentMediaTime scale)
    // at which the display link expects the frame on screen
    func takeOutputTime() -> Double {
        lock.lock()
        defer { lock.unlock() }
        pending = false
        return Double(outputHostTime) * Self.timebase
    }
}

enum RendererError: LocalizedError {
    case commandQueueUnavailable
    case shaderResourceMissing(String)
    case bufferAllocationFailed(String)

    var errorDescription: String? {
        switch self {
        case .commandQueueUnavailable:
            return "Unable to create Metal command queue."
        case .shaderResourceMissing(let name):
            return "Required shader resource '\(name)' could not be loaded."
        case .bufferAllocationFailed(let name):
            return "Unable to allocate Metal resource '\(name)'."
        }
    }
}

final class Renderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let lutBuffer: MTLBuffer
    let placeholderY: MTLTexture
    let placeholderCbCr: MTLTexture
    private var envTexture: MTLTexture?
    let tracker = HeadTracker()
    var video: VideoSource?
    var wallLeftVideo: VideoSource?
    var wallRightVideo: VideoSource?
    var wallLeftStereo: StereoLayout = .sbs
    var wallRightStereo: StereoLayout = .sbs
    private var wallSyncGen: UInt64 = 0

    // Cached master volume (avoids reading UserDefaults at 120 Hz in Multi-Wall mode)
    var masterVolume: Float = {
        let saved = (UserDefaults.standard.object(forKey: "volume") as? NSNumber)?.floatValue ?? 1.0
        return saved.isFinite ? max(0, min(1, saved)) : 1.0
    }()

    // Every change made while a file is open (keys, Format menu) is a manual
    // choice: remembered per file unless it matches the automatic guess
    var config: PlaybackConfig {
        didSet {
            if config.pitchDeg != oldValue.pitchDeg {
                tracker.basePitchDeg = config.pitchDeg
            }
            if config.projection != oldValue.projection {
                syncWallVideos()
            }
            guard config != oldValue, let url = video?.url else { return }
            FormatStore.set(config == detection.config ? nil : config, for: url)
        }
    }
    // What the file name and container metadata suggest for the open file
    var detection = PlaybackConfig.Detection()
    var hasManualFormatOverride = false
    var calibration: [Float]
    var hasHardwareCalibration = false
    private var calibrationRefreshInFlight = false
    private var calibrationRefreshQueued = false
    var chromaticEnabled = true
    var scanlineEnabled = true
    var sharpnessMode: SharpnessMode = SharpnessStore.current
    var overlay: UIOverlay?
    var playbackRate: Float = 1.0

    // A-B Loop state (single in-flight seek guard prevents 120 Hz seek storms)
    var loopA: Double?
    var loopB: Double?
    private var isSeekingLoop = false

    // Chapters (from VM), user Bookmarks (bidirectional) & Sidecar Subtitles
    var chapters: [ChapterMarker] = []
    var bookmarks: [ChapterMarker] = []
    var subtitles: [SubtitleCue] = []
    var subtitlesEnabled: Bool = true
    var allMarkers: [ChapterMarker] {
        (chapters + bookmarks).sorted { $0.time < $1.time }
    }

    // Playlist / Queue state
    var playlist: [PlaylistEntry] = []
    var playlistIndex: Int = -1
    var autoNext: Bool = false
    var currentTitle: String?
    var onOpenPlaylistEntry: ((Int) -> Void)?
    var onPlayNext: ((Bool) -> Void)?
    var onPlayPrev: (() -> Void)?
    var onPassthroughChanged: ((Bool) -> Void)?
    var onToggleAudioTarget: (() -> Void)?
    var onStateSyncNeeded: (() -> Void)?

    // View from the headset cameras
    var passthrough: PassthroughSource?
    private(set) var fullPassthroughActive = false
    private(set) var ctrlPeekActive = false
    var pausedByPassthrough = false
    private var smoothedPassthroughOpacity: Float = 0.0
    private var smoothedPanelAlpha: Float = 0.0
    private var lastAlphaTickTime = CACurrentMediaTime()

    var targetPassthroughOpacity: Float {
        if fullPassthroughActive { return 1.0 }
        if ctrlPeekActive { return PeekOpacityStore.current }
        return 0.0
    }

    var passthroughOpacity: Float {
        smoothedPassthroughOpacity
    }

    // UI panel in tan space: center and half-sizes (3:1 aspect matching 1536x512 texture;
    // central 1024x512 panel keeps exact ±0.50 x ±0.25 size, flanked by two 256-pt tag columns)
    let panelCenter = SIMD2<Float>(0, -0.05)
    let panelHalf = SIMD2<Float>(0.75, 0.25)
    private var panelAnchor = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)

    // Panel scanout: 2040/2200 of the frame's rows per refresh period (from Monado).
    private(set) var panelHz: Float = 120
    private(set) var scanoutDuration: Float = (1.0 / 120.0) * (2040.0 / 2200.0)

    func setPanelRate(hz: Double) {
        guard hz > 30, abs(Float(hz) - panelHz) > 0.5 else { return }
        panelHz = Float(hz)
        scanoutDuration = (1.0 / panelHz) * (2040.0 / 2200.0)
        // Default lookahead ≈ 1.2 frames: 10 ms at 120 Hz, 13.3 ms at 90 Hz
        tracker.extraLookaheadS = 1.2 / panelHz
        print(String(format: "[display] panel mode %.0f Hz: scanout %.1f ms, lookahead %.1f ms",
            hz, scanoutDuration * 1000, tracker.extraLookaheadS * 1000))
    }

    // Diagnostics
    private var statFrames = 0
    private var statGpuTime = 0.0
    private var statLastReport = CACurrentMediaTime()
    private var statCpuTime = 0.0
    private var statCpuMax = 0.0
    private var statGapMax = 0.0
    private var statLastDraw = 0.0
    private var statLatSum = 0.0
    private var statLatMin = 1e9
    private var statLatMax = 0.0
    private var statLatCount = 0
    private var statOutErrSum = 0.0
    private var statLookaheadSum = 0.0
    private var statMissed = 0
    var displayOutputTime = 0.0

    private var presentDelayHistory: [Int] = []
    private(set) var presentDelayPeriods = 1
    private var deepQueueFrames = 0
    private var lastQueueDrain = 0.0
    private var lastPoseTime = 0.0
    private var lastPresentedTime = 0.0

    private func notePresentDelay(_ seconds: Double) {
        let periods = max(0, min(4, Int((seconds * Double(panelHz)).rounded())))
        presentDelayHistory.append(periods)
        if presentDelayHistory.count > 15 {
            presentDelayHistory.removeFirst()
        }
        presentDelayPeriods = presentDelayHistory.sorted()[presentDelayHistory.count / 2]
        deepQueueFrames = periods >= 2 ? deepQueueFrames + 1 : 0
    }

    var lookaheadDescription: String {
        if tracker.displayTimedLookahead {
            return String(format: "measured %.1f ms (bias %+.0f ms)",
                          poseLookahead(now: lastPoseTime) * 1000, tracker.lookaheadBiasS * 1000)
        }
        return String(format: "fixed %.0f ms", tracker.extraLookaheadS * 1000)
    }

    private func poseLookahead(now: Double) -> Float {
        guard tracker.displayTimedLookahead, displayOutputTime > 0 else {
            return tracker.extraLookaheadS
        }
        let period = 1.0 / Double(panelHz)
        var present = displayOutputTime + Double(presentDelayPeriods) * period
        while present - now < 0.003 {
            present += period
        }
        let lookahead = present - now + Double(scanoutDuration) / 2 + Double(tracker.lookaheadBiasS)
        return Float(max(0, min(0.08, lookahead)))
    }

    private static func loadShaderSource() throws -> String {
        func findResource(_ name: String, ext: String) -> URL? {
            if let bundled = Bundle.main.url(forResource: name, withExtension: ext) {
                return bundled
            }
            if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
                let beside = execDir.appendingPathComponent("\(name).\(ext)")
                if FileManager.default.fileExists(atPath: beside.path) { return beside }
            }
            let cwdURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("\(name).\(ext)")
            return FileManager.default.fileExists(atPath: cwdURL.path) ? cwdURL : nil
        }

        guard let typesURL = findResource("ShaderTypes", ext: "h") else {
            throw RendererError.shaderResourceMissing("ShaderTypes.h")
        }
        guard let metalURL = findResource("Shader", ext: "metal") else {
            throw RendererError.shaderResourceMissing("Shader.metal")
        }
        let typesSrc = try String(contentsOf: typesURL, encoding: .utf8)
        let metalSrc = try String(contentsOf: metalURL, encoding: .utf8)
        return metalSrc.replacingOccurrences(of: "#include \"ShaderTypes.h\"", with: typesSrc)
    }

    init(device: MTLDevice, config: PlaybackConfig, calibration: [Float]) throws {
        self.device = device
        self.config = config
        self.calibration = calibration
        guard let q = device.makeCommandQueue() else {
            throw RendererError.commandQueueUnavailable
        }
        queue = q

        let source = try Self.loadShaderSource()
        let lib = try device.makeLibrary(source: source, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "vs_main")
        desc.fragmentFunction = lib.makeFunction(name: "fs_main")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: desc)

        let lutBytes = Int(PSVR2_DISTORTION_LUT_LEN) * 3 * MemoryLayout<Float>.size
        guard let lutPtr = psvr2_distortion_lut(),
              let lutBuf = device.makeBuffer(bytes: lutPtr, length: lutBytes, options: .storageModeShared) else {
            throw RendererError.bufferAllocationFailed("lutBuffer")
        }
        lutBuffer = lutBuf

        let yDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm, width: 2, height: 2, mipmapped: false)
        yDesc.usage = [.shaderRead]
        guard let pY = device.makeTexture(descriptor: yDesc) else {
            throw RendererError.bufferAllocationFailed("placeholderY")
        }
        placeholderY = pY
        var luma = [UInt8](repeating: 40, count: 4)
        placeholderY.replace(
            region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: &luma, bytesPerRow: 2)

        let cDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rg8Unorm, width: 2, height: 2, mipmapped: false)
        cDesc.usage = [.shaderRead]
        guard let pC = device.makeTexture(descriptor: cDesc) else {
            throw RendererError.bufferAllocationFailed("placeholderCbCr")
        }
        placeholderCbCr = pC
        var chroma = [UInt8](repeating: 128, count: 8)
        placeholderCbCr.replace(
            region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: &chroma, bytesPerRow: 4)

        super.init()

        // Decoding the 8K panorama takes a while — don't delay startup.
        // SRGB=false: the shader works in gamma space, same as with video
        if let url = Bundle.main.url(forResource: "environment", withExtension: "jpg") {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let loader = MTKTextureLoader(device: device)
                do {
                    let tex = try loader.newTexture(URL: url, options: [.SRGB: false])
                    DispatchQueue.main.async { self?.envTexture = tex }
                } catch {
                    print("[display] failed to load environment texture: \(error.localizedDescription)")
                }
            }
        }
    }

    private var lastButton = false
    private var buttonDownTime = 0.0
    private var buttonLongFired = false
    private var pendingSingleClick = false
    private var lastClickTime = 0.0
    private(set) var wornState = true
    private var lastProxRaw = true
    private var proxRawSince = CACurrentMediaTime()
    var autoPaused = false
    private var wornRecenterArmed = false
    private var didWornRecenter = false
    private var reanchorPanel = false
    var proximityEnabled = true {
        didSet {
            if proximityEnabled {
                wornState = false
                lastProxRaw = false
                proxRawSince = CACurrentMediaTime()
                overlay?.setWorn(false)
            }
        }
    }
    private var trackingWasOK = false
    private var lastTrackingMode: Int32 = 0
    private var trackingLostShown = false
    private(set) var currentIPDMm: Int32 = 63
    private var lastReportedIPD: Int32 = 0
    private var pendingIPD: Int32 = 0
    private var pendingIPDSince = 0.0

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func setPlaybackRate(_ v: Float) {
        playbackRate = v
        if let p = video?.player, p.rate != 0 {
            p.rate = v
            wallLeftVideo?.player.rate = v
            wallRightVideo?.player.rate = v
        }
        overlay?.showOSD(String(format: "Speed %g×", v))
        print(String(format: "[player] speed: %g×", v))
    }

    // Camera view: pause the video so nothing is missed and free the Mac cursor
    func togglePassthrough() {
        guard let pt = passthrough, pt.available else {
            overlay?.showOSD("Cameras unavailable")
            return
        }
        if fullPassthroughActive {
            exitPassthrough(resumeIfPaused: true)
            return
        }
        ctrlPeekActive = false
        if !pt.active {
            pt.startAsync { [weak self] in
                guard let self else { return }
                self.overlay?.showOSD("Cameras failed to start (see log)")
                self.exitPassthrough(resumeIfPaused: true)
            }
        }
        if fullPassthroughActive {
            fullPassthroughActive = false
            pausedByPassthrough = false
            wallLeftVideo?.player.pause()
            wallRightVideo?.player.pause()
        }
        if let p = video?.player, p.rate != 0 {
            p.pause()
            wallLeftVideo?.player.pause()
            wallRightVideo?.player.pause()
            pausedByPassthrough = true
        }
        fullPassthroughActive = true
        overlay?.hide()
        overlay?.clearOSD()
        overlay?.releaseMouseToDesktop()
        onPassthroughChanged?(true)
        onStateSyncNeeded?()
    }

    func exitPassthrough(resumeIfPaused: Bool) {
        guard fullPassthroughActive || (passthrough?.active == true && !ctrlPeekActive) else {
            pausedByPassthrough = false
            return
        }
        fullPassthroughActive = false
        if !ctrlPeekActive {
            passthrough?.stop()
        }
        if resumeIfPaused && pausedByPassthrough {
            pausedByPassthrough = false
            video?.player.rate = playbackRate
            wallLeftVideo?.player.rate = playbackRate
            wallRightVideo?.player.rate = playbackRate
        } else {
            pausedByPassthrough = false
        }
        onPassthroughChanged?(false)
        onStateSyncNeeded?()
    }

    // Momentary passthrough peek while holding Control on the Mac keyboard
    private func updateCtrlPeek() {
        guard let pt = passthrough, pt.available else { return }
        let ctrlDown = CGEventSource.flagsState(.combinedSessionState).contains(.maskControl)
        let canPeek = ctrlDown && !fullPassthroughActive && (!proximityEnabled || wornState)
        if canPeek && !ctrlPeekActive {
            ctrlPeekActive = true
            if !pt.active {
                pt.startAsync { [weak self] in
                    self?.ctrlPeekActive = false
                }
            }
            print("[passthrough] Ctrl peek ON")
        } else if !canPeek && ctrlPeekActive {
            ctrlPeekActive = false
            if !fullPassthroughActive {
                pt.stop()
            }
            print("[passthrough] Ctrl peek OFF")
        }
    }

    func stopVideo() {
        stopWallVideos()
        guard let v = video else { return }
        v.savePosition()
        v.stop()
        video = nil
        loopA = nil
        loopB = nil
        isSeekingLoop = false
        chapters = []
        bookmarks = []
        subtitles = []
        autoPaused = false
        pausedByPassthrough = false
        print("[player] stop — file closed")
        overlay?.openPicker()
        onStateSyncNeeded?()
    }

    func stopWallVideos() {
        wallSyncGen &+= 1
        wallLeftVideo?.stop()
        wallLeftVideo = nil
        wallRightVideo?.stop()
        wallRightVideo = nil
        // Restore main player volume after leaving Multi-Wall gaze attenuation
        if let mainV = video, mainV.deviceVolume() == nil {
            mainV.player.volume = masterVolume
        }
    }

    func syncWallVideos() {
        guard config.projection == .wall, let mainV = video else {
            stopWallVideos()
            return
        }
        guard wallLeftVideo == nil && wallRightVideo == nil else { return }

        wallSyncGen &+= 1
        let gen = wallSyncGen

        if playlist.count >= 2 {
            let cur = max(0, playlistIndex)
            let leftURL = playlist[(cur - 1 + playlist.count) % playlist.count].url
            let rightURL = playlist[(cur + 1) % playlist.count].url
            attachWallCompanions(mainV: mainV, leftURL: leftURL, rightURL: rightURL)
            return
        }

        guard mainV.url.isFileURL else {
            attachWallCompanions(mainV: mainV, leftURL: mainV.url, rightURL: mainV.url)
            return
        }

        let mainURL = mainV.url
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let siblings = (try? VideoFileFilter.siblingVideos(around: mainURL)) ?? []
            var leftURL = mainURL
            var rightURL = mainURL
            if let idx = siblings.firstIndex(where: { $0.standardizedFileURL == mainURL.standardizedFileURL }),
               siblings.count > 1 {
                leftURL = siblings[(idx - 1 + siblings.count) % siblings.count]
                rightURL = siblings[(idx + 1) % siblings.count]
            }
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.wallSyncGen == gen,
                      self.config.projection == .wall,
                      self.video === mainV else { return }
                self.attachWallCompanions(mainV: mainV, leftURL: leftURL, rightURL: rightURL)
            }
        }
    }

    private func attachWallCompanions(mainV: VideoSource, leftURL: URL, rightURL: URL) {
        let safeLeft = (UnplayableStore.reasonIfMarkedUnplayable(for: leftURL) == nil
            && HevcTagFixer.quickInspectUnplayable(url: leftURL) == nil) ? leftURL : mainV.url
        let safeRight = (UnplayableStore.reasonIfMarkedUnplayable(for: rightURL) == nil
            && HevcTagFixer.quickInspectUnplayable(url: rightURL) == nil) ? rightURL : mainV.url

        let leftCfg = FormatStore.config(for: safeLeft) ?? PlaybackConfig.detect(from: safeLeft.lastPathComponent).config
        let rightCfg = FormatStore.config(for: safeRight) ?? PlaybackConfig.detect(from: safeRight.lastPathComponent).config
        wallLeftStereo = (safeLeft == mainV.url) ? config.stereo : leftCfg.stereo
        wallRightStereo = (safeRight == mainV.url) ? config.stereo : rightCfg.stereo
        let targetRate = (mainV.player.rate == 0) ? 0.0 : playbackRate

        let vl = VideoSource(url: safeLeft, device: device, isWallCompanion: true)
        vl.applyAudioRouting()
        vl.player.volume = 0.0
        if safeLeft == mainV.url {
            vl.player.seek(to: CMTime(seconds: 60, preferredTimescale: 600))
        }
        vl.player.rate = targetRate
        wallLeftVideo = vl

        let vr = VideoSource(url: safeRight, device: device, isWallCompanion: true)
        vr.applyAudioRouting()
        vr.player.volume = 0.0
        if safeRight == mainV.url {
            vr.player.seek(to: CMTime(seconds: 180, preferredTimescale: 600))
        }
        vr.player.rate = targetRate
        wallRightVideo = vr
    }

    func toggleLoopPoint() {
        guard let p = video?.player else { return }
        let now = p.currentTime().seconds
        guard now.isFinite else { return }
        if loopA == nil {
            loopA = now
            loopB = nil
            isSeekingLoop = false
            overlay?.showOSD("Loop A: \(FormatHelpers.formatDuration(now))")
        } else if loopB == nil {
            if let a = loopA, now > a + 0.5 {
                loopB = now
                isSeekingLoop = false
                overlay?.showOSD("Loop A-B: \(FormatHelpers.formatDuration(a)) → \(FormatHelpers.formatDuration(now))")
            } else {
                loopA = now
                overlay?.showOSD("Loop A: \(FormatHelpers.formatDuration(now))")
            }
        } else {
            loopA = nil
            loopB = nil
            isSeekingLoop = false
            overlay?.showOSD("Loop A-B cleared")
        }
        overlay?.redrawSoon()
    }

    func addBookmarkAtCurrentTime() {
        guard let v = video else { return }
        let t = v.player.currentTime().seconds
        guard t.isFinite else { return }
        let lbl = "Bookmark \(FormatHelpers.formatDuration(t))"
        bookmarks = LibraryFeedbackStore.addBookmark(at: t, label: lbl, for: v.url)
        let key = PlayerBridgeSync.canonicalKey(for: v.url)
        for i in playlist.indices where PlayerBridgeSync.canonicalKey(for: playlist[i].url) == key {
            playlist[i].bookmarks = bookmarks
        }
        overlay?.showOSD("🔖 \(lbl)")
        overlay?.redrawSoon()
        onStateSyncNeeded?()
    }

    func removeBookmark(at time: Double, label: String) {
        guard let v = video else { return }
        bookmarks = LibraryFeedbackStore.removeBookmark(at: time, label: label, for: v.url)
        let key = PlayerBridgeSync.canonicalKey(for: v.url)
        for i in playlist.indices where PlayerBridgeSync.canonicalKey(for: playlist[i].url) == key {
            playlist[i].bookmarks = bookmarks
        }
        overlay?.showOSD("Removed bookmark")
        overlay?.refreshControls()
        onStateSyncNeeded?()
    }

    func jumpToMarker(forward: Bool) {
        guard let p = video?.player else { return }
        let markers = allMarkers
        guard !markers.isEmpty else {
            overlay?.showOSD("No chapters or bookmarks")
            return
        }
        let now = p.currentTime().seconds
        let target: ChapterMarker?
        if forward {
            target = markers.first { $0.time > now + 1.5 } ?? markers.first
        } else {
            target = markers.last { $0.time < now - 2.5 } ?? markers.last
        }
        guard let m = target else { return }
        p.seek(to: CMTime(seconds: m.time, preferredTimescale: 600),
               toleranceBefore: .zero, toleranceAfter: .zero)
        let prefix = m.isBookmark ? "🔖" : "▶"
        overlay?.showOSD("\(prefix) \(m.label) (\(FormatHelpers.formatDuration(m.time)))")
        overlay?.redrawSoon()
    }

    func showVideoInfoBanner(isPaused: Bool, subtitle: String? = nil, holdDuration: Double = 3.0) {
        guard let v = video else { return }
        let pos = v.player.currentTime().seconds
        let itemDur = v.player.currentItem?.duration
        let dur: Double? = (itemDur?.isNumeric == true ? itemDur?.seconds : nil) ?? v.durationSeconds
        let info = UIOverlay.VideoBannerInfo(
            title: currentTitle ?? v.url.lastPathComponent,
            position: pos.isFinite ? pos : nil,
            duration: dur,
            rating: LibraryFeedbackStore.rating(for: v.url),
            favorite: LibraryFeedbackStore.isFavorite(for: v.url),
            isPaused: isPaused,
            subtitle: subtitle
        )
        overlay?.showVideoBanner(info, holdDuration: holdDuration, fadeDuration: 0.7)
    }

    func toggleFavorite() {
        guard let url = video?.url else { return }
        let next = !LibraryFeedbackStore.isFavorite(for: url)
        LibraryFeedbackStore.setFavorite(next, for: url, fromHeadset: true)
        let key = PlayerBridgeSync.canonicalKey(for: url)
        for i in playlist.indices where PlayerBridgeSync.canonicalKey(for: playlist[i].url) == key {
            playlist[i].favorite = next
        }
        overlay?.showOSD(next ? "❤️ Added to Favorites" : "🤍 Removed from Favorites")
        overlay?.refreshControls()
        onStateSyncNeeded?()
    }

    func setRating(_ stars: Int) {
        guard let url = video?.url else { return }
        let cur = LibraryFeedbackStore.rating(for: url)
        let next = cur == stars ? 0 : max(0, min(5, stars))
        LibraryFeedbackStore.setRating(next, for: url, fromHeadset: true)
        let key = PlayerBridgeSync.canonicalKey(for: url)
        for i in playlist.indices where PlayerBridgeSync.canonicalKey(for: playlist[i].url) == key {
            playlist[i].rating = next
        }
        let starsStr = next > 0 ? String(repeating: "★", count: next) : "Cleared"
        overlay?.showOSD("Rating: \(starsStr)")
        overlay?.refreshControls()
        onStateSyncNeeded?()
    }

    func toggleTag(_ tag: String) {
        guard let url = video?.url else { return }
        let outcome = LibraryFeedbackStore.toggleTag(tag, for: url)
        let key = PlayerBridgeSync.canonicalKey(for: url)
        for i in playlist.indices where PlayerBridgeSync.canonicalKey(for: playlist[i].url) == key {
            playlist[i].tags = outcome.tags
        }
        overlay?.refreshControls()
        onStateSyncNeeded?()
    }

    func setTags(_ tags: [String], fromHeadset: Bool = true) {
        guard let url = video?.url else { return }
        LibraryFeedbackStore.setTags(tags, for: url, fromHeadset: fromHeadset)
        let updated = LibraryFeedbackStore.tags(for: url)
        let key = PlayerBridgeSync.canonicalKey(for: url)
        for i in playlist.indices where PlayerBridgeSync.canonicalKey(for: playlist[i].url) == key {
            playlist[i].tags = updated
        }
        overlay?.refreshControls()
        onStateSyncNeeded?()
    }

    func cycleZoom() {
        let steps: [Float] = [1.0, 1.25, 1.5, 1.75, 2.0]
        let idx = steps.firstIndex(where: { abs($0 - config.zoom) < 0.05 }) ?? 0
        config.zoom = steps[(idx + 1) % steps.count]
        overlay?.showOSD(String(format: "Zoom %.2g×", config.zoom))
        overlay?.redrawSoon()
    }

    func changeZoom(by delta: Float) {
        config.zoom = ((config.zoom + delta) * 10).rounded() / 10
        overlay?.showOSD(String(format: "Zoom %.2g×", config.zoom))
        overlay?.redrawSoon()
    }

    func cycleBedPitch() {
        let steps: [Float] = [0, 20, 35, 48]
        let idx = steps.firstIndex(where: { abs($0 - config.pitchDeg) < 3 }) ?? 0
        config.pitchDeg = steps[(idx + 1) % steps.count]
        overlay?.showOSD(String(format: "Bed Mode: %+.0f°", config.pitchDeg))
        overlay?.redrawSoon()
    }

    func cycleSharpness() {
        let next = SharpnessStore.cycle()
        sharpnessMode = next
        overlay?.showOSD("Focus: \(next.label)")
        overlay?.redrawSoon()
        print("[player] sweet-spot focus: \(next.label)")
    }

    var blackLevelLabel: String {
        let bl = config.blackLevel
        if bl < 0.005 { return "Off" }
        if bl < 0.018 { return "Low" }
        if bl < 0.030 { return "Med" }
        return "High"
    }

    func cycleBlackLevel() {
        let steps: [(Float, String)] = [(0.0, "Off"), (0.012, "Low"), (0.024, "Med"), (0.038, "High")]
        let idx = steps.firstIndex(where: { abs($0.0 - config.blackLevel) < 0.005 }) ?? 0
        let next = steps[(idx + 1) % steps.count]
        config.blackLevel = next.0
        overlay?.showOSD("OLED Black Guard: \(next.1)")
        overlay?.redrawSoon()
        print("[player] OLED black guard: \(next.1) (\(next.0))")
    }

    func cycleGamma() {
        let steps: [Float] = [0.85, 0.92, 1.0, 1.10, 1.22]
        let idx = steps.firstIndex(where: { abs($0 - config.gamma) < 0.03 }) ?? 2
        let next = steps[(idx + 1) % steps.count]
        config.gamma = next
        overlay?.showOSD(String(format: "Gamma %.2f", next))
        overlay?.redrawSoon()
        print(String(format: "[player] gamma: %.2f", next))
    }

    func cycleSaturation() {
        let steps: [Float] = [0.85, 1.0, 1.12, 1.25]
        let idx = steps.firstIndex(where: { abs($0 - config.saturation) < 0.04 }) ?? 1
        let next = steps[(idx + 1) % steps.count]
        config.saturation = next
        let pct = Int((next * 100).rounded())
        overlay?.showOSD("Saturation \(pct)%")
        overlay?.redrawSoon()
        print("[player] saturation: \(pct)%")
    }

    func toggleAmbilight() {
        let on = AmbilightStore.toggle()
        overlay?.showOSD("Theater Glow: \(on ? "ON" : "OFF")")
        overlay?.redrawSoon()
        print("[player] theater ambilight glow: \(on ? "on" : "off")")
    }

    func toggleBedFreeRoll() {
        tracker.freeRollInBedMode.toggle()
        overlay?.showOSD("Bed Free Roll: \(tracker.freeRollInBedMode ? "ON" : "OFF")")
        overlay?.redrawSoon()
        print("[player] bed free roll: \(tracker.freeRollInBedMode ? "on" : "off")")
    }

    func toggleSubtitles() {
        subtitlesEnabled.toggle()
        overlay?.showOSD("Subtitles: \(subtitlesEnabled ? "ON" : "OFF")")
        overlay?.redrawSoon()
    }

    func resetImageControls() {
        config.blackLevel = 0.0
        config.gamma = 1.0
        config.saturation = 1.0
        overlay?.showOSD("Color & Black Reset")
        overlay?.redrawSoon()
        print("[player] image color controls reset")
    }

    private static func packVideoFlags(_ v: VideoSource?) -> Float {
        guard let v else { return 0 }
        var bits: Int32 = 0
        if v.isBGRA { bits |= PSVR2_VIDFLAG_BGRA }
        if v.fullRange { bits |= PSVR2_VIDFLAG_FULLRANGE }
        if v.bt2020 { bits |= PSVR2_VIDFLAG_BT2020 }
        if v.transferFunction == 1 {
            bits |= PSVR2_VIDFLAG_TF_PQ
        } else if v.transferFunction == 2 {
            bits |= PSVR2_VIDFLAG_TF_HLG
        }
        return Float(bits)
    }

    private static func effectiveCinemaAspect(for v: VideoSource?, stereo: StereoLayout) -> Float {
        let raw = v?.naturalAspect ?? (16.0 / 9.0)
        let eff: Float
        switch stereo {
        case .sbs: eff = raw * 0.5
        case .tb: eff = raw * 2.0
        case .mono: eff = raw
        }
        return max(0.5, min(3.0, eff))
    }

    // Anchor the panel in front of the current gaze (keeping the horizon)
    func anchorPanel() {
        let f = tracker.viewQuat.act(SIMD3<Float>(0, 0, -1))
        let yaw = atan2(-f.x, -f.z)
        let pitch = asin(max(-1, min(1, f.y)))
        panelAnchor = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
            * simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0))
    }

    func resetIPDTracking() {
        lastReportedIPD = 0
        pendingIPD = 0
        pendingIPDSince = 0.0
    }

    // Asynchronously re-reads the headset's 8 optical distortion & lens-center parameters over USB
    // on psvr2ControlQueue so the 120 Hz render thread never blocks, coalescing rapid IPD dial turns.
    func refreshDistortionCalibration() {
        if calibrationRefreshInFlight {
            calibrationRefreshQueued = true
            return
        }
        calibrationRefreshInFlight = true
        psvr2ControlQueue.async { [weak self] in
            var fresh = [Float](repeating: 0, count: 8)
            let ok = psvr2_get_distortion_calibration(&fresh) == 0
            DispatchQueue.main.async {
                guard let self else { return }
                self.calibrationRefreshInFlight = false
                if ok {
                    self.hasHardwareCalibration = true
                    if fresh != self.calibration {
                        self.calibration = fresh
                        print("[usb] Distortion calibration refreshed: \(fresh)")
                    }
                }
                if self.calibrationRefreshQueued {
                    self.calibrationRefreshQueued = false
                    self.refreshDistortionCalibration()
                }
            }
        }
    }

    private func updateProximity() {
        var prox: Int32 = 0
        var ipd: Int32 = 0
        guard psvr2_get_status(&prox, &ipd) == 0 else { return }
        let raw = prox == 1

        let now = CACurrentMediaTime()
        if (50...78).contains(ipd) {
            if lastReportedIPD == 0 {
                lastReportedIPD = ipd
                currentIPDMm = ipd
                pendingIPD = ipd
                pendingIPDSince = now
                if !hasHardwareCalibration {
                    refreshDistortionCalibration()
                }
            } else if ipd != pendingIPD {
                pendingIPD = ipd
                pendingIPDSince = now
            } else if ipd != lastReportedIPD, now - pendingIPDSince > 0.12 {
                lastReportedIPD = ipd
                currentIPDMm = ipd
                overlay?.showOSD("↔ IPD: \(ipd) mm", duration: 1.8)
                print("[usb] IPD dial: \(ipd) mm")
                refreshDistortionCalibration()
            }
        }

        guard proximityEnabled else { return }

        if raw != lastProxRaw {
            lastProxRaw = raw
            proxRawSince = now
        }

        if !didWornRecenter {
            if !raw {
                wornRecenterArmed = true
            } else if wornRecenterArmed && now - proxRawSince > 0.4 {
                didWornRecenter = true
                tracker.requestRecenter()
                reanchorPanel = true
                print("[player] headset on — scene and panel aligned to gaze")
            }
        }

        guard raw != wornState, now - proxRawSince > 0.4 else { return }
        wornState = raw
        overlay?.setWorn(wornState)

        guard let player = video?.player else { return }
        if !wornState {
            if player.rate != 0 {
                player.pause()
                wallLeftVideo?.player.pause()
                wallRightVideo?.player.pause()
                autoPaused = true
                print("[player] headset off — pausing")
            }
        } else if autoPaused {
            player.rate = playbackRate
            wallLeftVideo?.player.rate = playbackRate
            wallRightVideo?.player.rate = playbackRate
            autoPaused = false
            print("[player] headset on — resuming")
        }
    }

    private func handleHeadsetFnButton() {
        let button = psvr2_get_button() == 1
        let nowBtn = CACurrentMediaTime()
        let doubleWindow = 0.35
        let isPS5 = FnButtonModeStore.current == .ps5
        if button && !lastButton {
            buttonDownTime = nowBtn
            buttonLongFired = false
        }
        if button && !buttonLongFired && nowBtn - buttonDownTime > 0.75 {
            buttonLongFired = true
            pendingSingleClick = false
            tracker.requestFullRecenter()
            if passthrough?.active != true {
                overlay?.showOSD("Centered on gaze direction")
            }
            print("[player] full recenter (long headset button press)")
        }
        if !button && lastButton && !buttonLongFired {
            if pendingSingleClick && nowBtn - lastClickTime < doubleWindow {
                pendingSingleClick = false
                if isPS5 {
                    tracker.requestRecenter()
                    if passthrough?.active != true {
                        overlay?.showOSD("Recentered")
                    }
                    print("[player] recenter (double headset button press)")
                } else {
                    togglePassthrough()
                    print("[player] camera view (double headset button press)")
                }
            } else {
                pendingSingleClick = true
                lastClickTime = nowBtn
            }
        }
        if pendingSingleClick && nowBtn - lastClickTime > doubleWindow {
            pendingSingleClick = false
            if isPS5 {
                togglePassthrough()
                print("[player] camera view (headset Fn button)")
            } else {
                tracker.requestRecenter()
                print("[player] recenter (headset button)")
            }
        }
        lastButton = button
    }

    func draw(in view: MTKView) {
        let drawStart = CACurrentMediaTime()
        if deepQueueFrames >= Int(panelHz), drawStart - lastQueueDrain > 10 {
            lastQueueDrain = drawStart
            deepQueueFrames = 0
            print("[display] present queue is \(presentDelayPeriods) frames deep — dropping one frame to drain it")
            return
        }
        if statLastDraw > 0 {
            statGapMax = max(statGapMax, drawStart - statLastDraw)
        }
        statLastDraw = drawStart

        handleHeadsetFnButton()
        updateProximity()
        updateCtrlPeek()

        overlay?.tick()
        video?.updateTexture()
        if config.projection == .wall {
            wallLeftVideo?.updateTexture()
            wallRightVideo?.updateTexture()
        }
        passthrough?.update()

        // A-B Loop enforcement (single in-flight seek at a time)
        if !isSeekingLoop,
           let a = loopA, let b = loopB, b > a + 0.5,
           let p = video?.player, p.rate != 0 {
            let curT = p.currentTime().seconds
            if curT.isFinite && curT >= b {
                isSeekingLoop = true
                p.seek(to: CMTime(seconds: a, preferredTimescale: 600),
                       toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    DispatchQueue.main.async {
                        self?.isSeekingLoop = false
                    }
                }
            }
        }

        // currentDrawable blocks while all drawables are in flight — sample pose only after it
        guard let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmd = queue.makeCommandBuffer() else { return }

        // Generate UI texture mipmaps only when CoreGraphics uploaded a new UI bitmap
        if let ov = overlay, ov.takeNeedsMipmapGeneration(),
           let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: ov.texture)
            blit.endEncoding()
        }

        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }

        let poseTime = CACurrentMediaTime()
        let alphaDt = Float(min(0.1, max(0.0, poseTime - lastAlphaTickTime)))
        lastAlphaTickTime = poseTime
        let alphaStep = 1.0 - expf(-alphaDt * 20.0)
        smoothedPassthroughOpacity += (targetPassthroughOpacity - smoothedPassthroughOpacity) * alphaStep
        if abs(targetPassthroughOpacity - smoothedPassthroughOpacity) < 0.004 {
            smoothedPassthroughOpacity = targetPassthroughOpacity
        }
        let panelShown = (overlay?.displayVisible ?? false) && NSEvent.pressedMouseButtons & 0x2 == 0
        if overlay?.active == true {
            let targetPanel: Float = panelShown ? 1.0 : 0.0
            smoothedPanelAlpha += (targetPanel - smoothedPanelAlpha) * alphaStep
        } else {
            // When only the OSD/banner plate is visible, it already animates its own fade alpha
            smoothedPanelAlpha = panelShown ? 1.0 : 0.0
        }

        lastPoseTime = poseTime
        tracker.frameLookaheadS = poseLookahead(now: poseTime)
        statLookaheadSum += Double(tracker.frameLookaheadS)
        let rot = tracker.viewRotation()
        video?.updateSpatialAudio(enabled: config.spatialAudio, yawRad: tracker.currentGazeYawRad)

        if let p = video?.player, subtitlesEnabled, !subtitles.isEmpty {
            let sub = SubtitleTrack.activeCue(in: subtitles, at: p.currentTime().seconds)
            overlay?.setSubtitle(sub)
        } else {
            overlay?.setSubtitle(nil)
        }

        // Gaze-focused audio in Multi-Screen Wall mode
        if config.projection == .wall, let mainV = video {
            let yaw = tracker.currentGazeYawRad
            let baseVol = masterVolume
            let angle = Float(PSVR2_WALL_ANGLE_RAD)
            let falloff = Float(PSVR2_WALL_FALLOFF_RAD)
            let wL = max(0.08, 1.0 - min(1.0, abs(yaw + angle) / falloff))
            let wC = max(0.08, 1.0 - min(1.0, abs(yaw) / falloff))
            let wR = max(0.08, 1.0 - min(1.0, abs(yaw - angle) / falloff))
            mainV.player.volume = baseVol * wC
            wallLeftVideo?.player.volume = baseVol * wL
            wallRightVideo?.player.volume = baseVol * wR
        }

        if reanchorPanel {
            reanchorPanel = false
            anchorPanel()
        }
        let gyroW = scanlineEnabled ? tracker.worldAngularVelocity : .zero

        let tMode = tracker.trackingMode
        if tMode != lastTrackingMode {
            let prev = lastTrackingMode
            lastTrackingMode = tMode
            trackingWasOK = (tMode != 0)
            switch tMode {
            case 1:
                if trackingLostShown || prev == 2 {
                    trackingLostShown = false
                    overlay?.showOSD(prev == 2 ? "SLAM 6DoF restored" : "Head tracking restored")
                }
                print("[usb] tracking: SLAM 6DoF active")
            case 2:
                trackingLostShown = false
                overlay?.showOSD("🌙 Dark Room 3DoF (IMU)", duration: 3.5)
                print("[usb] Dark Room 3DoF fallback active (no SLAM features)")
            default:
                trackingLostShown = true
                overlay?.showOSD("Head tracking lost — check the headset USB cable",
                                 duration: 3600)
                print("[usb] !!! tracking lost: no SLAM or IMU stream (USB unplugged?)")
            }
        }

        let panelInv: float4x4
        if overlay?.active == true {
            let gaze = tracker.viewQuat.act(SIMD3<Float>(0, 0, -1))
            if simd_dot(gaze, panelAnchor.act(SIMD3<Float>(0, 0, -1))) < 0.35 {
                anchorPanel()
            }
            panelInv = float4x4(panelAnchor.inverse)
        } else {
            panelInv = rot.transpose
        }

        let env = video == nil ? envTexture : nil
        let cinemaAspect = Self.effectiveCinemaAspect(for: video, stereo: config.stereo)
        let wallLeftAspect = Self.effectiveCinemaAspect(for: wallLeftVideo, stereo: wallLeftStereo)
        let wallRightAspect = Self.effectiveCinemaAspect(for: wallRightVideo, stereo: wallRightStereo)

        let cursorU: Float
        let cursorV: Float
        if let ov = overlay, ov.active {
            cursorU = Float(ov.cursorU)
            cursorV = Float(ov.cursorV)
        } else {
            cursorU = -10
            cursorV = -10
        }

        // Adaptive UI panel vergence based on physical IPD dial & scene depth
        let ipdScale = Float(max(50, min(78, currentIPDMm))) / 63.0
        let panelEyeDisp = max(0.014, min(0.030, 0.021 * ipdScale - max(0, config.depth) * 0.05))

        var uni = ShaderUniforms(
            rot: rot,
            panelInv: panelInv,
            calibL: SIMD4(calibration[0], calibration[1], calibration[4], calibration[5]),
            calibR: SIMD4(calibration[2], calibration[3], calibration[6], calibration[7]),
            p0: SIMD4(
                Float((env != nil ? .equirect360 : config.projection).rawValue),
                Float((env != nil ? .mono : config.stereo).rawValue),
                config.fisheyeFovDeg * .pi / 180,
                env != nil ? 1 : config.flipV),
            p1: SIMD4(gyroW.x, gyroW.y, gyroW.z, scanoutDuration),
            p2: SIMD4(
                chromaticEnabled ? 1 : 0,
                smoothedPanelAlpha,
                cursorU,
                cursorV),
            p3: SIMD4(panelCenter.x, panelCenter.y, panelHalf.x, panelHalf.y),
            p4: SIMD4(
                video?.textureY != nil || env != nil ? 1 : 0,
                (video?.fullRange ?? false) ? 1 : 0,
                (video?.bt2020 ?? false) ? 1 : 0,
                video?.isBGRA ?? false || env != nil ? 1 : 0),
            p5: SIMD4(
                (passthrough?.gotFrame ?? false) && passthroughOpacity > 0.01 ? 1 : 0,
                (passthrough?.fovDeg ?? 150) * .pi / 180,
                passthrough?.brightness ?? 1.6,
                Float(passthrough?.source.rawValue ?? 0)),
            p6: SIMD4(
                passthrough?.convergence ?? 0,
                env != nil ? 0 : config.depth,
                env != nil ? 1.0 : config.zoom,
                cinemaAspect),
            p7: SIMD4(
                wallLeftVideo?.textureY != nil ? 1 : 0,
                wallRightVideo?.textureY != nil ? 1 : 0,
                Self.packVideoFlags(wallLeftVideo),
                Self.packVideoFlags(wallRightVideo)),
            p8: SIMD4(
                passthrough?.zoom ?? 1.0,
                passthroughOpacity,
                env != nil ? 0 : sharpnessMode.strength,
                Float(env != nil ? 0 : (video?.transferFunction ?? 0))),
            p9: SIMD4(
                env != nil ? 0 : config.blackLevel,
                env != nil ? 1.0 : config.gamma,
                env != nil ? 1.0 : config.saturation,
                AmbilightStore.enabled ? 1.0 : 0.0),
            p10: SIMD4(
                wallLeftAspect,
                wallRightAspect,
                Float(wallLeftStereo.rawValue),
                Float(wallRightStereo.rawValue)),
            p11: SIMD4(panelEyeDisp, 0, 0, 0))

        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&uni, length: MemoryLayout<ShaderUniforms>.stride, index: 0)
        enc.setFragmentBuffer(lutBuffer, offset: 0, index: 1)
        enc.setFragmentTexture(video?.textureY ?? env ?? placeholderY, index: 0)
        enc.setFragmentTexture(overlay?.texture ?? placeholderY, index: 1)
        enc.setFragmentTexture(video?.textureCbCr ?? placeholderCbCr, index: 2)
        enc.setFragmentTexture(passthrough?.textureL ?? placeholderY, index: 3)
        enc.setFragmentTexture(passthrough?.textureR ?? placeholderY, index: 4)
        enc.setFragmentTexture(wallLeftVideo?.textureY ?? placeholderY, index: 5)
        enc.setFragmentTexture(wallLeftVideo?.textureCbCr ?? placeholderCbCr, index: 6)
        enc.setFragmentTexture(wallRightVideo?.textureY ?? placeholderY, index: 7)
        enc.setFragmentTexture(wallRightVideo?.textureCbCr ?? placeholderCbCr, index: 8)
        enc.setFragmentTexture(envTexture ?? placeholderY, index: 9)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()

        let expectedOutput = displayOutputTime
        drawable.addPresentedHandler { [weak self] d in
            let presented = d.presentedTime
            guard presented > 0 else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                let latency = presented - poseTime
                self.statLatSum += latency
                self.statLatMin = min(self.statLatMin, latency)
                self.statLatMax = max(self.statLatMax, latency)
                self.statOutErrSum += presented - expectedOutput
                self.statLatCount += 1
                if self.lastPresentedTime > 0 {
                    let intervals = ((presented - self.lastPresentedTime) * Double(self.panelHz)).rounded()
                    self.statMissed += max(0, Int(intervals) - 1)
                }
                self.lastPresentedTime = presented
                if expectedOutput > 0 {
                    self.notePresentDelay(presented - expectedOutput)
                }
            }
        }
        cmd.present(drawable)
        let frameRefs = (video?.frameRefs ?? []) + (wallLeftVideo?.frameRefs ?? []) + (wallRightVideo?.frameRefs ?? [])
        cmd.addCompletedHandler { [weak self] buf in
            withExtendedLifetime(frameRefs) {}
            guard let self else { return }
            DispatchQueue.main.async {
                self.statGpuTime += buf.gpuEndTime - buf.gpuStartTime
            }
        }
        cmd.commit()

        statFrames += 1
        let now = CACurrentMediaTime()
        statCpuTime += now - drawStart
        statCpuMax = max(statCpuMax, now - drawStart)
        if now - statLastReport >= 2.0 {
            let fps = Double(statFrames) / (now - statLastReport)
            let n = Double(max(statFrames, 1))
            let lat = Double(max(statLatCount, 1))
            print(String(format: "[stat] fps=%.1f gpu=%.2fms cpu=%.2f/%.1fms gap=%.1fms "
                + "lat=%.1f(%.1f..%.1f)ms out=%+.1fms look=%.1fms miss=%d mem=%.0fMB",
                fps, statGpuTime / n * 1000, statCpuTime / n * 1000, statCpuMax * 1000,
                statGapMax * 1000, statLatSum / lat * 1000,
                (statLatCount > 0 ? statLatMin : 0) * 1000, statLatMax * 1000,
                statOutErrSum / lat * 1000, statLookaheadSum / n * 1000,
                statMissed, Self.memoryFootprintMB()))
            statLookaheadSum = 0
            statMissed = 0
            statFrames = 0
            statGpuTime = 0
            statCpuTime = 0
            statCpuMax = 0
            statGapMax = 0
            statLatSum = 0
            statLatMin = 1e9
            statLatMax = 0
            statLatCount = 0
            statOutErrSum = 0
            statLastReport = now
        }
    }

    private static func memoryFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<Int32>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1048576 : 0
    }
}
