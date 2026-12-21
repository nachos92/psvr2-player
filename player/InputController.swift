// Window view, keyboard shortcuts, mouse/scroll interaction, and UI action dispatch.

import AppKit
import AVFoundation
import MetalKit

enum KeyCode {
    static let a: UInt16 = 0
    static let s: UInt16 = 1
    static let d: UInt16 = 2
    static let f: UInt16 = 3
    static let h: UInt16 = 4
    static let g: UInt16 = 5
    static let z: UInt16 = 6
    static let x: UInt16 = 7
    static let c: UInt16 = 8
    static let v: UInt16 = 9
    static let b: UInt16 = 11
    static let q: UInt16 = 12
    static let w: UInt16 = 13
    static let e: UInt16 = 14
    static let r: UInt16 = 15
    static let y: UInt16 = 16
    static let t: UInt16 = 17
    static let one: UInt16 = 18
    static let two: UInt16 = 19
    static let three: UInt16 = 20
    static let four: UInt16 = 21
    static let five: UInt16 = 23
    static let equal: UInt16 = 24
    static let nine: UInt16 = 25
    static let minus: UInt16 = 27
    static let zero: UInt16 = 29
    static let rightBracket: UInt16 = 30
    static let o: UInt16 = 31
    static let u: UInt16 = 32
    static let leftBracket: UInt16 = 33
    static let i: UInt16 = 34
    static let p: UInt16 = 35
    static let l: UInt16 = 37
    static let j: UInt16 = 38
    static let k: UInt16 = 40
    static let comma: UInt16 = 43
    static let n: UInt16 = 45
    static let m: UInt16 = 46
    static let period: UInt16 = 47
    static let space: UInt16 = 49
    static let escape: UInt16 = 53
    static let keypadPlus: UInt16 = 69
    static let keypadMinus: UInt16 = 78
    static let keypad1: UInt16 = 83
    static let keypad2: UInt16 = 84
    static let keypad3: UInt16 = 85
    static let keypad4: UInt16 = 86
    static let keypad5: UInt16 = 87
    static let pageUp: UInt16 = 116
    static let pageDown: UInt16 = 121
    static let leftArrow: UInt16 = 123
    static let rightArrow: UInt16 = 124
    static let downArrow: UInt16 = 125
    static let upArrow: UInt16 = 126
}

final class PlayerView: MTKView {
    var renderer: Renderer?

    private static let invisibleCursor: NSCursor = {
        let img = NSImage(size: NSSize(width: 1, height: 1))
        return NSCursor(image: img, hotSpot: .zero)
    }()

    override func resetCursorRects() {
        if renderer?.overlay?.captureEnabled == true {
            addCursorRect(bounds, cursor: Self.invisibleCursor)
        } else {
            super.resetCursorRects()
        }
    }

