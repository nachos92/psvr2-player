// Desktop monitor remote-control window: holds keyboard focus so system dialogs
// stay visible outside the headset, and provides large-print status + controls
// plus a live log stream for diagnostics.

import AppKit
import AVFoundation

enum LogStream {
    private static let lock = NSLock()
    private static var lines: [String] = []
    private static var partialLine = ""
    private static let maxLines = 400
    private static var installed = false
    private static var pendingNotify = false
    static var onUpdate: (() -> Void)?

    static func install(mirrorTo outFD: Int32) {
        lock.lock()
        guard !installed else {
            lock.unlock()
            return
        }
        installed = true
        lock.unlock()

        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return }
        let readFD = fds[0]
        let writeFD = fds[1]

        dup2(writeFD, STDOUT_FILENO)
        dup2(writeFD, STDERR_FILENO)
        close(writeFD)

        let thread = Thread {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(readFD, &buf, buf.count)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                if outFD >= 0 {
                    var offset = 0
                    while offset < n {
                        let written = buf.withUnsafeBytes { raw -> Int in
                            guard let base = raw.baseAddress else { return -1 }
                            return Darwin.write(outFD, base.advanced(by: offset), n - offset)
                        }
                        if written <= 0 {
                            if written < 0 && errno == EINTR { continue }
                            break
                        }
                        offset += written
                    }
                }
                let chunk = String(decoding: buf[0..<n], as: UTF8.self)
                appendChunk(chunk)
            }
            close(readFD)
            if outFD >= 0 {
                close(outFD)
            }
        }
        thread.name = "local.psvr2player.logstream"
        thread.qualityOfService = .utility
        thread.start()
    }

    private static func appendChunk(_ chunk: String) {
        var shouldSchedule = false
        lock.lock()
        let combined = partialLine + chunk
        var parts = combined.components(separatedBy: "\n")
        partialLine = parts.popLast() ?? ""
        for p in parts {
            let clean = p.hasSuffix("\r") ? String(p.dropLast()) : p
            lines.append(clean)
        }
        if lines.count > maxLines {
            lines.removeFirst(lines.count - maxLines)
        }
        if !pendingNotify {
            pendingNotify = true
            shouldSchedule = true
        }
        lock.unlock()

        if shouldSchedule {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                lock.lock()
                pendingNotify = false
                lock.unlock()
                onUpdate?()
            }
        }
    }

    static func snapshotText() -> String {
        lock.lock()
        let all = partialLine.isEmpty ? lines : (lines + [partialLine])
        lock.unlock()
        return all.joined(separator: "\n")
    }

    static func clear() {
        lock.lock()
        lines.removeAll()
        partialLine = ""
        lock.unlock()
        onUpdate?()
    }
}

private final class RemoteButton: NSButton {
    private var baseColor: NSColor
    private var borderColor: NSColor
    private var textFont: NSFont

    init(title: String, target: AnyObject?, action: Selector, tag: Int = 0,
         fontSize: CGFloat = 19, bg: NSColor, border: NSColor, minHeight: CGFloat = 64) {
        self.baseColor = bg
        self.borderColor = border
        self.textFont = .systemFont(ofSize: fontSize, weight: .bold)
        super.init(frame: .zero)
        self.target = target
        self.action = action
        self.tag = tag
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.borderWidth = 1.6
        setButtonType(.momentaryChange)
        heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight).isActive = true
        setTitleText(title)
        applyColors()
    }

    required init?(coder: NSCoder) { nil }

    override var title: String {
        didSet { setTitleText(title) }
    }

    override var isHighlighted: Bool {
        didSet { applyColors() }
    }

    func setColors(bg: NSColor, border: NSColor) {
        baseColor = bg
        borderColor = border
        applyColors()
    }

    private func setTitleText(_ s: String) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        attributedTitle = NSAttributedString(string: s, attributes: [
            .font: textFont,
            .foregroundColor: NSColor.white,
            .paragraphStyle: style,
        ])
    }

    private func applyColors() {
        let bg = isHighlighted ? baseColor.blended(withFraction: 0.25, of: .white) ?? baseColor : baseColor
        layer?.backgroundColor = bg.cgColor
        layer?.borderColor = borderColor.cgColor
    }
}

private final class RemoteSeekBarView: NSView {
    var fraction: Double = 0 {
        didSet {
            if abs(oldValue - fraction) > 0.0005 { needsDisplay = true }
        }
    }
    var markerFractions: [(fraction: Double, isBookmark: Bool)] = [] {
        didSet { needsDisplay = true }
    }
    var onSeekFraction: ((Double) -> Void)?
    private var dragging = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let trackH: CGFloat = 8
        let trackRect = NSRect(x: 8, y: (bounds.height - trackH) / 2, width: max(10, bounds.width - 16), height: trackH)
        NSColor(calibratedWhite: 0.25, alpha: 0.9).setFill()
        NSBezierPath(roundedRect: trackRect, xRadius: 4, yRadius: 4).fill()

        let f = max(0, min(1, fraction))
        if f > 0 {
            let fillRect = NSRect(x: trackRect.minX, y: trackRect.minY, width: trackRect.width * f, height: trackH)
            NSColor(calibratedRed: 0.34, green: 0.56, blue: 0.98, alpha: 1.0).setFill()
            NSBezierPath(roundedRect: fillRect, xRadius: 4, yRadius: 4).fill()
        }

