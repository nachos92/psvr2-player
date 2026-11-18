// Desktop monitor remote-control window: holds keyboard focus so system dialogs
// stay visible outside the headset, and provides large-print status + controls.

import AppKit
import AVFoundation

final class RemoteControlWindow {
    let window: NSWindow
    private var controlValues: [String: NSTextField] = [:]
    private var fnModeButton: NSButton?
    private var remotePlayButton: NSButton?
    private var remotePassthroughButton: NSButton?
    private var remoteFavButton: NSButton?
    private var remoteStarButtons: [NSButton] = []
    private var closeObserver: NSObjectProtocol?

    var onPrev: (() -> Void)?
    var onNext: (() -> Void)?
    var onUIAction: ((UIAction) -> Void)?
    var onTogglePassthrough: (() -> Void)?
    var onToggleAudio: (() -> Void)?
    var onStop: (() -> Void)?
    var onRate: ((Int) -> Void)?
    var onToggleFavorite: (() -> Void)?
    var onCamZoom: (() -> Void)?
    var onToggleFnMode: (() -> Void)?

    init?(screen: NSScreen) {
        let vis = screen.visibleFrame
        let size = NSSize(width: min(860, max(680, vis.width - 40)),
                          height: min(670, max(560, vis.height - 40)))
        let frame = NSRect(
            x: vis.minX + max(0, (vis.width - size.width) / 2),
            y: vis.minY + max(0, (vis.height - size.height) / 2),
            width: size.width, height: size.height)

        let win = NSWindow(
            contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false, screen: screen)
        win.title = "GAV PSVR2 Player — Remote"
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = NSColor(calibratedRed: 0.055, green: 0.075, blue: 0.125, alpha: 1.0)
        win.isReleasedWhenClosed = false
        guard let content = win.contentView else { return nil }
        content.wantsLayer = true
        self.window = win

        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main) { _ in
            NSApp.terminate(nil)
        }

