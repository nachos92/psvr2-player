// PSVR2 Player — 180°/360° video playback on PlayStation VR2 under macOS.
//
// Video is output to the headset display (4000x2040, side-by-side), head
// orientation is read from the headset's SLAM stream over USB (see cpsvr2.c),
// lens distortion is corrected using the calibration of the specific headset unit.
//
// Keys: Space — pause, R — recenter, F — projection, G — stereo layout,
// V — vertical flip, arrows — seek / volume, 9/0 — brightness,
// +/- — fisheye FOV, Q — quit.

import AppKit
import AVFoundation
import CoreAudio
import MediaToolbox
import Metal
import MetalKit
import VideoToolbox
import os.lock
import simd

// MARK: - Metal shader

let shaderSource = #"""
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 pos [[position]];
    float2 uv;
};

vertex VSOut vs_main(uint vid [[vertex_id]]) {
    float2 p[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    VSOut o;
    o.pos = float4(p[vid], 0.0, 1.0);
    // uv: (0,0) — top-left of the screen, y goes down
    o.uv = float2(p[vid].x * 0.5 + 0.5, 1.0 - (p[vid].y * 0.5 + 0.5));
    return o;
}

struct Uniforms {
    float4x4 rot;
    float4x4 panelInv; // world -> panel space (gaze anchor at the moment it was shown)
    float4 calibL;   // k1,k2,k3,k4 of the left eye
    float4 calibR;
    float4 p0;       // mode, stereo, fisheyeFovRad, flipV
    float4 p1;       // gyro in world axes (xyz) + scanout duration (w), seconds
    float4 p2;       // x: chromatic, y: UI panel visible, zw: cursor (panel texture uv)
    float4 p3;       // panel in tan space: center (xy), half-sizes (zw)
    float4 p4;       // x: has video, y: full-range YUV, z: BT.2020, w: BGRA frame
    float4 p5;       // x: passthrough on, y: camera FOV (rad), z: brightness, w: camera mode
    float4 p6;       // x: camera convergence, y: video stereo depth, z: digital zoom, w: cinema aspect
    float4 p7;       // x: has wall left, y: has wall right, z: wall left BGRA, w: wall right BGRA
    float4 p8;       // x: passthrough zoom, y: passthrough opacity (0..1)
};

constant float FX = 0.3585564;
constant float FY = 0.3762281;
constant float PI = 3.14159265358979;

static float2 apply_stereo_packing(float2 uv, int stereo, int eye, float shift) {
    float u = uv.x;
    float v = uv.y;
    if (shift != 0.0) {
        u = clamp(u + shift, 0.0, 1.0);
    }
    if (stereo == 1) {
        u = u * 0.5 + (eye == 1 ? 0.5 : 0.0);
    } else if (stereo == 2) {
        v = v * 0.5 + (eye == 1 ? 0.5 : 0.0);
    }
    return float2(u, v);
}

static float2 project_dir(float3 w, int mode, int stereo, int eye, float fovRad, float shift, float aspect, thread bool &valid, thread int &wallSlot) {
    float u = 0.0, v = 0.0;
    valid = true;
    wallSlot = 1;
    if (mode == 2) {
        // equidistant fisheye, forward axis -Z
        float cosT = clamp(-w.z, -1.0, 1.0);
        float theta = acos(cosT);
        if (theta > fovRad * 0.5) { valid = false; return float2(0.0); }
        float2 xy = w.xy;
        float len = length(xy);
        float2 d = len > 1e-6 ? xy / len : float2(0.0);
        float r = theta / fovRad;   // 0..0.5 at the edge
        u = 0.5 + r * d.x;
        v = 0.5 - r * d.y;
    } else if (mode == 3) {
        // Virtual curved OLED cinema screen
        if (w.z >= -1e-4) { valid = false; return float2(0.0); }
        float lon = atan2(w.x, -w.z);
        float cylY = w.y / max(1e-4, length(w.xz));
        float halfW = 0.62;
        float halfH = halfW / max(0.5, aspect);
        if (fabs(lon) > halfW || fabs(cylY) > halfH) { valid = false; return float2(0.0); }
        u = (lon / halfW) * 0.5 + 0.5;
        v = 0.5 - (cylY / halfH) * 0.5;
    } else if (mode == 4) {
        // Multi-Screen Wall: 3 curved screens at -48 deg, 0 deg, +48 deg
        if (w.z >= -1e-4) { valid = false; return float2(0.0); }
        float lon = atan2(w.x, -w.z);
        float cylY = w.y / max(1e-4, length(w.xz));
        float halfW = 0.36;
        float halfH = halfW / max(0.5, aspect);
        float centers[3] = { -0.84, 0.0, 0.84 };
        valid = false;
        for (int s = 0; s < 3; s++) {
            float dLon = lon - centers[s];
            if (fabs(dLon) <= halfW && fabs(cylY) <= halfH) {
                u = (dLon / halfW) * 0.5 + 0.5;
                v = 0.5 - (cylY / halfH) * 0.5;
                wallSlot = s;
                valid = true;
                break;
            }
        }
        if (!valid) { return float2(0.0); }
    } else {
        float lon = atan2(w.x, -w.z);
        float lat = asin(clamp(w.y, -1.0, 1.0));
        if (mode == 1) {
            // half-equirect 180°
            if (fabs(lon) > PI * 0.5) { valid = false; return float2(0.0); }
            u = lon / PI + 0.5;
        } else {
            u = lon / (2.0 * PI) + 0.5;
        }
        v = 0.5 - lat / PI;
    }
    return apply_stereo_packing(float2(u, v), stereo, eye, shift);
}

// Frames come in native YUV 4:2:0 (a third of the memory of BGRA: critical
// for 8K) and are converted to RGB here
static float3 yuv_to_rgb(float y, float2 cbcr, bool fullRange, bool bt2020) {
    if (!fullRange) {
        y = (y - 16.0 / 255.0) * (255.0 / 219.0);
        cbcr = (cbcr - 128.0 / 255.0) * (255.0 / 224.0);
    } else {
        cbcr -= 0.5;
    }
    float3 rgb;
    if (bt2020) {
        rgb = float3(y + 1.4746 * cbcr.y,
                     y - 0.16455 * cbcr.x - 0.57135 * cbcr.y,
                     y + 1.8814 * cbcr.x);
    } else { // BT.709
        rgb = float3(y + 1.5748 * cbcr.y,
                     y - 0.1873 * cbcr.x - 0.4681 * cbcr.y,
                     y + 1.8556 * cbcr.x);
    }
    return saturate(rgb);
}

static float3 sample_video_source(texture2d<float> texY,
                                  texture2d<float> texCbCr,
                                  float2 uv,
                                  bool isBGRA,
                                  bool fullRange,
                                  bool bt2020,
                                  sampler smp) {
    if (isBGRA) {
        return texY.sample(smp, uv).rgb;
    }
    float yv = texY.sample(smp, uv).r;
    float2 cc = texCbCr.sample(smp, uv).rg;
    return yuv_to_rgb(yv, cc, fullRange, bt2020);
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        constant Uniforms &uni [[buffer(0)]],
                        device const packed_float3 *lut [[buffer(1)]],
                        texture2d<float> videoY [[texture(0)]],
                        texture2d<float> ui [[texture(1)]],
                        texture2d<float> videoCbCr [[texture(2)]],
                        texture2d<float> camL [[texture(3)]],
                        texture2d<float> camR [[texture(4)]],
                        texture2d<float> wallLY [[texture(5)]],
                        texture2d<float> wallLCbCr [[texture(6)]],
                        texture2d<float> wallRY [[texture(7)]],
                        texture2d<float> wallRCbCr [[texture(8)]]) {
    constexpr sampler smp(mag_filter::linear, min_filter::linear, address::clamp_to_edge);

    bool hasVideo = uni.p4.x > 0.5;
    bool fullRange = uni.p4.y > 0.5;
    bool bt2020 = uni.p4.z > 0.5;

    int mode = int(uni.p0.x);
    int stereo = int(uni.p0.y);
    float fovRad = uni.p0.z;
    float flipV = uni.p0.w;
    float zoom = max(1.0, uni.p6.z);
    float aspect = max(0.5, uni.p6.w);

    int eye = in.uv.x < 0.5 ? 0 : 1;
    float fU = eye == 0 ? in.uv.x * 2.0 : (in.uv.x - 0.5) * 2.0;
    float fV = in.uv.y;

    float4 c = eye == 0 ? uni.calibL : uni.calibR;
    float k1 = c.x, k2 = c.y, k3 = c.z, k4 = c.w;

    float local_x = k1 + (fU * 2.0 - 1.0) * 0.9803922 * 0.9394987;
    float local_y = k2 + (fV * 2.0 - 1.0) * 0.9394987;

    float Rs = (local_x * local_x + local_y * local_y) * 1023.0;
    int idx = int(Rs);
    float3 scale;
    if (idx > -1 && idx + 1 < 1024) {
        float frac = Rs - float(idx);
        float3 t1 = float3(lut[idx + 1]);
        float3 t0 = float3(lut[idx]);
        scale = frac * t1 + (1.0 - frac) * t0;
    } else {
        float v = Rs - 1023.0;
        scale = float3(v * 0.003648639 + 1.592586,
                       v * 0.004862547 + 1.692979,
                       v * 0.007425308 + 1.841771);
    }

    float cxTan = eye == 0 ? 0.6603788 : 0.3396213;
    float3 rgb = float3(0.0);

    // Scanout correction: the panel scans top to bottom, so row uv.y sees
    // the pose time-shifted relative to the middle of the frame
    float3 gyroW = uni.p1.xyz;
    float rowTime = (in.uv.y - 0.5) * uni.p1.w;

    bool chromatic = uni.p2.x > 0.5;
    int chFrom = chromatic ? 0 : 1;
    int chTo = chromatic ? 2 : 1;

    for (int ch = chFrom; ch <= chTo; ch++) {
        float ny = local_y + (ch == 1 ? -0.0002302693 : 0.0);
        float a = local_x * scale[ch];
        float b = ny * scale[ch];

        float tanx = k3 * a - k4 * b;
        float tanyDown = k4 * a + k3 * b;

        // Outside the render area (per-eye uv outside [0,1]) — black
        float uvx = tanx * FX + cxTan;
        float uvy = tanyDown * FY + 0.5;
        if (uvx < 0.0 || uvx > 1.0 || uvy < 0.0 || uvy > 1.0) {
            continue;
        }

        float3 dir = normalize(float3(tanx / zoom, -tanyDown * flipV / zoom, -1.0));
        float3 w = (uni.rot * float4(dir, 0.0)).xyz;
        w = normalize(w + cross(gyroW, w) * rowTime);

        // p6.y — video depth: per-eye shift, mirrored between the eyes;
        // positive pushes the scene away, zero (default) leaves it untouched
        float depthShift = stereo == 0 ? 0.0 : (eye == 0 ? uni.p6.y : -uni.p6.y);
        bool valid;
        int wallSlot;
        float2 uv = project_dir(w, mode, stereo, eye, fovRad, depthShift, aspect, valid, wallSlot);
        if (!valid) {
            continue;
        }
        float3 sampled;
        if (hasVideo) {
            if (mode == 4 && wallSlot == 0 && uni.p7.x > 0.5) {
                sampled = sample_video_source(wallLY, wallLCbCr, uv, uni.p7.z > 0.5, fullRange, bt2020, smp);
            } else if (mode == 4 && wallSlot == 2 && uni.p7.y > 0.5) {
                sampled = sample_video_source(wallRY, wallRCbCr, uv, uni.p7.w > 0.5, fullRange, bt2020, smp);
            } else {
                sampled = sample_video_source(videoY, videoCbCr, uv, uni.p4.w > 0.5, fullRange, bt2020, smp);
            }
        } else {
            sampled = float3(0.16); // background when no file is open
        }

        if (chromatic) {
            rgb[ch] = sampled[ch];
        } else {
            rgb = sampled;
        }
    }

    // Passthrough: view from the headset's front cameras. The cameras are
    // rigidly attached to the body, so head pose is not applied — the image
    // stays fixed in the field of view. Lens model is equidistant (fisheye),
    // FOV is adjustable.
    if (uni.p5.x > 0.5) {
        float aG = local_x * scale[1];
        float bG = (local_y - 0.0002302693) * scale[1];
        float ptx = k3 * aG - k4 * bG;
        float ptyDown = k4 * aG + k3 * bG;

        float ptZoom = max(1.0, uni.p8.x);
        float ptOpacity = clamp(uni.p8.y, 0.0, 1.0);
        float3 dir = normalize(float3(ptx / ptZoom, -ptyDown / ptZoom, -1.0));
        float theta = acos(clamp(-dir.z, -1.0, 1.0));
        float r = theta / uni.p5.y;
        if (r <= 0.5) {
            float2 xy = dir.xy;
            float len = length(xy);
            float2 d = len > 1e-6 ? xy / len : float2(0.0);
            // p5.w: 0 — left camera to both eyes, 1 — right, 2 — stereo.
            // p6.x — convergence: shifts the images toward each other,
            // compensating the camera baseline (wider than the IPD)
            int camMode = int(uni.p5.w);
            bool stereoMode = camMode == 2;
            bool useR = camMode == 1 || (stereoMode && eye == 1);
            float shift = stereoMode ? (eye == 0 ? uni.p6.x : -uni.p6.x) : 0.0;

            // The 1016x1016 frame sits in a 1024-wide texture
            float u = (0.5 + r * d.x + shift) * (1016.0 / 1024.0);
            float v = 0.5 - r * d.y;
            float g = useR ? camR.sample(smp, float2(u, v)).r
                           : camL.sample(smp, float2(u, v)).r;
            float3 camRgb = float3(saturate(g * uni.p5.z));
            rgb = mix(rgb, camRgb, ptOpacity);
        } else {
            rgb = mix(rgb, float3(0.0), ptOpacity);
        }
    }

    // Control panel: anchored in space along the gaze direction at the moment
    // it was shown (~1.5 m, slight parallax). The ray direction is transformed
    // by the current pose into world space, then into panel space; coordinates
    // use the green channel, without the video flip
    if (uni.p2.y > 0.5) {
        float aG = local_x * scale[1];
        float bG = (local_y - 0.0002302693) * scale[1];
        float panelTanX = k3 * aG - k4 * bG;
        float panelTanUp = -(k4 * aG + k3 * bG);

        float3 wDir = (uni.rot * float4(panelTanX, panelTanUp, -1.0, 0.0)).xyz;
        float3 pDir = (uni.panelInv * float4(wDir, 0.0)).xyz;
        if (pDir.z < -1e-3) {
            float disp = eye == 0 ? 0.021 : -0.021;
            float2 pc = uni.p3.xy;
            float2 ph = uni.p3.zw;
            float pu = (pDir.x / -pDir.z - disp - pc.x) / (2.0 * ph.x) + 0.5;
            float pv = (pDir.y / -pDir.z - pc.y) / (2.0 * ph.y) + 0.5;
            // Margin around the panel (values match UIOverlay.marginU/V):
            // the cursor may go past the edge, clicking there hides the panel;
            // the texture edge is transparent, so clamp_to_edge doesn't smear
            if (pu >= -0.05 && pu <= 1.05 && pv >= -0.10 && pv <= 1.10) {
                float2 tuv = float2(pu, 1.0 - pv);
                float4 uiC = ui.sample(smp, tuv);

                // Virtual cursor: white dot with a dark outline
                float2 dvec = (tuv - uni.p2.zw) * float2(2.0, 1.0); // panel aspect 2:1
                float dcur = length(dvec);
                if (dcur < 0.014) {
                    uiC = float4(1.0, 1.0, 1.0, 1.0);
                } else if (dcur < 0.020) {
                    uiC = float4(0.0, 0.0, 0.0, 1.0);
                }

                rgb = rgb * (1.0 - uiC.a) + uiC.rgb; // premultiplied alpha
            }
        }
    }

    return float4(rgb, 1.0);
}
"""#

// MARK: - Playback settings

enum Projection: Int32, CaseIterable {
    case equirect360 = 0
    case equirect180 = 1
    case fisheye = 2
    case cinema2d = 3
    case wall = 4

    var label: String {
        switch self {
        case .equirect360: return "equirect 360°"
        case .equirect180: return "half-equirect 180°"
        case .fisheye: return "fisheye"
        case .cinema2d: return "Cinema 2D"
        case .wall: return "Multi Wall"
        }
    }

    var shortLabel: String {
        switch self {
        case .equirect360: return "360°"
        case .equirect180: return "180°"
        case .fisheye: return "fisheye"
        case .cinema2d: return "Cinema"
        case .wall: return "Wall"
        }
    }
}

enum StereoLayout: Int32, CaseIterable {
    case mono = 0
    case sbs = 1
    case tb = 2

    var label: String {
        switch self {
        case .mono: return "mono"
        case .sbs: return "stereo SBS"
        case .tb: return "stereo top/bottom"
        }
    }

    var shortLabel: String {
        switch self {
        case .mono: return "mono"
        case .sbs: return "SBS"
        case .tb: return "TB"
        }
    }
}

struct PlaybackConfig: Equatable {
    var projection = Projection.equirect180
    var stereo = StereoLayout.sbs
    // Clamped: the shader divides by the FOV
    var fisheyeFovDeg: Float = 190 {
        didSet { fisheyeFovDeg = max(60, min(240, fisheyeFovDeg)) }
    }
    var flipV: Float = 1
    // Stereo depth: horizontal shift of the eye images (fraction of the
    // per-eye frame). Positive pushes the scene away — for videos with
    // uncomfortably close shots. Separate from the passthrough convergence;
    // 0 for a new file, remembered per file like the rest (FormatStore)
    var depth: Float = 0 {
        didSet { depth = max(-0.1, min(0.1, depth)) }
    }
    // Digital zoom (1.0x..2.0x)
    var zoom: Float = 1.0 {
        didSet { zoom = max(1.0, min(2.0, zoom)) }
    }
    // Bed Mode vertical pitch offset in degrees (-60..+60)
    var pitchDeg: Float = 0.0 {
        didSet { pitchDeg = max(-60, min(60, pitchDeg)) }
    }
    // Head-tracked spatial audio panning
    var spatialAudio: Bool = false

    // Result of the automatic guess. The flags tell which parts the file name
    // actually named: the rest are defaults that container metadata may
    // override once the track is loaded
    struct Detection {
        var config = PlaybackConfig()
        var projectionFromName = false
        var stereoFromName = false

        // Container metadata (ProjectionKind / ViewPackingKind format
        // description extensions, MV-HEVC eye views) fills in what the file
        // name left open. Returns true if the config changed
        mutating func apply(projectionKind: String?, viewPacking: String?, multiview: Bool) -> Bool {
            let before = config
            if !projectionFromName {
                switch projectionKind {
                case "Equirectangular": config.projection = .equirect360
                case "HalfEquirectangular": config.projection = .equirect180
                default: break // rectilinear / unknown: keep the guess
                }
            }
            if !stereoFromName {
                switch viewPacking {
                case "SideBySide": config.stereo = .sbs
                case "OverUnder": config.stereo = .tb
                default:
                    // MV-HEVC keeps the eyes in separate layers and the
                    // decoder delivers only the base one: a single-eye frame.
                    // An unpacked full sphere is mono as well
                    if multiview || projectionKind == "Equirectangular" {
                        config.stereo = .mono
                    }
                }
            }
            return config != before
        }
    }

    // Fisheye lens names used by DeoVR-style file names → FOV in degrees
    private static let fisheyeLenses: [String: Float] = [
        "MKX200": 200, "MKX220": 220, "VRCA220": 220, "RF52": 190,
    ]

    // Guess the format from the file name. Short tags (_LR, _TB, _3DH…) are
    // matched as whole tokens between separators, and 180/360 must not be
    // part of a longer number (3600x1800, 1360…)
    static func detect(from name: String) -> Detection {
        var d = Detection()
        let n = (name as NSString).deletingPathExtension.uppercased()
        let tokens = Set(n.components(separatedBy: CharacterSet.alphanumerics.inverted))
        func standalone(_ number: String) -> Bool {
            n.range(of: "(?<![0-9])\(number)(?![0-9P])", options: .regularExpression) != nil
        }

        if let lens = fisheyeLenses.first(where: { tokens.contains($0.key) }) {
            d.config.projection = .fisheye
            d.config.fisheyeFovDeg = lens.value
            d.projectionFromName = true
        } else if n.contains("FISHEYE") || n.contains("VR180FISH") {
            d.config.projection = .fisheye
            if let range = n.range(of: #"FISHEYE\d{3}(?![0-9])"#, options: .regularExpression),
               let fov = Float(n[range].dropFirst("FISHEYE".count)) {
                d.config.fisheyeFovDeg = fov
            }
            d.projectionFromName = true
        } else if standalone("360") {
            d.config.projection = .equirect360
            d.projectionFromName = true
        } else if standalone("180") {
            d.config.projection = .equirect180
            d.projectionFromName = true
        }

        let hasToken = { (list: [String]) in list.contains(where: tokens.contains) }
        if hasToken(["TB", "OU", "3DV"]) || n.contains("OVERUNDER") || n.contains("TOPBOTTOM") {
            d.config.stereo = .tb
            d.stereoFromName = true
        } else if hasToken(["LR", "3DH"]) || n.contains("SBS") || n.contains("SIDEBYSIDE") {
            d.config.stereo = .sbs
            d.stereoFromName = true
        } else if hasToken(["MONO"]) {
            d.config.stereo = .mono
            d.stereoFromName = true
        } else if d.config.projection == .equirect360 {
            // An untagged full sphere is almost always mono; untagged 180 and
            // fisheye are almost always SBS (the default)
            d.config.stereo = .mono
        }
        return d
    }
}

// Headset panel brightness (0.1…1), remembered between launches. The command
// is a USB control transfer, so it goes through the control queue
enum HeadsetBrightness {
    private static let key = "brightness"

    static var value: Float {
        let saved = UserDefaults.standard.object(forKey: key) as? Float ?? 1
        return max(0.1, min(1, saved))
    }

    static func change(by delta: Float) -> Float {
        let v = max(0.1, min(1, ((value + delta) * 10).rounded() / 10))
        UserDefaults.standard.set(v, forKey: key)
        psvr2ControlQueue.async { _ = psvr2_set_brightness(v) }
        return v
    }
}

// MARK: - Head tracking

final class HeadTracker {
    private var recenter = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var didAutoRecenter = false
    private let correction = simd_quatf(ix: 0, iy: 0, iz: sqrt(0.5), r: sqrt(0.5))
    var connected = false
    var predictionEnabled = true
    // Pose lookahead = time from the pose sample to the photons. Normally the
    // renderer measures it per frame from display feedback (frameLookaheadS,
    // see Renderer.poseLookahead) and [ / ] only add a bias on top. The T key
    // switches to the old fixed value (extraLookaheadS, then tuned by [ / ]);
    // its default follows the panel rate — see Renderer.setPanelRate
    var displayTimedLookahead = true
    var lookaheadBiasS: Float = 0
    var extraLookaheadS: Float = 0.010
    var frameLookaheadS: Float = 0.010

    // Orientation in x-right, y-up, -z-forward space (Monado axes)
    private func currentOrientation() -> simd_quatf? {
        // SLAM updates at ~60 Hz, render at the panel rate (90/120 Hz): the C core integrates the
        // pose forward with IMU samples (2000 Hz) and extrapolates by the
        // output latency
        if predictionEnabled {
            var q = [Float](repeating: 0, count: 4)
            guard psvr2_get_predicted_quat(frameLookaheadS, &q) == 1 else { return nil }
            let mapped = simd_quatf(ix: q[1], iy: q[2], iz: q[3], r: q[0])
            return (correction * mapped).normalized
        }

        var q = [Float](repeating: 0, count: 4)
        var p = [Float](repeating: 0, count: 3)
        guard psvr2_get_pose(&q, &p) == 1 else { return nil }
        let mapped = simd_quatf(ix: -q[2], iy: -q[1], iz: q[3], r: q[0])
        return (correction * mapped).normalized
    }

    // Manual view adjustment (dragging the scene with the right button):
    // pitch only. Horizontal alignment is handled by recenter, and manual yaw
    // combined with pitch geometrically produces roll and "flying over the
    // pole" — so there is none.
    // The mouse sets the target; frames catch up smoothly via a slerp follower
    private var offsetTarget = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var offsetCurrent = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var manualPitch: Float = 0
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
        offsetTarget = simd_quatf(angle: totalPitchRad(), axis: SIMD3<Float>(1, 0, 0))
        if immediate {
            offsetCurrent = offsetTarget
        }
    }

    func requestRecenter() {
        didAutoRecenter = false
        manualPitch = 0
        updateOffsetTarget(immediate: true)
    }

    // Full recenter (long Fn press): the video center goes exactly where the
    // gaze points right now, including head pitch. For watching while lying down
    func requestFullRecenter() {
        guard let q = currentOrientation() else {
            requestRecenter()
            return
        }
        let f = q.act(SIMD3<Float>(0, 0, -1))
        let yaw = atan2(-f.x, -f.z)
        recenter = simd_quatf(angle: -yaw, axis: SIMD3<Float>(0, 1, 0))
        didAutoRecenter = true
        // Compensate head pitch with a manual scene pitch
        let baseRad = basePitchDeg * .pi / 180
        manualPitch = max(-1.4, min(1.4, -asin(max(-1, min(1, f.y))) - baseRad))
        updateOffsetTarget(immediate: true)
    }

    func addManualRotation(dxPx: Double, dyPx: Double) {
        _ = dxPx // horizontal is intentionally ignored
        let sens: Float = 0.002 // rad per pixel (~0.11°)
        // Pitch limited to ~±80°
        manualPitch = max(-1.4, min(1.4, manualPitch + Float(dyPx) * sens))
        updateOffsetTarget(immediate: false)
    }

    private func smoothManual() {
        let now = CACurrentMediaTime()
        let dt = Float(min(0.1, now - lastSmoothTime))
        lastSmoothTime = now
        // Exponential follower, ~90 ms to target
        let alpha = 1 - expf(-dt * 12)
        offsetCurrent = simd_slerp(offsetCurrent, offsetTarget, alpha)
    }

    // Angular velocity in world (already recentered) space — for per-row
    // scanout correction in the shader
    private(set) var worldAngularVelocity = SIMD3<Float>(repeating: 0)

    // Last view pose — used to anchor the UI panel
    private(set) var viewQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    // Gaze yaw relative to forward (-Z), positive right, negative left
    private(set) var currentGazeYawRad: Float = 0

    func viewRotation() -> float4x4 {
        guard let q = currentOrientation() else {
            // No pose (not started yet, or the stream went stale): keep the
            // last view instead of jumping to identity
            connected = false
            worldAngularVelocity = .zero
            return float4x4(viewQuat)
        }
        connected = true

        if !didAutoRecenter {
            // Remove yaw only, keeping the horizon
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

        var gyro = [Float](repeating: 0, count: 3)
        var age: Double = 0
        if psvr2_get_motion(&gyro, &age) == 1 {
            // Gyro in body axes -> world axes of the current view
            worldAngularVelocity = view.act(SIMD3<Float>(gyro[0], gyro[1], gyro[2]))
        } else {
            worldAngularVelocity = .zero
        }

        return float4x4(view)
    }
}

// MARK: - Uniforms

struct Uniforms {
    var rot: float4x4
    var panelInv: float4x4 // world -> panel space (anchor at the moment it was shown)
    var calibL: SIMD4<Float>
    var calibR: SIMD4<Float>
    var p0: SIMD4<Float>
    var p1: SIMD4<Float> // gyro in world axes (xyz) + scanout duration, seconds
    var p2: SIMD4<Float> // chromatic, panel visible, cursor uv
    var p3: SIMD4<Float> // panel: center and half-sizes in tan space
    var p4: SIMD4<Float> // has video, full-range YUV, BT.2020
    var p5: SIMD4<Float> // passthrough on, camera FOV (rad), brightness, camera mode
    var p6: SIMD4<Float> // camera convergence, video depth, digital zoom, cinema aspect
    var p7: SIMD4<Float> // has wall left, has wall right, wall left BGRA, wall right BGRA
    var p8: SIMD4<Float> // passthrough zoom, passthrough opacity
}

// MARK: - Video

// Thread-safe shared state for head-tracked spatial audio panning inside MTAudioProcessingTap
final class SpatialAudioContext {
    private var lock = os_unfair_lock()
    private var enabled = false
    private var yawRad: Float = 0

    func update(enabled: Bool, yawRad: Float) {
        os_unfair_lock_lock(&lock)
        self.enabled = enabled
        self.yawRad = yawRad
        os_unfair_lock_unlock(&lock)
    }

    func snapshot() -> (enabled: Bool, yawRad: Float) {
        if os_unfair_lock_trylock(&lock) {
            let res = (enabled, yawRad)
            os_unfair_lock_unlock(&lock)
            return res
        }
        return (false, 0)
    }
}

private let spatialTapInit: MTAudioProcessingTapInitCallback = { tap, clientInfo, tapStorageOut in
    tapStorageOut.pointee = clientInfo
}

private let spatialTapFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
    let storage = MTAudioProcessingTapGetStorage(tap)
    Unmanaged<SpatialAudioContext>.fromOpaque(storage).release()
}

private let spatialTapProcess: MTAudioProcessingTapProcessCallback = { tap, numberFrames, flags, bufferListInOut, numberFramesOut, flagsOut in
    let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut)
    guard status == noErr else { return }

    let storage = MTAudioProcessingTapGetStorage(tap)
    let ctx = Unmanaged<SpatialAudioContext>.fromOpaque(storage).takeUnretainedValue()
    let (enabled, yawRad) = ctx.snapshot()
    guard enabled else { return }

    // Apply smooth head-tracked stereo pan: looking right (yaw > 0) shifts front audio to left ear
    let pan = max(-0.85, min(0.85, -sinf(yawRad)))
    let gainL: Float = pan > 0 ? max(0.32, 1.0 - pan * 0.72) : 1.0
    let gainR: Float = pan < 0 ? max(0.32, 1.0 + pan * 0.72) : 1.0

    let abl = UnsafeMutableAudioBufferListPointer(bufferListInOut)
    let frames = Int(numberFramesOut.pointee)
    if abl.count == 2 {
        if let ptrL = abl[0].mData?.assumingMemoryBound(to: Float.self),
           abl[0].mDataByteSize >= UInt32(frames * MemoryLayout<Float>.size) {
            for i in 0..<frames { ptrL[i] *= gainL }
        }
        if let ptrR = abl[1].mData?.assumingMemoryBound(to: Float.self),
           abl[1].mDataByteSize >= UInt32(frames * MemoryLayout<Float>.size) {
            for i in 0..<frames { ptrR[i] *= gainR }
        }
    } else if abl.count == 1, abl[0].mNumberChannels == 2,
              let ptr = abl[0].mData?.assumingMemoryBound(to: Float.self),
              abl[0].mDataByteSize >= UInt32(frames * 2 * MemoryLayout<Float>.size) {
        for i in 0..<frames {
            ptr[i * 2] *= gainL
            ptr[i * 2 + 1] *= gainR
        }
    }
}

final class VideoSource {
    let player: AVPlayer
    private var output: AVPlayerItemVideoOutput
    private var textureCache: CVMetalTextureCache?
    private(set) var textureY: MTLTexture?
    private(set) var textureCbCr: MTLTexture?
    // The CVMetalTexture wrappers (and the pixel buffer) behind the current
    // textures. They must stay alive until the GPU is done with the frame,
    // otherwise the buffer returns to the decoder's pool and may be rewritten
    // while still being sampled — the renderer holds them in its command
    // buffer completion handler
    private(set) var frameRefs: [AnyObject] = []
    private(set) var fullRange = false
    private(set) var bt2020 = false
    private(set) var isBGRA = false
    private(set) var naturalAspect: Float = 16.0 / 9.0
    private(set) var durationSeconds: Double?
    private(set) var audioDeviceID: AudioDeviceID?
    private var endObserver: NSObjectProtocol?
    private let spatialCtx = SpatialAudioContext()
    let url: URL
    let isWallCompanion: Bool
    var onUnsupported: ((String) -> Void)?
    var onPlaybackEnded: (() -> Void)?
    var onDurationLoaded: ((Double) -> Void)?
    // Format hints found in the track: ProjectionKind, ViewPackingKind,
    // MV-HEVC stereo pair (called on main, only when there is any)
    var onFormatMetadata: ((String?, String?, Bool) -> Void)?
    private var loggedFormat = false
    private var noFrameSince = CACurrentMediaTime()
    private var gotAnyFrame = false
    // Not every file delivers frames in the requested format: if no frames
    // arrive, try the other variants in turn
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

    private static let formatAttempts: [OutputRecipe] = [
        // Native YUV: a third of the memory, important for 8K
        .attributes([
            kCVPixelBufferPixelFormatTypeKey as String: yuvFormats,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]),
        // MV-HEVC (Apple/DeoVR stereo video): without an explicit layer
        // request the decoder may not deliver frames at all
        .settings([
            kCVPixelBufferPixelFormatTypeKey as String: yuvFormats,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            AVVideoDecompressionPropertiesKey: [
                kVTDecompressionPropertyKey_RequestedMVHEVCVideoLayerIDs as String: [0],
            ],
        ]),
        // 8-bit YUV only
        .attributes([
            kCVPixelBufferPixelFormatTypeKey as String:
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]),
        // Let the system decide
        .attributes([kCVPixelBufferMetalCompatibilityKey as String: true]),
        .attributes(nil),
    ]

    init(url: URL, device: MTLDevice, isWallCompanion: Bool = false) {
        self.url = url
        self.isWallCompanion = isWallCompanion
        let item = AVPlayerItem(url: url)
        // Without pitch correction, audio at rates ≠ 1× turns into a squeak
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
        Task {
            guard let tracks = try? await item.asset.loadTracks(withMediaType: .audio),
                  let audioTrack = tracks.first else { return }
            var callbacks = MTAudioProcessingTapCallbacks(
                version: kMTAudioProcessingTapCallbacksVersion_0,
                clientInfo: Unmanaged.passRetained(spatialCtx).toOpaque(),
                init: spatialTapInit,
                finalize: spatialTapFinalize,
                prepare: nil,
                unprepare: nil,
                process: spatialTapProcess
            )
            var tapOut: MTAudioProcessingTap?
            let err = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tapOut)
            guard err == noErr, let tap = tapOut else {
                // If creation failed, release retained clientInfo
                if err != noErr {
                    Unmanaged<SpatialAudioContext>.fromOpaque(callbacks.clientInfo!).release()
                }
                return
            }
            let params = AVMutableAudioMixInputParameters(track: audioTrack)
            params.audioTapProcessor = tap
            let mix = AVMutableAudioMix()
            mix.inputParameters = [params]
            await MainActor.run {
                if self.player.currentItem === item {
                    item.audioMix = mix
                }
            }
        }
    }

    private var saveTimer: Timer?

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

    private func describeTracks(_ asset: AVAsset) {
        Task {
            guard let tracks = try? await asset.loadTracks(withMediaType: .video),
                  let track = tracks.first else {
                print("[video] No video track found")
                return
            }
            let size = (try? await track.load(.naturalSize)) ?? .zero
            if size.width > 0 && size.height > 0 {
                let rawAspect = Float(size.width / size.height)
                await MainActor.run {
                    self.naturalAspect = rawAspect
                }
            }
            if let dur = (try? await asset.load(.duration))?.seconds, dur.isFinite, dur > 0 {
                await MainActor.run {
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
                let sub = CMFormatDescriptionGetMediaSubType(desc)
                codec = String(bytes: [
                    UInt8((sub >> 24) & 0xff), UInt8((sub >> 16) & 0xff),
                    UInt8((sub >> 8) & 0xff), UInt8(sub & 0xff),
                ], encoding: .ascii) ?? "?"

                if let exts = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
                    // Marker of multi-layer (stereo) HEVC
                    if exts.keys.contains(where: { $0.contains("Heroes") || $0.contains("MVHEVC") }) {
                        extra += ", MV-HEVC"
                    }
                    // Literal keys: the constants need macOS 14/15
                    let projectionKind = exts["ProjectionKind"] as? String
                    let viewPacking = exts["ViewPackingKind"] as? String
                    let multiview = exts["HasLeftStereoEyeView"] as? Bool == true
                        && exts["HasRightStereoEyeView"] as? Bool == true
                    if let projectionKind {
                        extra += ", projection \(projectionKind)"
                    }
                    if let viewPacking {
                        extra += ", packing \(viewPacking)"
                    }
                    if projectionKind != nil || viewPacking != nil || multiview {
                        await MainActor.run {
                            self.onFormatMetadata?(projectionKind, viewPacking, multiview)
                        }
                    }
                }
                extra += ", layers: \(formats.count)"
            }

            print("[video] Track: \(codec), \(Int(size.width))x\(Int(size.height)), "
                + "\(String(format: "%.0f", fps)) fps, "
                + "decodable: \(decodable ? "yes" : "NO"), "
                + "playable: \(playable ? "yes" : "NO")\(extra)")

            // hev1 keeps codec parameters inside the stream — AVFoundation
            // cannot decode that; remuxing to hvc1 (lossless) is needed
            if codec == "hev1" || !decodable {
                let hint = codec == "hev1"
                    ? "hev1 format is not supported by macOS. Remux losslessly:"
                    : "Video track cannot be decoded. Remuxing may help:"
                print("[video] \(hint)")
                print("[video]   tools/fix-hev1 \"\(self.url.path)\"")
                await MainActor.run {
                    self.onUnsupported?(codec == "hev1"
                        ? "hev1 format not supported — remux needed (see log)"
                        : "Video cannot be decoded (see log)")
                }
            }
        }
    }

    // Explicit stop when replacing the file
    func stop() {
        savePosition()
        saveTimer?.invalidate()
        saveTimer = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }

    deinit {
        stop()
        // Diagnostics: if this line doesn't appear when switching files,
        // something is holding on to the old source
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
                // The headset exposes more than one device under this name,
                // including its input-only mic. Routing AVPlayer's output to
                // a device with no output streams silently breaks audio
                // rendering — which stalls playback entirely, since
                // AVPlayer's clock is normally driven by the audio output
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

    // The device's "virtual" system volume ('vmvc') — controlled by the slider
    // in Sound settings when the USB device has no volume control of its own
    private static let virtualMainVolume = AudioObjectPropertySelector(0x766D_7663) // 'vmvc'

    // (selector, element) pairs in order of preference: hardware control,
    // per-channel, then the macOS virtual volume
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
                    break // main or virtual control only needs to be set once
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
        // No hasNewPixelBuffer check: some files deliver frames without
        // reporting them via that flag
        guard let pb = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil),
              let cache = textureCache else {
            retryOtherFormatIfNeeded()
            return
        }
        noFrameSince = CACurrentMediaTime()
        gotAnyFrame = true

        let format = CVPixelBufferGetPixelFormatType(pb)
        let tenBit = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange

        if let matrix = CVBufferGetAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil)?
            .takeUnretainedValue() as? NSString {
            bt2020 = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as NSString)
        }

        if !loggedFormat {
            loggedFormat = true
            let fourCC = String(bytes: [
                UInt8((format >> 24) & 0xff), UInt8((format >> 16) & 0xff),
                UInt8((format >> 8) & 0xff), UInt8(format & 0xff),
            ], encoding: .ascii) ?? "?"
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

        // Both planes or neither: never mix planes of different frames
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

// MARK: - Frame pacing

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

// MARK: - Renderer

final class Renderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let lutBuffer: MTLBuffer
    let placeholderY: MTLTexture
    let placeholderCbCr: MTLTexture
    // Environment instead of gray emptiness while no file is open: a 360°
    // equirect panorama from Resources (generated by tools/nebula.swift),
    // loaded in the background after startup
    private var envTexture: MTLTexture?
    let tracker = HeadTracker()
    var video: VideoSource?
    var wallLeftVideo: VideoSource?
    var wallRightVideo: VideoSource?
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
    var calibration: [Float]
    var chromaticEnabled = true
    var scanlineEnabled = true
    var overlay: UIOverlay!
    // Playback rate; reset to 1× when a new file is opened
    var playbackRate: Float = 1.0
    // A-B Loop state
    var loopA: Double?
    var loopB: Double?
    // Chapters (from VM) & user Bookmarks (bidirectional)
    var chapters: [ChapterMarker] = []
    var bookmarks: [ChapterMarker] = []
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
    // View from the headset cameras (single Fn press in PS5 mode, or B key;
    // holding Ctrl on Mac gives a 50% semi-transparent peek without pausing)
    var passthrough: PassthroughSource?
    private(set) var fullPassthroughActive = false
    private(set) var ctrlPeekActive = false
    var pausedByPassthrough = false

    var passthroughOpacity: Float {
        if fullPassthroughActive { return 1.0 }
        if ctrlPeekActive { return PeekOpacityStore.current }
        return 0.0
    }
    // UI panel in tan space: center and half-sizes (2:1 aspect like the texture)
    let panelCenter = SIMD2<Float>(0, -0.05)
    let panelHalf = SIMD2<Float>(0.5, 0.25)
    // Panel anchor in world space: gaze direction (yaw+pitch, no roll)
    // at the moment it was shown
    private var panelAnchor = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    // Panel scanout: 2040/2200 of the frame's rows per refresh period (from
    // the Monado driver). The headset runs at 120 or 90 Hz — the duration
    // follows the active display mode (see setPanelRate)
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
    // Main-thread cost of a frame, the longest gap between frames (hitches)
    // and the measured pose-to-scanout latency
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
    // When the display link expects the frame being drawn to hit the screen
    var displayOutputTime = 0.0
    // Measured: how many refresh periods after that time frames really appear.
    // 1 is the normal state (a finished frame waits in the layer's queue);
    // 0 happens while the GPU finishes early enough. 2 means an extra frame
    // sits in the queue: left alone, that is where the pipeline ends up after
    // any display-side stall and stays (all drawables in flight, +1 period of
    // latency for the rest of the session). Dropping one frame drains it.
    // Measured over 94 s idle: untouched — 2 deep ~85 % of the time; with the
    // drain below — 1 deep 98 % of the time at the cost of 2 dropped frames.
    // (Tried and rejected: maximumDrawableCount = 2 — fps falls to ~100;
    // refusing a second frame within one refresh interval — no gain.)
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

    // Seconds from now to the middle of the scanout of the frame about to be
    // rendered (the shader's per-row correction is relative to mid-frame)
    private func poseLookahead(now: Double) -> Float {
        guard tracker.displayTimedLookahead, displayOutputTime > 0 else {
            return tracker.extraLookaheadS
        }
        let period = 1.0 / Double(panelHz)
        var present = displayOutputTime + Double(presentDelayPeriods) * period
        // Drawing late (stalled main thread): that vsync is already lost
        while present - now < 0.003 {
            present += period
        }
        let lookahead = present - now + Double(scanoutDuration) / 2 + Double(tracker.lookaheadBiasS)
        return Float(max(0, min(0.08, lookahead)))
    }

    init(device: MTLDevice, config: PlaybackConfig, calibration: [Float]) throws {
        self.device = device
        self.config = config
        self.calibration = calibration
        queue = device.makeCommandQueue()!

        let lib = try device.makeLibrary(source: shaderSource, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "vs_main")
        desc.fragmentFunction = lib.makeFunction(name: "fs_main")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: desc)

        lutBuffer = device.makeBuffer(
            bytes: psvr2_distortion_lut(), length: 1024 * 3 * 4, options: .storageModeShared)!

        let yDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm, width: 2, height: 2, mipmapped: false)
        yDesc.usage = [.shaderRead]
        placeholderY = device.makeTexture(descriptor: yDesc)!
        var luma = [UInt8](repeating: 40, count: 4)
        placeholderY.replace(
            region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: &luma, bytesPerRow: 2)

        let cDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rg8Unorm, width: 2, height: 2, mipmapped: false)
        cDesc.usage = [.shaderRead]
        placeholderCbCr = device.makeTexture(descriptor: cDesc)!
        var chroma = [UInt8](repeating: 128, count: 8)
        placeholderCbCr.replace(
            region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: &chroma, bytesPerRow: 4)

        super.init()

        // Decoding the 8K panorama takes a while — don't delay startup.
        // SRGB=false: the shader works in gamma space, same as with video
        if let url = Bundle.main.url(forResource: "environment", withExtension: "jpg") {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let loader = MTKTextureLoader(device: device)
                let tex = try? loader.newTexture(URL: url, options: [.SRGB: false])
                DispatchQueue.main.async { self?.envTexture = tex }
            }
        }
    }

    private var lastButton = false
    private var buttonDownTime = 0.0
    private var buttonLongFired = false
    private var pendingSingleClick = false
    private var lastClickTime = 0.0
    // Auto-pause via the proximity sensor (headset on/off), debounced
    private(set) var wornState = true
    private var lastProxRaw = true
    private var proxRawSince = CACurrentMediaTime()
    var autoPaused = false
    // At startup the headset usually lies taken off, and the auto-recenter
    // from the first pose points anywhere. Once "off" is detected, repeat the
    // recenter on first wear so the scene and panel end up in front of the eyes
    private var wornRecenterArmed = false
    private var didWornRecenter = false
    private var reanchorPanel = false
    // Proximity logic (auto-pause, mouse capture, picker visibility) needs a
    // live USB session and the headset display. Without them the sensor reads
    // "not worn" forever: the preview would pause the video and hide the UI
    var proximityEnabled = true
    // Tracking-loss notice (USB unplugged mid-run)
    private var trackingWasOK = false
    private var trackingLostShown = false

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func setPlaybackRate(_ v: Float) {
        playbackRate = v
        if let p = video?.player, p.rate != 0 {
            p.rate = v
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
            guard pt.start() else {
                overlay?.showOSD("Cameras failed to start (see log)")
                return
            }
        }
        fullPassthroughActive = true
        if let p = video?.player, p.rate != 0 {
            p.pause()
            pausedByPassthrough = true
        }
        // No OSD or panel over the cameras: a clear view of the room/PC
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
        } else {
            pausedByPassthrough = false
        }
        onPassthroughChanged?(false)
        onStateSyncNeeded?()
    }

    // Momentary 50% passthrough peek while holding Control on the Mac keyboard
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
            print("[passthrough] Ctrl peek ON (50%)")
        } else if !canPeek && ctrlPeekActive {
            ctrlPeekActive = false
            if !fullPassthroughActive {
                pt.stop()
            }
            print("[passthrough] Ctrl peek OFF")
        }
    }

    // Stop: close the file (position is saved) and return to the file list
    func stopVideo() {
        stopWallVideos()
        guard let v = video else { return }
        v.savePosition()
        v.stop()
        video = nil
        loopA = nil
        loopB = nil
        chapters = []
        bookmarks = []
        autoPaused = false
        pausedByPassthrough = false
        print("[player] stop — file closed")
        overlay?.openPicker()
        onStateSyncNeeded?()
    }

    func stopWallVideos() {
        wallLeftVideo?.stop()
        wallLeftVideo = nil
        wallRightVideo?.stop()
        wallRightVideo = nil
    }

    func syncWallVideos() {
        guard config.projection == .wall, let mainV = video else {
            stopWallVideos()
            return
        }
        guard wallLeftVideo == nil && wallRightVideo == nil else { return }

        var leftURL: URL?
        var rightURL: URL?
        if playlist.count >= 2 {
            let cur = max(0, playlistIndex)
            leftURL = playlist[(cur - 1 + playlist.count) % playlist.count].url
            rightURL = playlist[(cur + 1) % playlist.count].url
        } else if mainV.url.isFileURL {
            let dir = mainV.url.deletingLastPathComponent()
            let exts: Set<String> = ["mp4", "m4v", "mov"]
            let siblings = ((try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
                .filter { exts.contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
            if let idx = siblings.firstIndex(where: { $0.standardizedFileURL == mainV.url.standardizedFileURL }),
               siblings.count > 1 {
                leftURL = siblings[(idx - 1 + siblings.count) % siblings.count]
                rightURL = siblings[(idx + 1) % siblings.count]
            }
        }

        let targetLeft = leftURL ?? mainV.url
        let targetRight = rightURL ?? mainV.url

        let vl = VideoSource(url: targetLeft, device: device, isWallCompanion: true)
        vl.applyAudioRouting()
        vl.player.volume = 0.0
        if targetLeft == mainV.url {
            vl.player.seek(to: CMTime(seconds: 60, preferredTimescale: 600))
        }
        vl.player.rate = playbackRate
        wallLeftVideo = vl

        let vr = VideoSource(url: targetRight, device: device, isWallCompanion: true)
        vr.applyAudioRouting()
        vr.player.volume = 0.0
        if targetRight == mainV.url {
            vr.player.seek(to: CMTime(seconds: 180, preferredTimescale: 600))
        }
        vr.player.rate = playbackRate
        wallRightVideo = vr
    }

    private func formatTimeShort(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }

    func toggleLoopPoint() {
        guard let p = video?.player else { return }
        let now = p.currentTime().seconds
        guard now.isFinite else { return }
        if loopA == nil {
            loopA = now
            loopB = nil
            overlay?.showOSD("Loop A: \(formatTimeShort(now))")
        } else if loopB == nil {
            if now > (loopA ?? 0) + 0.5 {
                loopB = now
                overlay?.showOSD("Loop A-B: \(formatTimeShort(loopA!)) → \(formatTimeShort(now))")
            } else {
                loopA = now
                overlay?.showOSD("Loop A: \(formatTimeShort(now))")
            }
        } else {
            loopA = nil
            loopB = nil
            overlay?.showOSD("Loop A-B cleared")
        }
        overlay?.redrawSoon()
    }

    func addBookmarkAtCurrentTime() {
        guard let v = video else { return }
        let t = v.player.currentTime().seconds
        guard t.isFinite else { return }
        let lbl = "Bookmark \(formatTimeShort(t))"
        bookmarks = LibraryFeedbackStore.addBookmark(at: t, label: lbl, for: v.url)
        overlay?.showOSD("🔖 \(lbl)")
        overlay?.redrawSoon()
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
               toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
        let prefix = m.isBookmark ? "🔖" : "▶"
        overlay?.showOSD("\(prefix) \(m.label) (\(formatTimeShort(m.time)))")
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
        overlay?.showOSD(next ? "❤️ Added to Favorites" : "🤍 Removed from Favorites")
        overlay?.refreshControls()
        onStateSyncNeeded?()
    }

    func setRating(_ stars: Int) {
        guard let url = video?.url else { return }
        let cur = LibraryFeedbackStore.rating(for: url)
        let next = cur == stars ? 0 : max(0, min(5, stars))
        LibraryFeedbackStore.setRating(next, for: url, fromHeadset: true)
        let starsStr = next > 0 ? String(repeating: "★", count: next) : "Cleared"
        overlay?.showOSD("Rating: \(starsStr)")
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

    func cycleBedPitch() {
        let steps: [Float] = [0, 20, 35, 48]
        let idx = steps.firstIndex(where: { abs($0 - config.pitchDeg) < 3 }) ?? 0
        config.pitchDeg = steps[(idx + 1) % steps.count]
        overlay?.showOSD(String(format: "Bed Mode: %+.0f°", config.pitchDeg))
        overlay?.redrawSoon()
    }

    // Anchor the panel in front of the current gaze (keeping the horizon)
    func anchorPanel() {
        let f = tracker.viewQuat.act(SIMD3<Float>(0, 0, -1))
        let yaw = atan2(-f.x, -f.z)
        let pitch = asin(max(-1, min(1, f.y)))
        panelAnchor = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
            * simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0))
    }

    private func updateProximity() {
        guard proximityEnabled else { return }
        var prox: Int32 = 0
        var ipd: Int32 = 0
        psvr2_get_status(&prox, &ipd)
        let raw = prox == 1

        let now = CACurrentMediaTime()
        if raw != lastProxRaw {
            lastProxRaw = raw
            proxRawSince = now
        }

        // First wear after starting with the headset off — recenter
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

        // A state is accepted after 0.4 s of stability
        guard raw != wornState, now - proxRawSince > 0.4 else { return }
        wornState = raw
        // The player needs the mouse only while the headset is worn: take it
        // off and the cursor is free — no alt-tabbing just for the mouse
        overlay?.setWorn(wornState)

        guard let player = video?.player else { return }
        if !wornState {
            if player.rate != 0 {
                player.pause()
                autoPaused = true
                print("[player] headset off — pausing")
            }
        } else if autoPaused {
            player.play()
            autoPaused = false
            print("[player] headset on — resuming")
        }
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

        // Fn button on the headset:
        // - PS5 mode (default): single press — camera passthrough (like PS5),
        //   double — recenter (horizon kept), long (>0.75 s) — center on gaze
        // - Classic mode: single — recenter, double — camera passthrough, long — center on gaze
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
                pendingSingleClick = false // second click — double press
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
        // A single press fires once a pair can no longer happen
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

        updateProximity()
        updateCtrlPeek()

        overlay?.tick()
        video?.updateTexture()
        if config.projection == .wall {
            wallLeftVideo?.updateTexture()
            wallRightVideo?.updateTexture()
        }
        passthrough?.update()

        // A-B Loop enforcement
        if let a = loopA, let b = loopB, b > a + 0.5,
           let p = video?.player, p.rate != 0 {
            let curT = p.currentTime().seconds
            if curT.isFinite && curT >= b {
                p.seek(to: CMTime(seconds: a, preferredTimescale: 600),
                       toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
            }
        }

        // currentDrawable blocks while all drawables are in flight — the pose
        // is sampled only after it
        guard let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }

        let poseTime = CACurrentMediaTime()
        lastPoseTime = poseTime
        tracker.frameLookaheadS = poseLookahead(now: poseTime)
        statLookaheadSum += Double(tracker.frameLookaheadS)
        let rot = tracker.viewRotation()
        video?.updateSpatialAudio(enabled: config.spatialAudio, yawRad: tracker.currentGazeYawRad)

        // Gaze-focused audio in Multi-Screen Wall mode
        if config.projection == .wall, let mainV = video {
            let yaw = tracker.currentGazeYawRad
            let baseVol = (UserDefaults.standard.object(forKey: "volume") as? Float) ?? 1.0
            let wL = max(0.08, 1.0 - min(1.0, abs(yaw + 0.84) / 0.72))
            let wC = max(0.08, 1.0 - min(1.0, abs(yaw) / 0.72))
            let wR = max(0.08, 1.0 - min(1.0, abs(yaw - 0.84) / 0.72))
            mainV.player.volume = baseVol * wC
            wallLeftVideo?.player.volume = baseVol * wL
            wallRightVideo?.player.volume = baseVol * wR
        }
        // Anchor the panel after recenter is applied (viewQuat is already fresh)
        if reanchorPanel {
            reanchorPanel = false
            anchorPanel()
        }
        let gyroW = scanlineEnabled ? tracker.worldAngularVelocity : .zero

        if tracker.connected != trackingWasOK {
            trackingWasOK = tracker.connected
            if tracker.connected {
                if trackingLostShown {
                    trackingLostShown = false
                    overlay?.showOSD("Head tracking restored")
                }
                print("[usb] tracking: poses are coming in")
            } else {
                // Stays until tracking recovers (AppDelegate.checkUSBLink
                // reconnects once the cable is back) or something else
                // replaces it: the view is frozen and the user needs to know why
                trackingLostShown = true
                overlay?.showOSD("Head tracking lost — check the headset USB cable",
                                 duration: 3600)
                print("[usb] !!! tracking lost: no SLAM poses (USB unplugged?)")
            }
        }

        // The panel is fixed in the world; a lone OSD toast is glued to the
        // gaze (panelInv * rot = I). If the panel drifts more than ~70° out
        // of view, move it to the current gaze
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

        // With no file open, show the environment panorama: it goes through
        // the shader's video path as a 360° mono BGRA "video"
        let env = video == nil ? envTexture : nil

        let rawAspect = video?.naturalAspect ?? (16.0 / 9.0)
        let effectiveAspect: Float
        switch config.stereo {
        case .sbs: effectiveAspect = rawAspect * 0.5
        case .tb: effectiveAspect = rawAspect * 2.0
        case .mono: effectiveAspect = rawAspect
        }
        let cinemaAspect = max(0.5, min(3.0, effectiveAspect))

        var uni = Uniforms(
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
                // While RMB is held (scene rotation), hide the panel and cursor
                (overlay?.displayVisible ?? false) && NSEvent.pressedMouseButtons & 0x2 == 0 ? 1 : 0,
                // Show the cursor only with the panel (not with a lone OSD toast)
                Float((overlay?.active ?? false) ? overlay!.cursorU : -10),
                Float((overlay?.active ?? false) ? overlay!.cursorV : -10)),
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
                (wallLeftVideo?.isBGRA ?? false) ? 1 : 0,
                (wallRightVideo?.isBGRA ?? false) ? 1 : 0),
            p8: SIMD4(passthrough?.zoom ?? 1.0, passthroughOpacity, 0, 0))

        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&uni, length: MemoryLayout<Uniforms>.stride, index: 0)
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
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        // Ground truth for the pose lookahead: when the frame really hit the
        // screen, relative to the pose sample and to the display link's estimate
        let expectedOutput = displayOutputTime
        drawable.addPresentedHandler { [weak self] d in
            let presented = d.presentedTime
            guard presented > 0 else { return } // dropped
            DispatchQueue.main.async {
                guard let self else { return }
                let latency = presented - poseTime
                self.statLatSum += latency
                self.statLatMin = min(self.statLatMin, latency)
                self.statLatMax = max(self.statLatMax, latency)
                self.statOutErrSum += presented - expectedOutput
                self.statLatCount += 1
                // Vsyncs that showed no new frame (what the eye sees as judder)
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
        // Video frame buffers must outlive the GPU work that samples them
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
            // cpu: main-thread time per frame avg/max; gap: longest interval
            // between frames; lat: pose sample -> scanout start avg (min..max);
            // out: presented time minus the display link's output time;
            // look: pose lookahead used (to mid-scanout, so ≈ lat + scanout/2);
            // miss: vsyncs without a new frame (visible judder)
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

    // Physical memory of the process — for spotting leaks in the log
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

// MARK: - Window and keyboard

final class PlayerView: MTKView {
    var renderer: Renderer?

    override var acceptsFirstResponder: Bool { true }
    // Clicks on the non-key headset window (the key window is the remote on the monitor)
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func keyDown(with event: NSEvent) {
        guard let r = renderer else { return }
        switch event.keyCode {
        case 12, 53: // Q, Esc
            print("[player] quit")
            NSApp.terminate(nil) // cleanup lives in applicationWillTerminate
        case 49: // Space
            togglePause()
        case 15: // R
            r.tracker.requestRecenter()
            print("[player] recenter")
        case 3: // F
            cycleProjection()
        case 5: // G
            cycleStereo()
        case 9: // V
            r.config.flipV *= -1
            print("[player] vertical flip: \(r.config.flipV < 0 ? "on" : "off")")
        case 0: // A — toggle audio output between PSVR2 headset and Mac default
            toggleAudioTarget()
        case 11: // B — headset camera view
            r.togglePassthrough()
        case 46: // M — camera mode: stereo / mono left / mono right
            guard let pt = r.passthrough, pt.active else { break }
            let mode = pt.cycleSource()
            r.overlay?.showOSD(mode.label)
            print("[passthrough] mode: \(mode.label)")
        case 43, 47: // "," and "." — in camera view: convergence; in video: stereo depth
            let delta: Float = event.keyCode == 47 ? 0.005 : -0.005
            if let pt = r.passthrough, pt.active {
                pt.convergence = max(-0.15, min(0.15, pt.convergence + delta))
                r.overlay?.showOSD(String(format: "Convergence: %+.3f", pt.convergence))
                print(String(format: "[passthrough] convergence: %+.3f", pt.convergence))
            } else if r.video != nil, r.config.stereo != .mono {
                r.config.depth = max(-0.1, min(0.1, r.config.depth + delta))
                r.overlay?.showOSD(String(format: "Depth: %+.3f", r.config.depth))
                print(String(format: "[player] stereo depth: %+.3f", r.config.depth))
            }
        case 123: // ← (Shift+← = Prev video)
            if event.modifierFlags.contains(.shift) {
                r.onPlayPrev?()
            } else {
                seek(by: -15)
            }
        case 124: // → (Shift+→ = Next video)
            if event.modifierFlags.contains(.shift) {
                r.onPlayNext?(false)
            } else {
                seek(by: 15)
            }
        case 126: // ↑
            changeVolume(by: 0.05)
        case 125: // ↓
            changeVolume(by: -0.05)
        case 35: // P
            r.tracker.predictionEnabled.toggle()
            print("[player] pose prediction: \(r.tracker.predictionEnabled ? "on" : "off")")
        case 1: // S
            r.scanlineEnabled.toggle()
            print("[player] scanout correction: \(r.scanlineEnabled ? "on" : "off")")
        case 8: // C
            r.chromaticEnabled.toggle()
            print("[player] chromatic correction: \(r.chromaticEnabled ? "on" : "off")")
        case 2: // D
            if let layer = self.layer as? CAMetalLayer {
                layer.displaySyncEnabled.toggle()
                print("[player] presentation vsync: \(layer.displaySyncEnabled ? "on" : "off")")
            }
        case 30, 33: // ] and [ — lookahead: bias over the measured value, or the fixed value
            let step: Float = event.keyCode == 30 ? 0.002 : -0.002
            if r.tracker.displayTimedLookahead {
                r.tracker.lookaheadBiasS = max(-0.03, min(0.03, r.tracker.lookaheadBiasS + step))
            } else {
                r.tracker.extraLookaheadS = max(0, min(0.08, r.tracker.extraLookaheadS + step))
            }
            r.overlay?.showOSD("Lookahead: \(r.lookaheadDescription)")
            print("[player] pose lookahead: \(r.lookaheadDescription)")
        case 17: // T — lookahead timing: measured from display feedback / fixed
            r.tracker.displayTimedLookahead.toggle()
            r.overlay?.showOSD("Lookahead: \(r.lookaheadDescription)")
            print("[player] pose lookahead: \(r.lookaheadDescription)")
        case 25, 29: // 9 and 0 — in passthrough: camera brightness; in video: headset OLED brightness
            if let pt = r.passthrough, pt.active {
                let delta: Float = event.keyCode == 29 ? 0.2 : -0.2
                pt.brightness = max(0.6, min(3.0, ((pt.brightness + delta) * 10).rounded() / 10))
                r.overlay?.showOSD("Cam Brightness \(Int((pt.brightness * 100).rounded()))%")
                print("[passthrough] camera brightness: \(Int((pt.brightness * 100).rounded()))%")
            } else {
                let value = HeadsetBrightness.change(by: event.keyCode == 29 ? 0.1 : -0.1)
                r.overlay?.showOSD("Brightness \(Int((value * 100).rounded()))%")
                print("[player] display brightness: \(Int((value * 100).rounded()))%")
            }
        case 24, 69: // + (=)
            changeFov(by: 5)
        case 27, 78: // -
            changeFov(by: -5)
        case 37: // L — A-B Loop
            r.toggleLoopPoint()
        case 6: // Z — Digital Zoom (or Passthrough PC Reading Zoom)
            if let pt = r.passthrough, pt.active {
                let z = pt.cycleZoom()
                r.overlay?.showOSD(String(format: "Cam Zoom %.2g×", z))
                print(String(format: "[passthrough] camera zoom: %.2g×", z))
            } else {
                r.cycleZoom()
            }
        case 7: // X — Bed Mode Pitch
            r.cycleBedPitch()
        case 16: // Y — Head-Tracked Spatial Audio
            r.config.spatialAudio.toggle()
            r.overlay?.showOSD("Spatial Audio: \(r.config.spatialAudio ? "ON" : "OFF")")
            r.overlay?.redrawSoon()
        case 40: // K — Add Bookmark at current time
            r.addBookmarkAtCurrentTime()
        case 38: // J — Previous Chapter/Bookmark
            r.jumpToMarker(forward: false)
        case 45: // N — Next Chapter/Bookmark
            r.jumpToMarker(forward: true)
        case 4: // H — Toggle Favorite
            r.toggleFavorite()
        case 14: // E — Next in Playlist (Shift+E: Random)
            let isShift = event.modifierFlags.contains(.shift)
            r.onPlayNext?(isShift)
        case 18: r.setRating(1) // 1
        case 19: r.setRating(2) // 2
        case 20: r.setRating(3) // 3
        case 21: r.setRating(4) // 4
        case 23: r.setRating(5) // 5
        default:
            break
        }
    }

    private func changeFov(by delta: Float) {
        guard let r = renderer else { return }
        // In camera mode, +/- tune the lens angle to match the sense of scale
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
        guard let video = renderer?.video else { return }

        // First adjust the headset's USB audio hardware volume, if present
        if let current = video.deviceVolume() {
            let target = max(0, min(1, current + delta))
            if video.setDeviceVolume(target) {
                // The system remembers a device's own volume — nothing to save
                video.player.volume = 1
                let percent = Int((target * 100).rounded())
                renderer?.overlay?.showOSD("Volume \(percent)%")
                print("[player] headset volume (hardware): \(percent)%")
                return
            }
        }

        let p = video.player
        p.volume = max(0, min(1, p.volume + delta))
        let percent = Int((p.volume * 100).rounded())
        UserDefaults.standard.set(p.volume, forKey: "volume")
        renderer?.overlay?.showOSD("Volume \(percent)%")
        print("[player] player volume: \(percent)%")
    }

    // Target of the seek in flight. currentTime() does not move until a seek
    // lands (slow on 8K), so a burst of key presses has to add up from the
    // previous target, not from the stale position
    private var pendingSeek: (player: AVPlayer, target: CMTime)?
    private var seekGeneration = 0

    private func seek(by seconds: Double) {
        guard let p = renderer?.video?.player else { return }
        let base = pendingSeek.flatMap { $0.player === p ? $0.target : nil } ?? p.currentTime()
        var t = base.seconds + seconds
        if let item = p.currentItem, item.duration.isNumeric {
            t = min(t, item.duration.seconds)
        }
        seek(p, to: CMTime(seconds: max(0, t), preferredTimescale: 600))
    }

    private func seek(_ p: AVPlayer, to target: CMTime) {
        pendingSeek = (p, target)
        seekGeneration += 1
        let generation = seekGeneration
        p.seek(to: target, toleranceBefore: .zero, toleranceAfter: .positiveInfinity) { [weak self] _ in
            DispatchQueue.main.async {
                // A newer seek cancels this one — its target stays in charge
                guard let self, self.seekGeneration == generation else { return }
                self.pendingSeek = nil
            }
        }
    }

    func togglePause() {
        guard let r = renderer, let p = r.video?.player else { return }
        let pausing = p.rate != 0
        if pausing {
            p.pause()
            if r.overlay?.active != true {
                r.showVideoInfoBanner(isPaused: true, holdDuration: 3.0)
            }
        } else {
            p.rate = r.playbackRate
            if r.overlay?.active != true {
                r.showVideoInfoBanner(isPaused: false, holdDuration: 1.6)
            }
        }
        r.overlay?.redrawSoon()
        r.onStateSyncNeeded?()
        print("[player] \(p.rate == 0 ? "pause" : "play")")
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
        let next = all[(all.firstIndex(of: r.config.projection)! + 1) % all.count]
        r.config.projection = next
        print("[player] projection: \(next.label)")
    }

    private func cycleStereo() {
        guard let r = renderer else { return }
        let all = StereoLayout.allCases
        let next = all[(all.firstIndex(of: r.config.stereo)! + 1) % all.count]
        r.config.stereo = next
        print("[player] stereo: \(next.label)")
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard let r = renderer else { return }
        // "Grab" the scene: drag the image along with the cursor
        r.tracker.addManualRotation(dxPx: event.deltaX, dyPx: event.deltaY)
        r.overlay?.markActivity()
    }

    private var scrollAccum = 0.0

    override func scrollWheel(with event: NSEvent) {
        // File list scrolling. The touchpad sends a stream of tiny deltas and
        // adds inertial "coasting" after fingers lift — that would fling the
        // list dozens of rows, so the momentum phase is skipped and deltas
        // accumulate up to a whole row
        if event.momentumPhase != [] {
            return
        }
        // Touchpad deltas are "precise" and much smaller than a wheel click
        scrollAccum += event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? 28 : 1)
        while abs(scrollAccum) >= 1 {
            renderer?.overlay?.scrollPicker(rows: scrollAccum > 0 ? -1 : 1)
            scrollAccum -= scrollAccum > 0 ? 1 : -1
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let r = renderer, let overlay = r.overlay else { return }
        guard overlay.active else {
            overlay.markActivity()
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
            seek(p, to: CMTime(seconds: item.duration.seconds * f, preferredTimescale: 600))
            print("[player] seek to \(Int(item.duration.seconds * f)) s")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var renderer: Renderer!
    var keyMonitor: Any?
    var cvLink: CVDisplayLink?
    var headsetDisplayID: CGDirectDisplayID = 0
    // No headset display at launch — rendering to a window on the monitor
    var runningInPreview = false

    static func findVRScreen() -> NSScreen? {
        NSScreen.screens.first {
            $0.localizedName.localizedCaseInsensitiveContains("PS VR2")
                || ($0.frame.width * $0.backingScaleFactor) == 4000
        }
    }

    // The headset is plugged in but mirrors another display: it doesn't show
    // up in NSScreen.screens, and mirroring can't carry per-eye stereo anyway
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
    // Remote-control window on the regular monitor: holds keyboard focus so
    // system dialogs open on a visible screen, not inside the headset
    var controlWindow: NSWindow?
    // Value fields in the remote's table, by row identifier
    var controlValues: [String: NSTextField] = [:]
    var statusTimer: Timer?
    var sweeper: WindowSweeper?
    var usbTimer: Timer?
    var bridgePollTimer: Timer?
    private var usbRestarting = false
    private var lastConsumedLaunchID: String?
    // File to open at launch: command-line argument, or a Finder/Dock open
    // that started the app
    private var videoURL: URL?

    init(videoURL: URL?) {
        self.videoURL = videoURL
    }

    // "Open With", a drop on the Dock icon, `open -a PSVR2Player file`
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        guard let renderer else {
            // Still launching: applicationDidFinishLaunching picks it up
            videoURL = url
            return
        }
        // AppKit also reports the command-line argument this way
        guard url.standardizedFileURL != renderer.video?.url.standardizedFileURL else { return }
        print("[player] open request: \(url.path)")
        loadVideo(url)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // USB tracking
        var calibration = [Float](repeating: 0, count: 8)
        let usbOK = psvr2_start() == 0
        if usbOK {
            print("[usb] PSVR2 connected, SLAM tracking started")
            psvr2_get_distortion_calibration(&calibration)
            print("[usb] Distortion calibration: \(calibration)")
            psvr2_set_brightness(HeadsetBrightness.value)
        } else {
            print("[usb] !!! Headset not found on USB — rendering without tracking")
            calibration = [-0.09919293, 0, 0.09919293, 0, 1, 0, 1, 0]
        }
        Self.fixUpCalibration(&calibration)

        // Headset screen
        let vrScreen = Self.findVRScreen()
        let screen = vrScreen ?? NSScreen.main!
        if vrScreen == nil {
            print("[display] !!! PS VR2 display not found — output to a window on the main screen")
        } else {
            print("[display] PS VR2 display: \(screen.frame)")
        }

        let device = MTLCreateSystemDefaultDevice()!

        // loadVideo sets the real format
        renderer = try! Renderer(device: device, config: PlaybackConfig(), calibration: calibration)

        renderer.passthrough = PassthroughSource(device: device)
        renderer.proximityEnabled = usbOK && vrScreen != nil

        // Control panel inside the headset (appears on mouse movement)
        let overlay = UIOverlay(device: device)
        overlay.renderer = renderer
        overlay.captureEnabled = vrScreen != nil
        let primaryHeight = NSScreen.screens[0].frame.height
        overlay.warpPoint = CGPoint(x: screen.frame.midX, y: primaryHeight - screen.frame.midY)
        let deskScreen = NSScreen.screens.first {
            !$0.localizedName.localizedCaseInsensitiveContains("PS VR2")
        } ?? NSScreen.main!
        overlay.desktopScreenRect = CGRect(
            x: deskScreen.frame.minX,
            y: primaryHeight - deskScreen.frame.maxY,
            width: deskScreen.frame.width,
            height: deskScreen.frame.height)
        overlay.desktopWarpPoint = CGPoint(x: deskScreen.frame.midX, y: primaryHeight - deskScreen.frame.midY)
        overlay.onOpenFile = { [weak self] url in
            self?.loadVideo(url)
        }
        overlay.onWindowLevelRequest = { [weak self] onTop in
            onTop ? self?.hideAccessHelper() : self?.showAccessHelper()
        }
        renderer.overlay = overlay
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
            self.updateControlStatus()
        }
        renderer.onStateSyncNeeded = { [weak self] in
            self?.syncNowPlayingState()
        }

        if vrScreen == nil {
            runningInPreview = true
            // Keep the hint on screen until the headset shows up (any later
            // OSD message simply replaces it)
            overlay.showOSD(
                Self.vrDisplayIsMirrored()
                    ? "PS VR2 mirrors the monitor — set it to \u{201C}Extended display\u{201D} in Displays settings"
                    : "Headset not found — power on PS VR2, then restart the player",
                duration: 3600)
        }

        if let url = videoURL {
            loadVideo(url)
        } else if let pending = PlayerBridgeSync.pollPendingLaunch(), let target = pending.targetURL {
            lastConsumedLaunchID = pending.launchID
            loadVideo(target, preConsumedBridge: pending)
        }

        let view = PlayerView(frame: screen.frame, device: device)
        view.renderer = renderer
        view.delegate = renderer
        view.colorPixelFormat = .bgra8Unorm
        // MTKView's internal timer may tick from another (60 Hz) display —
        // we draw ourselves from a CADisplayLink bound to the window's screen
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        playerView = view

        if vrScreen != nil {
            // The borderless headset window intentionally does NOT become key:
            // keyboard focus lives in the remote window on the monitor, so
            // system dialogs open where they can be seen
            window = NSWindow(
                contentRect: screen.frame, styleMask: [.borderless],
                backing: .buffered, defer: false, screen: screen)
            window.level = .mainMenu + 1
            window.setFrame(screen.frame, display: true)
            window.contentView = view
            window.orderFrontRegardless()
            makeControlWindow()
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

        // Safety net: catch keys at the application level even if the window
        // on the headset display is not focused
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.modifierFlags.contains(.command) {
                return event
            }
            view.keyDown(with: event)
            return nil
        }
        _ = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDragged) { event in
            view.rightMouseDragged(with: event)
            return nil
        }

        // Pacing from the specific headset display via CVDisplayLink:
        // CADisplayLink/MTKView may tick from another (60 Hz) screen
        let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber
        let displayID = CGDirectDisplayID(truncating: screenNumber)
        headsetDisplayID = displayID
        if let mode = CGDisplayCopyDisplayMode(displayID) {
            print("[display] Headset display refresh rate per CoreGraphics: \(mode.refreshRate) Hz, "
                + "screen maxFPS: \(screen.maximumFramesPerSecond)")
            renderer.setPanelRate(hz: mode.refreshRate > 0 ? mode.refreshRate : Double(screen.maximumFramesPerSecond))
        }
        // The mode can change mid-run (90 ↔ 120 Hz in Displays settings);
        // CVDisplayLink follows the display by itself, scanout/lookahead don't
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            // Headset plugged in while running in preview: the window layout,
            // display link and USB session are built at launch, so ask for a
            // restart instead of migrating on the fly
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
            // USB link watchdog: cable unplugged mid-run, or plugged in only
            // after launch
            usbTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                self?.checkUSBLink()
            }
        }

        var linkOut: CVDisplayLink?
        CVDisplayLinkCreateWithCGDisplay(displayID, &linkOut)
        if let link = linkOut {
            let pacer = FramePacer()
            CVDisplayLinkSetOutputHandler(link) { [weak self] _, _, inOutputTime, _, _ in
                // A stalled main thread must not get a burst of queued draws
                // afterwards: one pending draw at a time, and it uses the
                // newest output time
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

        // No file or stream — open the picker in the headset right away
        if renderer.video == nil {
            overlay.openPicker()
        }

        // Poll vm_launch.json and vm_command.json so VM/CLI can launch or control playback live
        bridgePollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.checkBridgeLaunch()
            self?.checkBridgeCommands()
        }

        print("[player] Controls: Space pause · Fn (PS5) 1× cam / 2× recenter / hold full recenter · R recenter")
        print("[player]           ←/→ ±15s · Shift+←/→ prev/next video · ↑/↓ volume · Z zoom (or cam zoom)")
        print("[player]           B cam · M cam mode · ,/. conv/depth · 9/0 brightness · F proj · G stereo · Q quit")
    }

    private static func fixUpCalibration(_ calibration: inout [Float]) {
        if calibration[4] == 0 && calibration[6] == 0 {
            // Old calibration version: k3/k4 not set — identity rotation
            calibration[4] = 1
            calibration[6] = 1
        }
    }

    // No live USB session (a read thread died on an error, or the headset
    // wasn't on USB at launch): retry until the device is back. The restart
    // blocks on USB calls, so it runs on the control queue, serialized with
    // the camera calls
    private func checkUSBLink() {
        guard !usbRestarting, psvr2_link_lost() == 1, let renderer else { return }
        usbRestarting = true
        // The camera stream died with the link: leave camera view (this also
        // resumes the video it paused)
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
                    Self.fixUpCalibration(&calibration)
                    self.renderer.calibration = calibration
                }
                self.renderer.proximityEnabled = true
            }
        }
    }

    // Remote window on the regular monitor: high-contrast dark theme with large fonts
    // for instant readability even through PSVR2 passthrough cameras.
    // It also holds keyboard focus so system dialogs stay visible
    private var fnModeButton: NSButton?
    private var remotePlayButton: NSButton?
    private var remotePassthroughButton: NSButton?
    private var remoteFavButton: NSButton?
    private var remoteStarButtons: [NSButton] = []
    private var lastNowPlayingSync = 0.0

    private func makeControlWindow() {
        let deskScreen = NSScreen.screens.first {
            !$0.localizedName.localizedCaseInsensitiveContains("PS VR2")
        } ?? NSScreen.main!
        let vis = deskScreen.visibleFrame
        let size = NSSize(width: min(860, max(680, vis.width - 40)),
                          height: min(670, max(560, vis.height - 40)))
        let frame = NSRect(
            x: vis.minX + max(0, (vis.width - size.width) / 2),
            y: vis.minY + max(0, (vis.height - size.height) / 2),
            width: size.width, height: size.height)

        let win = NSWindow(
            contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false, screen: deskScreen)
        win.title = "GAV PSVR2 Player — Remote"
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = NSColor(calibratedRed: 0.055, green: 0.075, blue: 0.125, alpha: 1.0)
        win.isReleasedWhenClosed = false
        // The remote's close button quits the whole player — same as the Q key
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main) { _ in
            NSApp.terminate(nil)
        }
        let content = win.contentView!
        content.wantsLayer = true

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

        controlValues.removeAll()
        remoteStarButtons.removeAll()

        // 1. Hero "Now Playing" Card (large readable title, time & rating)
        let heroCard = makeCard(
            bg: NSColor(calibratedRed: 0.09, green: 0.125, blue: 0.22, alpha: 1.0),
            border: NSColor(calibratedRed: 0.36, green: 0.56, blue: 0.96, alpha: 0.55))
        let heroTitle = makeLabel("Nessun file aperto", size: 22, color: .white, weight: .bold)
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

        // 2. Large Clickable Action Toolbar (3 rows)
        let playBtn = makeActionButton("⏯ Play/Pausa", action: #selector(remotePlayPause),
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

        // 3. Large-Print Two-Column Status Cards (15pt legible text)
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

        let leftCard = buildInfoCard(title: "RIPRODUZIONE & IMMAGINE", rows: [
            ("Audio", "audio", "[A]"),
            ("Volume / Speed", "volspeed", "[↑/↓]"),
            ("Proiezione", "format", "[F / G]"),
            ("Comfort", "comfort", "[Z / X]"),
            ("Loop A-B", "loop", "[L]"),
            ("Coda", "queue", "[Shift+←/→]"),
        ])

        let rightCard = buildInfoCard(title: "VISORE & PASSTHROUGH", rows: [
            ("Passthrough", "pt", "[Fn / B / Hold Ctrl]"),
            ("Cam Mode", "ptmode", "[M]"),
            ("Cam Zoom/Lum", "ptcam", "[Z · 9/0]"),
            ("Tasto Fn", "fnmode", ""),
            ("OLED Bright", "bright", "[9 / 0]"),
            ("Tracking", "track", "[R]"),
        ])

        let cardsRow = NSStackView(views: [leftCard, rightCard])
        cardsRow.orientation = .horizontal
        cardsRow.spacing = 12
        cardsRow.distribution = .fillEqually
        cardsRow.alignment = .top

        let footer = makeLabel(
            "Tasto Fn (PS5): 1× Passthrough · 2× Recenter · Hold Centra  |  Tieni premuto CTRL (Mac): Peek Cam  |  Space Pausa · ←/→ ±15s · 1–5 Voto · Q Esci",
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

        win.makeKeyAndOrderFront(nil)
        controlWindow = win

        updateControlStatus()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.updateControlStatus()
            self?.syncNowPlayingState()
        }
    }

    @objc private func remotePrev() { playPrev() }
    @objc private func remoteNext() { playNext(random: false) }
    @objc private func remotePlayPause() { playerView?.perform(uiAction: .playPause) }
    @objc private func remoteSeekBack() { playerView?.perform(uiAction: .seekBack) }
    @objc private func remoteSeekFwd() { playerView?.perform(uiAction: .seekFwd) }
    @objc private func remoteRecenter() { playerView?.perform(uiAction: .recenter) }
    @objc private func remoteTogglePassthrough() { renderer?.togglePassthrough() }
    @objc private func remoteToggleAudio() { playerView?.toggleAudioTarget() }
    @objc private func remoteStop() { renderer?.stopVideo() }
    @objc private func remoteRate(_ sender: NSButton) {
        renderer?.setRating(sender.tag)
        updateControlStatus()
    }
    @objc private func remoteToggleFavorite() {
        renderer?.toggleFavorite()
        updateControlStatus()
    }
    @objc private func remoteCamZoom() {
        guard let pt = renderer?.passthrough else { return }
        if !pt.active { renderer?.togglePassthrough() }
        let z = pt.cycleZoom()
        renderer?.overlay?.showOSD(String(format: "Cam Zoom %.2g×", z))
        updateControlStatus()
    }
    @objc private func remoteToggleFnMode() {
        let mode = FnButtonModeStore.toggle()
        fnModeButton?.title = mode.shortLabel
        renderer?.overlay?.showOSD("Fn: \(mode.label)")
        updateControlStatus()
        print("[player] Fn button mode: \(mode.label)")
    }

    private static func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "--:--" }
        let s = Int(seconds.rounded())
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }

    // Current values of all settings — pushed to the remote once a second
    private func updateControlStatus() {
        guard let r = renderer, !controlValues.isEmpty else { return }
        func set(_ id: String, _ text: String) {
            controlValues[id]?.stringValue = text
        }

        if let v = r.video {
            let title = r.currentTitle ?? v.url.lastPathComponent
            set("heroTitle", title)
            var pos = "--:--", dur = "--:--"
            if let item = v.player.currentItem, item.duration.isNumeric {
                pos = Self.timeText(v.player.currentTime().seconds)
                dur = Self.timeText(item.duration.seconds)
            } else if let d = v.durationSeconds, d > 0 {
                pos = Self.timeText(v.player.currentTime().seconds)
                dur = Self.timeText(d)
            }
            let paused = v.player.rate == 0
            let stateBadge = r.fullPassthroughActive
                ? "👁 PASSTHROUGH"
                : (r.ctrlPeekActive ? "👁 PEEK \(Int((PeekOpacityStore.current * 100).rounded()))%" : (paused ? "❚❚ PAUSA" : "▶ PLAY"))
            set("heroPos", "\(stateBadge)   \(pos) / \(dur)")
            remotePlayButton?.title = paused ? "▶ Play" : "❚❚ Pausa"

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
            set("heroTitle", "File Picker aperto nel visore")
            set("heroPos", (r.passthrough?.active == true) ? "👁 PASSTHROUGH" : "In attesa di video")
            set("heroRating", "")
            remotePlayButton?.title = "⏯ Play/Pausa"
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
            set("loop", "\(Self.timeText(a)) → \(Self.timeText(b))")
        } else if let a = r.loopA {
            set("loop", "A = \(Self.timeText(a))")
        } else {
            set("loop", "off")
        }

        set("queue", r.playlist.isEmpty ? "Cartella locale" : "\(max(1, r.playlistIndex + 1)) / \(r.playlist.count)")

        if let pt = r.passthrough {
            let peekPct = Int((PeekOpacityStore.current * 100).rounded())
            let ptStatus = r.fullPassthroughActive
                ? "ATTIVO (100%)"
                : (r.ctrlPeekActive ? "PEEK CTRL (\(peekPct)%)" : (pt.available ? "OFF · Peek \(peekPct)%" : "Non disp."))
            set("pt", ptStatus)
            set("ptmode", pt.source.label)
            set("ptcam", String(format: "%.2g× · %d%% · %d°", pt.zoom, Int((pt.brightness * 100).rounded()), Int(pt.fovDeg)))
            remotePassthroughButton?.title = r.fullPassthroughActive ? "🥽 Esci Cam" : "👁 Passthrough"
            remotePassthroughButton?.bezelColor = r.fullPassthroughActive
                ? NSColor(calibratedRed: 0.80, green: 0.48, blue: 0.10, alpha: 1.0)
                : NSColor(calibratedRed: 0.14, green: 0.48, blue: 0.56, alpha: 1.0)
        }

        set("fnmode", FnButtonModeStore.current.shortLabel)
        fnModeButton?.title = FnButtonModeStore.current.shortLabel
        set("bright", "\(Int((HeadsetBrightness.value * 100).rounded()))%")
        set("track", "\(r.tracker.connected ? "SLAM OK" : "NO USB") · \(Int(r.panelHz)) Hz")
    }

    // Watchdog: foreign windows that land on the headset display are moved to the monitor
    private func startWindowSweeper(vrScreen: NSScreen) {
        let deskScreen = NSScreen.screens.first { $0 != vrScreen } ?? vrScreen
        guard deskScreen != vrScreen else { return }
        // NSScreen (y up from the bottom of the main screen) -> CG (y down from the top)
        let primaryHeight = NSScreen.screens[0].frame.height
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

    // macOS shows the system access prompt on the active window's screen.
    // Our window is in the headset, so while waiting we open a helper window
    // on the regular monitor: the dialog will appear there too.
    private func showAccessHelper() {
        window.level = .normal
        guard accessHelperWindow == nil else { return }

        let deskScreen = NSScreen.screens.first { !$0.localizedName.localizedCaseInsensitiveContains("PS VR2") }
            ?? NSScreen.main!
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
        if let control = controlWindow {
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
        if let control = controlWindow {
            control.makeKeyAndOrderFront(nil)
        } else if let win = window {
            win.makeKeyAndOrderFront(nil)
            if let view = playerView {
                win.makeFirstResponder(view)
            }
        }
    }

    private func syncNowPlayingState() {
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
        print("[bridge] received live launch request: \(pending.title ?? target.lastPathComponent)")
        loadVideo(target, preConsumedBridge: pending)
        activatePlayerForHeadset()
    }

    private func checkBridgeCommands() {
        guard let cmd = PlayerBridgeSync.pollPendingCommand(),
              let r = renderer else { return }
        print("[bridge] received live command: \(cmd.action)")
        switch cmd.action {
        case "play_pause":
            playerView?.perform(uiAction: .playPause)
        case "seek_rel":
            let delta = (cmd.value as? Double) ?? Double((cmd.value as? Int) ?? 15)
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
            remoteToggleFnMode()
        case "set_peek_opacity":
            let parsedVal: Float?
            if let d = cmd.value as? Double {
                parsedVal = Float(d)
            } else if let i = cmd.value as? Int {
                parsedVal = Float(i)
            } else if let s = cmd.value as? String, let d = Float(s) {
                parsedVal = d
            } else {
                parsedVal = nil
            }
            if let val = parsedVal {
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
        default:
            break
        }
        syncNowPlayingState()
        updateControlStatus()
    }

    func openPlaylistEntry(at index: Int) {
        guard let renderer, index >= 0, index < renderer.playlist.count else { return }
        renderer.playlistIndex = index
        let entry = renderer.playlist[index]
        loadVideo(entry.url, overrideEntry: entry)
    }

    private func siblingVideos(around url: URL) -> (files: [URL], index: Int)? {
        guard url.isFileURL else { return nil }
        let dir = url.deletingLastPathComponent()
        let exts: Set<String> = ["mp4", "m4v", "mov"]
        let siblings = ((try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter { exts.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
        guard siblings.count > 1,
              let idx = siblings.firstIndex(where: { $0.standardizedFileURL == url.standardizedFileURL }) else {
            return nil
        }
        return (siblings, idx)
    }

    func playNext(random: Bool = false) {
        guard let renderer else { return }
        if renderer.playlist.isEmpty {
            if let curURL = renderer.video?.url, let sib = siblingVideos(around: curURL) {
                let nextIdx = random
                    ? ((sib.index + Int.random(in: 1..<sib.files.count)) % sib.files.count)
                    : ((sib.index + 1) % sib.files.count)
                loadVideo(sib.files[nextIdx])
                return
            }
            renderer.overlay?.showOSD("Queue is empty")
            return
        }
        let nextIdx: Int
        if random && renderer.playlist.count > 1 {
            var cand = Int.random(in: 0..<renderer.playlist.count)
            if cand == renderer.playlistIndex {
                cand = (cand + 1) % renderer.playlist.count
            }
            nextIdx = cand
        } else {
            nextIdx = (max(-1, renderer.playlistIndex) + 1) % renderer.playlist.count
        }
        openPlaylistEntry(at: nextIdx)
    }

    func playPrev() {
        guard let renderer else { return }
        if renderer.playlist.isEmpty {
            if let curURL = renderer.video?.url, let sib = siblingVideos(around: curURL) {
                let prevIdx = (sib.index - 1 + sib.files.count) % sib.files.count
                loadVideo(sib.files[prevIdx])
                return
            }
            renderer.overlay?.showOSD("Queue is empty")
            return
        }
        let prevIdx = (max(0, renderer.playlistIndex) - 1 + renderer.playlist.count) % renderer.playlist.count
        openPlaylistEntry(at: prevIdx)
    }

    func loadVideo(_ url: URL,
                   overrideEntry: PlaylistEntry? = nil,
                   preConsumedBridge: PlayerBridgeSync.LaunchOverride? = nil) {
        guard let renderer else { return }
        if renderer.fullPassthroughActive {
            renderer.exitPassthrough(resumeIfPaused: false)
        }
        renderer.autoPaused = false
        renderer.pausedByPassthrough = false
        renderer.stopWallVideos()
        renderer.video?.stop()
        renderer.loopA = nil
        renderer.loopB = nil

        let bridgeOverride = preConsumedBridge ?? PlayerBridgeSync.consumeLaunchOverride(for: url)
        if let lid = bridgeOverride?.launchID {
            lastConsumedLaunchID = lid
        }
        if let audioPref = bridgeOverride?.audioTarget {
            AudioTargetStore.current = audioPref
        }
        if let peekPref = bridgeOverride?.peekOpacity {
            PeekOpacityStore.current = peekPref
        }

        // Update playlist if provided by VM launch payload
        if let ov = bridgeOverride, !ov.playlist.isEmpty {
            renderer.playlist = ov.playlist
            renderer.autoNext = ov.autoNext
            renderer.playlistIndex = ov.playlist.firstIndex(where: {
                $0.url.standardizedFileURL == url.standardizedFileURL || $0.url.absoluteString == url.absoluteString
            }) ?? 0
        } else if !renderer.playlist.isEmpty, overrideEntry == nil {
            if let idx = renderer.playlist.firstIndex(where: {
                $0.url.standardizedFileURL == url.standardizedFileURL || $0.url.absoluteString == url.absoluteString
            }) {
                renderer.playlistIndex = idx
            }
        }

        let vs = VideoSource(url: url, device: renderer.device)
        vs.onUnsupported = { [weak renderer] message in
            renderer?.overlay?.showOSD(message, duration: 8)
        }
        vs.onPlaybackEnded = { [weak self, weak renderer] in
            guard let self, let renderer else { return }
            if renderer.autoNext && renderer.playlist.count > 1 {
                self.playNext(random: false)
            }
        }
        vs.applyAudioRouting()
        // Restore the saved volume
        if let saved = UserDefaults.standard.object(forKey: "volume") as? Float {
            vs.player.volume = max(0, min(1, saved))
        }
        renderer.video = vs
        renderer.currentTitle = bridgeOverride?.title ?? overrideEntry?.title ?? url.lastPathComponent
        renderer.overlay?.setCurrentFile(url)

        // Seed chapters, bookmarks, favorite & rating
        let seededChapters = bridgeOverride?.chapters ?? overrideEntry?.chapters ?? []
        let seededBookmarks = bridgeOverride?.bookmarks ?? overrideEntry?.bookmarks ?? []
        renderer.chapters = seededChapters
        LibraryFeedbackStore.seedFromLaunch(
            url: url,
            favorite: bridgeOverride?.favorite ?? overrideEntry?.favorite,
            rating: bridgeOverride?.rating ?? overrideEntry?.rating,
            bookmarks: seededBookmarks)
        renderer.bookmarks = LibraryFeedbackStore.bookmarks(for: url)

        // A format picked by hand earlier beats the automatic guess
        renderer.detection = PlaybackConfig.detect(from: url.lastPathComponent)
        let remembered = FormatStore.config(for: url)
        var initialConfig = remembered ?? renderer.detection.config

        // Apply studio preset / playlist entry / launch override
        func applyFormatOverrides(proj: Projection?, stereo: StereoLayout?, fov: Float?, flip: Float?,
                                  depth: Float?, zoom: Float?, pitchDeg: Float?, spatial: Bool?) {
            if let p = proj {
                initialConfig.projection = p
                renderer.detection.projectionFromName = true
            }
            if let s = stereo {
                initialConfig.stereo = s
                renderer.detection.stereoFromName = true
            }
            if let fov { initialConfig.fisheyeFovDeg = fov }
            if let flip { initialConfig.flipV = flip }
            if let depth { initialConfig.depth = depth }
            if let zoom { initialConfig.zoom = zoom }
            if let pitchDeg { initialConfig.pitchDeg = pitchDeg }
            if let spatial { initialConfig.spatialAudio = spatial }
        }

        if let pe = overrideEntry {
            applyFormatOverrides(proj: pe.projection, stereo: pe.stereo, fov: pe.fisheyeFovDeg, flip: pe.flipV,
                                 depth: pe.depth, zoom: pe.zoom, pitchDeg: pe.pitchDeg, spatial: pe.spatialAudio)
        }
        if let ov = bridgeOverride {
            applyFormatOverrides(proj: ov.projection, stereo: ov.stereo, fov: ov.fisheyeFovDeg, flip: ov.flipV,
                                 depth: ov.depth, zoom: ov.zoom, pitchDeg: ov.pitchDeg, spatial: ov.spatialAudio)
        }
        renderer.config = initialConfig
        renderer.tracker.basePitchDeg = initialConfig.pitchDeg
        if initialConfig.projection == .wall {
            renderer.syncWallVideos()
        }

        // Track metadata arrives later and fills in what the name left open
        vs.onFormatMetadata = { [weak renderer, weak vs] projectionKind, viewPacking, multiview in
            guard let renderer, let vs, renderer.video === vs else { return }
            let manual = renderer.config != renderer.detection.config
            guard renderer.detection.apply(
                projectionKind: projectionKind, viewPacking: viewPacking, multiview: multiview),
                !manual else { return }
            renderer.config = renderer.detection.config
            print("[player] Format from track metadata: \(renderer.config.projection.label), "
                + "\(renderer.config.stereo.label)")
        }
        renderer.playbackRate = 1.0 // rate is situational; a new file starts at 1×

        // Resume from the last position if the file was watched before
        var resumeTarget: Double? = ResumeStore.position(for: url)
        if bridgeOverride?.resetResume == true {
            ResumeStore.set(nil, for: url)
            resumeTarget = nil
        } else if let overrideResume = bridgeOverride?.resumeSeconds {
            resumeTarget = overrideResume
        }
        var bannerSubtitle: String?
        if let resume = resumeTarget, resume > 15 {
            vs.player.seek(to: CMTime(seconds: resume, preferredTimescale: 600),
                           toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
            let s = Int(resume)
            let ts = s >= 3600
                ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
                : String(format: "%d:%02d", s / 60, s % 60)
            bannerSubtitle = "Ripresa da \(ts)"
            print("[player] resuming from \(ts)")
        } else if !url.isFileURL {
            bannerSubtitle = "🌐 Streaming"
        }

        vs.player.rate = renderer.playbackRate
        renderer.overlay?.refreshControls()
        renderer.showVideoInfoBanner(isPaused: false, subtitle: bannerSubtitle, holdDuration: 3.4)
        vs.onDurationLoaded = { [weak self, weak renderer, weak vs] _ in
            guard let self, let renderer, let vs, renderer.video === vs else { return }
            renderer.showVideoInfoBanner(isPaused: vs.player.rate == 0, subtitle: bannerSubtitle, holdDuration: 3.2)
            self.updateControlStatus()
            self.syncNowPlayingState()
        }
        syncNowPlayingState()
        updateControlStatus()
        let config = renderer.config
        print("[player] File: \(renderer.currentTitle ?? url.lastPathComponent)")
        print("[player] Projection: \(config.projection.label), \(config.stereo.label)"
            + (config.projection == .fisheye ? ", FOV \(config.fisheyeFovDeg)°" : "")
            + (remembered != nil ? " (remembered manual choice)" : ""))
    }

    func applicationWillTerminate(_ notification: Notification) {
        bridgePollTimer?.invalidate()
        renderer?.stopWallVideos()
        renderer?.video?.savePosition()
        renderer?.overlay?.hide()
        if let link = cvLink {
            CVDisplayLinkStop(link)
        }
        // Camera shutdown runs in the background — let it finish before the
        // device is closed
        renderer?.passthrough?.stopAndWait()
        psvr2_stop()
    }
}

// MARK: - Startup

setbuf(stdout, nil)
setbuf(stderr, nil)

// Launched from Finder/Dock: no terminal, so write the log to a file.
// Watch it: tail -f ~/Library/Logs/PSVR2Player.log or the Console app
if isatty(STDOUT_FILENO) == 0 {
    let logPath = ("~/Library/Logs/PSVR2Player.log" as NSString).expandingTildeInPath
    // One descriptor shared by both streams: two separate opens keep separate
    // offsets, and stdout would overwrite the C core's stderr lines
    let fd = open(logPath, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0o644)
    if fd >= 0 {
        dup2(fd, STDOUT_FILENO)
        dup2(fd, STDERR_FILENO)
        close(fd)
    }
    print("[player] Started \(Date()); log: \(logPath)")
}

let args = CommandLine.arguments.dropFirst()
var initialFileArg: String?
for arg in args {
    if arg == "--audio=mac" || arg == "--audio-mac" {
        AudioTargetStore.current = .mac
    } else if arg == "--audio=headset" || arg == "--audio-headset" {
        AudioTargetStore.current = .headset
    } else if !arg.hasPrefix("-"), initialFileArg == nil {
        initialFileArg = arg
    }
}
PlayerBridgeSync.syncState()
// With no argument, the file is chosen via the in-headset panel after launch
let url: URL? = initialFileArg.flatMap { arg in
    if arg.hasPrefix("http://") || arg.hasPrefix("https://") {
        return URL(string: arg)
    }
    return URL(fileURLWithPath: arg)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate(videoURL: url)
app.delegate = delegate
app.run()
