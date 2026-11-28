// AVFoundation video decoding into native YUV Metal textures + head-tracked spatial audio tap.

import AVFoundation
import CoreAudio
import MediaToolbox
import Metal
import VideoToolbox
import os

// Thread-safe shared state for head-tracked spatial audio panning inside MTAudioProcessingTap.
// Accessed from both the main/render thread and CoreAudio's real-time audio render thread.
final class SpatialAudioContext {
    struct State {
        var enabled = false
        var yawRad: Float = 0
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    // Audio-thread-only state (smooths across buffer boundaries and avoids dropouts on lock contention)
    private var lastAudioState = State()
    private var prevGainL: Float = 1.0
    private var prevGainR: Float = 1.0
    private var lpStateL: Float = 0.0
    private var lpStateR: Float = 0.0
    private var delayBufL = [Float](repeating: 0, count: 64)
    private var delayBufR = [Float](repeating: 0, count: 64)
    private var delayWriteIdx: Int = 0

    func update(enabled: Bool, yawRad: Float) {
        stateLock.withLock { state in
            state.enabled = enabled
            state.yawRad = yawRad
        }
    }

    func processAudio(frames: Int, bufferListInOut: UnsafeMutablePointer<AudioBufferList>) {
        guard frames > 0 else { return }
        if let snap = stateLock.withLockIfAvailable({ $0 }) {
            lastAudioState = snap
        }

        let targetL: Float
        let targetR: Float
        let delaySamplesL: Int
        let delaySamplesR: Int
        let shadowAlphaL: Float
        let shadowAlphaR: Float
        if lastAudioState.enabled {
            // Smooth head-tracked stereo pan + binaural ITD (~0.58 ms max) + head-shadow low-pass
            let pan = max(-0.85, min(0.85, -sinf(lastAudioState.yawRad)))
            targetL = pan > 0 ? max(0.32, 1.0 - pan * 0.72) : 1.0
            targetR = pan < 0 ? max(0.32, 1.0 + pan * 0.72) : 1.0
            let maxItdSamples: Float = 28.0
            delaySamplesL = pan > 0 ? Int((pan * maxItdSamples).rounded()) : 0
            delaySamplesR = pan < 0 ? Int((-pan * maxItdSamples).rounded()) : 0
            // One-pole lowpass coeff (1.0 = bypass, 0.25 = muffled far ear)
            shadowAlphaL = pan > 0 ? max(0.25, 1.0 - pan * 0.65) : 1.0
            shadowAlphaR = pan < 0 ? max(0.25, 1.0 + pan * 0.65) : 1.0
        } else {
            targetL = 1.0
            targetR = 1.0
            delaySamplesL = 0
            delaySamplesR = 0
            shadowAlphaL = 1.0
            shadowAlphaR = 1.0
        }

        let startL = prevGainL
        let startR = prevGainR
        prevGainL = targetL
        prevGainR = targetR

        if startL == 1.0 && targetL == 1.0 && startR == 1.0 && targetR == 1.0 &&
           delaySamplesL == 0 && delaySamplesR == 0 {
            return
        }

        let abl = UnsafeMutableAudioBufferListPointer(bufferListInOut)
        let denom = Float(max(1, frames - 1))
        let stepL = (targetL - startL) / denom
        let stepR = (targetR - startR) / denom
        let mask = delayBufL.count - 1

        if abl.count == 2 {
            if let ptrL = abl[0].mData?.assumingMemoryBound(to: Float.self),
               let ptrR = abl[1].mData?.assumingMemoryBound(to: Float.self),
               abl[0].mDataByteSize >= UInt32(frames * MemoryLayout<Float>.size),
               abl[1].mDataByteSize >= UInt32(frames * MemoryLayout<Float>.size) {
                for i in 0..<frames {
                    let inL = ptrL[i]
                    let inR = ptrR[i]
                    delayBufL[delayWriteIdx] = inL
                    delayBufR[delayWriteIdx] = inR
                    let dL = delayBufL[(delayWriteIdx - delaySamplesL) & mask]
                    let dR = delayBufR[(delayWriteIdx - delaySamplesR) & mask]
                    delayWriteIdx = (delayWriteIdx + 1) & mask
                    lpStateL += shadowAlphaL * (dL - lpStateL)
                    lpStateR += shadowAlphaR * (dR - lpStateR)
                    ptrL[i] = lpStateL * (startL + Float(i) * stepL)
                    ptrR[i] = lpStateR * (startR + Float(i) * stepR)
                }
            }
        } else if abl.count == 1, abl[0].mNumberChannels == 2,
                  let ptr = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  abl[0].mDataByteSize >= UInt32(frames * 2 * MemoryLayout<Float>.size) {
            for i in 0..<frames {
                let inL = ptr[i * 2]
                let inR = ptr[i * 2 + 1]
                delayBufL[delayWriteIdx] = inL
                delayBufR[delayWriteIdx] = inR
                let dL = delayBufL[(delayWriteIdx - delaySamplesL) & mask]
                let dR = delayBufR[(delayWriteIdx - delaySamplesR) & mask]
                delayWriteIdx = (delayWriteIdx + 1) & mask
                lpStateL += shadowAlphaL * (dL - lpStateL)
                lpStateR += shadowAlphaR * (dR - lpStateR)
                ptr[i * 2] = lpStateL * (startL + Float(i) * stepL)
                ptr[i * 2 + 1] = lpStateR * (startR + Float(i) * stepR)
            }
        }
    }
}

private let spatialTapInit: MTAudioProcessingTapInitCallback = { tap, clientInfo, tapStorageOut in
    tapStorageOut.pointee = clientInfo
}

private let spatialTapFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
    let storage = MTAudioProcessingTapGetStorage(tap)
    Unmanaged<SpatialAudioContext>.fromOpaque(storage).release()
}