        for m in markerFractions {
            let mx = trackRect.minX + trackRect.width * max(0, min(1, m.fraction))
            (m.isBookmark
                ? NSColor(calibratedRed: 0.96, green: 0.35, blue: 0.65, alpha: 1.0)
                : NSColor(calibratedRed: 0.98, green: 0.76, blue: 0.20, alpha: 1.0)).setFill()
            NSRect(x: mx - 1.5, y: trackRect.minY - 3, width: 3, height: trackH + 6).fill()
        }

        let kx = trackRect.minX + trackRect.width * f
        let knob = NSRect(x: kx - 7, y: bounds.midY - 7, width: 14, height: 14)
        NSColor.white.setFill()
        NSBezierPath(ovalIn: knob).fill()
    }

    private func fractionFor(_ event: NSEvent) -> Double {
        let pt = convert(event.locationInWindow, from: nil)
        let w = max(10, bounds.width - 16)
        return max(0, min(1, Double((pt.x - 8) / w)))
    }

    override func mouseDown(with event: NSEvent) {
        dragging = true
        fraction = fractionFor(event)
        onSeekFraction?(fraction)
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging else { return }
        fraction = fractionFor(event)
        onSeekFraction?(fraction)
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging else { return }
        dragging = false
        fraction = fractionFor(event)
        onSeekFraction?(fraction)
    }
}

private final class RemoteDropView: NSView {
    var onDropURLs: (([URL]) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let items = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL],
              !items.isEmpty else { return [] }
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL],
              !urls.isEmpty else { return false }
        onDropURLs?(urls)
        return true
    }
}

final class RemoteControlWindow {
    let window: NSWindow
    private var controlValues: [String: NSTextField] = [:]
    private var fnModeButton: RemoteButton?
    private var focusModeButton: RemoteButton?
    private var remotePlayButton: RemoteButton?
    private var remotePassthroughButton: RemoteButton?
    private var remoteFavButton: RemoteButton?
    private var remoteFixHev1Button: RemoteButton?
    private var pendingHev1FixURL: URL?
    private var remoteStarButtons: [RemoteButton] = []
    private var seekBarView: RemoteSeekBarView?
    private var volumeSlider: NSSlider?
    private var brightnessSlider: NSSlider?
    private var logTextView: NSTextView?
    private var logScrollView: NSScrollView?
    private var copyLogButton: NSButton?
    private var toggleLogButton: NSButton?
    private var logHeightConstraint: NSLayoutConstraint?
    private var logCollapsed = true
    private var lastRenderedLog = ""
    private var alertCardView: NSView?
    private var alertTitleLabel: NSTextField?
    private var alertDetailLabel: NSTextField?
    private var alertDismissWork: DispatchWorkItem?
    private var closeObserver: NSObjectProtocol?

    private static let defaultBtnBg = NSColor(calibratedRed: 0.15, green: 0.19, blue: 0.29, alpha: 1.0)
    private static let defaultBtnBorder = NSColor(calibratedRed: 0.36, green: 0.46, blue: 0.66, alpha: 0.60)
    private static let playBtnBg = NSColor(calibratedRed: 0.18, green: 0.38, blue: 0.88, alpha: 1.0)
    private static let playBtnBorder = NSColor(calibratedRed: 0.45, green: 0.66, blue: 1.0, alpha: 0.85)
    private static let stopBtnBg = NSColor(calibratedRed: 0.62, green: 0.16, blue: 0.22, alpha: 1.0)
    private static let stopBtnBorder = NSColor(calibratedRed: 0.94, green: 0.40, blue: 0.46, alpha: 0.80)
    private static let ptOffBg = NSColor(calibratedRed: 0.12, green: 0.42, blue: 0.50, alpha: 1.0)
    private static let ptOffBorder = NSColor(calibratedRed: 0.32, green: 0.78, blue: 0.88, alpha: 0.80)
    private static let ptOnBg = NSColor(calibratedRed: 0.78, green: 0.45, blue: 0.08, alpha: 1.0)
    private static let ptOnBorder = NSColor(calibratedRed: 1.0, green: 0.74, blue: 0.32, alpha: 0.90)
    private static let starOnBg = NSColor(calibratedRed: 0.68, green: 0.50, blue: 0.10, alpha: 1.0)
    private static let starOnBorder = NSColor(calibratedRed: 0.98, green: 0.80, blue: 0.22, alpha: 0.90)
    private static let favOnBg = NSColor(calibratedRed: 0.66, green: 0.16, blue: 0.28, alpha: 1.0)
    private static let favOnBorder = NSColor(calibratedRed: 0.98, green: 0.44, blue: 0.58, alpha: 0.90)

    var onPrev: (() -> Void)?
    var onNext: (() -> Void)?
    var onUIAction: ((UIAction) -> Void)?
    var onTogglePassthrough: (() -> Void)?
    var onToggleAudio: (() -> Void)?
    var onStop: (() -> Void)?
    var onRate: ((Int) -> Void)?
    var onToggleFavorite: (() -> Void)?
    var onCamZoom: (() -> Void)?
    var onCycleSharpness: (() -> Void)?
    var onToggleFnMode: (() -> Void)?
    var onFixHev1: (() -> Void)?
    var onSeekFraction: ((Double) -> Void)?
    var onSetVolume: ((Float) -> Void)?
    var onSetBrightness: ((Float) -> Void)?
    var onDropURLs: (([URL]) -> Void)?

