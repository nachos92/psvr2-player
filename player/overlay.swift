// Floating control panel and file picker shown inside the headset.
//
// Appears on mouse movement (while the app is active): the real cursor is
// captured (hidden and frozen over the headset window) and its deltas move a
// virtual cursor over the panel. After 3 s of inactivity the panel hides and
// the mouse is released. The panel is drawn with CoreGraphics into a texture;
// the cursor is drawn in the shader.
//
// File picker mode: scrollable list of folders and video files; opens
// automatically when started without an argument, or via the "File…" button.
//
// Timeline: progress bar with click and drag seeking; on hover it shows the
// time at the cursor position.

import AppKit
import AVFoundation
import Metal

enum UIAction {
    case playPause, seekBack, seekFwd, seekBack30, seekFwd30,
         volDown, volUp, recenter, cycleProjection, cycleStereo,
         prevVideo, nextVideo, togglePassthrough, toggleAudioTarget
    case seekFraction(Double) // seek to a fraction of the duration (timeline)
}

final class UIOverlay {
    static let centerW = 1024
    static let sideWingW = 256
    static let texW = centerW + 2 * sideWingW // 1536 (central 1024 untouched + two 256-pt side wings)
    static let texH = 512
    static let texScale = 2
    static let pixelW = texW * texScale
    static let pixelH = texH * texScale
    static let centerX = Double(sideWingW)
    private static let wingCardW = 242.0
    private static let leftWingRect = CGRect(x: 4, y: 4, width: wingCardW, height: Double(texH) - 8)
    private static let rightWingRect = CGRect(x: Double(texW) - 4 - wingCardW, y: 4, width: wingCardW, height: Double(texH) - 8)
    private static let singlePageMaxTags = 14
    private static let paginatedTagsPerPage = 12
    private static let mouseDivisorY = 450.0
    private static let mouseDivisorX = mouseDivisorY * Double(texW) / Double(texH)

    // Margin around the panel reachable by the cursor (shared with ShaderTypes.h)
    static let marginU = Double(PSVR2_UI_MARGIN_U)
    static let marginV = Double(PSVR2_UI_MARGIN_V)

    private enum PanelMode { case controls, picker, format, queue }
    private enum QueueTab { case playlist, markers }

    private enum ButtonStyle {
        case normal, primary, accent, danger, star(Int), favorite, tag(Bool)
    }

    struct VideoBannerInfo {
        let title: String
        let position: Double?
        let duration: Double?
        let rating: Int
        let favorite: Bool
        let isPaused: Bool
        let subtitle: String?
    }

    private enum ButtonAction {
        case ui(UIAction)
        case pickerEntry(Int)
        case pickerUp, pickerDown, pickerCancel, pickerDrives, pickerDownloads
        case stopVideo // close the file and return to the list
        case timeline
        // "Format" submenu: explicit selection instead of cycling
        case showFormat, formatDone
        case setProjection(Projection), setStereo(StereoLayout), setSpeed(Float)
        case toggleFlip, fovDown, fovUp
        case cycleSpeed
        // Comfort & NSFW controls
        case toggleLoop, addBookmark, nextMarker, toggleFavorite, openFiles
        case depthDown, depthUp, cycleZoom, cycleBedPitch, toggleBedFreeRoll, toggleSpatial, cycleSharpness
        case cycleBlackLevel, cycleGamma, cycleSaturation, toggleAmbilight, resetImageControls
        // Queue / Library / Rating / Tags panel
        case showQueue, queueDone, queueUp, queueDown, queueNext, queueRandom, toggleAutoNext
        case queueTabPlaylist, queueTabMarkers
        case setRating(Int), queueSelectPlaylist(Int), queueSelectMarker(Int), queueDeleteBookmark(Int)
        case toggleTag(String), tagsPrevPage, tagsNextPage
    }

    private struct Button {
        let rect: CGRect // CG texture coordinates (origin bottom-left)
        let label: () -> String
        let action: ButtonAction
        var highlighted = false // currently open file
        var style: ButtonStyle = .normal
    }

    private struct PickerEntry {
        let url: URL
        let isDir: Bool
        let name: String
    }

    private(set) var texture: MTLTexture
    private(set) var active = false
    private(set) var mouseCaptured = false

    // Virtual cursor in panel texture coordinates: u right, v down, 0..1
    private(set) var cursorU: Double = 0.5
    private(set) var cursorV: Double = 0.5

    // Where to teleport the real cursor on capture (headset screen center, CG coordinates)
    var warpPoint: CGPoint?
    // Where to place the real cursor on the Mac monitor when entering passthrough
    var desktopWarpPoint: CGPoint?
    var desktopScreenRect: CGRect?
    var captureEnabled = true

    weak var renderer: Renderer?
    var onOpenFile: ((URL) -> Void)?
    var onLiveScrub: ((Double) -> Void)?
    // true — window on top of everything (normal mode), false — lower it
    // so the system access dialog doesn't end up under our window
    var onWindowLevelRequest: ((Bool) -> Void)?

    private var mode = PanelMode.controls
    private var queueTab = QueueTab.playlist
    private var buttons: [Button] = []
    private var pickerDir = FileManager.default.homeDirectoryForCurrentUser
    private var pickerEntries: [PickerEntry] = []
    private var pickerScroll = 0
    private var queueScroll = 0
    private var tagPage = 0
    private let pickerRows = 6
    private let queueRows = 5
    private var appObservers: [NSObjectProtocol] = []

    private var showsSideTagColumns: Bool {
        renderer?.video != nil && (mode == .controls || mode == .queue)
    }

    // Thumbnails and metadata of video files for the list
    private let metaCache = VideoMetaCache()

    // Labels to the left of the "Format" submenu rows
    private var formatLabels: [(text: () -> String, rect: CGRect)] = []

    // Last opened file — highlighted in the list
    private var currentFile: URL?
    // Per-folder scroll position, to come back to the same spot
    private var scrollMemory: [String: Int] = [:]

    // Directory reading runs in the background: on external/network volumes
    // it can block (disk spin-up, macOS access prompt)
    private var loading = false
    private var loadStarted = 0.0
    private var loadToken = 0
    private var releasedForDialog = false
    // Headset on the head (proximity sensor): headset off means normal work
    // at the Mac — don't touch the mouse and don't wake the panel
    private var hmdWorn = true

    private var lastActivity = CACurrentMediaTime()
    private var lastRedraw = 0.0
    // Motion accumulator for waking the panel: filters out mouse jitter
    private var wakeAccum = 0.0
    private var lastWakeMove = 0.0
    private var lastButtonHeld = 0.0
    private var savedMousePos: CGPoint?
    private var lastHovered: Int = -1

    // Timeline knob dragging: while LMB is held, the cursor position sets
    // the target fraction; live scrub + thumbnail preview update throttled
    private var scrubbing = false
    private var scrubFraction = 0.0
    private var lastLiveScrubTime = 0.0
    private var previewThumb: CGImage?
    private var previewThumbBucket = -1
    private var previewThumbTask: Task<Void, Never>?
    private var previewThumbURL: URL?

    // Popup indicator (e.g. volume), dissolving video info banner, and 3D subtitles
    private var osdText: String?
    private var bannerInfo: VideoBannerInfo?
    private var osdFadeStart = 0.0
    private var osdUntil = 0.0
    private var osdDirty = false
    private var subtitleText: String?
    private var needsMipmapGen = false

    func takeNeedsMipmapGeneration() -> Bool {
        guard needsMipmapGen else { return false }
        needsMipmapGen = false
        return true
    }

    private var osdActive: Bool { osdUntil > CACurrentMediaTime() }

    // What the shader should show: the panel, the OSD plate, and/or active subtitles
    var displayVisible: Bool { active || osdActive || subtitleText != nil }

    func setSubtitle(_ text: String?) {
        let clean = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (clean?.isEmpty == false) ? clean : nil
        guard normalized != subtitleText else { return }
        subtitleText = normalized
        osdDirty = true
        redrawSoon()
    }

    // Remove the plate immediately (entering camera mode — image without UI)
    func clearOSD() {
        osdUntil = 0
        osdFadeStart = 0
        osdText = nil
        bannerInfo = nil
        osdDirty = true
        redrawSoon()
    }

    func showOSD(_ text: String, duration: Double = 1.5) {
        let now = CACurrentMediaTime()
        bannerInfo = nil
        osdText = text
        let fade = min(0.45, duration * 0.35)
        osdFadeStart = now + max(0.1, duration - fade)
        osdUntil = now + duration
        osdDirty = true
        redrawSoon()
    }

    func showVideoBanner(_ info: VideoBannerInfo, holdDuration: Double = 3.0, fadeDuration: Double = 0.7) {
        let now = CACurrentMediaTime()
        osdText = nil
        bannerInfo = info
        osdFadeStart = now + holdDuration
        osdUntil = now + holdDuration + fadeDuration
        osdDirty = true
        redrawSoon()
    }