private let spatialTapProcess: MTAudioProcessingTapProcessCallback = { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
    let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut)
    guard status == noErr else { return }

    let storage = MTAudioProcessingTapGetStorage(tap)
    let ctx = Unmanaged<SpatialAudioContext>.fromOpaque(storage).takeUnretainedValue()
    ctx.processAudio(frames: Int(numberFramesOut.pointee), bufferListInOut: bufferListInOut)
}

final class VideoSource {
    let player: AVPlayer
    private var output: AVPlayerItemVideoOutput
    private var textureCache: CVMetalTextureCache?
    private weak var lastPixelBuffer: CVPixelBuffer?
    private(set) var textureY: MTLTexture?
    private(set) var textureCbCr: MTLTexture?
    // The CVMetalTexture wrappers (and the pixel buffer) behind the current
    // textures. They must stay alive until the GPU is done with the frame.
    private(set) var frameRefs: [AnyObject] = []
    private(set) var fullRange = false
    private(set) var bt2020 = false
    private(set) var isBGRA = false
    // 0 = SDR (BT.709 / sRGB), 1 = PQ (SMPTE ST 2084), 2 = HLG (ITU-R BT.2100)
    private(set) var transferFunction: Int32 = 0
    private(set) var naturalAspect: Float = 16.0 / 9.0
    private(set) var durationSeconds: Double?
    private(set) var audioDeviceID: AudioDeviceID?
    private(set) var audioRouteLabel: String = AudioTargetStore.current.label
    private(set) var unsupportedCodec: String?
    private var endObserver: NSObjectProtocol?
    private var rateObserver: NSKeyValueObservation?
    private var itemStatusObserver: NSKeyValueObservation?
    private var saveTimer: Timer?
    private var trackTasks: [Task<Void, Never>] = []
    private var isStopped = false
    private let spatialCtx = SpatialAudioContext()
    private var spatialTapRequested = false
    private var hardwareVolumeSupported: Bool?
    let url: URL
    let isWallCompanion: Bool
    var onUnsupported: ((String) -> Void)?
    var onFailed: ((String) -> Void)?
    var onPlaybackEnded: (() -> Void)?
    var onDurationLoaded: ((Double) -> Void)?
    var onAudioMutedFallback: (() -> Void)?
    // Format hints found in the track: ProjectionKind, ViewPackingKind, MV-HEVC stereo pair
    var onFormatMetadata: ((String?, String?, Bool) -> Void)?
    private var loggedFormat = false
    private var noFrameSince = CACurrentMediaTime()
    private var gotAnyFrame = false
    private var formatAttempt = 0