    init?(screen: NSScreen) {
        let vis = screen.visibleFrame
        let initialFrame = NSRect(
            x: vis.midX - min(1060, vis.width * 0.86) / 2,
            y: vis.midY - min(820, vis.height * 0.88) / 2,
            width: min(1060, vis.width * 0.86),
            height: min(820, vis.height * 0.88))
        let win = NSWindow(
            contentRect: initialFrame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false, screen: screen)
        win.title = "GAV PSVR2 Player — Remote"
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = NSColor(calibratedRed: 0.055, green: 0.075, blue: 0.125, alpha: 1.0)
        win.collectionBehavior = [.fullScreenPrimary]
        win.minSize = NSSize(width: 820, height: 640)
        if !win.setFrameAutosaveName("RemoteControlWindow") {
            win.setFrame(initialFrame, display: true)
        }
        win.isReleasedWhenClosed = false
        let dropContent = RemoteDropView(frame: win.contentRect(forFrameRect: win.frame))
        dropContent.wantsLayer = true
        win.contentView = dropContent
        self.window = win
        dropContent.onDropURLs = { [weak self] urls in
            self?.onDropURLs?(urls)
        }

        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main) { _ in
            NSApp.terminate(nil)
        }

        buildLayout(in: dropContent)
        refreshLogs()
        LogStream.onUpdate = { [weak self] in
            self?.refreshLogs()
        }
        win.makeKeyAndOrderFront(nil)
    }

    func cleanup() {
        LogStream.onUpdate = nil
        alertDismissWork?.cancel()
        alertDismissWork = nil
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
                              fontSize: CGFloat = 19, minHeight: CGFloat = 64,
                              maxHeight: CGFloat? = nil,
                              verticalHugging: NSLayoutConstraint.Priority = .init(100),
                              bg: NSColor = Self.defaultBtnBg,
                              border: NSColor = Self.defaultBtnBorder) -> RemoteButton {
            let btn = RemoteButton(title: title, target: self, action: action, tag: tag,
                                   fontSize: fontSize, bg: bg, border: border, minHeight: minHeight)
            btn.setContentHuggingPriority(verticalHugging, for: .vertical)
            btn.setContentCompressionResistancePriority(.required, for: .vertical)
            if let maxH = maxHeight {
                btn.heightAnchor.constraint(lessThanOrEqualToConstant: maxH).isActive = true
            }
            return btn
        }

        func makeButtonRow(_ buttons: [NSView], distribution: NSStackView.Distribution = .fillEqually,
                           spacing: CGFloat = 12,
                           verticalHugging: NSLayoutConstraint.Priority = .init(100)) -> NSStackView {
            let row = NSStackView(views: buttons)
            row.orientation = .horizontal
            row.spacing = spacing
            row.distribution = distribution
            row.setContentHuggingPriority(verticalHugging, for: .vertical)
            NSLayoutConstraint.activate(buttons.map { $0.heightAnchor.constraint(equalTo: row.heightAnchor) })
            return row
        }

        // 1. Hero "Now Playing" Card
        let heroCard = makeCard(
            bg: NSColor(calibratedRed: 0.09, green: 0.125, blue: 0.22, alpha: 1.0),
            border: NSColor(calibratedRed: 0.36, green: 0.56, blue: 0.96, alpha: 0.55))
        let heroTitle = makeLabel("No file open", size: 28, color: .white, weight: .bold)
        heroTitle.lineBreakMode = .byTruncatingMiddle
        heroTitle.maximumNumberOfLines = 1
        controlValues["heroTitle"] = heroTitle

        let heroPos = makeLabel("—", size: 23,
                                color: NSColor(calibratedRed: 0.48, green: 0.84, blue: 1.0, alpha: 1.0),
                                weight: .bold, mono: true)
        controlValues["heroPos"] = heroPos

        let heroRating = makeLabel("", size: 22,
                                   color: NSColor(calibratedRed: 0.99, green: 0.82, blue: 0.20, alpha: 1.0),
                                   weight: .bold)
        heroRating.alignment = .right
        controlValues["heroRating"] = heroRating

        let fixHev1Btn = makeActionButton("🔧 Fix hev1 → hvc1", action: #selector(remoteFixHev1),
                                          fontSize: 17, minHeight: 46,
                                          bg: Self.ptOnBg, border: Self.ptOnBorder)
        fixHev1Btn.isHidden = true
        remoteFixHev1Button = fixHev1Btn

        let heroSubRow = NSStackView(views: [heroPos, fixHev1Btn, heroRating])
        heroSubRow.orientation = .horizontal
        heroSubRow.distribution = .fill
        heroSubRow.spacing = 14
        heroPos.setContentHuggingPriority(.defaultLow, for: .horizontal)
        fixHev1Btn.setContentHuggingPriority(.required, for: .horizontal)
        heroRating.setContentHuggingPriority(.required, for: .horizontal)

        let seekBar = RemoteSeekBarView()
        seekBar.heightAnchor.constraint(equalToConstant: 20).isActive = true
        seekBar.onSeekFraction = { [weak self] f in
            self?.onSeekFraction?(f)
        }
        seekBarView = seekBar

        let heroStack = NSStackView(views: [heroTitle, heroSubRow, seekBar])
        heroStack.orientation = .vertical
        heroStack.alignment = .leading
        heroStack.spacing = 8
        heroStack.translatesAutoresizingMaskIntoConstraints = false
        heroCard.addSubview(heroStack)
        NSLayoutConstraint.activate([
            heroStack.topAnchor.constraint(equalTo: heroCard.topAnchor, constant: 14),
            heroStack.bottomAnchor.constraint(equalTo: heroCard.bottomAnchor, constant: -12),
            heroStack.leadingAnchor.constraint(equalTo: heroCard.leadingAnchor, constant: 20),
            heroStack.trailingAnchor.constraint(equalTo: heroCard.trailingAnchor, constant: -20),
            heroSubRow.widthAnchor.constraint(equalTo: heroStack.widthAnchor),
            seekBar.widthAnchor.constraint(equalTo: heroStack.widthAnchor),
        ])

        // 2. Command Deck: two balanced cards (Playback | VR & Audio) + Rating strip
        func makeDeckCard(title: String, rows: [NSView]) -> NSView {
            let card = makeCard()
            let header = makeLabel(title, size: 13.5,
                                   color: NSColor(calibratedRed: 0.58, green: 0.76, blue: 1.0, alpha: 1.0),
                                   weight: .bold)
            header.setContentHuggingPriority(.required, for: .vertical)

            let stack = NSStackView(views: [header] + rows)
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 10
            stack.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(stack)

            var constraints = [
                stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
                stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
                stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
                stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            ]
            for r in rows {
                constraints.append(r.widthAnchor.constraint(equalTo: stack.widthAnchor))
            }
            NSLayoutConstraint.activate(constraints)
            return card
        }

        let seekBackBtn = makeActionButton("−15s", action: #selector(remoteSeekBack),
                                           fontSize: 21, minHeight: 80, maxHeight: 136)
        let playBtn = makeActionButton("⏯ Play/Pause", action: #selector(remotePlayPause),
                                       fontSize: 23, minHeight: 80, maxHeight: 136,
                                       bg: Self.playBtnBg, border: Self.playBtnBorder)
        remotePlayButton = playBtn
        let seekFwdBtn = makeActionButton("+15s", action: #selector(remoteSeekFwd),
                                          fontSize: 21, minHeight: 80, maxHeight: 136)
        let pbRow1 = makeButtonRow([seekBackBtn, playBtn, seekFwdBtn], distribution: .fill)
        NSLayoutConstraint.activate([
            playBtn.widthAnchor.constraint(equalTo: seekBackBtn.widthAnchor, multiplier: 1.5),
            seekFwdBtn.widthAnchor.constraint(equalTo: seekBackBtn.widthAnchor),
        ])

        let prevBtn = makeActionButton("⏮ Prev", action: #selector(remotePrev),
                                       fontSize: 19, minHeight: 68, maxHeight: 118)
        let nextBtn = makeActionButton("⏭ Next", action: #selector(remoteNext),
                                       fontSize: 19, minHeight: 68, maxHeight: 118)
        let stopBtn = makeActionButton("⏹ Stop", action: #selector(remoteStop),
                                       fontSize: 19, minHeight: 68, maxHeight: 118,
                                       bg: Self.stopBtnBg, border: Self.stopBtnBorder)
        let pbRow2 = makeButtonRow([prevBtn, nextBtn, stopBtn])

        let ptBtn = makeActionButton("👁 Passthrough", action: #selector(remoteTogglePassthrough),
                                     fontSize: 20, minHeight: 80, maxHeight: 136,
                                     bg: Self.ptOffBg, border: Self.ptOffBorder)
        remotePassthroughButton = ptBtn
        let recenterBtn = makeActionButton("🎯 Recenter", action: #selector(remoteRecenter),
                                           fontSize: 20, minHeight: 80, maxHeight: 136)
        let vrRow1 = makeButtonRow([ptBtn, recenterBtn])

        let camZoomBtn = makeActionButton("🔍 Zoom", action: #selector(remoteCamZoom),
                                          fontSize: 16.5, minHeight: 68, maxHeight: 118)
        let audioBtn = makeActionButton("🎧 Audio", action: #selector(remoteToggleAudio),
                                        fontSize: 16.5, minHeight: 68, maxHeight: 118)
        let focusBtn = makeActionButton("✨ Focus: \(SharpnessStore.current.label)",
                                          action: #selector(remoteCycleSharpness),
                                          fontSize: 16.5, minHeight: 68, maxHeight: 118)
        focusModeButton = focusBtn
        let fnBtn = makeActionButton(FnButtonModeStore.current.shortLabel, action: #selector(remoteToggleFnMode),
                                     fontSize: 16, minHeight: 68, maxHeight: 118)
        fnModeButton = fnBtn
        let vrRow2 = makeButtonRow([camZoomBtn, audioBtn, focusBtn, fnBtn])

        let playbackCard = makeDeckCard(title: "PLAYBACK", rows: [pbRow1, pbRow2])
        let vrCard = makeDeckCard(title: "VR & AUDIO", rows: [vrRow1, vrRow2])

        let ctaDeck = NSStackView(views: [playbackCard, vrCard])
        ctaDeck.orientation = .horizontal
        ctaDeck.spacing = 12
        ctaDeck.distribution = .fill
        ctaDeck.alignment = .top
        ctaDeck.setContentHuggingPriority(.init(100), for: .vertical)
        NSLayoutConstraint.activate([
            playbackCard.widthAnchor.constraint(equalTo: vrCard.widthAnchor, multiplier: 1.18),
            playbackCard.heightAnchor.constraint(equalTo: vrCard.heightAnchor),
            pbRow1.heightAnchor.constraint(equalTo: vrRow1.heightAnchor),
            pbRow2.heightAnchor.constraint(equalTo: vrRow2.heightAnchor),
            pbRow1.heightAnchor.constraint(equalTo: pbRow2.heightAnchor, multiplier: 1.16),
        ])

        for s in 1...5 {
            let starBtn = makeActionButton("☆ \(s)", action: #selector(remoteRate(_:)), tag: s,
                                           fontSize: 19, minHeight: 54, maxHeight: 72,
                                           verticalHugging: .init(140))
            remoteStarButtons.append(starBtn)
        }
        let favBtn = makeActionButton("🤍 Fav", action: #selector(remoteToggleFavorite),
                                      fontSize: 19, minHeight: 54, maxHeight: 72,
                                      verticalHugging: .init(140))
        remoteFavButton = favBtn
        let rateRow = makeButtonRow(remoteStarButtons + [favBtn], verticalHugging: .init(140))

        // Compact Volume & OLED Brightness sliders
        let volIcon = makeLabel("🔊 Volume", size: 13.5, color: NSColor(calibratedWhite: 0.78, alpha: 1.0), weight: .semibold)
        let volSld = NSSlider(value: 1.0, minValue: 0.0, maxValue: 1.0, target: self, action: #selector(remoteVolumeChanged(_:)))
        volSld.isContinuous = true
        volumeSlider = volSld

        let briIcon = makeLabel("☀ OLED Brightness", size: 13.5, color: NSColor(calibratedWhite: 0.78, alpha: 1.0), weight: .semibold)
        let briSld = NSSlider(value: Double(HeadsetBrightness.value), minValue: 0.1, maxValue: 1.0, target: self, action: #selector(remoteBrightnessChanged(_:)))
        briSld.isContinuous = true
        brightnessSlider = briSld

        let slidersCard = makeCard()
        let slidersRow = NSStackView(views: [volIcon, volSld, briIcon, briSld])
        slidersRow.orientation = .horizontal
        slidersRow.alignment = .centerY
        slidersRow.spacing = 12
        slidersRow.translatesAutoresizingMaskIntoConstraints = false
        slidersCard.addSubview(slidersRow)
        volIcon.setContentHuggingPriority(.required, for: .horizontal)
        briIcon.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            slidersRow.topAnchor.constraint(equalTo: slidersCard.topAnchor, constant: 8),
            slidersRow.bottomAnchor.constraint(equalTo: slidersCard.bottomAnchor, constant: -8),
            slidersRow.leadingAnchor.constraint(equalTo: slidersCard.leadingAnchor, constant: 16),
            slidersRow.trailingAnchor.constraint(equalTo: slidersCard.trailingAnchor, constant: -16),
            volSld.widthAnchor.constraint(equalTo: briSld.widthAnchor),
        ])
        slidersCard.setContentHuggingPriority(.required, for: .vertical)

        // 3. Status Cards
        func buildInfoCard(title: String, rows: [(name: String, id: String, key: String)]) -> NSView {
            let card = makeCard()
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 8
            stack.translatesAutoresizingMaskIntoConstraints = false

            let header = makeLabel(title, size: 16,
                                   color: NSColor(calibratedRed: 0.58, green: 0.76, blue: 1.0, alpha: 1.0),
                                   weight: .bold)
            stack.addArrangedSubview(header)

            let grid = NSGridView()
            grid.rowSpacing = 8
            grid.columnSpacing = 12
            for r in rows {
                let lbl = makeLabel(r.name, size: 16,
                                    color: NSColor(calibratedWhite: 0.76, alpha: 1.0), weight: .medium)
                let val = makeLabel("—", size: 16.5, color: .white, weight: .bold, mono: true)
                val.lineBreakMode = .byTruncatingMiddle
                let keyLbl = makeLabel(r.key, size: 14,
                                       color: NSColor(calibratedRed: 0.56, green: 0.65, blue: 0.78, alpha: 1.0),
                                       weight: .medium, mono: true)
                keyLbl.alignment = .right
                grid.addRow(with: [lbl, val, keyLbl])
                controlValues[r.id] = val
            }
            grid.column(at: 0).width = 135
            grid.column(at: 2).xPlacement = .trailing
            grid.setContentHuggingPriority(.required, for: .vertical)
            stack.setContentHuggingPriority(.required, for: .vertical)
            card.setContentHuggingPriority(.required, for: .vertical)
            stack.addArrangedSubview(grid)
            card.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
                stack.bottomAnchor.constraint(lessThanOrEqualTo: card.bottomAnchor, constant: -14),
                stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
                stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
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
            ("Focus / OLED", "bright", "[O · 9/0]"),
            ("Tracking", "track", "[R]"),
        ])

        let cardsRow = NSStackView(views: [leftCard, rightCard])
        cardsRow.orientation = .horizontal
        cardsRow.spacing = 12
        cardsRow.distribution = .fillEqually
        cardsRow.alignment = .top

        let footer = makeLabel(
            "Fn: 1×/2× · Hold Full Recenter  |  Hold CTRL: Peek Cam  |  Space Pause · ←/→ ±15s · Shift+←/→ or PgUp/PgDn Prev/Next · 1–5 Rate · Q Quit",
            size: 13.0,
            color: NSColor(calibratedWhite: 0.65, alpha: 1.0),
            weight: .medium)
        footer.lineBreakMode = .byWordWrapping
        footer.maximumNumberOfLines = 2

        // 4. Live Log Card
        let logCard = makeCard(
            bg: NSColor(calibratedRed: 0.045, green: 0.06, blue: 0.10, alpha: 1.0),
            border: NSColor(calibratedRed: 0.30, green: 0.40, blue: 0.58, alpha: 0.40))
        let logHeaderTitle = makeLabel("LIVE LOG", size: 13.5,
                                       color: NSColor(calibratedRed: 0.58, green: 0.76, blue: 1.0, alpha: 1.0),
                                       weight: .bold)
        let copyBtn = NSButton(title: "📋 Copy Log", target: self, action: #selector(remoteCopyLog))
        copyBtn.bezelStyle = .rounded
        copyBtn.controlSize = .small
        copyBtn.font = .systemFont(ofSize: 12.5, weight: .semibold)
        copyLogButton = copyBtn

        let clearBtn = NSButton(title: "Clear", target: self, action: #selector(remoteClearLog))
        clearBtn.bezelStyle = .rounded
        clearBtn.controlSize = .small
        clearBtn.font = .systemFont(ofSize: 12.5, weight: .medium)

        let toggleLogBtn = NSButton(title: "▶ Show Log", target: self, action: #selector(remoteToggleLog))
        toggleLogBtn.bezelStyle = .rounded
        toggleLogBtn.controlSize = .small
        toggleLogBtn.font = .systemFont(ofSize: 12.5, weight: .medium)
        toggleLogButton = toggleLogBtn

        let logHeader = NSStackView(views: [logHeaderTitle, NSView(), copyBtn, clearBtn, toggleLogBtn])
        logHeader.orientation = .horizontal
        logHeader.spacing = 8
        logHeader.alignment = .centerY

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor(calibratedRed: 0.03, green: 0.04, blue: 0.07, alpha: 1.0)
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8
        scroll.isHidden = logCollapsed

        let tv = NSTextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.usesFindPanel = true
        tv.drawsBackground = false
        tv.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        tv.textColor = NSColor(calibratedRed: 0.84, green: 0.90, blue: 0.98, alpha: 1.0)
        tv.textContainerInset = NSSize(width: 8, height: 6)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        scroll.documentView = tv
        logTextView = tv
        logScrollView = scroll

        let logStack = NSStackView(views: [logHeader, scroll])
        logStack.orientation = .vertical
        logStack.alignment = .leading
        logStack.spacing = 8
        logStack.translatesAutoresizingMaskIntoConstraints = false
        logCard.addSubview(logStack)
        let logHeight = scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 200)
        logHeight.priority = .init(900)
        logHeightConstraint = logHeight
        scroll.setContentHuggingPriority(.init(220), for: .vertical)
        NSLayoutConstraint.activate([
            logStack.topAnchor.constraint(equalTo: logCard.topAnchor, constant: 10),
            logStack.bottomAnchor.constraint(equalTo: logCard.bottomAnchor, constant: -10),
            logStack.leadingAnchor.constraint(equalTo: logCard.leadingAnchor, constant: 12),
            logStack.trailingAnchor.constraint(equalTo: logCard.trailingAnchor, constant: -12),
            logHeader.widthAnchor.constraint(equalTo: logStack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: logStack.widthAnchor),
        ])
        logHeight.isActive = !logCollapsed

        let alertCard = makeCard(
            bg: NSColor(calibratedRed: 0.36, green: 0.09, blue: 0.11, alpha: 1.0),
            border: NSColor(calibratedRed: 0.96, green: 0.38, blue: 0.38, alpha: 0.85))
        let alertTitle = makeLabel("⚠️ Video non riproducibile", size: 17,
                                   color: NSColor(calibratedRed: 1.0, green: 0.88, blue: 0.86, alpha: 1.0),
                                   weight: .bold)
        let alertDetail = makeLabel("", size: 14.5,
                                    color: NSColor(calibratedRed: 0.98, green: 0.78, blue: 0.78, alpha: 1.0),
                                    weight: .medium)
        alertDetail.lineBreakMode = .byTruncatingMiddle
        alertDetail.maximumNumberOfLines = 2
        let alertTextStack = NSStackView(views: [alertTitle, alertDetail])
        alertTextStack.orientation = .vertical
        alertTextStack.alignment = .leading
        alertTextStack.spacing = 3

        let dismissBtn = NSButton(title: "✕ Chiudi", target: self, action: #selector(remoteDismissAlert))
        dismissBtn.bezelStyle = .rounded
        dismissBtn.controlSize = .regular
        dismissBtn.font = .systemFont(ofSize: 13, weight: .semibold)
        dismissBtn.setContentHuggingPriority(.required, for: .horizontal)

        let alertRow = NSStackView(views: [alertTextStack, dismissBtn])
        alertRow.orientation = .horizontal
        alertRow.alignment = .centerY
        alertRow.spacing = 12
        alertRow.translatesAutoresizingMaskIntoConstraints = false
        alertTextStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        alertCard.addSubview(alertRow)
        NSLayoutConstraint.activate([
            alertRow.topAnchor.constraint(equalTo: alertCard.topAnchor, constant: 10),
            alertRow.bottomAnchor.constraint(equalTo: alertCard.bottomAnchor, constant: -10),
            alertRow.leadingAnchor.constraint(equalTo: alertCard.leadingAnchor, constant: 16),
            alertRow.trailingAnchor.constraint(equalTo: alertCard.trailingAnchor, constant: -16),
        ])
        alertCard.setContentHuggingPriority(.required, for: .vertical)
        alertCard.isHidden = true
        alertCardView = alertCard
        alertTitleLabel = alertTitle
        alertDetailLabel = alertDetail

        heroCard.setContentHuggingPriority(.required, for: .vertical)
        cardsRow.setContentHuggingPriority(.required, for: .vertical)
        footer.setContentHuggingPriority(.required, for: .vertical)

        let bottomSpacer = NSView()
        bottomSpacer.setContentHuggingPriority(.init(180), for: .vertical)
        bottomSpacer.heightAnchor.constraint(greaterThanOrEqualToConstant: 0).isActive = true

        let rootStack = NSStackView(views: [heroCard, alertCard, ctaDeck, rateRow, slidersCard, cardsRow, bottomSpacer, footer, logCard])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 10
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            rootStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            rootStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            rootStack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            heroCard.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            alertCard.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            ctaDeck.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            rateRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            slidersCard.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            cardsRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            logCard.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
        ])
    }

    @objc private func remoteCopyLog() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(LogStream.snapshotText(), forType: .string)
        copyLogButton?.title = "✓ Copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.copyLogButton?.title = "📋 Copy Log"
        }
    }

    @objc private func remoteClearLog() {
        LogStream.clear()
    }

    @objc private func remoteToggleLog() {
        logCollapsed.toggle()
        logHeightConstraint?.isActive = !logCollapsed
        logScrollView?.isHidden = logCollapsed
        toggleLogButton?.title = logCollapsed ? "▶ Show Log" : "▼ Hide Log"
        if !logCollapsed {
            refreshLogs()
        }
    }

    func refreshLogs() {
        guard !logCollapsed else { return }
        guard let tv = logTextView, let scroll = logScrollView else { return }
        let text = LogStream.snapshotText()
        guard text != lastRenderedLog else { return }
        lastRenderedLog = text

        let docH = scroll.documentView?.bounds.height ?? 0
        let visMaxY = scroll.contentView.bounds.maxY
        let nearBottom = (docH - visMaxY) < 40 || docH <= scroll.contentView.bounds.height + 4

        tv.string = text
        if nearBottom {
            tv.scrollToEndOfDocument(nil)
        }
    }

    @objc private func remoteDismissAlert() {
        alertDismissWork?.cancel()
        alertDismissWork = nil
        alertCardView?.isHidden = true
    }

    func showAlert(title: String, detail: String, duration: TimeInterval = 12.0) {
        alertDismissWork?.cancel()
        alertTitleLabel?.stringValue = title
        alertDetailLabel?.stringValue = detail
        alertCardView?.isHidden = false

        let work = DispatchWorkItem { [weak self] in
            self?.alertCardView?.isHidden = true
        }
        alertDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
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
    @objc private func remoteCycleSharpness() { onCycleSharpness?() }
    @objc private func remoteToggleFnMode() { onToggleFnMode?() }
    @objc private func remoteFixHev1() { onFixHev1?() }
    @objc private func remoteVolumeChanged(_ sender: NSSlider) { onSetVolume?(sender.floatValue) }
    @objc private func remoteBrightnessChanged(_ sender: NSSlider) { onSetBrightness?(sender.floatValue) }

    func setFixHev1Busy(_ busy: Bool) {
        remoteFixHev1Button?.isEnabled = !busy
        remoteFixHev1Button?.title = busy ? "⏳ Fixing…" : "🔧 Fix hev1 → hvc1"
    }

    func setPendingHev1FixURL(_ url: URL?) {
        pendingHev1FixURL = url
        if let url {
            remoteFixHev1Button?.isHidden = false
            remoteFixHev1Button?.title = "🔧 Fix hev1 (\(url.lastPathComponent.prefix(18)))"
        } else {
            remoteFixHev1Button?.title = "🔧 Fix hev1 → hvc1"
        }
    }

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
            let paused = v.player.rate == 0 || v.player.timeControlStatus == .paused
            let stateBadge: String
            if let uc = v.unsupportedCodec {
                stateBadge = "⚠ CODEC \(uc) (macOS needs hvc1)"
            } else {
                stateBadge = r.fullPassthroughActive
                    ? "👁 PASSTHROUGH"
                    : (r.ctrlPeekActive ? "👁 PEEK \(Int((PeekOpacityStore.current * 100).rounded()))%" : (paused ? "❚❚ PAUSE" : "▶ PLAY"))
            }
            set("heroPos", "\(stateBadge)   \(pos) / \(dur)")
            let canFixCurrent = (v.unsupportedCodec == "hev1" && v.url.isFileURL)
            remoteFixHev1Button?.isHidden = !(canFixCurrent || pendingHev1FixURL != nil)
            remotePlayButton?.title = paused ? "▶ Play" : "❚❚ Pause"

            let stars = LibraryFeedbackStore.rating(for: v.url)
            let isFav = LibraryFeedbackStore.isFavorite(for: v.url)
            let tagCount = LibraryFeedbackStore.tags(for: v.url).count
            let starDisp = stars > 0
                ? String(repeating: "★", count: stars) + String(repeating: "☆", count: 5 - stars)
                : "☆☆☆☆☆"
            let tagBadge = tagCount > 0 ? "  🏷 \(tagCount)" : ""
            set("heroRating", "\(starDisp)  \(isFav ? "❤️" : "🤍")\(tagBadge)")

            for btn in remoteStarButtons {
                let s = btn.tag
                btn.title = s <= stars ? "★ \(s)" : "☆ \(s)"
                if s <= stars {
                    btn.setColors(bg: Self.starOnBg, border: Self.starOnBorder)
                } else {
                    btn.setColors(bg: Self.defaultBtnBg, border: Self.defaultBtnBorder)
                }
            }
            remoteFavButton?.title = isFav ? "❤️ Fav" : "🤍 Fav"
            if isFav {
                remoteFavButton?.setColors(bg: Self.favOnBg, border: Self.favOnBorder)
            } else {
                remoteFavButton?.setColors(bg: Self.defaultBtnBg, border: Self.defaultBtnBorder)
            }

            let volVal = v.deviceVolume() ?? v.player.volume
            let volTxt = v.player.isMuted
                ? "🔇 Muted"
                : "\(Int((volVal * 100).rounded()))%"
            set("volspeed", "\(volTxt) · \(String(format: "%g×", r.playbackRate))")
            volumeSlider?.floatValue = volVal
            if let dur = (v.player.currentItem?.duration.isNumeric == true ? v.player.currentItem?.duration.seconds : nil) ?? v.durationSeconds,
               dur > 0 {
                let cur = v.player.currentTime().seconds
                seekBarView?.fraction = cur.isFinite ? max(0, min(1, cur / dur)) : 0
                seekBarView?.markerFractions = r.allMarkers.map { ($0.time / dur, $0.isBookmark) }
            } else {
                seekBarView?.fraction = 0
                seekBarView?.markerFractions = []
            }
        } else {
            set("heroTitle", "File Picker open in headset")
            set("heroPos", (r.passthrough?.active == true) ? "👁 PASSTHROUGH" : "Waiting for video")
            set("heroRating", "")
            seekBarView?.fraction = 0
            seekBarView?.markerFractions = []
            remoteFixHev1Button?.isHidden = (pendingHev1FixURL == nil)
            remotePlayButton?.title = "⏯ Play/Pause"
            for btn in remoteStarButtons {
                btn.title = "☆ \(btn.tag)"
                btn.setColors(bg: Self.defaultBtnBg, border: Self.defaultBtnBorder)
            }
            remoteFavButton?.title = "🤍 Fav"
            remoteFavButton?.setColors(bg: Self.defaultBtnBg, border: Self.defaultBtnBorder)
            set("volspeed", String(format: "— · %g×", r.playbackRate))
        }
        brightnessSlider?.floatValue = HeadsetBrightness.value

        set("audio", r.video?.audioRouteLabel ?? AudioTargetStore.current.label)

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
            if r.fullPassthroughActive {
                remotePassthroughButton?.setColors(bg: Self.ptOnBg, border: Self.ptOnBorder)
            } else {
                remotePassthroughButton?.setColors(bg: Self.ptOffBg, border: Self.ptOffBorder)
            }
        }

        refreshFnModeTitle()
        focusModeButton?.title = "✨ Focus: \(r.sharpnessMode.label)"
        if r.sharpnessMode == .off {
            focusModeButton?.setColors(bg: Self.defaultBtnBg, border: Self.defaultBtnBorder)
        } else {
            focusModeButton?.setColors(bg: Self.ptOffBg, border: Self.ptOffBorder)
        }
        let hdrBadge: String
        if let tf = r.video?.transferFunction, tf == 1 {
            hdrBadge = " · HDR10"
        } else if let tf = r.video?.transferFunction, tf == 2 {
            hdrBadge = " · HLG"
        } else if r.video?.bt2020 == true {
            hdrBadge = " · BT.2020"
        } else {
            hdrBadge = ""
        }
        let blkTag = r.config.blackLevel > 0.005 ? " · Blk:\(r.blackLevelLabel)" : ""
        set("bright", "\(r.sharpnessMode.label) · \(Int((HeadsetBrightness.value * 100).rounded()))%\(hdrBadge)\(blkTag)")
        let trackModeStr = r.tracker.trackingMode == 2 ? "Dark 3DoF" : (r.tracker.connected ? "SLAM 6DoF" : "NO USB")
        set("track", "\(trackModeStr) · IPD \(r.currentIPDMm)mm · \(Int(r.panelHz)) Hz")
    }
}
