// Application lifecycle, display management, USB watchdog, live bridge polling, and video loading.

import AppKit
import AVFoundation
import MediaPlayer
import Metal
import MetalKit

extension NSScreen {
    static var desktopScreen: NSScreen? {
        screens.first { !$0.localizedName.localizedCaseInsensitiveContains("PS VR2") }
            ?? main
            ?? screens.first
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var renderer: Renderer!
    var keyMonitor: Any?
    var rightDragMonitor: Any?
    var mouseCaptureMonitor: Any?
    var screenObserver: NSObjectProtocol?
    var cvLink: CVDisplayLink?
    var headsetDisplayID: CGDirectDisplayID = 0
    var runningInPreview = false

    static func findVRScreen() -> NSScreen? {
        NSScreen.screens.first {
            $0.localizedName.localizedCaseInsensitiveContains("PS VR2")
                || ($0.frame.width * $0.backingScaleFactor) == 4000
        }
    }

    static func vrDisplayIsMirrored() -> Bool {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return false }
        for id in ids.prefix(Int(count)) where CGDisplayMirrorsDisplay(id) != 0 {
            if CGDisplayVendorNumber(id) == 0x4DD9 { return true } // EDID "SNY"
            let modes = CGDisplayCopyAllDisplayModes(id, nil) as? [CGDisplayMode] ?? []
            if modes.contains(where: { $0.pixelWidth == 4000 }) { return true }
        }
        return false
    }

    var playerView: PlayerView?
    var accessHelperWindow: NSWindow?
    var remoteControl: RemoteControlWindow?
    var statusTimer: Timer?
    var sweeper: WindowSweeper?
    var usbTimer: Timer?
    var bridgePollTimer: Timer?
    private var usbRestarting = false
    private var lastConsumedLaunchID: String?
    private var recentBridgeURLKeys: Set<String> = []
    private var recentBridgeLaunchTime: CFTimeInterval = 0
    private var videoURL: URL?
    private var loadGeneration: UInt64 = 0
    private var consecutiveUnplayableSkips = 0
    private var unplayableSkipDirection = 1
    private var sleepActivity: NSObjectProtocol?
    private var lastUnplayableHev1URL: URL?
    private var lastUnplayableHev1Entry: PlaylistEntry?