    override var acceptsFirstResponder: Bool { true }
    // Clicks on the non-key headset window (the key window is the remote on the monitor)
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func keyDown(with event: NSEvent) {
        guard let r = renderer else { return }
        switch event.keyCode {
        case KeyCode.q, KeyCode.escape:
            print("[player] quit")
            NSApp.terminate(nil)
        case KeyCode.space:
            togglePause()
        case KeyCode.r:
            r.tracker.requestRecenter()
            print("[player] recenter")
        case KeyCode.f:
            cycleProjection()
        case KeyCode.g:
            cycleStereo()
        case KeyCode.v:
            r.config.flipV *= -1
            print("[player] vertical flip: \(r.config.flipV < 0 ? "on" : "off")")
        case KeyCode.a:
            toggleAudioTarget()
        case KeyCode.b:
            r.togglePassthrough()
        case KeyCode.m:
            guard let pt = r.passthrough, pt.active else { break }
            let mode = pt.cycleSource()
            r.overlay?.showOSD(mode.label)
            print("[passthrough] mode: \(mode.label)")
        case KeyCode.comma, KeyCode.period:
            let delta: Float = event.keyCode == KeyCode.period ? 0.005 : -0.005
            if let pt = r.passthrough, pt.active {
                pt.convergence = max(-0.15, min(0.15, pt.convergence + delta))
                r.overlay?.showOSD(String(format: "Convergence: %+.3f", pt.convergence))
                print(String(format: "[passthrough] convergence: %+.3f", pt.convergence))
            } else if r.video != nil, r.config.stereo != .mono {
                r.config.depth = max(-0.1, min(0.1, r.config.depth + delta))
                r.overlay?.showOSD(String(format: "Depth: %+.3f", r.config.depth))
                print(String(format: "[player] stereo depth: %+.3f", r.config.depth))
            }
        case KeyCode.leftArrow:
            if event.modifierFlags.contains(.shift) {
                r.overlay?.hide()
                r.onPlayPrev?()
            } else {
                seek(by: -15)
            }
        case KeyCode.rightArrow:
            if event.modifierFlags.contains(.shift) {
                r.overlay?.hide()
                r.onPlayNext?(false)
            } else {
                seek(by: 15)
            }
        case KeyCode.upArrow:
            changeVolume(by: 0.05)
        case KeyCode.downArrow:
            changeVolume(by: -0.05)
        case KeyCode.p:
            r.tracker.predictionEnabled.toggle()
            print("[player] pose prediction: \(r.tracker.predictionEnabled ? "on" : "off")")
        case KeyCode.s:
            r.scanlineEnabled.toggle()
            print("[player] scanout correction: \(r.scanlineEnabled ? "on" : "off")")
        case KeyCode.c:
            r.chromaticEnabled.toggle()
            print("[player] chromatic correction: \(r.chromaticEnabled ? "on" : "off")")
        case KeyCode.d:
            if let layer = self.layer as? CAMetalLayer {
                layer.displaySyncEnabled.toggle()
                print("[player] presentation vsync: \(layer.displaySyncEnabled ? "on" : "off")")
            }
        case KeyCode.rightBracket, KeyCode.leftBracket:
            let step: Float = event.keyCode == KeyCode.rightBracket ? 0.002 : -0.002
            if r.tracker.displayTimedLookahead {
                r.tracker.lookaheadBiasS = max(-0.03, min(0.03, r.tracker.lookaheadBiasS + step))
            } else {
                r.tracker.extraLookaheadS = max(0, min(0.08, r.tracker.extraLookaheadS + step))
            }
            r.overlay?.showOSD("Lookahead: \(r.lookaheadDescription)")
            print("[player] pose lookahead: \(r.lookaheadDescription)")
        case KeyCode.t:
            r.tracker.displayTimedLookahead.toggle()
            r.overlay?.showOSD("Lookahead: \(r.lookaheadDescription)")
            print("[player] pose lookahead: \(r.lookaheadDescription)")
        case KeyCode.nine, KeyCode.zero:
            if let pt = r.passthrough, pt.active {
                let delta: Float = event.keyCode == KeyCode.zero ? 0.2 : -0.2
                pt.brightness = max(0.6, min(3.0, ((pt.brightness + delta) * 10).rounded() / 10))
                r.overlay?.showOSD("Cam Brightness \(Int((pt.brightness * 100).rounded()))%")
                print("[passthrough] camera brightness: \(Int((pt.brightness * 100).rounded()))%")
            } else {
                let value = HeadsetBrightness.change(by: event.keyCode == KeyCode.zero ? 0.1 : -0.1)
                r.overlay?.showOSD("Brightness \(Int((value * 100).rounded()))%")
                print("[player] display brightness: \(Int((value * 100).rounded()))%")
            }
        case KeyCode.equal, KeyCode.keypadPlus:
            changeFov(by: 5)
        case KeyCode.minus, KeyCode.keypadMinus:
            changeFov(by: -5)
        case KeyCode.l:
            r.toggleLoopPoint()
        case KeyCode.z:
            let delta: Float = event.modifierFlags.contains(.shift) ? -0.1 : 0.1
            if let pt = r.passthrough, pt.active {
                let z = pt.changeZoom(by: delta)
                r.overlay?.showOSD(String(format: "Cam Zoom %.2g×", z))
                print(String(format: "[passthrough] camera zoom: %.2g×", z))
            } else {
                r.changeZoom(by: delta)
            }
        case KeyCode.x:
            r.cycleBedPitch()
        case KeyCode.y:
            r.config.spatialAudio.toggle()
            r.overlay?.showOSD("Spatial Audio: \(r.config.spatialAudio ? "ON" : "OFF")")
            r.overlay?.redrawSoon()
        case KeyCode.o:
            r.cycleSharpness()
        case KeyCode.u:
            r.cycleBlackLevel()
        case KeyCode.i:
            r.cycleGamma()
        case KeyCode.w:
            r.cycleSaturation()
        case KeyCode.k:
            r.addBookmarkAtCurrentTime()
        case KeyCode.j:
            r.jumpToMarker(forward: false)
        case KeyCode.n:
            r.jumpToMarker(forward: true)
        case KeyCode.h:
            r.toggleFavorite()
        case KeyCode.e:
            r.onPlayNext?(event.modifierFlags.contains(.shift))
        case KeyCode.pageUp:
            r.onPlayPrev?()
        case KeyCode.pageDown:
            r.onPlayNext?(false)
        case KeyCode.one, KeyCode.keypad1: r.setRating(1)
        case KeyCode.two, KeyCode.keypad2: r.setRating(2)
        case KeyCode.three, KeyCode.keypad3: r.setRating(3)
        case KeyCode.four, KeyCode.keypad4: r.setRating(4)
        case KeyCode.five, KeyCode.keypad5: r.setRating(5)
        default:
            break
        }
    }

