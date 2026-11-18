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

    func update(enabled: Bool, yawRad: Float) {
        stateLock.withLock { state in
            state.enabled = enabled
            state.yawRad = yawRad
        }
    }

    func processAudio(frames: Int, bufferListInOut: UnsafeMutablePointer<AudioBufferList>) {
        if let snap = stateLock.withLockIfAvailable({ $0 }) {
            lastAudioState = snap
        }

        let targetL: Float
        let targetR: Float
        if lastAudioState.enabled {
            // Smooth head-tracked stereo pan: looking right (yaw > 0) shifts front audio to left ear
            let pan = max(-0.85, min(0.85, -sinf(lastAudioState.yawRad)))
            targetL = pan > 0 ? max(0.32, 1.0 - pan * 0.72) : 1.0
            targetR = pan < 0 ? max(0.32, 1.0 + pan * 0.72) : 1.0
        } else {
            targetL = 1.0
            targetR = 1.0
        }

        let startL = prevGainL
        let startR = prevGainR
        prevGainL = targetL
        prevGainR = targetR

        if startL == 1.0 && targetL == 1.0 && startR == 1.0 && targetR == 1.0 {
            return
        }

        let abl = UnsafeMutableAudioBufferListPointer(bufferListInOut)
        let denom = Float(max(1, frames - 1))
        let stepL = (targetL - startL) / denom
        let stepR = (targetR - startR) / denom

        if abl.count == 2 {
            if let ptrL = abl[0].mData?.assumingMemoryBound(to: Float.self),
               abl[0].mDataByteSize >= UInt32(frames * MemoryLayout<Float>.size) {
                for i in 0..<frames { ptrL[i] *= startL + Float(i) * stepL }
            }
            if let ptrR = abl[1].mData?.assumingMemoryBound(to: Float.self),
               abl[1].mDataByteSize >= UInt32(frames * MemoryLayout<Float>.size) {
                for i in 0..<frames { ptrR[i] *= startR + Float(i) * stepR }
            }
        } else if abl.count == 1, abl[0].mNumberChannels == 2,
                  let ptr = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  abl[0].mDataByteSize >= UInt32(frames * 2 * MemoryLayout<Float>.size) {
            for i in 0..<frames {
                ptr[i * 2] *= startL + Float(i) * stepL
                ptr[i * 2 + 1] *= startR + Float(i) * stepR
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

private let spatialTapProcess: MTAudioProcessingTapProcessCallback = { tap, _, _, bufferListInOut, numberFramesOut, flagsOut in
    let status = MTAudioProcessingTapGetSourceAudio(tap, numberFramesOut.pointee, bufferListInOut, flagsOut, nil, numberFramesOut)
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
    private(set) var naturalAspect: Float = 16.0 / 9.0
    private(set) var durationSeconds: Double?
    private(set) var audioDeviceID: AudioDeviceID?
    private var endObserver: NSObjectProtocol?
    private var saveTimer: Timer?
    private var trackTasks: [Task<Void, Never>] = []
    private var isStopped = false
    private let spatialCtx = SpatialAudioContext()
    let url: URL
    let isWallCompanion: Bool
    var onUnsupported: ((String) -> Void)?
    var onPlaybackEnded: (() -> Void)?
    var onDurationLoaded: ((Double) -> Void)?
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

    init(url: URL, device: MTLDevice, isWallCompanion: Bool = false) {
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
        if !isWallCompanion {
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
            // Save the position periodically so playback can resume there next time
            saveTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                self?.savePosition()
            }
        }
    }

    func updateSpatialAudio(enabled: Bool, yawRad: Float) {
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
        guard t.isFinite, d > 60 else { return } // don't remember short clips
        if t > 15 && t < d - 30 {
            ResumeStore.set(t, for: url)
        } else if t >= d - 30 {
            WatchedStore.setWatched(true, for: url)
            ResumeStore.set(nil, for: url)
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

                if codec == "hev1" || !decodable {
                    let isHev1 = (codec == "hev1")
                    let hint = isHev1
                        ? "hev1 format is not supported by macOS. Remux losslessly:"
                        : "Video track cannot be decoded. Remuxing may help:"
                    print("[video] \(hint)")
                    if self.url.isFileURL {
                        print("[video]   tools/fix-hev1 \"\(self.url.path)\"")
                    }
                    await MainActor.run { [weak self] in
                        self?.onUnsupported?(isHev1
                            ? "hev1 format not supported — remux needed (see log)"
                            : "Video cannot be decoded (see log)")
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

    func routeAudioToMac() {
        player.audioOutputDeviceUniqueID = nil
        audioDeviceID = nil
        print("[audio] Audio routed to Mac default output")
    }

    func routeAudioToHeadset() {
        // Find the "PS VR2" audio output via CoreAudio and route sound there
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return }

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
            if (name as String).contains("PS VR2") || (name as String).contains("PSVR2") {
                // Skip input-only mic devices: routing AVPlayer there stalls playback
                var streamAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyStreams,
                    mScope: kAudioObjectPropertyScopeOutput,
                    mElement: kAudioObjectPropertyElementMain)
                var streamSize: UInt32 = 0
                let hasOutput = AudioObjectGetPropertyDataSize(id, &streamAddr, 0, nil, &streamSize) == noErr
                    && streamSize > 0
                guard hasOutput else {
                    print("[audio] skipping input-only device: \(name)")
                    continue
                }

                var uidAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyDeviceUID,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain)
                var uid: CFString = "" as CFString
                var uidSize = UInt32(MemoryLayout<CFString>.size)
                let uidErr = withUnsafeMutablePointer(to: &uid) { ptr -> OSStatus in
                    AudioObjectGetPropertyData(id, &uidAddr, 0, nil, &uidSize, ptr)
                }
                if uidErr == noErr {
                    player.audioOutputDeviceUniqueID = uid as String
                    audioDeviceID = id
                    print("[audio] Audio routed to headset: \(name)")
                }
                return
            }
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
        for var addr in volumeAddresses {
            guard AudioObjectHasProperty(id, &addr) else { continue }
            var vol: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &vol) == noErr {
                return vol
            }
        }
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

        if let matrix = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) as? NSString {
            bt2020 = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as NSString)
        }

        if !loggedFormat {
            loggedFormat = true
            let fourCC = Self.decodeFourCC(format)
            print("[video] \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) "
                + "\(fourCC), \(tenBit ? "10-bit" : "8-bit"), "
                + "\(fullRange ? "full" : "video") range, \(bt2020 ? "BT.2020" : "BT.709")")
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
