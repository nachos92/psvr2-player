// Passthrough: view from the headset's front cameras.
//
// The C core (cpsvr2.c) reads frames from USB in the background; here they are
// uploaded into a pair of BC4 textures (left and right cameras). BC4 is a Metal
// block format (.bc4_rUnorm) decoded by the GPU for free, so frames go into
// the texture as-is, without CPU unpacking.

import Metal

// All C-core calls that touch the USB device handle (camera start/stop,
// session restart) are serialized here so the main/render thread does not block.
let psvr2ControlQueue = DispatchQueue(label: "psvr2.usb-control")

final class PassthroughSource {
    static let width = Int(PSVR2_CAM_WIDTH)
    static let height = Int(PSVR2_CAM_HEIGHT)
    // BC4: 4 bits per pixel (the composite macro from cpsvr2.h isn't visible in Swift)
    private static let planeBytes = width * height / 2

    private enum State: Equatable {
        case stopped
        case starting(UInt64)
        case running
    }

    private(set) var textureL: MTLTexture?
    private(set) var textureR: MTLTexture?
    private var state: State = .stopped
    var active: Bool {
        switch state {
        case .starting, .running: return true
        case .stopped: return false
        }
    }
    private(set) var gotFrame = false

    private static let keyFov = "passthroughFovDeg"
    private static let keyBrightness = "passthroughBrightness"
    private static let keySource = "passthroughSource"
    private static let keyConvergence = "passthroughConvergence"
    private static let keyZoom = "passthroughZoom"

    // Camera field of view: we have no precise lens calibration,
    // tuned by eye with the +/- keys
    var fovDeg: Float = {
        let v = (UserDefaults.standard.object(forKey: keyFov) as? NSNumber)?.floatValue ?? 150
        return max(60, min(220, v.isFinite ? v : 150))
    }() {
        didSet {
            let clamped = max(60, min(220, fovDeg.isFinite ? fovDeg : 150))
            if clamped != fovDeg { fovDeg = clamped }
            UserDefaults.standard.set(fovDeg, forKey: Self.keyFov)
        }
    }

    var brightness: Float = {
        let v = (UserDefaults.standard.object(forKey: keyBrightness) as? NSNumber)?.floatValue ?? 1.6
        return max(0.6, min(3.0, v.isFinite ? v : 1.6))
    }() {
        didSet {
            let clamped = max(0.6, min(3.0, brightness.isFinite ? brightness : 1.6))
            if clamped != brightness { brightness = clamped }
            UserDefaults.standard.set(brightness, forKey: Self.keyBrightness)
        }
    }

    // Digital zoom in passthrough (1.0x..2.5x) for reading small PC/CLI/VM text
    var zoom: Float = {
        let v = (UserDefaults.standard.object(forKey: keyZoom) as? NSNumber)?.floatValue ?? 1.0
        return max(1.0, min(2.5, v.isFinite ? v : 1.0))
    }() {
        didSet {
            let clamped = max(1.0, min(2.5, zoom.isFinite ? zoom : 1.0))
            if clamped != zoom { zoom = clamped }
            UserDefaults.standard.set(zoom, forKey: Self.keyZoom)
        }
    }

    // The cameras are spaced wider than the eyes, so the stereo comes out
    // exaggerated ("hyperstereo") and is hard to fuse. The M key switches
    // the mode; mono is the guaranteed-comfortable option.
    enum Source: Int32, CaseIterable {
        case stereo = 2, mono0 = 0, mono1 = 1

        var label: String {
            switch self {
            case .stereo: return "stereo"
            case .mono0: return "mono (left camera)"
            case .mono1: return "mono (right camera)"
            }
        }
    }
    var source: Source = {
        if let raw = (UserDefaults.standard.object(forKey: keySource) as? NSNumber)?.int32Value,
           let s = Source(rawValue: raw) {
            return s
        }
        return .stereo
    }() {
        didSet {
            UserDefaults.standard.set(source.rawValue, forKey: Self.keySource)
        }
    }

