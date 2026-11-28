// Head tracking (SLAM + IMU prediction) and headset OLED brightness control.

import AppKit
import simd

// Headset panel brightness (0.1…1), remembered between launches. The command
// is a USB control transfer, so it goes through the control queue.
enum HeadsetBrightness {
    private static let key = "brightness"
    private static let lock = NSLock()
    private static var pendingSend: DispatchWorkItem?

    static var value: Float {
        let saved = (UserDefaults.standard.object(forKey: key) as? NSNumber)?.floatValue ?? 1
        return max(0.1, min(1, saved.isFinite ? saved : 1))
    }

    static func change(by delta: Float) -> Float {
        let v = max(0.1, min(1, ((value + delta) * 10).rounded() / 10))
        UserDefaults.standard.set(v, forKey: key)
        // Coalesce rapid key repeats before hitting USB
        lock.lock()
        pendingSend?.cancel()
        let work = DispatchWorkItem { _ = psvr2_set_brightness(v) }
        pendingSend = work
        lock.unlock()
        psvr2ControlQueue.asyncAfter(deadline: .now() + .milliseconds(25), execute: work)
        return v
    }
}

final class HeadTracker {
    private var recenter = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var didAutoRecenter = false
    private let correction = simd_quatf(ix: 0, iy: 0, iz: sqrt(0.5), r: sqrt(0.5))
    var connected = false
    // 0 = disconnected, 1 = SLAM 6DoF, 2 = Dark Room 3DoF (IMU fallback)
    private(set) var trackingMode: Int32 = 0
    var freeRollInBedMode = false
    var predictionEnabled = true
    // Pose lookahead = time from the pose sample to the photons.
    var displayTimedLookahead = true
    var lookaheadBiasS: Float = 0
    var extraLookaheadS: Float = 0.010
    var frameLookaheadS: Float = 0.010

    // Orientation in x-right, y-up, -z-forward space (Monado axes) — zero heap allocations
    private func currentOrientation() -> simd_quatf? {
        var q = SIMD4<Float>.zero
        if predictionEnabled {
            let ok = withUnsafeMutableBytes(of: &q) { raw -> Int32 in
                let ptr = raw.baseAddress!.assumingMemoryBound(to: Float.self)
                return psvr2_get_predicted_quat(frameLookaheadS, ptr)
            }
            trackingMode = ok
            guard ok >= 1 else { return nil }
            let mapped = simd_quatf(ix: q.y, iy: q.z, iz: q.w, r: q.x)
            return (correction * mapped).normalized
        }

        var p = SIMD3<Float>.zero
        let ok = withUnsafeMutableBytes(of: &q) { qRaw -> Int32 in
            withUnsafeMutableBytes(of: &p) { pRaw -> Int32 in
                let qPtr = qRaw.baseAddress!.assumingMemoryBound(to: Float.self)
                let pPtr = pRaw.baseAddress!.assumingMemoryBound(to: Float.self)
                return psvr2_get_pose(qPtr, pPtr)
            }
        }
        trackingMode = ok
        guard ok >= 1 else { return nil }
        let mapped = simd_quatf(ix: -q.z, iy: -q.y, iz: q.w, r: q.x)
        return (correction * mapped).normalized
    }

    // Manual view adjustment (dragging the scene with the right button): pitch + optional roll.
    private var offsetTarget = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var offsetCurrent = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var manualPitch: Float = 0
    private var manualRoll: Float = 0
    var basePitchDeg: Float = 0 {
        didSet {
            updateOffsetTarget(immediate: false)
        }
    }
    private var lastSmoothTime = CACurrentMediaTime()

    private func totalPitchRad() -> Float {
        let baseRad = basePitchDeg * .pi / 180
        return max(-1.4, min(1.4, baseRad + manualPitch))
    }

    private func updateOffsetTarget(immediate: Bool) {
        let pitchQ = simd_quatf(angle: totalPitchRad(), axis: SIMD3<Float>(1, 0, 0))
        let rollQ = simd_quatf(angle: manualRoll, axis: SIMD3<Float>(0, 0, 1))
        offsetTarget = rollQ * pitchQ
        if immediate {
            offsetCurrent = offsetTarget
        }
    }

    func requestRecenter() {
        didAutoRecenter = false
        manualPitch = 0
        manualRoll = 0
        updateOffsetTarget(immediate: true)
    }

    // Full recenter (long Fn press): the video center goes exactly where the
    // gaze points right now, including head pitch (and head roll if freeRollInBedMode is active).
    func requestFullRecenter() {
        guard let q = currentOrientation() else {
            requestRecenter()
            return
        }
        let f = q.act(SIMD3<Float>(0, 0, -1))
        let yaw = atan2(-f.x, -f.z)
        recenter = simd_quatf(angle: -yaw, axis: SIMD3<Float>(0, 1, 0))
        didAutoRecenter = true
        let baseRad = basePitchDeg * .pi / 180
        manualPitch = max(-1.4, min(1.4, -asin(max(-1, min(1, f.y))) - baseRad))
        if freeRollInBedMode {
            let yawPitch = simd_quatf(angle: totalPitchRad(), axis: SIMD3<Float>(1, 0, 0)) * recenter * q
            let right = yawPitch.act(SIMD3<Float>(1, 0, 0))
            manualRoll = max(-1.2, min(1.2, -atan2(right.y, max(0.05, right.x))))
        } else {
            manualRoll = 0
        }
        updateOffsetTarget(immediate: true)
    }

    func addManualRotation(dxPx: Double, dyPx: Double) {
        _ = dxPx // horizontal is intentionally ignored
        let sens: Float = 0.002 // rad per pixel (~0.11°)
        manualPitch = max(-1.4, min(1.4, manualPitch + Float(dyPx) * sens))
        updateOffsetTarget(immediate: false)
    }

    private func smoothManual() {
        let now = CACurrentMediaTime()
        let dt = Float(min(0.1, now - lastSmoothTime))
        lastSmoothTime = now
        let alpha = 1 - expf(-dt * 12)
        offsetCurrent = simd_slerp(offsetCurrent, offsetTarget, alpha)
    }

    private(set) var worldAngularVelocity = SIMD3<Float>(repeating: 0)
    private(set) var viewQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private(set) var currentGazeYawRad: Float = 0

    func viewRotation() -> float4x4 {
        guard let q = currentOrientation() else {
            connected = false
            worldAngularVelocity = .zero
            return float4x4(viewQuat)
        }
        connected = true

        if !didAutoRecenter {
            let f = q.act(SIMD3<Float>(0, 0, -1))
            let yaw = atan2(-f.x, -f.z)
            recenter = simd_quatf(angle: -yaw, axis: SIMD3<Float>(0, 1, 0))
            didAutoRecenter = true
        }

        smoothManual()
        let view = offsetCurrent * recenter * q
        viewQuat = view
        let gaze = view.act(SIMD3<Float>(0, 0, -1))
        currentGazeYawRad = atan2(gaze.x, -gaze.z)

        var gyro = SIMD3<Float>.zero
        var age: Double = 0
        let haveMotion = withUnsafeMutableBytes(of: &gyro) { raw -> Int32 in
            let ptr = raw.baseAddress!.assumingMemoryBound(to: Float.self)
            return psvr2_get_motion(ptr, &age)
        }
        if haveMotion == 1 {
            worldAngularVelocity = view.act(gyro)
        } else {
            worldAngularVelocity = .zero
        }

        return float4x4(view)
    }
}