    private func updateDisplaySleepAssertion() {
        let shouldPreventSleep: Bool
        if let r = renderer,
           let v = r.video,
           v.player.rate != 0,
           v.player.timeControlStatus != .paused,
           (!r.proximityEnabled || r.wornState) {
            shouldPreventSleep = true
        } else {
            shouldPreventSleep = false
        }
        if shouldPreventSleep && sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled, .userInitiated],
                reason: "PSVR2 VR Video Playback")
        } else if !shouldPreventSleep, let act = sleepActivity {
            ProcessInfo.processInfo.endActivity(act)
            sleepActivity = nil
        }
    }

    init(videoURL: URL?) {
        self.videoURL = videoURL
    }

    // "Open With", a drop on the Dock icon, `open -a PSVR2Player file`
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        guard let renderer else {
            videoURL = url
            return
        }
        let openKey = PlayerBridgeSync.canonicalKey(for: url)
        if (CACurrentMediaTime() - recentBridgeLaunchTime) < 2.0 && recentBridgeURLKeys.contains(openKey) {
            return
        }
        if let pending = PlayerBridgeSync.consumeLaunchOverride(for: url) {
            let target = pending.targetURL ?? url
            if !pending.candidateKeys.isEmpty {
                recentBridgeURLKeys = pending.candidateKeys
                recentBridgeLaunchTime = CACurrentMediaTime()
            }
            if let lid = pending.launchID, lid == lastConsumedLaunchID,
               let curURL = renderer.video?.url,
               PlayerBridgeSync.canonicalKey(for: curURL) == PlayerBridgeSync.canonicalKey(for: target) {
                return
            }
            lastConsumedLaunchID = pending.launchID
            print("[player] open request (with bridge): \(target.path)")
            loadVideo(target, preConsumedBridge: pending)
            return
        }
        if let curURL = renderer.video?.url,
           PlayerBridgeSync.canonicalKey(for: curURL) == openKey {
            return
        }
        print("[player] open request: \(url.path)")
        loadVideo(url)
    }

    private func showFatalErrorAndTerminate(_ message: String) {
        print("[player] FATAL: \(message)")
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "PSVR2 Player could not start"
        alert.informativeText = message
        alert.addButton(withTitle: "Quit")
        alert.runModal()
        NSApp.terminate(nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        var calibration = [Float](repeating: 0, count: 8)
        var haveHardwareCalibration = false
        let usbOK = psvr2_start() == 0
        if usbOK {
            print("[usb] PSVR2 connected, SLAM tracking started")
            if psvr2_get_distortion_calibration(&calibration) == 0 {
                haveHardwareCalibration = true
            } else {
                calibration = [-0.09919293, 0, 0.09919293, 0, 1, 0, 1, 0]
            }
            print("[usb] Distortion calibration: \(calibration)")
            psvr2_set_brightness(HeadsetBrightness.value)
        } else {
            print("[usb] !!! Headset not found on USB — rendering without tracking")
            calibration = [-0.09919293, 0, 0.09919293, 0, 1, 0, 1, 0]
        }

        let vrScreen = Self.findVRScreen()
        guard let screen = vrScreen ?? NSScreen.desktopScreen else {
            showFatalErrorAndTerminate("No display screen is available.")
            return
        }
        if vrScreen == nil {
            print("[display] !!! PS VR2 display not found — output to a window on the main screen")
        } else {
            print("[display] PS VR2 display: \(screen.frame)")
        }

        guard let device = MTLCreateSystemDefaultDevice() else {
            showFatalErrorAndTerminate("Metal GPU device is not available on this Mac.")
            return
        }

        do {
            renderer = try Renderer(device: device, config: PlaybackConfig(), calibration: calibration)
            renderer.hasHardwareCalibration = haveHardwareCalibration
        } catch {
            showFatalErrorAndTerminate("Metal renderer initialization failed: \(error.localizedDescription)")
            return
        }

        renderer.passthrough = PassthroughSource(device: device)
        renderer.proximityEnabled = usbOK && vrScreen != nil

        guard let overlay = UIOverlay(device: device) else {
            showFatalErrorAndTerminate("Unable to allocate Metal UI overlay texture.")
            return
        }
        overlay.renderer = renderer
        overlay.captureEnabled = vrScreen != nil
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        overlay.warpPoint = CGPoint(x: screen.frame.midX, y: primaryHeight - screen.frame.midY)
        let deskScreen = NSScreen.desktopScreen ?? screen
        overlay.desktopScreenRect = CGRect(
            x: deskScreen.frame.minX,
            y: primaryHeight - deskScreen.frame.maxY,
            width: deskScreen.frame.width,
            height: deskScreen.frame.height)
        overlay.desktopWarpPoint = CGPoint(x: deskScreen.frame.midX, y: primaryHeight - deskScreen.frame.midY)
        overlay.onOpenFile = { [weak self] url in
            self?.loadVideo(url)
        }
        overlay.onLiveScrub = { [weak self] fraction in
            self?.playerView?.seekToFraction(fraction)
        }
        overlay.onWindowLevelRequest = { [weak self] onTop in
            onTop ? self?.hideAccessHelper() : self?.showAccessHelper()
        }
        renderer.overlay = overlay
        overlay.setWorn(renderer.wornState)
        renderer.onOpenPlaylistEntry = { [weak self] index in
            self?.openPlaylistEntry(at: index)
        }
        renderer.onPlayNext = { [weak self] random in
            self?.playNext(random: random)
        }
        renderer.onPlayPrev = { [weak self] in
            self?.playPrev()
        }
        renderer.onToggleAudioTarget = { [weak self] in
            self?.playerView?.toggleAudioTarget()
        }
        renderer.onPassthroughChanged = { [weak self] active in
            guard let self else { return }
            if !active && self.renderer.wornState {
                self.activatePlayerForHeadset()
            }
            self.remoteControl?.updateStatus(renderer: self.renderer)
        }
        renderer.onStateSyncNeeded = { [weak self] in
            guard let self else { return }
            self.syncNowPlayingState()
            if let r = self.renderer {
                self.remoteControl?.updateStatus(renderer: r)
            }
        }

        if vrScreen == nil {
            runningInPreview = true
            overlay.showOSD(
                Self.vrDisplayIsMirrored()
                    ? "PS VR2 mirrors the monitor — set it to \u{201C}Extended display\u{201D} in Displays settings"
                    : "Preview Mode — PS VR2 headset not detected",
                duration: 6)
        }

        let view = PlayerView(frame: screen.frame, device: device)
        view.renderer = renderer
        view.delegate = renderer
        view.colorPixelFormat = .bgra8Unorm
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        playerView = view

        if vrScreen != nil {
            window = NSWindow(
                contentRect: screen.frame, styleMask: [.borderless],
                backing: .buffered, defer: false, screen: screen)
            window.level = .mainMenu + 1
            window.setFrame(screen.frame, display: true)
            window.contentView = view
            window.orderFrontRegardless()
            setupRemoteControlWindow(screen: deskScreen)
        } else {
            let rect = NSRect(x: 100, y: 100, width: 1000, height: 510)
            window = NSWindow(
                contentRect: rect, styleMask: [.titled, .closable, .resizable],
                backing: .buffered, defer: false)
            window.title = "PSVR2 Player (preview)"
            window.contentView = view
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(view)
        }
        NSApp.activate(ignoringOtherApps: true)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.modifierFlags.contains(.command) {
                return event
            }
            view.keyDown(with: event)
            return nil
        }
        rightDragMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDragged) { event in
            view.rightMouseDragged(with: event)
            return nil
        }
        mouseCaptureMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .scrollWheel]
        ) { [weak self] event in
            guard let self,
                  let ov = self.renderer?.overlay,
                  ov.mouseCaptured, ov.active else {
                return event
            }
            switch event.type {
            case .leftMouseDown:
                view.mouseDown(with: event)
            case .leftMouseUp:
                view.mouseUp(with: event)
            case .scrollWheel:
                view.scrollWheel(with: event)
            default:
                return event
            }
            return nil
        }

        let screenNumVal = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
        let displayID = CGDirectDisplayID(screenNumVal)
        headsetDisplayID = displayID
        if let mode = CGDisplayCopyDisplayMode(displayID) {
            print("[display] Headset display refresh rate per CoreGraphics: \(mode.refreshRate) Hz, "
                + "screen maxFPS: \(screen.maximumFramesPerSecond)")
            renderer.setPanelRate(hz: mode.refreshRate > 0 ? mode.refreshRate : Double(screen.maximumFramesPerSecond))
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if self.runningInPreview {
                if Self.findVRScreen() != nil {
                    self.renderer.overlay?.showOSD(
                        "PS VR2 detected — restart the player to use the headset", duration: 3600)
                } else if Self.vrDisplayIsMirrored() {
                    self.renderer.overlay?.showOSD(
                        "PS VR2 mirrors the monitor — set it to \u{201C}Extended display\u{201D} in Displays settings",
                        duration: 3600)
                }
            }
            guard let mode = CGDisplayCopyDisplayMode(self.headsetDisplayID) else { return }
            self.renderer.setPanelRate(hz: mode.refreshRate)
        }

        if vrScreen != nil {
            startWindowSweeper(vrScreen: screen)
            usbTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                self?.checkUSBLink()
            }
        }

        var linkOut: CVDisplayLink?
        CVDisplayLinkCreateWithCGDisplay(displayID, &linkOut)
        if let link = linkOut {
            let pacer = FramePacer()
            CVDisplayLinkSetOutputHandler(link) { [weak self] _, _, inOutputTime, _, _ in
                let first = pacer.vsync(outputHostTime: inOutputTime.pointee.hostTime)
                guard first else { return kCVReturnSuccess }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.renderer.displayOutputTime = pacer.takeOutputTime()
                    self.playerView?.draw()
                }
                return kCVReturnSuccess
            }
            CVDisplayLinkStart(link)
            cvLink = link
        } else {
            print("[display] !!! CVDisplayLink failed to create — falling back to the MTKView timer")
            view.isPaused = false
        }

        if let url = videoURL {
            loadVideo(url)
        } else if let pending = PlayerBridgeSync.pollPendingLaunch(), let target = pending.targetURL {
            lastConsumedLaunchID = pending.launchID
            recentBridgeURLKeys = pending.candidateKeys
            recentBridgeLaunchTime = CACurrentMediaTime()
            loadVideo(target, preConsumedBridge: pending)
        }

        if loadGeneration == 0 && renderer.video == nil {
            overlay.openPicker()
        }

        let pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.checkBridgeLaunch()
            self?.checkBridgeCommands()
        }
        RunLoop.main.add(pollTimer, forMode: .common)
        bridgePollTimer = pollTimer

        setupMediaRemoteCommands()

        print("[player] Controls: Space pause · Fn (PS5) 1× cam / 2× recenter / hold full recenter · R recenter")
        print("[player]           ←/→ ±15s · Shift+←/→ prev/next video · ↑/↓ volume · Z/Shift+Z zoom (or cam zoom)")
        print("[player]           B cam · M cam mode · ,/. conv/depth · 9/0 brightness · F proj · G stereo · Q quit")
    }

    private func setupRemoteControlWindow(screen: NSScreen) {
        guard let rc = RemoteControlWindow(screen: screen) else { return }
        rc.onPrev = { [weak self] in
            guard let self else { return }
            self.playPrev()
            self.remoteControl?.updateStatus(renderer: self.renderer)
        }
        rc.onNext = { [weak self] in
            guard let self else { return }
            self.playNext(random: false)
            self.remoteControl?.updateStatus(renderer: self.renderer)
        }
        rc.onUIAction = { [weak self] action in self?.playerView?.perform(uiAction: action) }
        rc.onTogglePassthrough = { [weak self] in self?.renderer?.togglePassthrough() }
        rc.onToggleAudio = { [weak self] in self?.playerView?.toggleAudioTarget() }
        rc.onStop = { [weak self] in self?.renderer?.stopVideo() }
        rc.onRate = { [weak self] stars in
            guard let self, let r = self.renderer else { return }
            r.setRating(stars)
            self.remoteControl?.updateStatus(renderer: r)
        }
        rc.onToggleFavorite = { [weak self] in
            guard let self, let r = self.renderer else { return }
            r.toggleFavorite()
            self.remoteControl?.updateStatus(renderer: r)
        }
        rc.onCamZoom = { [weak self] in
            guard let self, let r = self.renderer, let pt = r.passthrough else { return }
            if !pt.active { r.togglePassthrough() }
            let z = pt.cycleZoom()
            r.overlay?.showOSD(String(format: "Cam Zoom %.2g×", z))
            self.remoteControl?.updateStatus(renderer: r)
        }
        rc.onCycleSharpness = { [weak self] in
            guard let self, let r = self.renderer else { return }
            r.cycleSharpness()
            self.remoteControl?.updateStatus(renderer: r)
        }
        rc.onToggleFnMode = { [weak self] in
            self?.toggleFnMode()
        }
        rc.onFixHev1 = { [weak self] in
            self?.fixCurrentHev1Video()
        }
        rc.onSeekFraction = { [weak self] fraction in
            self?.playerView?.seekToFraction(fraction)
        }
        rc.onSetVolume = { [weak self] vol in
            guard let self, let r = self.renderer, let v = r.video else { return }
            let clamped = max(0, min(1, vol))
            if v.setDeviceVolume(clamped) {
                v.player.volume = 1
            } else {
                v.player.volume = clamped
                r.masterVolume = clamped
                UserDefaults.standard.set(clamped, forKey: "volume")
            }
        }
        rc.onSetBrightness = { [weak self] val in
            let delta = val - HeadsetBrightness.value
            let newVal = HeadsetBrightness.change(by: delta)
            self?.renderer?.overlay?.showOSD("Brightness \(Int((newVal * 100).rounded()))%")
        }
        rc.onDropURLs = { [weak self] urls in
            guard let self, let first = urls.first else { return }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: first.path, isDirectory: &isDir), isDir.boolValue {
                self.renderer?.overlay?.openPicker(startDir: first)
            } else {
                self.loadVideo(first)
            }
        }
        remoteControl = rc
        rc.updateStatus(renderer: renderer)
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.remoteControl?.updateStatus(renderer: self.renderer)
            self.syncNowPlayingState()
        }
        RunLoop.main.add(timer, forMode: .common)
        statusTimer = timer
    }

    private func setupMediaRemoteCommands() {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.addTarget { [weak self] _ in
            guard let self, let p = self.renderer?.video?.player else { return .noActionableNowPlayingItem }
            if p.rate == 0 { self.playerView?.togglePause() }
            return .success
        }
        cc.pauseCommand.addTarget { [weak self] _ in
            guard let self, let p = self.renderer?.video?.player else { return .noActionableNowPlayingItem }
            if p.rate != 0 { self.playerView?.togglePause() }
            return .success
        }
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self, self.renderer?.video != nil else { return .noActionableNowPlayingItem }
            self.playerView?.togglePause()
            return .success
        }
        cc.nextTrackCommand.addTarget { [weak self] _ in
            self?.playNext(random: false)
            return .success
        }
        cc.previousTrackCommand.addTarget { [weak self] _ in
            self?.playPrev()
            return .success
        }
    }

    private func fixCurrentHev1Video() {
        guard let renderer else { return }
        let fileURL: URL
        let entry: PlaylistEntry?
        if let v = renderer.video, v.url.isFileURL {
            fileURL = v.url
            entry = (renderer.playlistIndex >= 0 && renderer.playlistIndex < renderer.playlist.count)
                ? renderer.playlist[renderer.playlistIndex]
                : nil
            // Release AVFoundation file handles before patching/remuxing on disk.
            renderer.stopWallVideos()
            v.stop()
            renderer.video = nil
        } else if let pendingURL = lastUnplayableHev1URL, pendingURL.isFileURL {
            fileURL = pendingURL
            entry = lastUnplayableHev1Entry
        } else {
            return
        }

        remoteControl?.setFixHev1Busy(true)
        renderer.overlay?.showOSD("Fixing hev1 → hvc1…", duration: 10)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let res = HevcTagFixer.fix(url: fileURL)
            DispatchQueue.main.async {
                guard let self else { return }
                self.remoteControl?.setFixHev1Busy(false)
                switch res {
                case .alreadySupported:
                    UnplayableStore.clear(for: fileURL)
                    self.lastUnplayableHev1URL = nil
                    self.remoteControl?.setPendingHev1FixURL(nil)
                    print("[video] hev1 fix: already supported, reloading")
                    self.loadVideo(fileURL, overrideEntry: entry)
                case .patchedInPlace(let fixedURL, let detail):
                    UnplayableStore.clear(for: fileURL)
                    UnplayableStore.clear(for: fixedURL)
                    self.lastUnplayableHev1URL = nil
                    self.remoteControl?.setPendingHev1FixURL(nil)
                    print("[video] hev1 → hvc1 patched in place (\(detail)): \(fixedURL.lastPathComponent)")
                    self.renderer?.overlay?.showOSD("Fixed hev1 → hvc1 (\(detail))")
                    self.loadVideo(fixedURL, overrideEntry: entry)
                case .remuxed(let outURL):
                    UnplayableStore.clear(for: fileURL)
                    UnplayableStore.clear(for: outURL)
                    self.lastUnplayableHev1URL = nil
                    self.remoteControl?.setPendingHev1FixURL(nil)
                    print("[video] hev1 remuxed to: \(outURL.lastPathComponent)")
                    self.renderer?.overlay?.showOSD("Remuxed to \(outURL.lastPathComponent)")
                    self.loadVideo(outURL, overrideEntry: entry)
                case .failed(let err):
                    print("[video] hev1 fix failed: \(err)")
                    self.renderer?.overlay?.showOSD("Fix failed: \(err)", duration: 6)
                    self.remoteControl?.showAlert(title: "⚠️ Fix hev1 fallito", detail: err, duration: 12)
                }
            }
        }
    }

    private func toggleFnMode() {
        let mode = FnButtonModeStore.toggle()
        remoteControl?.refreshFnModeTitle()
        renderer?.overlay?.showOSD("Fn: \(mode.label)")
        if let r = renderer {
            remoteControl?.updateStatus(renderer: r)
        }
        print("[player] Fn button mode: \(mode.label)")
    }

    private func checkUSBLink() {
        guard !usbRestarting, psvr2_link_lost() == 1, let renderer else { return }
        usbRestarting = true
        if renderer.fullPassthroughActive {
            renderer.exitPassthrough(resumeIfPaused: true)
        } else if renderer.passthrough?.active == true {
            renderer.passthrough?.stop()
        }
        psvr2ControlQueue.async { [weak self] in
            let ok = psvr2_restart() == 0
            var calibration = [Float](repeating: 0, count: 8)
            let haveCalibration = ok && psvr2_get_distortion_calibration(&calibration) == 0
            if ok {
                psvr2_set_brightness(HeadsetBrightness.value)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.usbRestarting = false
                guard ok else { return }
                print("[usb] PSVR2 reconnected, SLAM tracking restarted")
                if haveCalibration {
                    self.renderer.calibration = calibration
                    self.renderer.hasHardwareCalibration = true
                } else {
                    self.renderer.hasHardwareCalibration = false
                }
                self.renderer.resetIPDTracking()
                self.renderer.proximityEnabled = true
            }
        }
    }

    private func startWindowSweeper(vrScreen: NSScreen) {
        let deskScreen = NSScreen.screens.first { $0 != vrScreen } ?? vrScreen
        guard deskScreen != vrScreen else { return }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? vrScreen.frame.height
        func cgRect(_ f: NSRect) -> CGRect {
            CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
        }
        let sweeper = WindowSweeper(
            vrFrame: cgRect(vrScreen.frame), targetFrame: cgRect(deskScreen.frame))
        sweeper.onStray = { [weak self] name, moved in
            if moved {
                self?.renderer.overlay?.showOSD("Window \"\(name)\" moved to the monitor", duration: 4)
                print("[sweeper] window \"\(name)\" moved from the headset screen to the monitor")
            } else {
                self?.renderer.overlay?.showOSD(
                    "Window \"\(name)\" opened on the headset screen (see log)", duration: 6)
                print("[sweeper] Window \"\(name)\" is on the headset screen. For auto-move, grant access:")
                print("[sweeper] Settings → Privacy & Security → Accessibility → \"+\" → PSVR2Player.app")
            }
        }
        sweeper.start()
        self.sweeper = sweeper
    }

    private func showAccessHelper() {
        window.level = .normal
        guard accessHelperWindow == nil, let deskScreen = NSScreen.desktopScreen else { return }

        let size = NSSize(width: 520, height: 150)
        let frame = NSRect(
            x: deskScreen.frame.midX - size.width / 2,
            y: deskScreen.frame.midY - size.height / 2,
            width: size.width, height: size.height)

        let helper = NSWindow(
            contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false,
            screen: deskScreen)
        helper.title = "GAV PSVR2 Player — Disk Access"
        helper.level = .floating

        let label = NSTextField(wrappingLabelWithString:
            "Waiting for disk access.\n\n"
            + "Allow access in the system prompt if it appeared. "
            + "If there is no prompt, press the button below: \"Full Disk Access\" "
            + "and the app folder will open. Add PSVR2Player.app with the \"+\" button, "
            + "enable the toggle, then pick the disk again.")
        label.frame = NSRect(x: 20, y: 60, width: size.width - 40, height: size.height - 76)
        label.font = .systemFont(ofSize: 13)
        helper.contentView?.addSubview(label)

        let button = NSButton(title: "Open access settings", target: self,
                              action: #selector(openFullDiskAccess))
        button.frame = NSRect(x: 20, y: 16, width: 240, height: 32)
        button.bezelStyle = .rounded
        helper.contentView?.addSubview(button)

        helper.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        accessHelperWindow = helper
        print("[player] Access-waiting window opened on the monitor")
    }

    @objc private func openFullDiskAccess() {
        if let url = URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        print("[player] Full Disk Access → \"+\" → \(Bundle.main.bundleURL.path)")
    }

    private func hideAccessHelper() {
        if let helper = accessHelperWindow {
            helper.orderOut(nil)
            accessHelperWindow = nil
        }
        window.level = .mainMenu + 1
        window.orderFrontRegardless()
        if let control = remoteControl?.window {
            control.makeKeyAndOrderFront(nil)
        } else {
            window.makeKeyAndOrderFront(nil)
            if let view = playerView {
                window.makeFirstResponder(view)
            }
        }
    }

    private func activatePlayerForHeadset() {
        NSApp.activate(ignoringOtherApps: true)
        if let control = remoteControl?.window {
            control.makeKeyAndOrderFront(nil)
        } else if let win = window {
            win.makeKeyAndOrderFront(nil)
            if let view = playerView {
                win.makeFirstResponder(view)
            }
        }
    }

    private func syncNowPlayingState() {
        updateDisplaySleepAssertion()
        guard let r = renderer else { return }
        var np: [String: Any] = [
            "passthrough": r.fullPassthroughActive,
            "passthrough_peek": r.ctrlPeekActive,
            "peek_opacity": Double(PeekOpacityStore.current),
            "playlist_count": r.playlist.count,
            "playlist_index": r.playlistIndex,
            "auto_next": r.autoNext,
            "fn_mode": FnButtonModeStore.current.rawValue,
        ]
        if let v = r.video {
            np["file"] = v.url.isFileURL ? v.url.path : v.url.absoluteString
            np["title"] = r.currentTitle ?? v.url.lastPathComponent
            np["paused"] = v.player.rate == 0
            np["tags"] = LibraryFeedbackStore.tags(for: v.url)
            let pos = v.player.currentTime().seconds
            if pos.isFinite {
                np["position"] = (pos * 10).rounded() / 10
            }
            if let item = v.player.currentItem, item.duration.isNumeric {
                np["duration"] = (item.duration.seconds * 10).rounded() / 10
            }
        } else {
            np["file"] = ""
            np["title"] = ""
            np["paused"] = true
        }
        PlayerBridgeSync.syncState(nowPlaying: np)
    }

    private func checkBridgeLaunch() {
        guard let pending = PlayerBridgeSync.pollPendingLaunch(),
              let target = pending.targetURL else { return }
        if let lid = pending.launchID, lid == lastConsumedLaunchID { return }
        lastConsumedLaunchID = pending.launchID
        recentBridgeURLKeys = pending.candidateKeys
        recentBridgeLaunchTime = CACurrentMediaTime()
        print("[bridge] received live launch request: \(pending.title ?? target.lastPathComponent)")
        loadVideo(target, preConsumedBridge: pending)
        if renderer?.wornState == true {
            activatePlayerForHeadset()
        }
    }

    private func checkBridgeCommands() {
        if let updatedCatalogTags = PlayerBridgeSync.pollPendingCatalogTags() {
            LibraryFeedbackStore.setCatalogTags(updatedCatalogTags)
            renderer?.overlay?.refreshControls()
        }
        guard let cmd = PlayerBridgeSync.pollPendingCommand(),
              let r = renderer else { return }
        print("[bridge] received live command: \(cmd.action)")
        switch cmd.action {
        case "play_pause":
            playerView?.perform(uiAction: .playPause)
        case "play":
            if let p = r.video?.player, p.rate == 0 {
                playerView?.perform(uiAction: .playPause)
            }
        case "pause":
            if let p = r.video?.player, p.rate != 0 {
                playerView?.perform(uiAction: .playPause)
            }
        case "seek_rel":
            let rawDelta = (cmd.value as? NSNumber)?.doubleValue ?? 15.0
            guard rawDelta.isFinite else { break }
            let delta = max(-86400.0, min(86400.0, rawDelta))
            if let p = r.video?.player {
                let cur = p.currentTime().seconds
                if cur.isFinite {
                    let target = max(0, cur + delta)
                    p.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                           toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
                }
            }
        case "next":
            playNext(random: false)
            activatePlayerForHeadset()
        case "prev":
            playPrev()
            activatePlayerForHeadset()
        case "recenter":
            r.tracker.requestRecenter()
            r.overlay?.showOSD("Recentered")
        case "full_recenter":
            r.tracker.requestFullRecenter()
            r.overlay?.showOSD("Centered on gaze direction")
        case "toggle_passthrough":
            r.togglePassthrough()
        case "exit_passthrough":
            if r.fullPassthroughActive {
                r.exitPassthrough(resumeIfPaused: true)
            }
            activatePlayerForHeadset()
        case "set_audio_target":
            if let targetStr = cmd.value as? String, let target = AudioTarget(rawValue: targetStr) {
                AudioTargetStore.current = target
                r.video?.applyAudioRouting()
                r.overlay?.showOSD("Audio: \(target.label)")
            } else {
                playerView?.toggleAudioTarget()
            }
        case "toggle_fn_mode":
            toggleFnMode()
        case "set_peek_opacity":
            let parsedVal: Float?
            if let num = cmd.value as? NSNumber {
                parsedVal = num.floatValue
            } else if let s = cmd.value as? String, let d = Float(s) {
                parsedVal = d
            } else {
                parsedVal = nil
            }
            if let val = parsedVal, val.isFinite {
                PeekOpacityStore.current = val
                let pct = Int((PeekOpacityStore.current * 100).rounded())
                if !r.fullPassthroughActive {
                    r.overlay?.showOSD("Peek Ctrl: \(pct)%")
                }
                print("[passthrough] Ctrl peek opacity: \(pct)%")
            }
        case "stop":
            if r.fullPassthroughActive {
                r.exitPassthrough(resumeIfPaused: false)
            }
            r.stopVideo()
            activatePlayerForHeadset()
        case "set_catalog_tags":
            if let tags = PlayerBridgeSync.parseTagArray(cmd.value) {
                LibraryFeedbackStore.setCatalogTags(tags)
                r.overlay?.refreshControls()
            }
        case "set_tags":
            if let tags = PlayerBridgeSync.parseTagArray(cmd.value) {
                r.setTags(tags, fromHeadset: false)
            }
        default:
            break
        }
        syncNowPlayingState()
        remoteControl?.updateStatus(renderer: r)
    }

    func openPlaylistEntry(at index: Int, skipDirection: Int = 0) {
        guard let renderer, index >= 0, index < renderer.playlist.count else { return }
        renderer.playlistIndex = index
        let entry = renderer.playlist[index]
        loadVideo(entry.url, overrideEntry: entry, skipDirection: skipDirection)
    }

    private func siblingVideos(around url: URL) -> (files: [URL], index: Int)? {
        guard url.isFileURL,
              let siblings = try? VideoFileFilter.siblingVideos(around: url),
              siblings.count > 1,
              let idx = siblings.firstIndex(where: { $0.standardizedFileURL == url.standardizedFileURL }) else {
            return nil
        }
        return (siblings, idx)
    }

    func playNext(random: Bool = false) {
        guard let renderer else { return }
        if renderer.playlist.count <= 1 {
            if let curURL = renderer.video?.url, let sib = siblingVideos(around: curURL) {
                let nextIdx = random
                    ? ((sib.index + Int.random(in: 1..<sib.files.count)) % sib.files.count)
                    : ((sib.index + 1) % sib.files.count)
                loadVideo(sib.files[nextIdx], skipDirection: 1)
                return
            }
            renderer.overlay?.showOSD("Queue is empty")
            return
        }
        let nextIdx: Int
        if random {
            var cand = Int.random(in: 0..<renderer.playlist.count)
            if cand == renderer.playlistIndex {
                cand = (cand + 1) % renderer.playlist.count
            }
            nextIdx = cand
        } else {
            nextIdx = (max(-1, renderer.playlistIndex) + 1) % renderer.playlist.count
        }
        openPlaylistEntry(at: nextIdx, skipDirection: 1)
    }

    func playPrev() {
        guard let renderer else { return }
        if renderer.playlist.count <= 1 {
            if let curURL = renderer.video?.url, let sib = siblingVideos(around: curURL) {
                let prevIdx = (sib.index - 1 + sib.files.count) % sib.files.count
                loadVideo(sib.files[prevIdx], skipDirection: -1)
                return
            }
            renderer.overlay?.showOSD("Queue is empty")
            return
        }
        let prevIdx = (max(0, renderer.playlistIndex) - 1 + renderer.playlist.count) % renderer.playlist.count
        openPlaylistEntry(at: prevIdx, skipDirection: -1)
    }

    func loadVideo(_ url: URL,
                   overrideEntry: PlaylistEntry? = nil,
                   preConsumedBridge: PlayerBridgeSync.LaunchOverride? = nil,
                   skipDirection: Int = 0) {
        guard let renderer else { return }
        if skipDirection == 0 {
            consecutiveUnplayableSkips = 0
            unplayableSkipDirection = 1
        } else {
            unplayableSkipDirection = skipDirection
        }
        loadGeneration &+= 1
        let gen = loadGeneration

        if renderer.fullPassthroughActive {
            renderer.exitPassthrough(resumeIfPaused: false)
        }
        renderer.autoPaused = false
        renderer.pausedByPassthrough = false
        renderer.stopWallVideos()
        renderer.video?.stop()
        renderer.video = nil
        renderer.loopA = nil
        renderer.loopB = nil

        let bridgeOverride = preConsumedBridge ?? PlayerBridgeSync.consumeLaunchOverride(for: url)
        let effectiveURL = bridgeOverride?.targetURL ?? url
        if let lid = bridgeOverride?.launchID {
            lastConsumedLaunchID = lid
        }
        if let ov = bridgeOverride, !ov.candidateKeys.isEmpty {
            recentBridgeURLKeys = ov.candidateKeys
            recentBridgeLaunchTime = CACurrentMediaTime()
        }
        if let audioPref = bridgeOverride?.audioTarget {
            AudioTargetStore.current = audioPref
        }
        if let peekPref = bridgeOverride?.peekOpacity {
            PeekOpacityStore.current = peekPref
        }
        if let catalogTags = bridgeOverride?.catalogTags {
            LibraryFeedbackStore.setCatalogTags(catalogTags)
        } else if let fileCatalogTags = PlayerBridgeSync.pollPendingCatalogTags() {
            LibraryFeedbackStore.setCatalogTags(fileCatalogTags)
        }

        let effectiveKey = PlayerBridgeSync.canonicalKey(for: effectiveURL)
        if let ov = bridgeOverride, !ov.playlist.isEmpty {
            renderer.playlist = ov.playlist
            renderer.autoNext = ov.autoNext
            renderer.playlistIndex = ov.playlist.firstIndex(where: {
                PlayerBridgeSync.canonicalKey(for: $0.url) == effectiveKey
            }) ?? 0
        } else if !renderer.playlist.isEmpty, overrideEntry == nil {
            if let idx = renderer.playlist.firstIndex(where: {
                PlayerBridgeSync.canonicalKey(for: $0.url) == effectiveKey
            }) {
                renderer.playlistIndex = idx
            }
        }

        renderer.detection = PlaybackConfig.detect(from: effectiveURL.lastPathComponent)
        let remembered = FormatStore.config(for: effectiveURL)
        renderer.hasManualFormatOverride = remembered != nil
        var initialConfig = remembered ?? renderer.detection.config

        func applyFormatOverrides(proj: Projection?, stereo: StereoLayout?, fov: Float?, flip: Float?,
                                  depth: Float?, zoom: Float?, pitchDeg: Float?, spatial: Bool?) {
            if let p = proj {
                initialConfig.projection = p
                renderer.detection.config.projection = p
                renderer.detection.projectionFromName = true
            }
            if let s = stereo {
                initialConfig.stereo = s
                renderer.detection.config.stereo = s
                renderer.detection.stereoFromName = true
            }
            if let fov {
                initialConfig.fisheyeFovDeg = fov
                renderer.detection.config.fisheyeFovDeg = fov
            }
            if let flip {
                initialConfig.flipV = flip
                renderer.detection.config.flipV = flip
            }
            if let depth {
                initialConfig.depth = depth
                renderer.detection.config.depth = depth
            }
            if let zoom {
                initialConfig.zoom = zoom
                renderer.detection.config.zoom = zoom
            }
            if let pitchDeg {
                initialConfig.pitchDeg = pitchDeg
                renderer.detection.config.pitchDeg = pitchDeg
            }
            if let spatial {
                initialConfig.spatialAudio = spatial
                renderer.detection.config.spatialAudio = spatial
            }
        }

        if let pe = overrideEntry {
            applyFormatOverrides(proj: pe.projection, stereo: pe.stereo, fov: pe.fisheyeFovDeg, flip: pe.flipV,
                                 depth: pe.depth, zoom: pe.zoom, pitchDeg: pe.pitchDeg, spatial: pe.spatialAudio)
        }
        if let ov = bridgeOverride {
            applyFormatOverrides(proj: ov.projection, stereo: ov.stereo, fov: ov.fisheyeFovDeg, flip: ov.flipV,
                                 depth: ov.depth, zoom: ov.zoom, pitchDeg: ov.pitchDeg, spatial: ov.spatialAudio)
        }
        // Set config before renderer.video so config.didSet does not treat initial overrides as a manual FormatStore edit.
        renderer.config = initialConfig
        renderer.tracker.basePitchDeg = initialConfig.pitchDeg
        renderer.playbackRate = 1.0

        let displayTitle = bridgeOverride?.title ?? overrideEntry?.title ?? effectiveURL.lastPathComponent
        renderer.currentTitle = displayTitle

        if let cachedReason = UnplayableStore.reasonIfMarkedUnplayable(for: effectiveURL) {
            // If a previously marked hev1 file can be losslessly 4-byte patched in place, fix it now
            if cachedReason.contains("hev1"), effectiveURL.isFileURL,
               let detail = HevcTagFixer.tryPatchInPlace(url: effectiveURL) {
                UnplayableStore.clear(for: effectiveURL)
                print("[video] auto-patched cached hev1 → hvc1 in place (\(detail)): \(effectiveURL.lastPathComponent)")
            } else {
                handleUnplayableVideo(url: effectiveURL, title: displayTitle, reason: cachedReason,
                                      overrideEntry: overrideEntry, generation: gen)
                return
            }
        }

        if effectiveURL.isFileURL {
            let resolvedConfig = initialConfig
            remoteControl?.updateStatus(renderer: renderer)
            Task.detached(priority: .userInitiated) { [weak self] in
                let reason = await VideoPreflight.checkPlayability(url: effectiveURL)
                await MainActor.run { [weak self] in
                    guard let self, self.loadGeneration == gen else { return }
                    if let reason {
                        UnplayableStore.markUnplayable(effectiveURL, reason: reason)
                        self.handleUnplayableVideo(url: effectiveURL, title: displayTitle, reason: reason,
                                                   overrideEntry: overrideEntry, generation: gen)
                        return
                    }
                    UnplayableStore.clear(for: effectiveURL)
                    self.lastUnplayableHev1URL = nil
                    self.remoteControl?.setPendingHev1FixURL(nil)
                    self.consecutiveUnplayableSkips = 0
                    self.startPlayback(
                        effectiveURL: effectiveURL,
                        displayTitle: displayTitle,
                        overrideEntry: overrideEntry,
                        bridgeOverride: bridgeOverride,
                        initialConfig: resolvedConfig,
                        remembered: remembered)
                }
            }
            return
        }

        consecutiveUnplayableSkips = 0
        startPlayback(
            effectiveURL: effectiveURL,
            displayTitle: displayTitle,
            overrideEntry: overrideEntry,
            bridgeOverride: bridgeOverride,
            initialConfig: initialConfig,
            remembered: remembered)
    }

    private func handleUnplayableVideo(url: URL,
                                       title: String,
                                       reason: String,
                                       overrideEntry: PlaylistEntry? = nil,
                                       generation: UInt64) {
        guard let renderer, loadGeneration == generation else { return }
        renderer.stopWallVideos()
        renderer.video?.stop()
        renderer.video = nil
        if reason.contains("hev1") && url.isFileURL {
            lastUnplayableHev1URL = url
            lastUnplayableHev1Entry = overrideEntry
            remoteControl?.setPendingHev1FixURL(url)
        }
        print("[video] UNPLAYABLE (\(reason)): \(url.lastPathComponent)")

        consecutiveUnplayableSkips += 1
        let candidatesCount: Int = renderer.playlist.count > 1
            ? renderer.playlist.count
            : (siblingVideos(around: url)?.files.count ?? 1)

        if candidatesCount <= 1 || consecutiveUnplayableSkips >= candidatesCount {
            consecutiveUnplayableSkips = 0
            let detail = "\(title) — \(reason). No other playable video."
            remoteControl?.showAlert(title: "⚠️ Video not playable", detail: detail, duration: 14)
            renderer.overlay?.showOSD("⚠️ \(title): \(reason)", duration: 7)
            renderer.overlay?.openPicker()
            syncNowPlayingState()
            remoteControl?.updateStatus(renderer: renderer)
            return
        }

        let detail = "\(title) — \(reason) · Skipping to next video"
        remoteControl?.showAlert(title: "⚠️ Video not playable (skipped)", detail: detail, duration: 12)
        renderer.overlay?.showOSD("⚠️ Skipped: \(title) (\(reason))", duration: 5.5)
        advanceAfterUnplayable(from: url)
    }

    private func advanceAfterUnplayable(from url: URL) {
        guard let renderer else { return }
        let dir = unplayableSkipDirection >= 0 ? 1 : -1

        if renderer.playlist.count > 1 {
            let count = renderer.playlist.count
            let start = max(0, renderer.playlistIndex)
            for step in 1..<count {
                let idx = ((start + step * dir) % count + count) % count
                let entry = renderer.playlist[idx]
                if UnplayableStore.reasonIfMarkedUnplayable(for: entry.url) == nil {
                    openPlaylistEntry(at: idx, skipDirection: dir)
                    return
                }
            }
        } else if let sib = siblingVideos(around: url) {
            let count = sib.files.count
            for step in 1..<count {
                let idx = ((sib.index + step * dir) % count + count) % count
                let cand = sib.files[idx]
                if UnplayableStore.reasonIfMarkedUnplayable(for: cand) == nil {
                    loadVideo(cand, skipDirection: dir)
                    return
                }
            }
        }

        consecutiveUnplayableSkips = 0
        remoteControl?.showAlert(
            title: "⚠️ Video not playable",
            detail: "All videos in the queue are unplayable on macOS.",
            duration: 14)
        renderer.overlay?.showOSD("⚠️ No playable video in queue", duration: 7)
        renderer.overlay?.openPicker()
        syncNowPlayingState()
        remoteControl?.updateStatus(renderer: renderer)
    }

    private func startPlayback(effectiveURL: URL,
                               displayTitle: String,
                               overrideEntry: PlaylistEntry?,
                               bridgeOverride: PlayerBridgeSync.LaunchOverride?,
                               initialConfig: PlaybackConfig,
                               remembered: PlaybackConfig?) {
        guard let renderer else { return }
        let gen = loadGeneration
        let vs = VideoSource(url: effectiveURL, device: renderer.device, spatialAudio: initialConfig.spatialAudio)
        let handleRuntimeFailure: (String) -> Void = { [weak self, weak vs] reason in
            guard let self, let vs, self.renderer?.video === vs, self.loadGeneration == gen else { return }
            UnplayableStore.markUnplayable(effectiveURL, reason: reason)
            self.handleUnplayableVideo(url: effectiveURL, title: displayTitle, reason: reason,
                                       overrideEntry: overrideEntry, generation: gen)
        }
        vs.onUnsupported = handleRuntimeFailure
        vs.onFailed = handleRuntimeFailure
        vs.onAudioMutedFallback = { [weak renderer] in
            renderer?.overlay?.showOSD("🔇 No PSVR2 headphones — press [A] for Mac audio", duration: 4.5)
        }
        vs.onPlaybackEnded = { [weak self, weak renderer] in
            guard let self, let renderer else { return }
            if renderer.autoNext && renderer.playlist.count > 1 {
                self.playNext(random: false)
            }
        }
        vs.applyAudioRouting()
        if let saved = (UserDefaults.standard.object(forKey: "volume") as? NSNumber)?.floatValue, saved.isFinite {
            let clamped = max(0, min(1, saved))
            vs.player.volume = clamped
            renderer.masterVolume = clamped
        }
        renderer.video = vs
        if initialConfig.projection == .wall {
            renderer.syncWallVideos()
        }
        renderer.currentTitle = displayTitle
        renderer.overlay?.setCurrentFile(effectiveURL)

        let seededChapters = bridgeOverride?.chapters ?? overrideEntry?.chapters ?? []
        let seededBookmarks = bridgeOverride?.bookmarks ?? overrideEntry?.bookmarks ?? []
        renderer.chapters = seededChapters
        LibraryFeedbackStore.seedFromLaunch(
            url: effectiveURL,
            favorite: bridgeOverride?.favorite ?? overrideEntry?.favorite,
            rating: bridgeOverride?.rating ?? overrideEntry?.rating,
            bookmarks: seededBookmarks,
            tags: bridgeOverride?.tags ?? overrideEntry?.tags,
            isExternalLaunch: bridgeOverride != nil)
        renderer.bookmarks = LibraryFeedbackStore.bookmarks(for: effectiveURL)

        // Track metadata arrives later and fills in what the name left open
        vs.onFormatMetadata = { [weak renderer, weak vs] projectionKind, viewPacking, multiview in
            guard let renderer, let vs, renderer.video === vs else { return }
            let manual = renderer.hasManualFormatOverride || renderer.config != renderer.detection.config
            guard renderer.detection.apply(
                projectionKind: projectionKind, viewPacking: viewPacking, multiview: multiview),
                !manual else { return }
            renderer.config = renderer.detection.config
            print("[player] Format from track metadata: \(renderer.config.projection.label), "
                + "\(renderer.config.stereo.label)")
        }

        // Load optional sidecar .srt / .vtt subtitles
        renderer.subtitles = SubtitleTrack.loadSidecar(for: effectiveURL)

        var bannerSubtitle: String?
        if !effectiveURL.isFileURL {
            bannerSubtitle = "🌐 Streaming"
        }

        // Resume position (respect reset_resume, bridge resume_seconds, or saved ResumeStore position > 10s)
        let resumeTarget: Double?
        if bridgeOverride?.resetResume == true {
            ResumeStore.set(nil, for: effectiveURL)
            resumeTarget = nil
        } else if let explicit = bridgeOverride?.resumeSeconds, explicit > 10 {
            resumeTarget = explicit
        } else if let savedPos = ResumeStore.position(for: effectiveURL), savedPos > 10 {
            resumeTarget = savedPos
        } else {
            resumeTarget = nil
        }
        if let targetSec = resumeTarget {
            vs.player.seek(to: CMTime(seconds: targetSec, preferredTimescale: 600),
                           toleranceBefore: .zero, toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600))
            let resumeTag = "↩ Resumed \(FormatHelpers.formatDuration(targetSec))"
            bannerSubtitle = bannerSubtitle.map { "\($0) · \(resumeTag)" } ?? resumeTag
        }

        let startPaused = bridgeOverride?.startPaused
            ?? overrideEntry?.startPaused
            ?? LibraryFeedbackStore.hasTag("img", for: effectiveURL)
        if startPaused {
            vs.player.pause()
        } else {
            vs.player.rate = renderer.playbackRate
        }
        renderer.overlay?.refreshControls()
        renderer.showVideoInfoBanner(isPaused: startPaused, subtitle: bannerSubtitle, holdDuration: 3.4)
        vs.onDurationLoaded = { [weak self, weak renderer, weak vs] _ in
            guard let self, let renderer, let vs, renderer.video === vs else { return }
            renderer.showVideoInfoBanner(isPaused: vs.player.rate == 0, subtitle: bannerSubtitle, holdDuration: 3.2)
            self.remoteControl?.updateStatus(renderer: renderer)
            self.syncNowPlayingState()
        }
        syncNowPlayingState()
        remoteControl?.updateStatus(renderer: renderer)
        let config = renderer.config
        print("[player] File: \(displayTitle)")
        print("[player] Projection: \(config.projection.label), \(config.stereo.label)"
            + (config.projection == .fisheye ? ", FOV \(config.fisheyeFovDeg)°" : "")
            + (remembered != nil ? " (remembered manual choice)" : ""))
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let act = sleepActivity {
            ProcessInfo.processInfo.endActivity(act)
            sleepActivity = nil
        }
        bridgePollTimer?.invalidate()
        bridgePollTimer = nil
        statusTimer?.invalidate()
        statusTimer = nil
        usbTimer?.invalidate()
        usbTimer = nil
        sweeper?.stop()
        sweeper = nil
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let rightDragMonitor {
            NSEvent.removeMonitor(rightDragMonitor)
            self.rightDragMonitor = nil
        }
        if let mouseCaptureMonitor {
            NSEvent.removeMonitor(mouseCaptureMonitor)
            self.mouseCaptureMonitor = nil
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        remoteControl?.cleanup()
        renderer?.stopWallVideos()
        renderer?.video?.savePosition()
        renderer?.video?.stop()
        renderer?.overlay?.hide()
        if let link = cvLink {
            CVDisplayLinkStop(link)
            cvLink = nil
        }
        renderer?.passthrough?.stopAndWait()
        psvr2_stop()
    }
}