    init?(device: MTLDevice) {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: Self.pixelW, height: Self.pixelH, mipmapped: true)
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        texture = tex
        metaCache.onUpdate = { [weak self] in self?.redrawSoon() }
        appObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.hide()
        })
        appObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.hide()
        })
        buildControlButtons()
    }

    deinit {
        if mouseCaptured {
            releaseMouse(restorePosition: false)
        }
        for obs in appObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    // MARK: - Buttons: controls mode

    private func buildControlButtons() {
        let rowH = 72.0, gap = 10.0
        let x0 = Self.centerX + 24.0
        let totalW = Double(Self.centerW) - 48.0
        func rectInRow(_ col: Int, _ row: Int, cols: Int) -> CGRect {
            let w = (totalW - Double(cols - 1) * gap) / Double(cols)
            let y = 16.0 + Double(3 - row) * (rowH + gap)
            return CGRect(x: x0 + Double(col) * (w + gap), y: y, width: w, height: rowH)
        }

        let currentStars = renderer?.video.map { LibraryFeedbackStore.rating(for: $0.url) } ?? 0
        let isFav = renderer?.video.map { LibraryFeedbackStore.isFavorite(for: $0.url) } ?? false

        var list: [Button] = [
            Button(rect: CGRect(x: x0, y: 356, width: totalW, height: 64),
                   label: { "" }, action: .timeline),
            // Row 0: Prev, Play/Pause, Stop, Next
            Button(rect: rectInRow(0, 0, cols: 4), label: { "⏮ Prev" }, action: .ui(.prevVideo)),
            Button(rect: rectInRow(1, 0, cols: 4), label: { [weak self] in
                (self?.renderer?.video?.player.rate ?? 0) == 0 ? "▶ Play" : "❚❚ Pause"
            }, action: .ui(.playPause), style: .primary),
            Button(rect: rectInRow(2, 0, cols: 4), label: { "⏹ Stop" }, action: .stopVideo, style: .danger),
            Button(rect: rectInRow(3, 0, cols: 4), label: { "⏭ Next" }, action: .ui(.nextVideo)),
            // Row 1: Seek, Speed, Volume
            Button(rect: rectInRow(0, 1, cols: 7), label: { "−30 s" }, action: .ui(.seekBack30)),
            Button(rect: rectInRow(1, 1, cols: 7), label: { "+30 s" }, action: .ui(.seekFwd30)),
            Button(rect: rectInRow(2, 1, cols: 7), label: { "−15 s" }, action: .ui(.seekBack)),
            Button(rect: rectInRow(3, 1, cols: 7), label: { "+15 s" }, action: .ui(.seekFwd)),
            Button(rect: rectInRow(4, 1, cols: 7), label: { [weak self] in
                let spd = String(format: "%g×", self?.renderer?.playbackRate ?? 1)
                return "⚡ \(spd)"
            }, action: .cycleSpeed),
            Button(rect: rectInRow(5, 1, cols: 7), label: { "Vol −" }, action: .ui(.volDown)),
            Button(rect: rectInRow(6, 1, cols: 7), label: { "Vol +" }, action: .ui(.volUp)),
            // Row 2: Bookmarks, Next Marker, Loop A-B, Recenter
            Button(rect: rectInRow(0, 2, cols: 4), label: { "🔖 +Mark" }, action: .addBookmark),
            Button(rect: rectInRow(1, 2, cols: 4), label: { "⏭ Marker" }, action: .nextMarker),
            Button(rect: rectInRow(2, 2, cols: 4), label: { [weak self] in
                guard let r = self?.renderer else { return "Loop A-B" }
                if r.loopA != nil && r.loopB != nil { return "🔁 A↔B" }
                if r.loopA != nil { return "🔁 Set B" }
                return "🔁 Loop A-B"
            }, action: .toggleLoop, highlighted: (renderer?.loopA != nil)),
            Button(rect: rectInRow(3, 2, cols: 4), label: { "🎯 Recenter" }, action: .ui(.recenter)),
            // Row 3: Zoom, Format, Passthrough Cam, Queue/Marks
            Button(rect: rectInRow(0, 3, cols: 4), label: { [weak self] in
                let zm = self?.renderer?.config.zoom ?? 1.0
                return zm > 1.01 ? String(format: "🔍 %.2g×", zm) : "🔍 Zoom"
            }, action: .cycleZoom, highlighted: (renderer?.config.zoom ?? 1.0) > 1.01),
            Button(rect: rectInRow(1, 3, cols: 4), label: { [weak self] in
                guard let cfg = self?.renderer?.config else { return "Format…" }
                return "⚙ \(cfg.projection.shortLabel) · \(cfg.stereo.shortLabel)"
            }, action: .showFormat),
            Button(rect: rectInRow(2, 3, cols: 4), label: { "👁 Cam" }, action: .ui(.togglePassthrough), style: .accent),
            Button(rect: rectInRow(3, 3, cols: 4), label: { [weak self] in
                guard let r = self?.renderer else { return "📋 Queue" }
                return r.playlist.isEmpty ? "📋 Marks" : "📋 Queue (\(r.playlist.count))"
            }, action: .showQueue),
        ]

        // Direct 1..5 Star Rating + Favorite pills + non-destructive Files button in the header bar
        let starW = 48.0, starGap = 6.0, starY = 440.0, starH = 50.0
        let centerRight = Self.centerX + Double(Self.centerW)
        let starsStartX = centerRight - 24.0 - 70.0 - 10.0 - (5.0 * starW + 4.0 * starGap)
        let filesW = 116.0
        list.append(Button(
            rect: CGRect(x: starsStartX - filesW - 10.0, y: starY, width: filesW, height: starH),
            label: { "📂 Files" },
            action: .openFiles))
        for s in 1...5 {
            let x = starsStartX + Double(s - 1) * (starW + starGap)
            list.append(Button(
                rect: CGRect(x: x, y: starY, width: starW, height: starH),
                label: { s <= currentStars ? "★" : "☆" },
                action: .setRating(s),
                highlighted: s <= currentStars,
                style: .star(s)))
        }
        list.append(Button(
            rect: CGRect(x: centerRight - 24.0 - 70.0, y: starY, width: 70.0, height: starH),
            label: { isFav ? "❤️" : "🤍" },
            action: .toggleFavorite,
            highlighted: isFav,
            style: .favorite))

        appendSideTagButtons(into: &list)
        buttons = list
    }

    private func appendSideTagButtons(into list: inout [Button]) {
        guard let url = renderer?.video?.url else { return }
        let allTags = LibraryFeedbackStore.availableCatalogTags(for: url, playlist: renderer?.playlist ?? [])
        guard !allTags.isEmpty else {
            tagPage = 0
            return
        }
        let selectedTags = LibraryFeedbackStore.tags(for: url)
        func isSelected(_ tag: String) -> Bool {
            selectedTags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame }
        }

        let padX = 12.0
        let btnW = Self.wingCardW - 2 * padX
        let leftX = Self.leftWingRect.minX + padX
        let rightX = Self.rightWingRect.minX + padX
        let topEdge = 420.0

        if allTags.count <= Self.singlePageMaxTags {
            tagPage = 0
            let leftCount = min(7, (allTags.count + 1) / 2)
            let btnH = 49.0, btnGap = 10.0
            for r in 0..<leftCount {
                let tag = allTags[r]
                let sel = isSelected(tag)
                let y = topEdge - btnH - Double(r) * (btnH + btnGap)
                list.append(Button(
                    rect: CGRect(x: leftX, y: y, width: btnW, height: btnH),
                    label: { sel ? "✓ \(tag)" : tag },
                    action: .toggleTag(tag),
                    highlighted: sel,
                    style: .tag(sel)))
            }
            for idx in leftCount..<allTags.count {
                let r = idx - leftCount
                let tag = allTags[idx]
                let sel = isSelected(tag)
                let y = topEdge - btnH - Double(r) * (btnH + btnGap)
                list.append(Button(
                    rect: CGRect(x: rightX, y: y, width: btnW, height: btnH),
                    label: { sel ? "✓ \(tag)" : tag },
                    action: .toggleTag(tag),
                    highlighted: sel,
                    style: .tag(sel)))
            }
        } else {
            let perPage = Self.paginatedTagsPerPage
            let totalPages = (allTags.count + perPage - 1) / perPage
            tagPage = max(0, min(totalPages - 1, tagPage))
            let start = tagPage * perPage
            let pageTags = Array(allTags[start..<min(allTags.count, start + perPage)])
            let leftCount = min(6, (pageTags.count + 1) / 2)
            let btnH = 49.0, btnGap = 9.0
            for r in 0..<leftCount {
                let tag = pageTags[r]
                let sel = isSelected(tag)
                let y = topEdge - btnH - Double(r) * (btnH + btnGap)
                list.append(Button(
                    rect: CGRect(x: leftX, y: y, width: btnW, height: btnH),
                    label: { sel ? "✓ \(tag)" : tag },
                    action: .toggleTag(tag),
                    highlighted: sel,
                    style: .tag(sel)))
            }
            for idx in leftCount..<pageTags.count {
                let r = idx - leftCount
                let tag = pageTags[idx]
                let sel = isSelected(tag)
                let y = topEdge - btnH - Double(r) * (btnH + btnGap)
                list.append(Button(
                    rect: CGRect(x: rightX, y: y, width: btnW, height: btnH),
                    label: { sel ? "✓ \(tag)" : tag },
                    action: .toggleTag(tag),
                    highlighted: sel,
                    style: .tag(sel)))
            }
            list.append(Button(
                rect: CGRect(x: leftX, y: 16.0, width: btnW, height: 50.0),
                label: { "◀ Prev" },
                action: .tagsPrevPage))
            list.append(Button(
                rect: CGRect(x: rightX, y: 16.0, width: btnW, height: 50.0),
                label: { "More ▶" },
                action: .tagsNextPage))
        }
    }

    // MARK: - Buttons: "Format" submenu

    private static let speeds: [Float] = [0.5, 1.0, 1.25, 1.5, 2.0]

    private func buildFormatButtons() {
        buttons.removeAll()
        formatLabels.removeAll()
        let x0 = Self.centerX + 24.0, labelW = 190.0, rowH = 47.0, gap = 8.0
        let optX = x0 + labelW + 14.0
        let optW = Self.centerX + Double(Self.centerW) - 24.0 - optX

        func rowRect(_ i: Int) -> Double { // CG y of the bottom edge of row i (from the top)
            Double(Self.texH) - 66.0 - Double(i) * (rowH + gap) - rowH
        }
        func addRow(_ i: Int, label: @escaping () -> String,
                    options: [(String, ButtonAction, Bool)]) {
            let y = rowRect(i)
            formatLabels.append((label, CGRect(x: x0, y: y, width: labelW, height: rowH)))
            let g = 10.0
            let w = (optW - Double(options.count - 1) * g) / Double(options.count)
            for (j, opt) in options.enumerated() {
                buttons.append(Button(
                    rect: CGRect(x: optX + Double(j) * (w + g), y: y, width: w, height: rowH),
                    label: { opt.0 }, action: opt.1, highlighted: opt.2))
            }
        }

        let cfg = renderer?.config
        addRow(0, label: { "Projection" }, options: Projection.allCases.map {
            ($0.shortLabel, .setProjection($0), cfg?.projection == $0)
        })
        addRow(1, label: { "Stereo" }, options: StereoLayout.allCases.map {
            ($0.shortLabel, .setStereo($0), cfg?.stereo == $0)
        })
        addRow(2, label: { "Speed" }, options: Self.speeds.map {
            (String(format: "%g×", $0), .setSpeed($0), renderer?.playbackRate == $0)
        })
        addRow(3, label: { [weak self] in
            let d = self?.renderer?.config.depth ?? 0
            return d == 0 ? "Comfort" : String(format: "Depth %+.3f", d)
        }, options: [
            ("Depth−", .depthDown, false),
            ("Depth+", .depthUp, false),
            (String(format: "Z %.2g×", cfg?.zoom ?? 1.0), .cycleZoom, (cfg?.zoom ?? 1.0) > 1.01),
            (String(format: "Bed %.0f°", cfg?.pitchDeg ?? 0), .cycleBedPitch, abs(cfg?.pitchDeg ?? 0) > 1),
            ((renderer?.tracker.freeRollInBedMode ?? false) ? "Roll:Free" : "Roll:Lock", .toggleBedFreeRoll, renderer?.tracker.freeRollInBedMode ?? false),
            ((cfg?.spatialAudio ?? false) ? "Spatial:On" : "Spatial", .toggleSpatial, cfg?.spatialAudio ?? false),
        ])
        addRow(4, label: { [weak self] in
            "Fisheye \(Int(self?.renderer?.config.fisheyeFovDeg ?? 0))°"
        }, options: [
            ("FOV −", .fovDown, false),
            ("FOV +", .fovUp, false),
            (cfg?.flipV ?? 1 < 0 ? "Flip: on" : "Flip: off", .toggleFlip, cfg?.flipV ?? 1 < 0),
            ("✨ Focus: \(SharpnessStore.current.label)", .cycleSharpness, SharpnessStore.current != .off),
            (AudioTargetStore.current == .headset ? "🎧 Headset" : "🔊 Mac", .ui(.toggleAudioTarget), AudioTargetStore.current == .mac),
        ])
        let blLabel = renderer?.blackLevelLabel ?? "Off"
        let gm = cfg?.gamma ?? 1.0
        let satPct = Int(((cfg?.saturation ?? 1.0) * 100).rounded())
        let glowOn = AmbilightStore.enabled
        addRow(5, label: { "OLED & Color" }, options: [
            ("🌑 Blk: \(blLabel)", .cycleBlackLevel, (cfg?.blackLevel ?? 0) > 0.005),
            (String(format: "☀ γ %.2f", gm), .cycleGamma, abs(gm - 1.0) > 0.02),
            ("🎨 Sat \(satPct)%", .cycleSaturation, abs((cfg?.saturation ?? 1.0) - 1.0) > 0.02),
            (glowOn ? "🌌 Glow:On" : "🌌 Glow:Off", .toggleAmbilight, glowOn),
            ("↺ Reset", .resetImageControls, false),
        ])

        buttons.append(Button(
            rect: CGRect(x: Self.centerX + (Double(Self.centerW) - 300) / 2, y: 10, width: 300, height: 46),
            label: { "Done" }, action: .formatDone))
    }

    // MARK: - Buttons: "Queue & Library" submenu

    private func buildQueueButtons() {
        buttons.removeAll()
        formatLabels.removeAll()
        let x0 = Self.centerX + 24.0, w = Double(Self.centerW) - 48.0, gap = 10.0

        let pl = renderer?.playlist ?? []
        let markers = renderer?.allMarkers ?? []
        if pl.isEmpty {
            queueTab = .markers
        }
        let showPlaylist = (queueTab == .playlist) && !pl.isEmpty

        // Top row: Tab switches (when playlist exists) + 5 stars + Favorite
        let currentStars = renderer?.video.map { LibraryFeedbackStore.rating(for: $0.url) } ?? 0
        let isFav = renderer?.video.map { LibraryFeedbackStore.isFavorite(for: $0.url) } ?? false
        let topY = Double(Self.texH) - 122.0
        if !pl.isEmpty {
            let tabW = 148.0
            buttons.append(Button(
                rect: CGRect(x: x0, y: topY, width: tabW, height: 54),
                label: { "📋 Queue (\(pl.count))" },
                action: .queueTabPlaylist,
                highlighted: showPlaylist))
            buttons.append(Button(
                rect: CGRect(x: x0 + tabW + gap, y: topY, width: tabW, height: 54),
                label: { "🔖 Marks (\(markers.count))" },
                action: .queueTabMarkers,
                highlighted: !showPlaylist))
            let remX = x0 + 2 * (tabW + gap)
            let remW = (x0 + w) - remX
            let topW = (remW - 5.0 * gap) / 6.0
            for s in 1...5 {
                buttons.append(Button(
                    rect: CGRect(x: remX + Double(s - 1) * (topW + gap), y: topY, width: topW, height: 54),
                    label: { s <= currentStars ? "★\(s)" : "☆\(s)" },
                    action: .setRating(s),
                    highlighted: s <= currentStars))
            }
            buttons.append(Button(
                rect: CGRect(x: remX + 5 * (topW + gap), y: topY, width: topW, height: 54),
                label: { isFav ? "❤️" : "🤍" },
                action: .toggleFavorite,
                highlighted: isFav))
        } else {
            let topCount = 6.0
            let topW = (w - (topCount - 1) * gap) / topCount
            for s in 1...5 {
                buttons.append(Button(
                    rect: CGRect(x: x0 + Double(s - 1) * (topW + gap), y: topY, width: topW, height: 54),
                    label: { s <= currentStars ? "★\(s)" : "☆\(s)" },
                    action: .setRating(s),
                    highlighted: s <= currentStars))
            }
            buttons.append(Button(
                rect: CGRect(x: x0 + 5 * (topW + gap), y: topY, width: topW, height: 54),
                label: { isFav ? "❤️ Fav" : "🤍 Fav" },
                action: .toggleFavorite,
                highlighted: isFav))
        }

        // Middle list: Playlist queue or Chapters & Bookmarks of current video
        let totalRows = showPlaylist ? pl.count : markers.count
        let maxScroll = max(0, totalRows - queueRows)
        queueScroll = max(0, min(maxScroll, queueScroll))

        let rowH = 48.0, rowGap = 6.0
        for i in 0..<queueRows {
            let idx = queueScroll + i
            guard idx < totalRows else { break }
            let y = topY - 12.0 - Double(i + 1) * rowH - Double(i) * rowGap
            if showPlaylist {
                let entry = pl[idx]
                let isCur = idx == (renderer?.playlistIndex ?? -1)
                let liveFav = LibraryFeedbackStore.isFavorite(for: entry.url) || entry.favorite
                let liveRating = LibraryFeedbackStore.rating(for: entry.url)
                let effRating = liveRating > 0 ? liveRating : entry.rating
                let favMark = liveFav ? "❤️ " : ""
                let starMark = effRating > 0 ? " ★\(effRating)" : ""
                buttons.append(Button(
                    rect: CGRect(x: x0, y: y, width: w, height: rowH),
                    label: { (isCur ? "▶ " : "") + favMark + String(entry.title.prefix(44)) + starMark },
                    action: .queueSelectPlaylist(idx),
                    highlighted: isCur))
            } else {
                let m = markers[idx]
                let ts = FormatHelpers.formatDuration(m.time)
                let icon = m.isBookmark ? "🔖 " : "🎬 "
                let delW = m.isBookmark ? 54.0 : 0.0
                let rowW = m.isBookmark ? (w - delW - 8.0) : w
                buttons.append(Button(
                    rect: CGRect(x: x0, y: y, width: rowW, height: rowH),
                    label: { "\(icon)\(ts) — \(String(m.label.prefix(38)))" },
                    action: .queueSelectMarker(idx)))
                if m.isBookmark {
                    buttons.append(Button(
                        rect: CGRect(x: x0 + rowW + 8.0, y: y, width: delW, height: rowH),
                        label: { "✕" },
                        action: .queueDeleteBookmark(idx),
                        style: .danger))
                }
            }
        }

        // Bottom bar
        let bottom: [(String, ButtonAction, Bool)] = [
            ("▲", .queueUp, false),
            ("▼", .queueDown, false),
            ((renderer?.autoNext ?? false) ? "Auto: ON" : "Auto: OFF", .toggleAutoNext, renderer?.autoNext ?? false),
            ("🔀 Rand", .queueRandom, false),
            ("⏭ Next", .queueNext, false),
            ("Done", .queueDone, false),
        ]
        let bw = (w - Double(bottom.count - 1) * gap) / Double(bottom.count)
        for (i, item) in bottom.enumerated() {
            buttons.append(Button(
                rect: CGRect(x: x0 + Double(i) * (bw + gap), y: 12, width: bw, height: 52),
                label: { item.0 }, action: item.1, highlighted: item.2))
        }
        appendSideTagButtons(into: &buttons)
    }

    // MARK: - Buttons: file picker mode

    // File opened from a command-line argument or external launch
    func setCurrentFile(_ url: URL) {
        if currentFile?.standardizedFileURL != url.standardizedFileURL {
            tagPage = 0
        }
        currentFile = url
        // Opened from outside (Finder, Dock, VM bridge) while the file list was showing
        if mode == .picker {
            mode = .controls
            buildControlButtons()
            metaCache.cancelPending()
            hide()
            redrawSoon()
        }
    }

    func openPicker(startDir: URL? = nil) {
        mode = .picker
        var dir = startDir
        if dir == nil, let current = currentFile {
            dir = current.deletingLastPathComponent()
        }
        if dir == nil, let saved = UserDefaults.standard.string(forKey: "lastFile") {
            currentFile = URL(fileURLWithPath: saved)
        }
        if dir == nil, let saved = UserDefaults.standard.string(forKey: "lastDir") {
            let url = URL(fileURLWithPath: saved)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                dir = url
            }
        }
        let targetDir: URL
        if let dir {
            targetDir = dir
        } else {
            let movies = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
            targetDir = FileManager.default.fileExists(atPath: movies.path)
                ? movies : FileManager.default.homeDirectoryForCurrentUser
        }
        loadDir(targetDir)
        if !active {
            show()
        }
        redrawSoon()
    }

    private func loadDir(_ dir: URL) {
        // Remember where we stopped in the folder we are leaving
        if !pickerEntries.isEmpty {
            scrollMemory[pickerDir.path] = pickerScroll
        }
        pickerDir = dir
        pickerScroll = 0
        pickerEntries = []
        metaCache.cancelPending() // thumbnails of the folder we left are no longer needed
        loading = true
        loadStarted = CACurrentMediaTime()
        loadToken += 1
        let token = loadToken
        buildPickerButtons()
        redrawSoon()

        DispatchQueue.global(qos: .userInitiated).async {
            var entries: [PickerEntry] = []
            if dir.path == "/" {
                // Above the root — list of mounted drives
                entries.append(PickerEntry(
                    url: URL(fileURLWithPath: "/Volumes"), isDir: true, name: ".."))
            } else if dir.path != "/Volumes" {
                entries.append(PickerEntry(
                    url: dir.deletingLastPathComponent(), isDir: true, name: ".."))
            }

            // Resolve symlinks: /Volumes/Macintosh HD points to /
            let target = dir.resolvingSymlinksInPath()
            let contents: [URL]
            do {
                contents = try FileManager.default.contentsOfDirectory(
                    at: target, includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles])
            } catch {
                print("[picker] failed to list \(target.path): \(error.localizedDescription)")
                contents = []
            }

            var dirs: [PickerEntry] = []
            var files: [PickerEntry] = []
            for url in contents {
                // fileExists follows symlinks — important for /Volumes/Macintosh HD
                var isDirObjC: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirObjC) else {
                    continue
                }
                if isDirObjC.boolValue {
                    dirs.append(PickerEntry(url: url, isDir: true, name: url.lastPathComponent))
                } else if VideoFileFilter.isVideoFile(url) {
                    files.append(PickerEntry(url: url, isDir: false, name: url.lastPathComponent))
                }
            }
            let byName: (PickerEntry, PickerEntry) -> Bool = {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            entries += dirs.sorted(by: byName) + files.sorted(by: byName)

            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadToken == token else { return }
                self.pickerEntries = entries
                self.loading = false
                self.restoreScroll()
                if self.releasedForDialog {
                    self.releasedForDialog = false
                    self.onWindowLevelRequest?(true)
                    self.captureMouse()
                    self.clearOSD() // dialog answered — remove the hint
                }
                self.buildPickerButtons()
                self.redrawSoon()
            }
        }
    }

    private func buildPickerButtons() {
        buttons.removeAll()
        let x0 = Self.centerX + 24.0, gap = 8.0
        let w = Double(Self.centerW) - 48.0
        let rowH = 54.0

        for i in 0..<pickerRows {
            let idx = pickerScroll + i
            guard idx < pickerEntries.count else { break }
            let yTop = 76.0 + Double(i) * (rowH + gap)
            let entry = pickerEntries[idx]
            let inVolumes = pickerDir.path == "/Volumes"
            let isCurrent = !entry.isDir && entry.url.path == currentFile?.path
            buttons.append(Button(
                rect: CGRect(x: x0, y: Double(Self.texH) - yTop - rowH, width: w, height: rowH),
                label: {
                    let icon = entry.isDir
                        ? (inVolumes && entry.name != ".." ? "💾 " : "📁 ")
                        : (isCurrent ? "▶ " : "🎬 ")
                    return icon + String(entry.name.prefix(48))
                },
                action: .pickerEntry(idx),
                highlighted: isCurrent))
        }

        let bottom: [(String, ButtonAction)] = [
            ("▲", .pickerUp),
            ("▼", .pickerDown),
            ("⬇ Downloads", .pickerDownloads),
            ("💾 Drives", .pickerDrives),
            ("Cancel", .pickerCancel),
        ]
        let bw = (w - Double(bottom.count - 1) * gap) / Double(bottom.count)
        let by = 10.0, bh = 56.0
        for (i, item) in bottom.enumerated() {
            buttons.append(Button(
                rect: CGRect(x: x0 + Double(i) * (bw + gap), y: by, width: bw, height: bh),
                label: { item.0 }, action: item.1))
        }
    }

    // Return to the previous position; if the open file is in this folder — to it
    private func restoreScroll() {
        let maxScroll = max(0, pickerEntries.count - pickerRows)

        if let current = currentFile,
           current.deletingLastPathComponent().path == pickerDir.path,
           let idx = pickerEntries.firstIndex(where: { $0.url.path == current.path }) {
            // Put the file in the middle of the visible area
            pickerScroll = min(maxScroll, max(0, idx - pickerRows / 2))
            return
        }

        pickerScroll = min(maxScroll, scrollMemory[pickerDir.path] ?? 0)
    }

    func scrollPicker(rows: Int) {
        guard mode == .picker else { return }
        markActivity()
        pickerScroll = max(0, min(max(0, pickerEntries.count - pickerRows), pickerScroll + rows))
        scrollMemory[pickerDir.path] = pickerScroll
        buildPickerButtons()
        redrawSoon()
    }

    func scroll(rows: Int) {
        if mode == .picker {
            scrollPicker(rows: rows)
            return
        }
        guard active else { return }
        let p = cursorCGPoint()
        if showsSideTagColumns && (p.x < Self.centerX || p.x > Self.centerX + Double(Self.centerW)) {
            let allTags = LibraryFeedbackStore.availableCatalogTags(
                for: renderer?.video?.url, playlist: renderer?.playlist ?? [])
            guard allTags.count > Self.singlePageMaxTags else { return }
            let totalPages = (allTags.count + Self.paginatedTagsPerPage - 1) / Self.paginatedTagsPerPage
            markActivity()
            let step = rows > 0 ? 1 : -1
            tagPage = ((tagPage + step) % totalPages + totalPages) % totalPages
            refreshControls()
            return
        }
        if mode == .queue {
            markActivity()
            let showPl = (queueTab == .playlist) && !(renderer?.playlist.isEmpty ?? true)
            let count = showPl
                ? (renderer?.playlist.count ?? 0)
                : (renderer?.allMarkers.count ?? 0)
            queueScroll = max(0, min(max(0, count - queueRows), queueScroll + rows))
            buildQueueButtons()
            redrawSoon()
        }
    }

    // MARK: - Lifecycle

    // Called every frame from the render loop
    func tick() {
        let (dx, dy) = CGGetLastMouseDelta()
        let moved = dx != 0 || dy != 0
        // While the right button is held, the mouse rotates the scene: don't
        // move the panel cursor and don't show the panel
        let rightHeld = NSEvent.pressedMouseButtons & 0x2 != 0
        // Any mouse button: while pressed and for half a second after,
        // movement doesn't wake the panel — a click always nudges the mouse
        if NSEvent.pressedMouseButtons != 0 {
            lastButtonHeld = CACurrentMediaTime()
        }

        if moved && NSApp.isActive {
            lastActivity = CACurrentMediaTime()
            if active && !rightHeld {
                let minU: Double
                let maxU: Double
                if showsSideTagColumns {
                    minU = -Self.marginU
                    maxU = 1.0 + Self.marginU
                } else {
                    let cMin = Self.centerX / Double(Self.texW)
                    let cMax = (Self.centerX + Double(Self.centerW)) / Double(Self.texW)
                    minU = cMin - Self.marginU
                    maxU = cMax + Self.marginU
                }
                cursorU = min(maxU, max(minU, cursorU + Double(dx) / Self.mouseDivisorX))
                cursorV = min(1 + Self.marginV, max(-Self.marginV, cursorV + Double(dy) / Self.mouseDivisorY))
            } else if !active && !rightHeld && hmdWorn
                        && renderer?.passthrough?.active != true {
                // In camera mode there is no UI at all: the panel doesn't
                // appear and the mouse isn't captured — you can just look
                // around. A micro-shift from pressing/releasing a button
                // doesn't wake the panel: movement near a press is ignored
                // entirely; otherwise require a noticeable accumulated path
                // without long pauses
                let now = CACurrentMediaTime()
                if now - lastButtonHeld < 0.5 {
                    wakeAccum = 0
                } else {
                    if now - lastWakeMove > 0.3 {
                        wakeAccum = 0
                    }
                    lastWakeMove = now
                    wakeAccum += Double(abs(dx) + abs(dy))
                    if wakeAccum > 15 {
                        show()
                    }
                }
            }
        }

        // Volume read is taking long: macOS showed an access prompt on the
        // monitor. The dialog steals focus from the app, so this check goes
        // before all the NSApp.isActive and panel-visibility exits — otherwise
        // the hint wouldn't show exactly when it is needed
        if loading && !releasedForDialog && CACurrentMediaTime() - loadStarted > 1.5 {
            releasedForDialog = true
            releaseMouse(restorePosition: false)
            // Lower the window: the access dialog could be under it
            onWindowLevelRequest?(false)
            // Stays until the dialog is answered (cleared at the end of loadDir)
            showOSD("Confirm access in the dialog on the main monitor", duration: 3600)
            print("[player] Volume read is taking long — macOS is probably waiting for access permission.")
            print("[player] The dialog should appear on the monitor; if it is not there, click")
            print("[player] \"Open access settings\" in the hint window on the monitor.")
        }

        // Without an open video the hidden panel means an empty gray scene:
        // whoever puts on the headset won't guess to move the mouse, so keep
        // the file list on screen ourselves
        if !active && hmdWorn && NSApp.isActive && renderer?.video == nil
            && renderer?.passthrough?.active != true {
            if mode != .picker {
                openPicker()
            } else {
                show()
            }
        }

        guard active else {
            // Panel hidden, but the OSD/banner plate may have updated or be dissolving
            let now = CACurrentMediaTime()
            if osdActive && now >= osdFadeStart && now - lastRedraw >= 1.0 / 30.0 {
                redraw()
            } else if osdDirty {
                osdDirty = false
                redraw()
            }
            return
        }

        // App deactivated — release the mouse
        if !NSApp.isActive {
            hide()
            return
        }

        // While RMB is held, the file picker is open or the timeline is being
        // dragged — auto-hide doesn't tick
        if rightHeld || mode == .picker || scrubbing {
            lastActivity = CACurrentMediaTime()
            if rightHeld {
                return
            }
        }

        let autoHideTimeout = (mode == .format || mode == .queue) ? 7.0 : 3.0
        if CACurrentMediaTime() - lastActivity > autoHideTimeout {
            hide()
            return
        }

        // Redraw: hover change or progress tick; more often over the timeline
        // so the time plate follows the cursor
        let hovered = hitIndex()
        var maxAge = 0.5
        if scrubbing {
            scrubFraction = timelineFraction()
            maxAge = 1.0 / 30
            let now = CACurrentMediaTime()
            if now - lastLiveScrubTime >= 0.16 {
                lastLiveScrubTime = now
                onLiveScrub?(scrubFraction)
            }
        } else if hovered >= 0, case .timeline = buttons[hovered].action {
            maxAge = 1.0 / 30
        }
        if hovered != lastHovered || CACurrentMediaTime() - lastRedraw > maxAge {
            redraw()
        }
    }

    // Proximity sensor state change (already debounced in Renderer)
    func setWorn(_ worn: Bool) {
        guard worn != hmdWorn else { return }
        hmdWorn = worn
        if !worn {
            hide() // hides the panel and releases the mouse
        } else if active {
            captureMouse()
        }
    }

    private func captureMouse() {
        guard captureEnabled, hmdWorn, !mouseCaptured else { return }
        mouseCaptured = true
        savedMousePos = CGEvent(source: nil)?.location
        // Keep the physical macOS cursor on the desktop monitor (never warp it onto the headset display)
        // so macOS never renders a stray arrow cursor inside the VR viewport.
        if let deskRect = desktopScreenRect {
            if let cur = savedMousePos, deskRect.contains(cur) {
                // Already on the desktop monitor — leave it in place before disassociating
            } else if let deskPt = desktopWarpPoint {
                CGWarpMouseCursorPosition(deskPt)
            }
        } else if let deskPt = desktopWarpPoint {
            CGWarpMouseCursorPosition(deskPt)
        }
        CGAssociateMouseAndMouseCursorPosition(0)
        NSCursor.hide()
    }

    private func releaseMouse(restorePosition: Bool = true) {
        guard mouseCaptured else { return }
        mouseCaptured = false
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
        if restorePosition, let pos = savedMousePos {
            CGWarpMouseCursorPosition(pos)
        }
    }

    // Ensure the real macOS cursor is freed and visibly positioned on the Mac desktop monitor
    // so the user can immediately use PC windows (VM / CLI) while in passthrough
    func releaseMouseToDesktop() {
        releaseMouse(restorePosition: false)
        CGAssociateMouseAndMouseCursorPosition(1)
        let cur = CGEvent(source: nil)?.location
        if let deskRect = desktopScreenRect, let cur, deskRect.contains(cur) {
            return
        }
        if let saved = savedMousePos, let deskRect = desktopScreenRect, deskRect.contains(saved) {
            CGWarpMouseCursorPosition(saved)
            return
        }
        if let deskPt = desktopWarpPoint {
            CGWarpMouseCursorPosition(deskPt)
        }
    }

    private func show() {
        active = true
        cursorU = 0.5
        cursorV = 0.5
        renderer?.anchorPanel() // pin the panel in front of the current gaze
        captureMouse()
        redraw()
    }

    func hide() {
        guard active else { return }
        active = false
        releasedForDialog = false
        // Submenus don't survive hiding the panel
        if mode == .format || mode == .queue {
            mode = .controls
            buildControlButtons()
        }
        releaseMouse()
        redrawSoon()
    }

    private func cursorCGPoint() -> CGPoint {
        // The cursor is stored with v down; CG texture coordinates have y up
        CGPoint(x: cursorU * Double(Self.texW), y: (1 - cursorV) * Double(Self.texH))
    }

    private func hitIndex() -> Int {
        let p = cursorCGPoint()
        return buttons.firstIndex { $0.rect.contains(p) } ?? -1
    }

    // Click on the panel; returns an action for the player if its button was hit
    func click() -> UIAction? {
        lastActivity = CACurrentMediaTime()
        let idx = hitIndex()
        guard idx >= 0 else {
            let p = cursorCGPoint()
            if showsSideTagColumns && (Self.leftWingRect.contains(p) || Self.rightWingRect.contains(p)) {
                return nil
            }
            // Click outside buttons (or on the margin around the panel) hides
            // the panel. Without an open video keep the file list: behind it
            // is an empty scene
            if renderer?.video != nil || mode != .picker {
                hide()
            }
            return nil
        }

        switch buttons[idx].action {
        case .ui(let action):
            return action
        case .pickerEntry(let i):
            guard i >= 0, i < pickerEntries.count else { break }
            let entry = pickerEntries[i]
            if entry.isDir {
                loadDir(entry.url)
            } else {
                UserDefaults.standard.set(
                    entry.url.deletingLastPathComponent().path, forKey: "lastDir")
                UserDefaults.standard.set(entry.url.path, forKey: "lastFile")
                currentFile = entry.url
                scrollMemory[pickerDir.path] = pickerScroll
                mode = .controls
                buildControlButtons()
                // Don't compete with the decoder of the video being opened
                metaCache.cancelPending()
                onOpenFile?(entry.url)
            }
            redrawSoon()
        case .pickerUp:
            scrollPicker(rows: -pickerRows)
        case .pickerDown:
            scrollPicker(rows: pickerRows)
        case .pickerDrives:
            loadDir(URL(fileURLWithPath: "/Volumes"))
            redrawSoon()
        case .pickerDownloads:
            let dl = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
            loadDir(dl)
            redrawSoon()
        case .pickerCancel:
            if renderer?.video != nil {
                mode = .controls
                buildControlButtons()
                metaCache.cancelPending()
                redrawSoon()
            }
        case .stopVideo:
            renderer?.stopVideo() // opens the file list itself
        case .showFormat:
            mode = .format
            buildFormatButtons()
            redrawSoon()
        case .formatDone:
            mode = .controls
            buildControlButtons()
            redrawSoon()
        case .setProjection(let p):
            renderer?.config.projection = p
            print("[player] projection: \(p.label)")
            buildFormatButtons()
            redrawSoon()
        case .setStereo(let s):
            renderer?.config.stereo = s
            print("[player] stereo: \(s.label)")
            buildFormatButtons()
            redrawSoon()
        case .setSpeed(let v):
            renderer?.setPlaybackRate(v)
            buildFormatButtons()
            redrawSoon()
        case .toggleFlip:
            renderer?.config.flipV *= -1
            print("[player] vertical flip: \((renderer?.config.flipV ?? 1) < 0 ? "on" : "off")")
            buildFormatButtons()
            redrawSoon()
        case .fovDown:
            renderer?.config.fisheyeFovDeg -= 5
            redrawSoon()
        case .fovUp:
            renderer?.config.fisheyeFovDeg += 5
            redrawSoon()
        case .cycleSpeed:
            let cur = renderer?.playbackRate ?? 1
            let idx = Self.speeds.firstIndex(of: cur) ?? 1
            renderer?.setPlaybackRate(Self.speeds[(idx + 1) % Self.speeds.count])
            redrawSoon()
        case .toggleLoop:
            renderer?.toggleLoopPoint()
            buildControlButtons()
            redrawSoon()
        case .addBookmark:
            renderer?.addBookmarkAtCurrentTime()
            if mode == .queue { buildQueueButtons() }
            redrawSoon()
        case .nextMarker:
            renderer?.jumpToMarker(forward: true)
            redrawSoon()
        case .toggleFavorite:
            renderer?.toggleFavorite()
            if mode == .queue { buildQueueButtons() } else { buildControlButtons() }
            redrawSoon()
        case .openFiles:
            openPicker()
            redrawSoon()
        case .depthDown:
            if let r = renderer, r.video != nil, r.config.stereo != .mono {
                r.config.depth -= 0.005
                r.overlay?.showOSD(String(format: "Depth: %+.3f", r.config.depth))
                buildFormatButtons()
                redrawSoon()
            }
        case .depthUp:
            if let r = renderer, r.video != nil, r.config.stereo != .mono {
                r.config.depth += 0.005
                r.overlay?.showOSD(String(format: "Depth: %+.3f", r.config.depth))
                buildFormatButtons()
                redrawSoon()
            }
        case .cycleZoom:
            renderer?.cycleZoom()
            if mode == .format { buildFormatButtons() } else if mode == .controls { buildControlButtons() }
            redrawSoon()
        case .cycleBedPitch:
            renderer?.cycleBedPitch()
            buildFormatButtons()
            redrawSoon()
        case .toggleBedFreeRoll:
            renderer?.toggleBedFreeRoll()
            buildFormatButtons()
            redrawSoon()
        case .toggleSpatial:
            if let r = renderer {
                r.config.spatialAudio.toggle()
                r.overlay?.showOSD("Spatial Audio: \(r.config.spatialAudio ? "ON" : "OFF")")
                buildFormatButtons()
                redrawSoon()
            }
        case .cycleSharpness:
            renderer?.cycleSharpness()
            buildFormatButtons()
            redrawSoon()
        case .cycleBlackLevel:
            renderer?.cycleBlackLevel()
            buildFormatButtons()
            redrawSoon()
        case .cycleGamma:
            renderer?.cycleGamma()
            buildFormatButtons()
            redrawSoon()
        case .cycleSaturation:
            renderer?.cycleSaturation()
            buildFormatButtons()
            redrawSoon()
        case .toggleAmbilight:
            renderer?.toggleAmbilight()
            buildFormatButtons()
            redrawSoon()
        case .resetImageControls:
            renderer?.resetImageControls()
            buildFormatButtons()
            redrawSoon()
        case .showQueue:
            mode = .queue
            buildQueueButtons()
            redrawSoon()
        case .queueDone:
            mode = .controls
            buildControlButtons()
            redrawSoon()
        case .queueUp:
            queueScroll = max(0, queueScroll - queueRows)
            buildQueueButtons()
            redrawSoon()
        case .queueDown:
            let showPl = (queueTab == .playlist) && !(renderer?.playlist.isEmpty ?? true)
            let count = showPl
                ? (renderer?.playlist.count ?? 0)
                : (renderer?.allMarkers.count ?? 0)
            queueScroll = min(max(0, count - queueRows), queueScroll + queueRows)
            buildQueueButtons()
            redrawSoon()
        case .queueTabPlaylist:
            queueTab = .playlist
            queueScroll = 0
            buildQueueButtons()
            redrawSoon()
        case .queueTabMarkers:
            queueTab = .markers
            queueScroll = 0
            buildQueueButtons()
            redrawSoon()
        case .queueNext:
            renderer?.onPlayNext?(false)
            mode = .controls
            buildControlButtons()
            redrawSoon()
        case .queueRandom:
            renderer?.onPlayNext?(true)
            mode = .controls
            buildControlButtons()
            redrawSoon()
        case .toggleAutoNext:
            renderer?.autoNext.toggle()
            buildQueueButtons()
            redrawSoon()
        case .setRating(let stars):
            renderer?.setRating(stars)
            if mode == .queue { buildQueueButtons() } else if mode == .controls { buildControlButtons() }
            redrawSoon()
        case .toggleTag(let tag):
            renderer?.toggleTag(tag)
        case .tagsPrevPage:
            let allTags = LibraryFeedbackStore.availableCatalogTags(
                for: renderer?.video?.url, playlist: renderer?.playlist ?? [])
            if allTags.count > Self.singlePageMaxTags {
                let totalPages = (allTags.count + Self.paginatedTagsPerPage - 1) / Self.paginatedTagsPerPage
                tagPage = ((tagPage - 1) % totalPages + totalPages) % totalPages
                refreshControls()
            }
        case .tagsNextPage:
            let allTags = LibraryFeedbackStore.availableCatalogTags(
                for: renderer?.video?.url, playlist: renderer?.playlist ?? [])
            if allTags.count > Self.singlePageMaxTags {
                let totalPages = (allTags.count + Self.paginatedTagsPerPage - 1) / Self.paginatedTagsPerPage
                tagPage = (tagPage + 1) % totalPages
                refreshControls()
            }
        case .queueSelectPlaylist(let idx):
            renderer?.onOpenPlaylistEntry?(idx)
            mode = .controls
            buildControlButtons()
            redrawSoon()
        case .queueSelectMarker(let idx):
            if let markers = renderer?.allMarkers, idx >= 0, idx < markers.count,
               let p = renderer?.video?.player {
                let m = markers[idx]
                p.seek(to: CMTime(seconds: m.time, preferredTimescale: 600),
                       toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
                showOSD("\(m.isBookmark ? "🔖" : "▶") \(m.label)")
                redrawSoon()
            }
        case .queueDeleteBookmark(let idx):
            if let markers = renderer?.allMarkers, idx >= 0, idx < markers.count {
                let m = markers[idx]
                if m.isBookmark {
                    renderer?.removeBookmark(at: m.time, label: m.label)
                    buildQueueButtons()
                    redrawSoon()
                }
            }
        case .timeline:
            guard durationSeconds() != nil else { return nil }
            scrubbing = true
            scrubFraction = timelineFraction()
            redrawSoon()
        }
        return nil
    }

    // LMB release: finish timeline dragging
    func mouseUp() -> UIAction? {
        guard scrubbing else { return nil }
        scrubbing = false
        markActivity()
        redrawSoon()
        return .seekFraction(scrubFraction)
    }

    func markActivity() {
        lastActivity = CACurrentMediaTime()
    }

    func wakeFromClick() {
        lastActivity = CACurrentMediaTime()
        if !active && renderer?.passthrough?.active != true {
            show()
        }
    }

    func redrawSoon() {
        lastRedraw = 0
    }

    func refreshControls() {
        switch mode {
        case .controls: buildControlButtons()
        case .queue: buildQueueButtons()
        case .format: buildFormatButtons()
        case .picker: buildPickerButtons()
        }
        redrawSoon()
    }

    // MARK: - Drawing

    private func durationSeconds() -> Double? {
        guard let d = renderer?.video?.player.currentItem?.duration,
              d.isNumeric, d.seconds > 0 else { return nil }
        return d.seconds
    }

    // Fraction of the duration under the cursor (along the timeline track)
    private func timelineFraction() -> Double {
        guard let b = buttons.first(where: { if case .timeline = $0.action { return true }
                                             return false }) else { return 0 }
        let track = trackRect(in: b.rect)
        let x = cursorU * Double(Self.texW)
        return max(0, min(1, (x - track.minX) / track.width))
    }

    private func trackRect(in rect: CGRect) -> CGRect {
        CGRect(x: rect.minX + 18, y: rect.minY + 12, width: rect.width - 36, height: 12)
    }

    private func timeString(_ t: CMTime) -> String {
        guard t.isNumeric else { return "--:--" }
        return FormatHelpers.formatDuration(t.seconds)
    }

    // The panel is redrawn on the render thread's time budget (up to 30 times
    // a second over the timeline): the 2× Retina bitmap and its graphics context
    // are created once for crisp typography in VR
    private lazy var drawContext: CGContext? = CGContext(
        data: nil, width: Self.pixelW, height: Self.pixelH,
        bitsPerComponent: 8, bytesPerRow: Self.pixelW * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue)
    private lazy var drawGraphicsContext: NSGraphicsContext? =
        drawContext.map { NSGraphicsContext(cgContext: $0, flipped: false) }

    private func redraw() {
        lastRedraw = CACurrentMediaTime()
        lastHovered = hitIndex()

        guard let ctx = drawContext, let graphicsContext = drawGraphicsContext else { return }

        ctx.clear(CGRect(x: 0, y: 0, width: Self.pixelW, height: Self.pixelH))

        ctx.saveGState()
        ctx.scaleBy(x: CGFloat(Self.texScale), y: CGFloat(Self.texScale))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext

        // Panel hidden: draw only the OSD / video banner / subtitle plates on a transparent background
        if !active {
            drawOSDIfNeeded(ctx)
            drawSubtitleIfNeeded(ctx)
            NSGraphicsContext.restoreGraphicsState()
            ctx.restoreGState()
            upload(ctx)
            return
        }

        let bgRect = CGRect(x: Self.centerX + 4, y: 4, width: Double(Self.centerW) - 8, height: Double(Self.texH) - 8)
        let bgPath = CGPath(roundedRect: bgRect, cornerWidth: 26, cornerHeight: 26, transform: nil)
        ctx.addPath(bgPath)
        ctx.setFillColor(CGColor(red: 0.05, green: 0.07, blue: 0.12, alpha: 0.90))
        ctx.fillPath()
        ctx.addPath(bgPath)
        ctx.setStrokeColor(CGColor(red: 0.45, green: 0.56, blue: 0.78, alpha: 0.30))
        ctx.setLineWidth(1.5)
        ctx.strokePath()

        if showsSideTagColumns {
            drawSideTagColumnsChrome(ctx)
        }

        // Subtle header divider in controls mode
        if mode == .controls {
            ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.08))
            ctx.fill(CGRect(x: Self.centerX + 24, y: 432, width: Double(Self.centerW) - 48, height: 1.5))
        }

        // Hover star preview (hovering star 4 highlights stars 1..4)
        var hoveredStarLimit = 0
        if lastHovered >= 0, lastHovered < buttons.count,
           case .star(let hs) = buttons[lastHovered].style {
            hoveredStarLimit = hs
        }

        for (i, b) in buttons.enumerated() {
            let hovered = i == lastHovered
            if case .timeline = b.action {
                drawTimeline(ctx, rect: b.rect, showPreview: hovered || scrubbing)
                continue
            }
            let btnPath = CGPath(roundedRect: b.rect, cornerWidth: 14, cornerHeight: 14, transform: nil)
            ctx.addPath(btnPath)
            var strokeColor = CGColor(red: 1, green: 1, blue: 1, alpha: 0.09)
            var textColor = NSColor.white

            switch b.style {
            case .star(let starIdx):
                let starPreview = hoveredStarLimit > 0 && starIdx <= hoveredStarLimit
                if hovered || starPreview {
                    ctx.setFillColor(CGColor(red: 0.28, green: 0.24, blue: 0.10, alpha: 0.96))
                    strokeColor = CGColor(red: 0.98, green: 0.80, blue: 0.18, alpha: 0.85)
                    textColor = NSColor(calibratedRed: 0.99, green: 0.88, blue: 0.28, alpha: 1.0)
                } else if b.highlighted {
                    ctx.setFillColor(CGColor(red: 0.20, green: 0.18, blue: 0.10, alpha: 0.94))
                    strokeColor = CGColor(red: 0.98, green: 0.78, blue: 0.14, alpha: 0.50)
                    textColor = NSColor(calibratedRed: 0.98, green: 0.80, blue: 0.15, alpha: 1.0)
                } else {
                    ctx.setFillColor(CGColor(red: 0.14, green: 0.16, blue: 0.22, alpha: 0.92))
                    textColor = NSColor(calibratedWhite: 0.62, alpha: 1.0)
                }
            case .favorite:
                if hovered {
                    ctx.setFillColor(CGColor(red: 0.55, green: 0.18, blue: 0.28, alpha: 0.95))
                    strokeColor = CGColor(red: 0.98, green: 0.45, blue: 0.58, alpha: 0.8)
                } else if b.highlighted {
                    ctx.setFillColor(CGColor(red: 0.42, green: 0.14, blue: 0.22, alpha: 0.94))
                    strokeColor = CGColor(red: 0.96, green: 0.35, blue: 0.50, alpha: 0.55)
                } else {
                    ctx.setFillColor(CGColor(red: 0.14, green: 0.16, blue: 0.22, alpha: 0.92))
                }
            case .tag(let selected):
                if selected {
                    if hovered {
                        ctx.setFillColor(CGColor(red: 0.15, green: 0.54, blue: 0.46, alpha: 0.98))
                        strokeColor = CGColor(red: 0.46, green: 0.98, blue: 0.82, alpha: 0.92)
                    } else {
                        ctx.setFillColor(CGColor(red: 0.11, green: 0.42, blue: 0.36, alpha: 0.95))
                        strokeColor = CGColor(red: 0.30, green: 0.88, blue: 0.72, alpha: 0.72)
                    }
                    textColor = NSColor(calibratedRed: 0.90, green: 1.0, blue: 0.96, alpha: 1.0)
                } else if hovered {
                    ctx.setFillColor(CGColor(red: 0.26, green: 0.35, blue: 0.78, alpha: 0.96))
                    strokeColor = CGColor(red: 0.58, green: 0.70, blue: 1.0, alpha: 0.75)
                } else {
                    ctx.setFillColor(CGColor(red: 0.13, green: 0.16, blue: 0.23, alpha: 0.94))
                    textColor = NSColor(calibratedWhite: 0.90, alpha: 1.0)
                }
            case .primary:
                if hovered {
                    ctx.setFillColor(CGColor(red: 0.34, green: 0.48, blue: 0.98, alpha: 0.98))
                    strokeColor = CGColor(red: 0.65, green: 0.78, blue: 1.0, alpha: 0.8)
                } else {
                    ctx.setFillColor(CGColor(red: 0.22, green: 0.34, blue: 0.78, alpha: 0.96))
                    strokeColor = CGColor(red: 0.45, green: 0.60, blue: 1.0, alpha: 0.45)
                }
            case .accent:
                if hovered {
                    ctx.setFillColor(CGColor(red: 0.14, green: 0.56, blue: 0.66, alpha: 0.98))
                    strokeColor = CGColor(red: 0.45, green: 0.88, blue: 0.96, alpha: 0.8)
                } else {
                    ctx.setFillColor(CGColor(red: 0.10, green: 0.36, blue: 0.44, alpha: 0.94))
                    strokeColor = CGColor(red: 0.25, green: 0.72, blue: 0.82, alpha: 0.42)
                }
            case .danger:
                if hovered {
                    ctx.setFillColor(CGColor(red: 0.72, green: 0.20, blue: 0.26, alpha: 0.98))
                    strokeColor = CGColor(red: 1.0, green: 0.50, blue: 0.55, alpha: 0.8)
                } else {
                    ctx.setFillColor(CGColor(red: 0.42, green: 0.14, blue: 0.18, alpha: 0.92))
                    strokeColor = CGColor(red: 0.85, green: 0.30, blue: 0.36, alpha: 0.40)
                }
            case .normal:
                if hovered {
                    ctx.setFillColor(CGColor(red: 0.31, green: 0.40, blue: 0.92, alpha: 0.96))
                    strokeColor = CGColor(red: 0.60, green: 0.72, blue: 1.0, alpha: 0.75)
                } else if b.highlighted {
                    ctx.setFillColor(CGColor(red: 0.18, green: 0.27, blue: 0.48, alpha: 0.95))
                    strokeColor = CGColor(red: 0.38, green: 0.56, blue: 0.96, alpha: 0.55)
                } else {
                    ctx.setFillColor(CGColor(red: 0.14, green: 0.17, blue: 0.24, alpha: 0.94))
                }
            }
            ctx.fillPath()
            ctx.addPath(btnPath)
            ctx.setStrokeColor(strokeColor)
            ctx.setLineWidth(1.2)
            ctx.strokePath()

            if case .pickerEntry(let idx) = b.action,
               idx >= 0, idx < pickerEntries.count,
               !pickerEntries[idx].isDir {
                drawVideoRow(ctx, rect: b.rect, entry: pickerEntries[idx])
                continue
            }
            let fontSize: CGFloat
            if case .tag = b.style {
                fontSize = 21
            } else {
                switch mode {
                case .picker: fontSize = 26
                case .format: fontSize = 21
                case .queue: fontSize = 21
                case .controls:
                    switch b.style {
                    case .star: fontSize = 29
                    case .favorite: fontSize = 24
                    default: fontSize = 24
                    }
                }
            }
            let labelText: String
            if case .star(let s) = b.style, hoveredStarLimit > 0 && s <= hoveredStarLimit {
                labelText = "★"
            } else {
                labelText = b.label()
            }
            drawText(labelText, in: b.rect, size: fontSize, color: textColor,
                     centered: mode != .picker || !isEntryButton(b))
        }

        // "Format" submenu row labels
        if mode == .format {
            for label in formatLabels {
                drawText(label.text(), in: label.rect, size: 23,
                         color: NSColor(white: 0.84, alpha: 1), centered: false)
            }
        }

        // Header at the top
        let topRect = CGRect(x: Self.centerX + 24, y: Double(Self.texH) - 68, width: Double(Self.centerW) - 48, height: 48)
        switch mode {
        case .controls:
            let headerLeft = CGRect(x: Self.centerX + 24, y: 440, width: 465, height: 50)
            if let player = renderer?.video?.player, let item = player.currentItem {
                let progress = "\(timeString(player.currentTime())) / \(timeString(item.duration))"
                let title = renderer?.currentTitle.map { String($0.prefix(24)) } ?? ""
                drawText("\(progress)  ·  \(title)", in: headerLeft, size: 23,
                         color: NSColor(calibratedRed: 0.93, green: 0.96, blue: 1.0, alpha: 1.0),
                         centered: false)
            } else {
                drawText("No file open", in: headerLeft, size: 25, color: NSColor(white: 0.7, alpha: 1), centered: false)
            }
        case .picker:
            let path = pickerDir.path
            let shown = path.count > 52 ? "…" + path.suffix(51) : path
            drawText(loading ? "Reading… " + shown : shown,
                     in: topRect, size: 26, color: NSColor(white: 0.80, alpha: 1))
        case .format:
            drawText("Playback, OLED & Comfort", in: topRect, size: 28,
                     color: NSColor(white: 0.94, alpha: 1))
        case .queue:
            let hasPl = !(renderer?.playlist.isEmpty ?? true)
            let header = hasPl
                ? "Queue (\(max(1, (renderer?.playlistIndex ?? 0) + 1)) / \(renderer?.playlist.count ?? 0))"
                : "Chapters & Bookmarks"
            drawText(header, in: topRect, size: 30, color: NSColor(white: 0.94, alpha: 1))
        }

        drawOSDIfNeeded(ctx)

        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
        upload(ctx)
    }

    private func drawSideTagColumnsChrome(_ ctx: CGContext) {
        for wingRect in [Self.leftWingRect, Self.rightWingRect] {
            let path = CGPath(roundedRect: wingRect, cornerWidth: 24, cornerHeight: 24, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(CGColor(red: 0.05, green: 0.07, blue: 0.12, alpha: 0.90))
            ctx.fillPath()
            ctx.addPath(path)
            ctx.setStrokeColor(CGColor(red: 0.45, green: 0.56, blue: 0.78, alpha: 0.30))
            ctx.setLineWidth(1.5)
            ctx.strokePath()
        }

        let padX = 12.0
        let innerW = Self.wingCardW - 2 * padX
        let leftInnerX = Self.leftWingRect.minX + padX
        let rightInnerX = Self.rightWingRect.minX + padX

        ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.08))
        ctx.fill(CGRect(x: leftInnerX, y: 432, width: innerW, height: 1.5))
        ctx.fill(CGRect(x: rightInnerX, y: 432, width: innerW, height: 1.5))

        let url = renderer?.video?.url
        let allTags = LibraryFeedbackStore.availableCatalogTags(for: url, playlist: renderer?.playlist ?? [])
        let selCount = url.map { LibraryFeedbackStore.tags(for: $0).count } ?? 0

        let leftHeader = CGRect(x: leftInnerX, y: 440, width: innerW, height: 50)
        let leftTitle = selCount > 0 ? "🏷 Tags (\(selCount))" : "🏷 Tags"
        let leftColor = selCount > 0
            ? NSColor(calibratedRed: 0.48, green: 0.96, blue: 0.80, alpha: 1.0)
            : NSColor(calibratedWhite: 0.93, alpha: 1.0)
        drawText(leftTitle, in: leftHeader, size: 22, color: leftColor)

        let rightHeader = CGRect(x: rightInnerX, y: 440, width: innerW, height: 50)
        let rightTitle: String
        if allTags.count > Self.singlePageMaxTags {
            let totalPages = (allTags.count + Self.paginatedTagsPerPage - 1) / Self.paginatedTagsPerPage
            rightTitle = "Page \(min(totalPages, tagPage + 1)) / \(totalPages)"
        } else if !allTags.isEmpty {
            rightTitle = "Top \(allTags.count) Tags"
        } else {
            rightTitle = "Catalog"
        }
        drawText(rightTitle, in: rightHeader, size: 20,
                 color: NSColor(calibratedRed: 0.72, green: 0.82, blue: 0.96, alpha: 1.0))

        if allTags.isEmpty {
            drawText("No catalog tags",
                     in: CGRect(x: leftInnerX, y: 230, width: innerW, height: 32),
                     size: 19, color: NSColor(calibratedWhite: 0.60, alpha: 1.0))
            drawText("synced yet",
                     in: CGRect(x: leftInnerX, y: 200, width: innerW, height: 28),
                     size: 17, color: NSColor(calibratedWhite: 0.45, alpha: 1.0))
            drawText("Open from Library",
                     in: CGRect(x: rightInnerX, y: 230, width: innerW, height: 32),
                     size: 18, color: NSColor(calibratedWhite: 0.60, alpha: 1.0))
            drawText("to load top tags",
                     in: CGRect(x: rightInnerX, y: 200, width: innerW, height: 28),
                     size: 17, color: NSColor(calibratedWhite: 0.45, alpha: 1.0))
        }
    }

    private func drawTimeline(_ ctx: CGContext, rect: CGRect, showPreview: Bool) {
        let track = trackRect(in: rect)
        ctx.addPath(CGPath(roundedRect: track, cornerWidth: 6, cornerHeight: 6, transform: nil))
        ctx.setFillColor(CGColor(red: 0.30, green: 0.32, blue: 0.38, alpha: 0.95))
        ctx.fillPath()

        guard let dur = durationSeconds(), let player = renderer?.video?.player else { return }
        let current = player.currentTime().seconds
        let played = scrubbing
            ? scrubFraction
            : max(0, min(1, (current.isFinite ? current : 0) / dur))

        if played > 0 {
            let fill = CGRect(x: track.minX, y: track.minY,
                              width: track.width * played, height: track.height)
            ctx.addPath(CGPath(roundedRect: fill, cornerWidth: 6, cornerHeight: 6, transform: nil))
            ctx.setFillColor(CGColor(red: 0.36, green: 0.42, blue: 0.95, alpha: 1))
            ctx.fillPath()
        }

        // A-B Loop range highlight
        if let a = renderer?.loopA {
            let fa = max(0, min(1, a / dur))
            let ax = track.minX + track.width * fa
            if let b = renderer?.loopB, b > a {
                let fb = max(0, min(1, b / dur))
                let bx = track.minX + track.width * fb
                let loopRect = CGRect(x: ax, y: track.minY - 2, width: max(4, bx - ax), height: track.height + 4)
                ctx.setFillColor(CGColor(red: 0.16, green: 0.82, blue: 0.72, alpha: 0.55))
                ctx.fill(loopRect)
                ctx.setFillColor(CGColor(red: 0.2, green: 0.95, blue: 0.85, alpha: 1))
                ctx.fill(CGRect(x: bx - 2, y: track.minY - 6, width: 4, height: track.height + 12))
            }
            ctx.setFillColor(CGColor(red: 0.2, green: 0.95, blue: 0.85, alpha: 1))
            ctx.fill(CGRect(x: ax - 2, y: track.minY - 6, width: 4, height: track.height + 12))
        }

        // Chapters (amber) and Bookmarks (pink) ticks
        if let markers = renderer?.allMarkers {
            for m in markers {
                let mf = max(0, min(1, m.time / dur))
                let mx = track.minX + track.width * mf
                if m.isBookmark {
                    ctx.setFillColor(CGColor(red: 0.96, green: 0.35, blue: 0.65, alpha: 1))
                } else {
                    ctx.setFillColor(CGColor(red: 0.98, green: 0.75, blue: 0.20, alpha: 1))
                }
                ctx.fill(CGRect(x: mx - 2, y: track.minY - 5, width: 4, height: track.height + 10))
            }
        }

        let knobX = track.minX + track.width * played
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: knobX - 14, y: track.midY - 14, width: 28, height: 28))

        // Time plate + live thumbnail preview at the cursor position
        if showPreview {
            let f = scrubbing ? scrubFraction : timelineFraction()
            let targetSec = dur * f
            requestTimelinePreview(at: targetSec, duration: dur)
            var text = timeString(CMTime(seconds: targetSec, preferredTimescale: 600))
            if let near = renderer?.allMarkers.min(by: { abs($0.time - targetSec) < abs($1.time - targetSec) }),
               abs(near.time - targetSec) <= max(5.0, dur * 0.02) {
                text += " · \(String(near.label.prefix(18)))"
            }
            let plateW = text.count > 8 ? 280.0 : 150.0
            let plateH = 34.0
            let cx = min(max(track.minX + track.width * f, rect.minX + plateW / 2),
                         rect.maxX - plateW / 2)
            let plate = CGRect(x: cx - plateW / 2, y: rect.maxY - plateH,
                               width: plateW, height: plateH)
            if let thumb = previewThumb, previewThumbURL == renderer?.video?.url {
                let tw = 148.0, th = 84.0
                let tx = min(max(cx - tw / 2, rect.minX), rect.maxX - tw)
                let thumbBox = CGRect(x: tx, y: plate.maxY + 6, width: tw, height: th)
                ctx.saveGState()
                let tPath = CGPath(roundedRect: thumbBox, cornerWidth: 10, cornerHeight: 10, transform: nil)
                ctx.addPath(tPath)
                ctx.clip()
                ctx.draw(thumb, in: thumbBox)
                ctx.restoreGState()
                ctx.addPath(tPath)
                ctx.setStrokeColor(CGColor(red: 0.65, green: 0.78, blue: 1.0, alpha: 0.85))
                ctx.setLineWidth(1.5)
                ctx.strokePath()
            }
            ctx.addPath(CGPath(roundedRect: plate, cornerWidth: 10, cornerHeight: 10, transform: nil))
            ctx.setFillColor(CGColor(red: 0.05, green: 0.06, blue: 0.08, alpha: 0.95))
            ctx.fillPath()
            drawText(text, in: plate, size: 22, color: .white)
        }
    }

    private func requestTimelinePreview(at seconds: Double, duration: Double) {
        guard let url = renderer?.video?.url, url.isFileURL, duration > 0 else { return }
        let bucket = Int((seconds / max(1.0, duration / 120.0)).rounded())
        if previewThumbURL != url {
            previewThumbURL = url
            previewThumb = nil
            previewThumbBucket = -1
        }
        guard bucket != previewThumbBucket else { return }
        previewThumbBucket = bucket
        previewThumbTask?.cancel()
        let isSBS = renderer?.config.stereo == .sbs
        previewThumbTask = Task.detached(priority: .utility) { [weak self] in
            let asset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 320, height: 180)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 1.0, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 1.0, preferredTimescale: 600)
            let t = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
            guard !Task.isCancelled, let rawImg = try? await gen.image(at: t).image else { return }
            let finalImg: CGImage
            if isSBS && rawImg.width > rawImg.height {
                finalImg = rawImg.cropping(to: CGRect(x: 0, y: 0, width: rawImg.width / 2, height: rawImg.height)) ?? rawImg
            } else {
                finalImg = rawImg
            }
            await MainActor.run { [weak self] in
                guard let self, self.previewThumbURL == url, !Task.isCancelled else { return }
                self.previewThumb = finalImg
                self.redrawSoon()
            }
        }
    }

    private func drawSubtitleIfNeeded(_ ctx: CGContext) {
        guard let text = subtitleText, !text.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 28, weight: .semibold),
        ]
        let lines = text.components(separatedBy: "\n").prefix(2)
        let joined = lines.joined(separator: "\n")
        let sz = (joined as NSString).boundingRect(
            with: CGSize(width: Double(Self.centerW) - 120, height: 110),
            options: [.usesLineFragmentOrigin], attributes: attrs).size
        let boxW = min(Double(Self.centerW) - 80, max(280.0, Double(sz.width) + 48))
        let boxH = max(54.0, Double(sz.height) + 24)
        let rect = CGRect(x: (Double(Self.texW) - boxW) / 2, y: 20, width: boxW, height: boxH)
        let path = CGPath(roundedRect: rect, cornerWidth: 16, cornerHeight: 16, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(CGColor(red: 0.03, green: 0.04, blue: 0.08, alpha: 0.82))
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.14))
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        let pStyle = NSMutableParagraphStyle()
        pStyle.alignment = .center
        pStyle.lineSpacing = 3
        let drawAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 28, weight: .semibold),
            .foregroundColor: NSColor.white,
            .paragraphStyle: pStyle,
        ]
        let str = NSAttributedString(string: joined, attributes: drawAttrs)
        let drawRect = CGRect(x: rect.minX + 16, y: rect.midY - sz.height / 2, width: rect.width - 32, height: sz.height + 6)
        str.draw(in: drawRect)
    }

    // Video file row in the list: thumbnail, name, duration and resolution,
    // a "where you left off" progress strip over the thumbnail
    private func drawVideoRow(_ ctx: CGContext, rect: CGRect, entry: PickerEntry) {
        metaCache.request(entry.url)
        let meta = metaCache.meta(for: entry.url)

        let thumbRect = CGRect(x: rect.minX + 5, y: rect.minY + 4,
                               width: 82, height: rect.height - 8)
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: thumbRect, cornerWidth: 6, cornerHeight: 6, transform: nil))
        ctx.clip()
        if let thumb = meta?.thumb {
            ctx.draw(thumb, in: thumbRect)
        } else {
            ctx.setFillColor(CGColor(gray: 0.12, alpha: 1))
            ctx.fill(thumbRect)
            drawText("🎬", in: thumbRect, size: 22, color: .white)
        }
        if let pos = ResumeStore.position(for: entry.url),
           let d = meta?.durationS, d > 0 {
            let frac = max(0, min(1, pos / d))
            ctx.setFillColor(CGColor(red: 0.36, green: 0.42, blue: 0.95, alpha: 1))
            ctx.fill(CGRect(x: thumbRect.minX, y: thumbRect.minY,
                            width: thumbRect.width * frac, height: 4))
        }
        ctx.restoreGState()

        let textX = rect.minX + 100
        let isCurrent = entry.url.path == currentFile?.path
        let isWatched = WatchedStore.isWatched(entry.url)
        let isFav = LibraryFeedbackStore.isFavorite(for: entry.url)
        let prefix = (isCurrent ? "▶ " : "") + (isFav ? "❤️ " : "") + (isWatched ? "✓ " : "")
        let name = prefix + String(entry.name.prefix(48))
        drawText(name,
                 in: CGRect(x: textX, y: rect.midY - 2,
                            width: rect.maxX - 8 - textX, height: rect.height / 2 - 2),
                 size: 23, color: .white, centered: false)

        var info: [String] = []
        if let d = meta?.durationS, d.isFinite, d > 0 {
            info.append(timeString(CMTime(seconds: d, preferredTimescale: 600)))
        }
        if let dims = meta?.dims, dims.width > 0 {
            info.append("\(Int(dims.width))×\(Int(dims.height))")
        }
        if !info.isEmpty {
            drawText(info.joined(separator: " · "),
                     in: CGRect(x: textX, y: rect.minY + 2,
                                width: rect.maxX - 8 - textX, height: rect.height / 2 - 4),
                     size: 18, color: NSColor(white: 0.62, alpha: 1), centered: false)
        }
    }

    private func drawOSDIfNeeded(_ ctx: CGContext) {
        let now = CACurrentMediaTime()
        guard now < osdUntil else { return }
        let fadeWindow = max(0.05, osdUntil - osdFadeStart)
        let alpha = now < osdFadeStart ? 1.0 : max(0.0, min(1.0, (osdUntil - now) / fadeWindow))
        guard alpha > 0.01 else { return }

        ctx.saveGState()
        let needsTransparencyLayer = alpha < 0.99
        if needsTransparencyLayer {
            ctx.setAlpha(CGFloat(alpha))
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        }

        if let b = bannerInfo {
            let cardW = 860.0, cardH = 114.0
            let rect = CGRect(x: (Double(Self.texW) - cardW) / 2, y: Double(Self.texH) - cardH - 16,
                              width: cardW, height: cardH)
            let cardPath = CGPath(roundedRect: rect, cornerWidth: 22, cornerHeight: 22, transform: nil)
            ctx.addPath(cardPath)
            ctx.setFillColor(CGColor(red: 0.05, green: 0.07, blue: 0.13, alpha: 0.92))
            ctx.fillPath()
            ctx.addPath(cardPath)
            ctx.setStrokeColor(CGColor(red: 0.42, green: 0.62, blue: 0.98, alpha: 0.55))
            ctx.setLineWidth(1.8)
            ctx.strokePath()

            // State badge pill
            let badgeW = 148.0, badgeH = 38.0
            let badgeRect = CGRect(x: rect.minX + 18, y: rect.maxY - badgeH - 16, width: badgeW, height: badgeH)
            let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: 12, cornerHeight: 12, transform: nil)
            ctx.addPath(badgePath)
            if b.isPaused {
                ctx.setFillColor(CGColor(red: 0.85, green: 0.52, blue: 0.08, alpha: 0.95))
            } else {
                ctx.setFillColor(CGColor(red: 0.22, green: 0.44, blue: 0.94, alpha: 0.95))
            }
            ctx.fillPath()
            drawText(b.isPaused ? "❚❚ PAUSE" : "▶ PLAY", in: badgeRect, size: 21, color: .white)

            // Video title
            let titleRect = CGRect(x: badgeRect.maxX + 12, y: rect.maxY - 56,
                                   width: rect.maxX - badgeRect.maxX - 28, height: 42)
            drawText(b.title, in: titleRect, size: 26, color: .white, centered: false)

            // Second row: Duration / Position + Rating (if present) + Favorite (if present)
            var metaParts: [String] = []
            if let dur = b.duration, dur.isFinite, dur > 0 {
                let durStr = timeString(CMTime(seconds: dur, preferredTimescale: 600))
                if let pos = b.position, pos.isFinite, pos > 1 {
                    let posStr = timeString(CMTime(seconds: pos, preferredTimescale: 600))
                    metaParts.append("\(posStr) / \(durStr)")
                } else {
                    metaParts.append("Duration \(durStr)")
                }
            } else {
                metaParts.append("Duration --:--")
            }
            if let sub = b.subtitle, !sub.isEmpty {
                metaParts.append(sub)
            }
            let metaLeft = CGRect(x: rect.minX + 18, y: rect.minY + 14, width: 520, height: 36)
            drawText(metaParts.joined(separator: "  ·  "), in: metaLeft, size: 22,
                     color: NSColor(calibratedRed: 0.75, green: 0.86, blue: 1.0, alpha: 1.0), centered: false)

            if b.rating > 0 || b.favorite {
                let stars = b.rating > 0
                    ? String(repeating: "★", count: b.rating) + String(repeating: "☆", count: max(0, 5 - b.rating))
                    : ""
                let favStr = b.favorite ? (stars.isEmpty ? "❤️ Favorite" : "  ❤️") : ""
                let rateRect = CGRect(x: rect.maxX - 310, y: rect.minY + 14, width: 292, height: 36)
                drawText(stars + favStr, in: rateRect, size: 24,
                         color: b.rating > 0
                            ? NSColor(calibratedRed: 0.99, green: 0.82, blue: 0.18, alpha: 1.0)
                            : NSColor(calibratedRed: 0.98, green: 0.45, blue: 0.58, alpha: 1.0),
                         centered: true)
            }
        } else if let text = osdText {
            // The plate adapts to the text; very long text gets a smaller font
            var fontSize = 32.0
            var textW = Double(NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold)]).size().width)
            let maxTextW = Double(Self.centerW) - 88
            if textW > maxTextW {
                fontSize *= maxTextW / textW
                textW = maxTextW
            }
            let w = max(440.0, textW + 52), h = 72.0
            let rect = CGRect(x: (Double(Self.texW) - w) / 2, y: Double(Self.texH) - h - 14, width: w, height: h)
            let platePath = CGPath(roundedRect: rect, cornerWidth: 20, cornerHeight: 20, transform: nil)
            ctx.addPath(platePath)
            ctx.setFillColor(CGColor(red: 0.05, green: 0.07, blue: 0.12, alpha: 0.92))
            ctx.fillPath()
            ctx.addPath(platePath)
            ctx.setStrokeColor(CGColor(red: 0.45, green: 0.58, blue: 0.88, alpha: 0.45))
            ctx.setLineWidth(1.5)
            ctx.strokePath()
            drawText(text, in: rect, size: fontSize, color: .white)
        }

        if needsTransparencyLayer {
            ctx.endTransparencyLayer()
        }
        ctx.restoreGState()
    }

    private func upload(_ ctx: CGContext) {
        if let data = ctx.data {
            texture.replace(
                region: MTLRegionMake2D(0, 0, Self.pixelW, Self.pixelH), mipmapLevel: 0,
                withBytes: data, bytesPerRow: Self.pixelW * 4)
            needsMipmapGen = true
        }
    }

    private func isEntryButton(_ b: Button) -> Bool {
        if case .pickerEntry = b.action { return true }
        return false
    }

    private func drawText(_ s: String, in rect: CGRect, size: CGFloat, color: NSColor,
                          centered: Bool = true) {
        var fontSize = size
        let maxW = max(20, rect.width - (centered ? 12 : 24))
        var attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: color,
        ]
        var sz = (s as NSString).size(withAttributes: attrs)
        if sz.width > maxW && fontSize > 13 {
            fontSize = max(13, fontSize * (maxW / sz.width))
            attrs[.font] = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
            sz = (s as NSString).size(withAttributes: attrs)
        }
        let str = NSAttributedString(string: s, attributes: attrs)
        let x = centered ? rect.midX - sz.width / 2 : rect.minX + 18
        str.draw(at: CGPoint(x: x, y: rect.midY - sz.height / 2))
    }
}