        buildLayout(in: content)
        win.makeKeyAndOrderFront(nil)
    }

    func cleanup() {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
    }

    private func buildLayout(in content: NSView) {
        func makeLabel(_ s: String, size: CGFloat = 15, color: NSColor = .white,
                       weight: NSFont.Weight = .regular, mono: Bool = false) -> NSTextField {
            let l = NSTextField(labelWithString: s)
            l.font = mono
                ? .monospacedDigitSystemFont(ofSize: size, weight: weight)
                : .systemFont(ofSize: size, weight: weight)
            l.textColor = color
            return l
        }

        func makeCard(bg: NSColor = NSColor(calibratedRed: 0.10, green: 0.13, blue: 0.21, alpha: 1.0),
                      border: NSColor = NSColor(calibratedRed: 0.35, green: 0.45, blue: 0.65, alpha: 0.35)) -> NSView {
            let v = NSView()
            v.wantsLayer = true
            v.layer?.backgroundColor = bg.cgColor
            v.layer?.cornerRadius = 12
            v.layer?.borderWidth = 1.2
            v.layer?.borderColor = border.cgColor
            return v
        }

        func makeActionButton(_ title: String, action: Selector, tag: Int = 0,
                              tint: NSColor? = nil) -> NSButton {
            let btn = NSButton(title: title, target: self, action: action)
            btn.bezelStyle = .rounded
            btn.controlSize = .large
            btn.font = .systemFont(ofSize: 15, weight: .semibold)
            btn.tag = tag
            if let tint {
                btn.bezelColor = tint
            }
            btn.heightAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
            return btn
        }

        // 1. Hero "Now Playing" Card
        let heroCard = makeCard(
            bg: NSColor(calibratedRed: 0.09, green: 0.125, blue: 0.22, alpha: 1.0),
            border: NSColor(calibratedRed: 0.36, green: 0.56, blue: 0.96, alpha: 0.55))
        let heroTitle = makeLabel("No file open", size: 22, color: .white, weight: .bold)
        heroTitle.lineBreakMode = .byTruncatingMiddle
        heroTitle.maximumNumberOfLines = 1
        controlValues["heroTitle"] = heroTitle

        let heroPos = makeLabel("—", size: 19,
                                color: NSColor(calibratedRed: 0.48, green: 0.84, blue: 1.0, alpha: 1.0),
                                weight: .bold, mono: true)
        controlValues["heroPos"] = heroPos

        let heroRating = makeLabel("", size: 18,
                                   color: NSColor(calibratedRed: 0.99, green: 0.82, blue: 0.20, alpha: 1.0),
                                   weight: .bold)
        heroRating.alignment = .right
        controlValues["heroRating"] = heroRating

        let heroSubRow = NSStackView(views: [heroPos, heroRating])
        heroSubRow.orientation = .horizontal
        heroSubRow.distribution = .fill
        heroSubRow.spacing = 12
        heroPos.setContentHuggingPriority(.defaultLow, for: .horizontal)
        heroRating.setContentHuggingPriority(.required, for: .horizontal)

        let heroStack = NSStackView(views: [heroTitle, heroSubRow])
        heroStack.orientation = .vertical
        heroStack.alignment = .leading
        heroStack.spacing = 6
        heroStack.translatesAutoresizingMaskIntoConstraints = false
        heroCard.addSubview(heroStack)
        NSLayoutConstraint.activate([
            heroStack.topAnchor.constraint(equalTo: heroCard.topAnchor, constant: 14),
            heroStack.bottomAnchor.constraint(equalTo: heroCard.bottomAnchor, constant: -14),
            heroStack.leadingAnchor.constraint(equalTo: heroCard.leadingAnchor, constant: 18),
            heroStack.trailingAnchor.constraint(equalTo: heroCard.trailingAnchor, constant: -18),
            heroSubRow.widthAnchor.constraint(equalTo: heroStack.widthAnchor),
        ])

        // 2. Action Toolbar
        let playBtn = makeActionButton("⏯ Play/Pause", action: #selector(remotePlayPause),
                                       tint: NSColor(calibratedRed: 0.24, green: 0.42, blue: 0.92, alpha: 1.0))
        remotePlayButton = playBtn
        let stopBtn = makeActionButton("⏹ Stop", action: #selector(remoteStop),
                                       tint: NSColor(calibratedRed: 0.65, green: 0.18, blue: 0.24, alpha: 1.0))
        let barRow1 = NSStackView(views: [
            makeActionButton("⏮ Prev", action: #selector(remotePrev)),
            makeActionButton("−15s", action: #selector(remoteSeekBack)),
            playBtn,
            makeActionButton("+15s", action: #selector(remoteSeekFwd)),
            makeActionButton("⏭ Next", action: #selector(remoteNext)),
            stopBtn,
        ])
        barRow1.orientation = .horizontal
        barRow1.spacing = 8
        barRow1.distribution = .fillEqually

        let ptBtn = makeActionButton("👁 Passthrough", action: #selector(remoteTogglePassthrough),
                                     tint: NSColor(calibratedRed: 0.14, green: 0.48, blue: 0.56, alpha: 1.0))
        remotePassthroughButton = ptBtn
        let fnBtn = makeActionButton(FnButtonModeStore.current.shortLabel, action: #selector(remoteToggleFnMode))
        fnModeButton = fnBtn
        let barRow2 = NSStackView(views: [
            makeActionButton("🎯 Recenter", action: #selector(remoteRecenter)),
            ptBtn,
            makeActionButton("🔍 Cam Zoom", action: #selector(remoteCamZoom)),
            makeActionButton("🎧 Audio", action: #selector(remoteToggleAudio)),
            fnBtn,
        ])
        barRow2.orientation = .horizontal
        barRow2.spacing = 8
        barRow2.distribution = .fillEqually

        for s in 1...5 {
            let starBtn = makeActionButton("☆ \(s)", action: #selector(remoteRate(_:)), tag: s)
            remoteStarButtons.append(starBtn)
        }
        let favBtn = makeActionButton("🤍 Fav", action: #selector(remoteToggleFavorite))
        remoteFavButton = favBtn
        let barRow3 = NSStackView(views: remoteStarButtons + [favBtn])
        barRow3.orientation = .horizontal
        barRow3.spacing = 8
        barRow3.distribution = .fillEqually

        let toolbar = NSStackView(views: [barRow1, barRow2, barRow3])
        toolbar.orientation = .vertical
        toolbar.spacing = 8
        toolbar.alignment = .leading

        // 3. Status Cards
        func buildInfoCard(title: String, rows: [(name: String, id: String, key: String)]) -> NSView {
            let card = makeCard()
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 8
            stack.translatesAutoresizingMaskIntoConstraints = false

            let header = makeLabel(title, size: 15,
                                   color: NSColor(calibratedRed: 0.58, green: 0.76, blue: 1.0, alpha: 1.0),
                                   weight: .bold)
            stack.addArrangedSubview(header)

            let grid = NSGridView()
            grid.rowSpacing = 7
            grid.columnSpacing = 10
            for r in rows {
                let lbl = makeLabel(r.name, size: 14.5,
                                    color: NSColor(calibratedWhite: 0.72, alpha: 1.0), weight: .medium)
                let val = makeLabel("—", size: 15, color: .white, weight: .semibold, mono: true)
                val.lineBreakMode = .byTruncatingMiddle
                let keyLbl = makeLabel(r.key, size: 13,
                                       color: NSColor(calibratedRed: 0.52, green: 0.60, blue: 0.72, alpha: 1.0),
                                       weight: .medium, mono: true)
                keyLbl.alignment = .right
                grid.addRow(with: [lbl, val, keyLbl])
                controlValues[r.id] = val
            }
            grid.column(at: 0).width = 115
            grid.column(at: 2).xPlacement = .trailing
            stack.addArrangedSubview(grid)
            card.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
                stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
                stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
                stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
                grid.widthAnchor.constraint(equalTo: stack.widthAnchor),
            ])
            return card
        }

        let leftCard = buildInfoCard(title: "PLAYBACK & IMAGE", rows: [
            ("Audio", "audio", "[A]"),
            ("Volume / Speed", "volspeed", "[↑/↓]"),
            ("Projection", "format", "[F / G]"),
            ("Comfort", "comfort", "[Z / X]"),
            ("Loop A-B", "loop", "[L]"),
            ("Queue", "queue", "[Shift+←/→]"),
        ])

        let rightCard = buildInfoCard(title: "HEADSET & PASSTHROUGH", rows: [
            ("Passthrough", "pt", "[Fn / B / Hold Ctrl]"),
            ("Cam Mode", "ptmode", "[M]"),
            ("Cam Zoom/Lum", "ptcam", "[Z · 9/0]"),
            ("Fn Button", "fnmode", ""),
            ("OLED Bright", "bright", "[9 / 0]"),
            ("Tracking", "track", "[R]"),
        ])

        let cardsRow = NSStackView(views: [leftCard, rightCard])
        cardsRow.orientation = .horizontal
        cardsRow.spacing = 12
        cardsRow.distribution = .fillEqually
        cardsRow.alignment = .top

        let footer = makeLabel(
            "Fn: 1×/2× per mode · Hold Full Recenter  |  Hold CTRL (Mac): Peek Cam  |  Space Pause · ←/→ ±15s · 1–5 Rate · Q Quit",
            size: 13.5,
            color: NSColor(calibratedWhite: 0.65, alpha: 1.0),
            weight: .medium)
        footer.lineBreakMode = .byWordWrapping
        footer.maximumNumberOfLines = 2

        let rootStack = NSStackView(views: [heroCard, toolbar, cardsRow, footer])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 14
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            rootStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            rootStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            rootStack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -14),
            heroCard.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            toolbar.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            barRow1.widthAnchor.constraint(equalTo: toolbar.widthAnchor),
            barRow2.widthAnchor.constraint(equalTo: toolbar.widthAnchor),
            barRow3.widthAnchor.constraint(equalTo: toolbar.widthAnchor),
            cardsRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
        ])
    }

    @objc private func remotePrev() { onPrev?() }
    @objc private func remoteNext() { onNext?() }
    @objc private func remotePlayPause() { onUIAction?(.playPause) }
    @objc private func remoteSeekBack() { onUIAction?(.seekBack) }
    @objc private func remoteSeekFwd() { onUIAction?(.seekFwd) }
    @objc private func remoteRecenter() { onUIAction?(.recenter) }
    @objc private func remoteTogglePassthrough() { onTogglePassthrough?() }
    @objc private func remoteToggleAudio() { onToggleAudio?() }
    @objc private func remoteStop() { onStop?() }
    @objc private func remoteRate(_ sender: NSButton) { onRate?(sender.tag) }
    @objc private func remoteToggleFavorite() { onToggleFavorite?() }
    @objc private func remoteCamZoom() { onCamZoom?() }
    @objc private func remoteToggleFnMode() { onToggleFnMode?() }

    func refreshFnModeTitle() {
        let short = FnButtonModeStore.current.shortLabel
        fnModeButton?.title = short
        controlValues["fnmode"]?.stringValue = short
    }

    func updateStatus(renderer r: Renderer) {
        guard !controlValues.isEmpty else { return }
        func set(_ id: String, _ text: String) {
            controlValues[id]?.stringValue = text
        }

        if let v = r.video {
            let title = r.currentTitle ?? v.url.lastPathComponent
            set("heroTitle", title)
            var pos = "--:--", dur = "--:--"
            if let item = v.player.currentItem, item.duration.isNumeric {
                pos = FormatHelpers.formatDuration(v.player.currentTime().seconds)
                dur = FormatHelpers.formatDuration(item.duration.seconds)
            } else if let d = v.durationSeconds, d > 0 {
                pos = FormatHelpers.formatDuration(v.player.currentTime().seconds)
                dur = FormatHelpers.formatDuration(d)
            }
            let paused = v.player.rate == 0
            let stateBadge = r.fullPassthroughActive
                ? "👁 PASSTHROUGH"
                : (r.ctrlPeekActive ? "👁 PEEK \(Int((PeekOpacityStore.current * 100).rounded()))%" : (paused ? "❚❚ PAUSE" : "▶ PLAY"))
            set("heroPos", "\(stateBadge)   \(pos) / \(dur)")
            remotePlayButton?.title = paused ? "▶ Play" : "❚❚ Pause"

            let stars = LibraryFeedbackStore.rating(for: v.url)
            let isFav = LibraryFeedbackStore.isFavorite(for: v.url)
            let starDisp = stars > 0
                ? String(repeating: "★", count: stars) + String(repeating: "☆", count: 5 - stars)
                : "☆☆☆☆☆"
            set("heroRating", "\(starDisp)  \(isFav ? "❤️" : "🤍")")

            for btn in remoteStarButtons {
                let s = btn.tag
                btn.title = s <= stars ? "★ \(s)" : "☆ \(s)"
                btn.bezelColor = s <= stars
                    ? NSColor(calibratedRed: 0.72, green: 0.56, blue: 0.12, alpha: 1.0)
                    : nil
            }
            remoteFavButton?.title = isFav ? "❤️ Fav" : "🤍 Fav"
            remoteFavButton?.bezelColor = isFav
                ? NSColor(calibratedRed: 0.68, green: 0.18, blue: 0.30, alpha: 1.0)
                : nil

            let volTxt = v.deviceVolume().map { "\(Int($0 * 100))%" } ?? "\(Int(v.player.volume * 100))%"
            set("volspeed", "\(volTxt) · \(String(format: "%g×", r.playbackRate))")
        } else {
            set("heroTitle", "File Picker open in headset")
            set("heroPos", (r.passthrough?.active == true) ? "👁 PASSTHROUGH" : "Waiting for video")
            set("heroRating", "")
            remotePlayButton?.title = "⏯ Play/Pause"
            for btn in remoteStarButtons {
                btn.title = "☆ \(btn.tag)"
                btn.bezelColor = nil
            }
            remoteFavButton?.title = "🤍 Fav"
            remoteFavButton?.bezelColor = nil
            set("volspeed", String(format: "— · %g×", r.playbackRate))
        }

        set("audio", AudioTargetStore.current.label)

        let cfg = r.config
        let flipTag = cfg.flipV < 0 ? " · Flip" : ""
        set("format", "\(cfg.projection.shortLabel) · \(cfg.stereo.shortLabel)\(flipTag)")
        set("comfort", String(format: "Z %.2g× · Bed %+.0f° · D %+.3f", cfg.zoom, cfg.pitchDeg, cfg.depth))

        if let a = r.loopA, let b = r.loopB {
            set("loop", "\(FormatHelpers.formatDuration(a)) → \(FormatHelpers.formatDuration(b))")
        } else if let a = r.loopA {
            set("loop", "A = \(FormatHelpers.formatDuration(a))")
        } else {
            set("loop", "off")
        }

        set("queue", r.playlist.isEmpty ? "Local folder" : "\(max(1, r.playlistIndex + 1)) / \(r.playlist.count)")

        if let pt = r.passthrough {
            let peekPct = Int((PeekOpacityStore.current * 100).rounded())
            let ptStatus = r.fullPassthroughActive
                ? "ACTIVE (100%)"
                : (r.ctrlPeekActive ? "PEEK CTRL (\(peekPct)%)" : (pt.available ? "OFF · Peek \(peekPct)%" : "Unavailable"))
            set("pt", ptStatus)
            set("ptmode", pt.source.label)
            set("ptcam", String(format: "%.2g× · %d%% · %d°", pt.zoom, Int((pt.brightness * 100).rounded()), Int(pt.fovDeg)))
            remotePassthroughButton?.title = r.fullPassthroughActive ? "🥽 Exit Cam" : "👁 Passthrough"
            remotePassthroughButton?.bezelColor = r.fullPassthroughActive
                ? NSColor(calibratedRed: 0.80, green: 0.48, blue: 0.10, alpha: 1.0)
                : NSColor(calibratedRed: 0.14, green: 0.48, blue: 0.56, alpha: 1.0)
        }

        refreshFnModeTitle()
        set("bright", "\(Int((HeadsetBrightness.value * 100).rounded()))%")
        set("track", "\(r.tracker.connected ? "SLAM OK" : "NO USB") · \(Int(r.panelHz)) Hz")
    }
}
