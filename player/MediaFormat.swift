// Video projection, stereo layout, and automatic filename/metadata detection.

import Foundation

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
        didSet { fisheyeFovDeg = Self.clampFov(fisheyeFovDeg) }
    }
    var flipV: Float = 1 {
        didSet { flipV = flipV < 0 ? -1 : 1 }
    }
    // Stereo depth: horizontal shift of the eye images (fraction of the
    // per-eye frame). Positive pushes the scene away.
    var depth: Float = 0 {
        didSet { depth = Self.clampDepth(depth) }
    }
    // Digital zoom (1.0x..2.0x)
    var zoom: Float = 1.0 {
        didSet { zoom = Self.clampZoom(zoom) }
    }
    // Bed Mode vertical pitch offset in degrees (-60..+60)
    var pitchDeg: Float = 0.0 {
        didSet { pitchDeg = Self.clampPitch(pitchDeg) }
    }
    // Head-tracked spatial audio panning
    var spatialAudio: Bool = false

    static func clampFov(_ v: Float) -> Float { v.isFinite ? max(60, min(240, v)) : 190 }
    static func clampDepth(_ v: Float) -> Float { v.isFinite ? max(-0.1, min(0.1, v)) : 0 }
    static func clampZoom(_ v: Float) -> Float { v.isFinite ? max(1.0, min(2.0, v)) : 1.0 }
    static func clampPitch(_ v: Float) -> Float { v.isFinite ? max(-60, min(60, v)) : 0 }

    init(projection: Projection = .equirect180,
         stereo: StereoLayout = .sbs,
         fisheyeFovDeg: Float = 190,
         flipV: Float = 1,
         depth: Float = 0,
         zoom: Float = 1.0,
         pitchDeg: Float = 0.0,
         spatialAudio: Bool = false) {
        self.projection = projection
        self.stereo = stereo
        self.fisheyeFovDeg = Self.clampFov(fisheyeFovDeg)
        self.flipV = flipV < 0 ? -1 : 1
        self.depth = Self.clampDepth(depth)
        self.zoom = Self.clampZoom(zoom)
        self.pitchDeg = Self.clampPitch(pitchDeg)
        self.spatialAudio = spatialAudio
    }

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
    // part of a longer number (3600x1800, 1360…) or framerate (180fps)
    static func detect(from name: String) -> Detection {
        var d = Detection()
        let n = (name as NSString).deletingPathExtension.uppercased()
        let tokens = Set(n.components(separatedBy: CharacterSet.alphanumerics.inverted))
        func standalone(_ number: String) -> Bool {
            n.range(of: "(?<![0-9])\(number)(?![0-9A-Z])", options: .regularExpression) != nil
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
        } else if tokens.contains("FLAT") || tokens.contains("2D") {
            d.config.projection = .cinema2d
            d.config.stereo = .mono
            d.projectionFromName = true
            d.stereoFromName = true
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
        } else if d.config.projection == .equirect360 && !d.stereoFromName {
            // An untagged full sphere is almost always mono; untagged 180 and
            // fisheye are almost always SBS (the default)
            d.config.stereo = .mono
        }
        return d
    }
}