    private func changeFov(by delta: Float) {
        guard let r = renderer else { return }
        if let pt = r.passthrough, pt.active {
            pt.fovDeg = max(60, min(220, pt.fovDeg + delta))
            r.overlay?.showOSD("Camera FOV: \(Int(pt.fovDeg))°")
            print("[passthrough] camera FOV: \(Int(pt.fovDeg))°")
            return
        }
        r.config.fisheyeFovDeg += delta
        if r.config.projection == .fisheye {
            print("[player] fisheye FOV: \(r.config.fisheyeFovDeg)°")
        } else {
            print("[player] fisheye FOV: \(r.config.fisheyeFovDeg)° — only affects the fisheye projection (switch with F)")
        }
    }

    private func changeVolume(by delta: Float) {
        guard let r = renderer, let video = r.video else { return }

        if let current = video.deviceVolume() {
            let target = max(0, min(1, current + delta))
            if video.setDeviceVolume(target) {
                video.player.volume = 1
                let percent = Int((target * 100).rounded())
                r.overlay?.showOSD("Volume \(percent)%")
                print("[player] headset volume (hardware): \(percent)%")
                return
            }
        }

        let p = video.player
        p.volume = max(0, min(1, p.volume + delta))
        r.masterVolume = p.volume
        let percent = Int((p.volume * 100).rounded())
        UserDefaults.standard.set(p.volume, forKey: "volume")
        r.overlay?.showOSD("Volume \(percent)%")
        print("[player] player volume: \(percent)%")
    }

    private var pendingSeek: (player: AVPlayer, target: CMTime)?
    private var seekGeneration = 0