    // Convergence: shifting the images toward each other, in fractions of the
    // frame. Compensates for the camera spacing (noticeably wider than the
    // interpupillary distance). 0.100 tuned by live viewing; adjusted with
    // the "," and "." keys
    var convergence: Float = {
        let v = (UserDefaults.standard.object(forKey: keyConvergence) as? NSNumber)?.floatValue ?? 0.100
        return max(-0.15, min(0.15, v.isFinite ? v : 0.100))
    }() {
        didSet {
            let clamped = max(-0.15, min(0.15, convergence.isFinite ? convergence : 0.100))
            if clamped != convergence { convergence = clamped }
            UserDefaults.standard.set(convergence, forKey: Self.keyConvergence)
        }
    }

    func cycleZoom() -> Float {
        let steps: [Float] = [1.0, 1.5, 2.0, 2.5]
        let idx = steps.firstIndex(where: { abs($0 - zoom) < 0.08 }) ?? 0
        zoom = steps[(idx + 1) % steps.count]
        return zoom
    }

    func changeZoom(by delta: Float) -> Float {
        zoom = ((zoom + delta) * 10).rounded() / 10
        return zoom
    }

    func cycleSource() -> Source {
        let all = Source.allCases
        let idx = all.firstIndex(of: source) ?? 0
        source = all[(idx + 1) % all.count]
        return source
    }

    private var bufL = [UInt8](repeating: 0, count: planeBytes)
    private var bufR = [UInt8](repeating: 0, count: planeBytes)

    init(device: MTLDevice) {
        // BC4 is supported on Apple Silicon; if the format is unavailable,
        // passthrough simply won't turn on
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bc4_rUnorm, width: Self.width, height: Self.height,
            mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        textureL = device.makeTexture(descriptor: desc)
        textureR = device.makeTexture(descriptor: desc)
    }

    var available: Bool { textureL != nil && textureR != nil }

    private let usbQueue = psvr2ControlQueue
    private var startGen: UInt64 = 0

    // Non-blocking start: executes psvr2_camera_start on usbQueue without stalling the render loop.
    func startAsync(onFailure: (() -> Void)? = nil) {
        guard available, state == .stopped else { return }
        startGen &+= 1
        let gen = startGen
        state = .starting(gen)
        gotFrame = false
        usbQueue.async { [weak self] in
            let ok = psvr2_camera_start() == 0
            DispatchQueue.main.async {
                guard let self else {
                    if ok { psvr2ControlQueue.async { psvr2_camera_stop() } }
                    return
                }
                guard self.state == .starting(gen) else {
                    // Stopped before start completed — stop() already queued behind us on usbQueue
                    return
                }
                if ok {
                    self.state = .running
                    print("[passthrough] cameras on")
                } else {
                    self.state = .stopped
                    self.gotFrame = false
                    print("[passthrough] cameras failed to start")
                    onFailure?()
                }
            }
        }
    }

    func stop() {
        guard state != .stopped else { return }
        startGen &+= 1
        state = .stopped
        gotFrame = false
        usbQueue.async { psvr2_camera_stop() }
        print("[passthrough] cameras off")
    }

    // Before closing the USB device: the background shutdown must be over
    func stopAndWait() {
        stop()
        usbQueue.sync {}
    }

    // Called every render frame; only polls C frame buffer once camera startup completed.
    func update() {
        guard case .running = state, let tl = textureL, let tr = textureR else { return }
        var fresh: Int32 = 0
        bufL.withUnsafeMutableBufferPointer { l in
            bufR.withUnsafeMutableBufferPointer { r in
                fresh = psvr2_camera_get_frame(l.baseAddress, r.baseAddress)
            }
        }
        guard fresh == 1 else { return }

        // BC4: 4 bits per pixel, 4x4 block = 8 bytes -> block row = width*2 bytes
        let bytesPerRow = Self.width * 2
        let region = MTLRegionMake2D(0, 0, Self.width, Self.height)
        bufL.withUnsafeBytes {
            tl.replace(region: region, mipmapLevel: 0,
                       withBytes: $0.baseAddress!, bytesPerRow: bytesPerRow)
        }
        bufR.withUnsafeBytes {
            tr.replace(region: region, mipmapLevel: 0,
                       withBytes: $0.baseAddress!, bytesPerRow: bytesPerRow)
        }
        gotFrame = true
    }
}