    private enum OutputRecipe {
        case attributes([String: Any]?)
        case settings([String: Any])
    }

    private static let yuvFormats: [OSType] = [
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    ]

    private static let formatAttempts: [OutputRecipe] = {
        var recipes: [OutputRecipe] = [
            // Native YUV: a third of the memory, important for 8K
            .attributes([
                kCVPixelBufferPixelFormatTypeKey as String: yuvFormats,
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]),
        ]
        // MV-HEVC (Apple/DeoVR stereo video): without an explicit layer
        // request the decoder may not deliver frames at all
        if #available(macOS 14.0, *) {
            recipes.append(.settings([
                kCVPixelBufferPixelFormatTypeKey as String: yuvFormats,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                AVVideoDecompressionPropertiesKey: [
                    kVTDecompressionPropertyKey_RequestedMVHEVCVideoLayerIDs as String: [0],
                ],
            ]))
        }
        recipes.append(contentsOf: [
            // 8-bit YUV only
            .attributes([
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]),
            // Let the system decide
            .attributes([kCVPixelBufferMetalCompatibilityKey as String: true]),
            .attributes(nil),
        ])
        return recipes
    }()

    init(url: URL, device: MTLDevice, isWallCompanion: Bool = false, spatialAudio: Bool = false) {
        self.url = url
        self.isWallCompanion = isWallCompanion
        let item = AVPlayerItem(url: url)
        // Without pitch correction, audio at rates != 1x turns into a squeak
        item.audioTimePitchAlgorithm = .timeDomain
        output = Self.makeOutput(attempt: 0)
        item.add(output)
        player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)

        describeTracks(item.asset)
        if !isWallCompanion && spatialAudio {
            spatialTapRequested = true
            spatialCtx.update(enabled: true, yawRad: 0)
            attachSpatialAudioTap(to: item)
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            if self.isWallCompanion {
                self.player.play()
                return
            }
            print("[player] end of file")
            if let dur = item.duration.isNumeric ? item.duration.seconds : nil {
                WatchedStore.setDuration(dur, for: self.url)
            }
            WatchedStore.setWatched(true, for: self.url)
            ResumeStore.set(nil, for: self.url) // watched to the end — restart
            self.onPlaybackEnded?()
        }

        if !isWallCompanion {
            rateObserver = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] p, _ in
                guard let self else { return }
                let statusStr: String
                switch p.timeControlStatus {
                case .paused: statusStr = "paused"
                case .waitingToPlayAtSpecifiedRate:
                    let reason = p.reasonForWaitingToPlay?.rawValue ?? "unknown"
                    statusStr = "waiting(\(reason))"
                case .playing: statusStr = "playing"
                @unknown default: statusStr = "unknown(\(p.timeControlStatus.rawValue))"
                }
                print("[video] timeControlStatus=\(statusStr), rate=\(p.rate), t=\(String(format: "%.2f", p.currentTime().seconds))s")
                _ = self
            }
            itemStatusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                switch item.status {
                case .readyToPlay:
                    print("[video] item readyToPlay (dur=\(item.duration.isNumeric ? String(format: "%.1fs", item.duration.seconds) : "?"))")
                case .failed:
                    let msg = item.error?.localizedDescription ?? "Errore decodifica video"
                    print("[video] item FAILED: \(msg)")
                    DispatchQueue.main.async {
                        self?.onFailed?(msg)
                    }
                default:
                    break
                }
            }
            // Save the position periodically so playback can resume there next time
            saveTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                self?.savePosition()
            }
        }
    }

    func updateSpatialAudio(enabled: Bool, yawRad: Float) {
        if enabled && !isWallCompanion && !spatialTapRequested, let item = player.currentItem {
            spatialTapRequested = true
            attachSpatialAudioTap(to: item)
        }
        spatialCtx.update(enabled: enabled, yawRad: yawRad)
    }

    private func attachSpatialAudioTap(to item: AVPlayerItem) {
        let task = Task { [weak self] in
            do {
                let tracks = try await item.asset.loadTracks(withMediaType: .audio)
                guard !Task.isCancelled, let audioTrack = tracks.first else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.player.currentItem === item else { return }
                    var callbacks = MTAudioProcessingTapCallbacks(
                        version: kMTAudioProcessingTapCallbacksVersion_0,
                        clientInfo: Unmanaged.passRetained(self.spatialCtx).toOpaque(),
                        init: spatialTapInit,
                        finalize: spatialTapFinalize,
                        prepare: nil,
                        unprepare: nil,
                        process: spatialTapProcess
                    )
                    var tapOut: MTAudioProcessingTap?
                    let err = MTAudioProcessingTapCreate(
                        kCFAllocatorDefault, &callbacks,
                        kMTAudioProcessingTapCreationFlag_PostEffects, &tapOut)
                    guard err == noErr, let tap = tapOut else {
                        Unmanaged<SpatialAudioContext>.fromOpaque(callbacks.clientInfo!).release()
                        print("[audio] MTAudioProcessingTapCreate failed: \(err)")
                        return
                    }
                    let params = AVMutableAudioMixInputParameters(track: audioTrack)
                    params.audioTapProcessor = tap
                    let mix = AVMutableAudioMix()
                    mix.inputParameters = [params]
                    item.audioMix = mix
                }
            } catch {
                if !Task.isCancelled {
                    print("[audio] failed to load audio tracks: \(error.localizedDescription)")
                }
            }
        }
        trackTasks.append(task)
    }

    func savePosition() {
        guard !isWallCompanion, let item = player.currentItem, item.duration.isNumeric else { return }
        let t = player.currentTime().seconds
        let d = item.duration.seconds
        WatchedStore.setDuration(d, for: url)
        guard t.isFinite, d > 60 else { return }
        if t >= d - 30 {
            WatchedStore.setWatched(true, for: url)
            ResumeStore.set(nil, for: url)
        } else if t >= 10 {
            ResumeStore.set(t, for: url)
        }
    }

    private static func decodeFourCC(_ code: OSType) -> String {
        String(bytes: [
            UInt8((code >> 24) & 0xff), UInt8((code >> 16) & 0xff),
            UInt8((code >> 8) & 0xff), UInt8(code & 0xff),
        ], encoding: .ascii) ?? "?"
    }

    private func describeTracks(_ asset: AVAsset) {
        let task = Task { [weak self] in
            do {
                let tracks = try await asset.loadTracks(withMediaType: .video)
                guard !Task.isCancelled, let self, let track = tracks.first else {
                    if !Task.isCancelled { print("[video] No video track found") }
                    return
                }
                let size = (try? await track.load(.naturalSize)) ?? .zero
                if size.width > 0 && size.height > 0 {
                    let rawAspect = Float(size.width / size.height)
                    await MainActor.run { [weak self] in
                        self?.naturalAspect = rawAspect
                    }
                }
                if let dur = (try? await asset.load(.duration))?.seconds, dur.isFinite, dur > 0 {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.durationSeconds = dur
                        self.onDurationLoaded?(dur)
                    }
                }
                let fps = (try? await track.load(.nominalFrameRate)) ?? 0
                let decodable = (try? await track.load(.isDecodable)) ?? false
                let playable = (try? await track.load(.isPlayable)) ?? false
                let formats = (try? await track.load(.formatDescriptions)) ?? []

                var codec = "?"
                var extra = ""
                if let desc = formats.first {
                    codec = Self.decodeFourCC(CMFormatDescriptionGetMediaSubType(desc))

                    if let exts = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
                        if exts.keys.contains(where: { $0.contains("Heroes") || $0.contains("MVHEVC") }) {
                            extra += ", MV-HEVC"
                        }
                        let projectionKind = exts["ProjectionKind"] as? String
                        let viewPacking = exts["ViewPackingKind"] as? String
                        let multiview = exts["HasLeftStereoEyeView"] as? Bool == true
                            && exts["HasRightStereoEyeView"] as? Bool == true
                        if let projectionKind { extra += ", projection \(projectionKind)" }
                        if let viewPacking { extra += ", packing \(viewPacking)" }
                        if projectionKind != nil || viewPacking != nil || multiview {
                            await MainActor.run { [weak self] in
                                self?.onFormatMetadata?(projectionKind, viewPacking, multiview)
                            }
                        }
                    }
                    extra += ", layers: \(formats.count)"
                }

                print("[video] Track: \(codec), \(Int(size.width))x\(Int(size.height)), "
                    + "\(String(format: "%.0f", fps)) fps, "
                    + "decodable: \(decodable ? "yes" : "NO"), "
                    + "playable: \(playable ? "yes" : "NO")\(extra)")

                if codec == "hev1" || !decodable || !playable {
                    let isHev1 = (codec == "hev1")
                    let reason = isHev1
                        ? "Codec hev1 non supportato su macOS"
                        : (!decodable ? "Codec \(codec) non decodificabile su macOS" : "Traccia video \(codec) non riproducibile")
                    print("[video] \(reason)")
                    if self.url.isFileURL {
                        print("[video]   tools/fix-hev1 \"\(self.url.path)\"")
                    }
                    let detectedCodec = codec
                    await MainActor.run { [weak self] in
                        guard let self, !self.isStopped else { return }
                        self.unsupportedCodec = detectedCodec
                        self.gotAnyFrame = true
                        self.player.pause()
                        self.onUnsupported?(reason)
                    }
                }
            } catch {
                if !Task.isCancelled {
                    print("[video] Failed to inspect tracks: \(error.localizedDescription)")
                }
            }
        }
        trackTasks.append(task)
    }

    // Explicit stop when replacing the file (must be called on main thread)
    func stop() {
        guard !isStopped else { return }
        isStopped = true
        for t in trackTasks { t.cancel() }
        trackTasks.removeAll()
        savePosition()
        saveTimer?.invalidate()
        saveTimer = nil
        rateObserver?.invalidate()
        rateObserver = nil
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        frameRefs.removeAll()
        textureY = nil
        textureCbCr = nil
        lastPixelBuffer = nil
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    deinit {
        if !isStopped {
            for t in trackTasks { t.cancel() }
            saveTimer?.invalidate()
            rateObserver?.invalidate()
            rateObserver = nil
            itemStatusObserver?.invalidate()
            itemStatusObserver = nil
            player.pause()
            if let endObserver {
                NotificationCenter.default.removeObserver(endObserver)
            }
        }
        print("[video] source released: \(url.lastPathComponent)")
    }

    func applyAudioRouting() {
        switch AudioTargetStore.current {
        case .headset:
            routeAudioToHeadset()
        case .mac:
            routeAudioToMac()
        }
    }

    func routeAudioToMac(fallbackReason: String? = nil, muted: Bool = false) {
        player.audioOutputDeviceUniqueID = nil
        player.isMuted = muted
        audioDeviceID = nil
        hardwareVolumeSupported = nil
        audioRouteLabel = fallbackReason ?? AudioTarget.mac.label
        print("[audio] Audio routed to Mac default output" + (muted ? " [MUTED]" : "") + (fallbackReason.map { " (\($0))" } ?? ""))
    }

    func routeAudioToHeadset() {
        // Find the USB "PS VR2" audio output via CoreAudio and route sound there.
        // DisplayPort/HDMI PS VR2 endpoints (e.g. EDID 4DD9) stall CoreAudio StartIO for ~10s and abort playback.
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return }

        struct Candidate {
            let id: AudioDeviceID
            let name: String
            let uid: String
            let transport: UInt32
            let streamSize: UInt32
        }
        var usbCandidate: Candidate?
        var otherCandidate: Candidate?
        var allOutputs: [String] = []

        for id in ids {
            var nameAddr = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var name: CFString = "" as CFString
            var nameSize = UInt32(MemoryLayout<CFString>.size)
            let err = withUnsafeMutablePointer(to: &name) { ptr -> OSStatus in
                AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &nameSize, ptr)
            }
            guard err == noErr else { continue }
            let nameStr = name as String

            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain)
            var streamSize: UInt32 = 0
            let hasOutput = AudioObjectGetPropertyDataSize(id, &streamAddr, 0, nil, &streamSize) == noErr
                && streamSize > 0

            var transAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var transport: UInt32 = 0
            var transSize = UInt32(MemoryLayout<UInt32>.size)
            _ = AudioObjectGetPropertyData(id, &transAddr, 0, nil, &transSize, &transport)
            let transStr = transport != 0 ? Self.decodeFourCC(transport) : "none"

            if hasOutput {
                allOutputs.append("\(nameStr)[\(transStr),id=\(id)]")
            }

            guard nameStr.localizedCaseInsensitiveContains("PS VR2")
                || nameStr.localizedCaseInsensitiveContains("PSVR2") else { continue }

            var aliveAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var alive: UInt32 = 1
            var aliveSize = UInt32(MemoryLayout<UInt32>.size)
            _ = AudioObjectGetPropertyData(id, &aliveAddr, 0, nil, &aliveSize, &alive)

            var uidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var uid: CFString = "" as CFString
            var uidSize = UInt32(MemoryLayout<CFString>.size)
            let uidErr = withUnsafeMutablePointer(to: &uid) { ptr -> OSStatus in
                AudioObjectGetPropertyData(id, &uidAddr, 0, nil, &uidSize, ptr)
            }
            let uidStr = uidErr == noErr ? (uid as String) : "?"

            var jackAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyJackIsConnected,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain)
            var jack: UInt32 = 0
            var jackSize = UInt32(MemoryLayout<UInt32>.size)
            let hasJack = AudioObjectHasProperty(id, &jackAddr)
                && AudioObjectGetPropertyData(id, &jackAddr, 0, nil, &jackSize, &jack) == noErr

            var rateAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var srate: Float64 = 0
            var rateSize = UInt32(MemoryLayout<Float64>.size)
            let hasRate = AudioObjectGetPropertyData(id, &rateAddr, 0, nil, &rateSize, &srate) == noErr

            let jackDesc = hasJack ? "\(jack)" : "n/a"
            let rateDesc = hasRate ? "\(Int(srate))Hz" : "?"
            print("[audio] candidate PS VR2 device: \(nameStr) (id=\(id), uid=\(uidStr), transport='\(transStr)', outBytes=\(streamSize), alive=\(alive), jack=\(jackDesc), rate=\(rateDesc))")

            guard hasOutput, alive != 0, uidErr == noErr else {
                continue
            }
            if transport == kAudioDeviceTransportTypeDisplayPort || transport == kAudioDeviceTransportTypeHDMI {
                print("[audio] skipping DisplayPort/HDMI PS VR2 device (stalls AVPlayer): \(nameStr)")
                continue
            }

            let c = Candidate(id: id, name: nameStr, uid: uidStr, transport: transport, streamSize: streamSize)
            if transport == kAudioDeviceTransportTypeUSB {
                if usbCandidate == nil { usbCandidate = c }
            } else if otherCandidate == nil {
                otherCandidate = c
            }
        }

        if let best = usbCandidate ?? otherCandidate {
            let t0 = CACurrentMediaTime()
            player.audioOutputDeviceUniqueID = best.uid
            player.isMuted = false
            let dtMs = (CACurrentMediaTime() - t0) * 1000
            audioDeviceID = best.id
            hardwareVolumeSupported = nil
            audioRouteLabel = AudioTarget.headset.label
            print(String(format: "[audio] Audio routed to headset: %@ (id=%u, uid=%@, transport='%@', dt=%.1fms)",
                         best.name, best.id, best.uid, Self.decodeFourCC(best.transport), dtMs))
            return
        }

        print("[audio] No usable USB PS VR2 output found (outputs: \(allOutputs.joined(separator: ", "))) — muting Mac speakers while Headset audio is selected")
        routeAudioToMac(fallbackReason: "Muted (no VR jack/USB out)", muted: true)
        DispatchQueue.main.async { [weak self] in
            self?.onAudioMutedFallback?()
        }
    }

    private static let virtualMainVolume = AudioObjectPropertySelector(0x766D_7663) // 'vmvc'

    private var volumeAddresses: [AudioObjectPropertyAddress] {
        let candidates: [(AudioObjectPropertySelector, UInt32)] = [
            (kAudioDevicePropertyVolumeScalar, UInt32(kAudioObjectPropertyElementMain)),
            (kAudioDevicePropertyVolumeScalar, 1),
            (kAudioDevicePropertyVolumeScalar, 2),
            (Self.virtualMainVolume, UInt32(kAudioObjectPropertyElementMain)),
        ]
        return candidates.map {
            AudioObjectPropertyAddress(
                mSelector: $0.0,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: $0.1)
        }
    }

    func deviceVolume() -> Float? {
        guard let id = audioDeviceID else { return nil }
        if hardwareVolumeSupported == false { return nil }
        for var addr in volumeAddresses {
            guard AudioObjectHasProperty(id, &addr) else { continue }
            var vol: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &vol) == noErr {
                hardwareVolumeSupported = true
                return vol
            }
        }
        hardwareVolumeSupported = false
        return nil
    }

    func setDeviceVolume(_ v: Float) -> Bool {
        guard let id = audioDeviceID else { return false }
        var vol = Float32(max(0, min(1, v)))
        let size = UInt32(MemoryLayout<Float32>.size)
        var ok = false
        for var addr in volumeAddresses {
            guard AudioObjectHasProperty(id, &addr) else { continue }
            if AudioObjectSetPropertyData(id, &addr, 0, nil, size, &vol) == noErr {
                ok = true
                if addr.mSelector != kAudioDevicePropertyVolumeScalar || addr.mElement == UInt32(kAudioObjectPropertyElementMain) {
                    break
                }
            }
        }
        return ok
    }

    private static func makeOutput(attempt: Int) -> AVPlayerItemVideoOutput {
        switch formatAttempts[attempt] {
        case .attributes(let attrs):
            if let attrs {
                return AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
            }
            return AVPlayerItemVideoOutput(outputSettings: nil)
        case .settings(let settings):
            return AVPlayerItemVideoOutput(outputSettings: settings)
        }
    }

    func updateTexture() {
        let t = output.itemTime(forHostTime: CACurrentMediaTime())
        // No hasNewPixelBuffer check: some files deliver frames without reporting via that flag
        guard let pb = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil),
              let cache = textureCache else {
            retryOtherFormatIfNeeded()
            return
        }
        noFrameSince = CACurrentMediaTime()
        gotAnyFrame = true

        // Skip redundant Metal texture recreation when paused on the exact same buffer
        if pb === lastPixelBuffer {
            return
        }
        lastPixelBuffer = pb
        CVMetalTextureCacheFlush(cache, 0)

        let format = CVPixelBufferGetPixelFormatType(pb)
        let tenBit = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange

        var isBt2020 = false
        if let matrix = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) as? NSString {
            isBt2020 = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as NSString)
        }
        if let primaries = CVBufferCopyAttachment(pb, kCVImageBufferColorPrimariesKey, nil) as? NSString,
           primaries == (kCVImageBufferColorPrimaries_ITU_R_2020 as NSString) {
            isBt2020 = true
        }
        bt2020 = isBt2020

        var tfCode: Int32 = 0
        if let tf = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) as? NSString {
            let tfStr = tf as String
            if tf == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as NSString) || tfStr.contains("2084") {
                tfCode = 1
            } else if tf == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as NSString) || tfStr.contains("HLG") {
                tfCode = 2
            }
        }
        transferFunction = tfCode

        if !loggedFormat {
            loggedFormat = true
            let fourCC = Self.decodeFourCC(format)
            let tfLabel = tfCode == 1 ? "PQ HDR10" : (tfCode == 2 ? "HLG HDR" : "SDR")
            print("[video] \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) "
                + "\(fourCC), \(tenBit ? "10-bit" : "8-bit"), "
                + "\(fullRange ? "full" : "video") range, \(bt2020 ? "BT.2020" : "BT.709"), \(tfLabel)")
        }

        // Non-planar frame (BGRA) — read as RGB, no YUV conversion needed
        isBGRA = CVPixelBufferGetPlaneCount(pb) == 0
        if isBGRA {
            if let (tex, ref) = makeTexture(pb, cache: cache, plane: 0, format: .bgra8Unorm) {
                textureY = tex
                textureCbCr = tex
                frameRefs = [pb, ref]
            }
            return
        }

        let yFormat: MTLPixelFormat = tenBit ? .r16Unorm : .r8Unorm
        let cbcrFormat: MTLPixelFormat = tenBit ? .rg16Unorm : .rg8Unorm

        if let (y, yRef) = makeTexture(pb, cache: cache, plane: 0, format: yFormat),
           let (cbcr, cbcrRef) = makeTexture(pb, cache: cache, plane: 1, format: cbcrFormat) {
            textureY = y
            textureCbCr = cbcr
            frameRefs = [pb, yRef, cbcrRef]
        }
    }

    private func makeTexture(_ pb: CVPixelBuffer, cache: CVMetalTextureCache,
                             plane: Int, format: MTLPixelFormat) -> (MTLTexture, CVMetalTexture)? {
        let w = CVPixelBufferGetWidthOfPlane(pb, plane)
        let h = CVPixelBufferGetHeightOfPlane(pb, plane)
        var cvTex: CVMetalTexture?
        let res = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, pb, nil, format, w, h, plane, &cvTex)
        guard res == kCVReturnSuccess, let cvTex else {
            print("[video] failed to create texture for plane \(plane): code \(res)")
            return nil
        }
        guard let tex = CVMetalTextureGetTexture(cvTex) else { return nil }
        return (tex, cvTex)
    }

    // No frames — try the next pixel format
    private func retryOtherFormatIfNeeded() {
        guard !gotAnyFrame, player.rate != 0,
              CACurrentMediaTime() - noFrameSince > 2,
              let item = player.currentItem else { return }
        noFrameSince = CACurrentMediaTime()

        guard formatAttempt + 1 < Self.formatAttempts.count else {
            print("[video] No frames arrive in any format. Status: "
                + "\(item.status.rawValue)"
                + (item.error.map { ", error: \($0.localizedDescription)" } ?? ""))
            gotAnyFrame = true // stop trying
            return
        }

        formatAttempt += 1
        item.remove(output)
        output = Self.makeOutput(attempt: formatAttempt)
        item.add(output)
        loggedFormat = false
        print("[video] No frames — switching to format #\(formatAttempt + 1)")
    }
}