    private func seek(_ p: AVPlayer, to target: CMTime, precise: Bool = false) {
        pendingSeek = (p, target)
        seekGeneration += 1
        let generation = seekGeneration
        let tolAfter: CMTime = precise ? CMTime(seconds: 0.5, preferredTimescale: 600) : .positiveInfinity
        p.seek(to: target, toleranceBefore: .zero, toleranceAfter: tolAfter) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.seekGeneration == generation else { return }
                self.pendingSeek = nil
            }
        }
    }

    func seek(by seconds: Double) {
        guard let p = renderer?.video?.player else { return }
        let base = pendingSeek.flatMap { $0.player === p ? $0.target : nil } ?? p.currentTime()
        var t = base.seconds + seconds
        if let item = p.currentItem, item.duration.isNumeric {
            t = min(t, item.duration.seconds)
        }
        seek(p, to: CMTime(seconds: max(0, t), preferredTimescale: 600), precise: abs(seconds) <= 30)
    }

    func seekToFraction(_ f: Double) {
        guard let p = renderer?.video?.player, let item = p.currentItem, item.duration.isNumeric else { return }
        let clamped = max(0, min(1, f))
        let target = item.duration.seconds * clamped
        seek(p, to: CMTime(seconds: target, preferredTimescale: 600), precise: false)
    }

    func togglePause() {
        guard let r = renderer, let p = r.video?.player else { return }
        let pausing = p.rate != 0 && p.timeControlStatus != .paused
        let t0 = CACurrentMediaTime()
        if pausing {
            p.pause()
            r.wallLeftVideo?.player.pause()
            r.wallRightVideo?.player.pause()
            if r.overlay?.active != true {
                r.showVideoInfoBanner(isPaused: true, holdDuration: 3.0)
            }
        } else {
            if p.rate != 0 && p.timeControlStatus == .paused {
                p.pause()
            }
            p.rate = r.playbackRate
            r.wallLeftVideo?.player.rate = r.playbackRate
            r.wallRightVideo?.player.rate = r.playbackRate
            if r.overlay?.active != true {
                r.showVideoInfoBanner(isPaused: false, holdDuration: 1.6)
            }
        }
        let dtMs = (CACurrentMediaTime() - t0) * 1000
        r.overlay?.redrawSoon()
        r.onStateSyncNeeded?()
        let reason = p.reasonForWaitingToPlay?.rawValue ?? "none"
        print(String(format: "[player] %@ (rate=%.2f, tcs=%d, wait=%@, dt=%.1fms)",
                     p.rate == 0 ? "pause" : "play",
                     p.rate, p.timeControlStatus.rawValue, reason, dtMs))
    }

    func toggleAudioTarget() {
        guard let r = renderer else { return }
        let next: AudioTarget = AudioTargetStore.current == .headset ? .mac : .headset
        AudioTargetStore.current = next
        r.video?.applyAudioRouting()
        r.overlay?.showOSD("Audio: \(next.label)")
        r.overlay?.redrawSoon()
        r.onStateSyncNeeded?()
        print("[audio] output switched to: \(next.label)")
    }

    private func cycleProjection() {
        guard let r = renderer else { return }
        let all = Projection.allCases
        let idx = all.firstIndex(of: r.config.projection) ?? 0
        let next = all[(idx + 1) % all.count]
        r.config.projection = next
        print("[player] projection: \(next.label)")
    }

    private func cycleStereo() {
        guard let r = renderer else { return }
        let all = StereoLayout.allCases
        let idx = all.firstIndex(of: r.config.stereo) ?? 0
        let next = all[(idx + 1) % all.count]
        r.config.stereo = next
        print("[player] stereo: \(next.label)")
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard let r = renderer else { return }
        r.tracker.addManualRotation(dxPx: event.deltaX, dyPx: event.deltaY)
        r.overlay?.markActivity()
    }

    private var scrollAccum = 0.0

    override func scrollWheel(with event: NSEvent) {
        if event.momentumPhase != [] {
            return
        }
        scrollAccum += event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? 28 : 1)
        while abs(scrollAccum) >= 1 {
            let step = scrollAccum > 0 ? -1 : 1
            if renderer?.overlay?.active == true {
                renderer?.overlay?.scroll(rows: step)
            } else if renderer?.video != nil {
                if event.modifierFlags.contains(.shift) {
                    seek(by: Double(-step) * 5.0)
                    renderer?.overlay?.showOSD(step < 0 ? "Seek +5 s" : "Seek −5 s")
                } else {
                    changeVolume(by: Float(-step) * 0.05)
                }
            }
            scrollAccum -= scrollAccum > 0 ? 1 : -1
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let r = renderer, let overlay = r.overlay else { return }
        guard overlay.active else {
            overlay.wakeFromClick()
            return
        }
        if let action = overlay.click() {
            perform(uiAction: action)
            overlay.redrawSoon()
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let overlay = renderer?.overlay else { return }
        if let action = overlay.mouseUp() {
            perform(uiAction: action)
            overlay.redrawSoon()
        }
    }

    func perform(uiAction: UIAction) {
        guard let r = renderer else { return }
        switch uiAction {
        case .playPause: togglePause()
        case .seekBack: seek(by: -15)
        case .seekFwd: seek(by: 15)
        case .seekBack30: seek(by: -30)
        case .seekFwd30: seek(by: 30)
        case .volDown: changeVolume(by: -0.05)
        case .volUp: changeVolume(by: 0.05)
        case .recenter:
            r.tracker.requestRecenter()
            print("[player] recenter")
        case .cycleProjection: cycleProjection()
        case .cycleStereo: cycleStereo()
        case .prevVideo: r.onPlayPrev?()
        case .nextVideo: r.onPlayNext?(false)
        case .togglePassthrough: r.togglePassthrough()
        case .toggleAudioTarget: toggleAudioTarget()
        case .seekFraction(let f):
            guard let p = r.video?.player, let item = p.currentItem,
                  item.duration.isNumeric else { break }
            let target = max(0, item.duration.seconds * f)
            seek(p, to: CMTime(seconds: target, preferredTimescale: 600))
            print("[player] seek to \(Int(target.rounded())) s")
        }
    }
}
