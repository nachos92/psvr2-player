// Video projection, stereo layout, and automatic filename/metadata detection.

import AVFoundation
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
    // OLED Mura Guard black point toe (0.0..0.06)
    var blackLevel: Float = 0.0 {
        didSet { blackLevel = Self.clampBlackLevel(blackLevel) }
    }
    // Midtone gamma adjustment (0.75..1.35, 1.0 = neutral)
    var gamma: Float = 1.0 {
        didSet { gamma = Self.clampGamma(gamma) }
    }
    // Color saturation (0.5..1.5, 1.0 = neutral)
    var saturation: Float = 1.0 {
        didSet { saturation = Self.clampSaturation(saturation) }
    }

    static func clampFov(_ v: Float) -> Float { v.isFinite ? max(60, min(240, v)) : 190 }
    static func clampDepth(_ v: Float) -> Float { v.isFinite ? max(-0.1, min(0.1, v)) : 0 }
    static func clampZoom(_ v: Float) -> Float { v.isFinite ? max(1.0, min(2.0, v)) : 1.0 }
    static func clampPitch(_ v: Float) -> Float { v.isFinite ? max(-60, min(60, v)) : 0 }
    static func clampBlackLevel(_ v: Float) -> Float { v.isFinite ? max(0.0, min(0.06, v)) : 0.0 }
    static func clampGamma(_ v: Float) -> Float { v.isFinite ? max(0.75, min(1.35, v)) : 1.0 }
    static func clampSaturation(_ v: Float) -> Float { v.isFinite ? max(0.5, min(1.5, v)) : 1.0 }

    init(projection: Projection = .equirect180,
         stereo: StereoLayout = .sbs,
         fisheyeFovDeg: Float = 190,
         flipV: Float = 1,
         depth: Float = 0,
         zoom: Float = 1.0,
         pitchDeg: Float = 0.0,
         spatialAudio: Bool = false,
         blackLevel: Float = 0.0,
         gamma: Float = 1.0,
         saturation: Float = 1.0) {
        self.projection = projection
        self.stereo = stereo
        self.fisheyeFovDeg = Self.clampFov(fisheyeFovDeg)
        self.flipV = flipV < 0 ? -1 : 1
        self.depth = Self.clampDepth(depth)
        self.zoom = Self.clampZoom(zoom)
        self.pitchDeg = Self.clampPitch(pitchDeg)
        self.spatialAudio = spatialAudio
        self.blackLevel = Self.clampBlackLevel(blackLevel)
        self.gamma = Self.clampGamma(gamma)
        self.saturation = Self.clampSaturation(saturation)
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

/// Losslessly converts HEVC MP4/MOV tracks tagged `hev1` to `hvc1` so macOS AVFoundation can decode them.
enum HevcTagFixer {
    enum Result: Equatable {
        case alreadySupported
        case patchedInPlace(URL, detail: String)
        case remuxed(URL)
        case failed(String)
    }

    private static let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl"]
    private static let maxSampleEntryBytes = 16 * 1024 * 1024

    private static func readU32BE(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readU16BE(_ data: Data, at offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    private static func readU64BE(_ data: Data, at offset: Int) -> UInt64 {
        (UInt64(readU32BE(data, at: offset)) << 32) | UInt64(readU32BE(data, at: offset + 4))
    }

    private static func fourCC(_ data: Data, at offset: Int) -> String {
        String(bytes: data[offset..<(offset + 4)], encoding: .ascii) ?? "????"
    }

    private static func findSampleEntries(fh: FileHandle, start: UInt64, end: UInt64) throws -> [(tagOffset: UInt64, tag: String, entryOffset: UInt64, size: UInt64)] {
        var entries: [(UInt64, String, UInt64, UInt64)] = []
        var pos = start
        while pos + 8 <= end {
            try fh.seek(toOffset: pos)
            guard let hdr = try fh.read(upToCount: 8), hdr.count == 8 else { break }
            var boxSize = UInt64(readU32BE(hdr, at: 0))
            let typ = fourCC(hdr, at: 4)
            var body = pos + 8
            if boxSize == 1 {
                guard let ext = try fh.read(upToCount: 8), ext.count == 8 else { break }
                boxSize = readU64BE(ext, at: 0)
                body = pos + 16
            } else if boxSize == 0 {
                boxSize = end - pos
            }
            guard boxSize >= (body - pos), pos + boxSize <= end else { break }
            let boxEnd = pos + boxSize

            if containers.contains(typ) {
                entries += try findSampleEntries(fh: fh, start: body, end: boxEnd)
            } else if typ == "stsd", body + 8 <= boxEnd {
                try fh.seek(toOffset: body + 4) // version + flags
                guard let cntData = try fh.read(upToCount: 4), cntData.count == 4 else { break }
                let count = readU32BE(cntData, at: 0)
                var epos = body + 8
                for _ in 0..<count {
                    guard epos + 8 <= boxEnd else { break }
                    try fh.seek(toOffset: epos)
                    guard let ehdr = try fh.read(upToCount: 8), ehdr.count == 8 else { break }
                    let esize = UInt64(readU32BE(ehdr, at: 0))
                    let etype = fourCC(ehdr, at: 4)
                    guard esize >= 8, epos + esize <= boxEnd else { break }
                    entries.append((epos + 4, etype, epos, esize))
                    epos += esize
                }
            }
            pos = boxEnd
        }
        return entries
    }

    private static func hvccParameterDetail(in entryData: Data) -> (ok: Bool, detail: String) {
        // SampleEntry (8 box hdr + 8) + VisualSampleEntry fixed fields (70) = 86 bytes
        var pos = 86
        var hvcc: Data?
        while pos + 8 <= entryData.count {
            var boxSize = Int(readU32BE(entryData, at: pos))
            let boxType = fourCC(entryData, at: pos + 4)
            var hdrSize = 8
            if boxSize == 1 {
                guard pos + 16 <= entryData.count else { break }
                let raw64 = readU64BE(entryData, at: pos + 8)
                guard raw64 <= UInt64(entryData.count - pos) else { break }
                boxSize = Int(raw64)
                hdrSize = 16
            } else if boxSize == 0 {
                boxSize = entryData.count - pos
            }
            guard boxSize >= hdrSize, pos + boxSize <= entryData.count else { break }
            if boxType == "hvcC" {
                hvcc = entryData[(pos + hdrSize)..<(pos + boxSize)]
                break
            }
            pos += boxSize
        }

        guard let box = hvcc else { return (false, "no hvcC box") }
        guard box.count >= 23 else { return (false, "hvcC truncated") }
        let base = box.startIndex
        let numArrays = Int(box[base + 22])
        var p = base + 23
        var kinds = Set<UInt8>()
        for _ in 0..<numArrays {
            guard p + 3 <= box.endIndex else { return (false, "hvcC corrupted") }
            let nalType = box[p] & 0x3F
            let count = Int(readU16BE(box, at: p + 1))
            p += 3
            for _ in 0..<count {
                guard p + 2 <= box.endIndex else { return (false, "hvcC corrupted") }
                let len = Int(readU16BE(box, at: p))
                p += 2 + len
                guard p <= box.endIndex else { return (false, "hvcC corrupted") }
            }
            if count > 0 { kinds.insert(nalType) }
        }
        if kinds.contains(33) && kinds.contains(34) {
            let names: [UInt8: String] = [32: "VPS", 33: "SPS", 34: "PPS"]
            let summary = kinds.sorted().map { names[$0] ?? "\($0)" }.joined(separator: ", ")
            return (true, summary)
        }
        return (false, "no SPS/PPS in hvcC")
    }

    static func fix(url: URL) -> Result {
        guard url.isFileURL else { return .failed("Not a local file") }
        let ext = url.pathExtension.lowercased()
        guard ["mp4", "mov", "m4v"].contains(ext) else {
            return .failed("Unsupported container .\(ext)")
        }

        do {
            let fh = try FileHandle(forReadingFrom: url)
            defer { try? fh.close() }
            let fileSize = try fh.seekToEnd()
            let entries = try findSampleEntries(fh: fh, start: 0, end: fileSize)
            let hev1Entries = entries.filter { $0.tag == "hev1" }
            if hev1Entries.isEmpty {
                return .alreadySupported
            }

            var patchTargets: [(offset: UInt64, detail: String)] = []
            var needsRemuxReason = "no SPS/PPS in hvcC"
            for e in hev1Entries {
                guard e.size <= UInt64(maxSampleEntryBytes) else {
                    needsRemuxReason = "sample entry too large"
                    continue
                }
                try fh.seek(toOffset: e.entryOffset)
                guard let data = try fh.read(upToCount: Int(e.size)), data.count == Int(e.size) else {
                    needsRemuxReason = "truncated sample entry"
                    continue
                }
                let check = hvccParameterDetail(in: data)
                if check.ok {
                    patchTargets.append((e.tagOffset, check.detail))
                } else {
                    needsRemuxReason = check.detail
                }
            }

            if patchTargets.count == hev1Entries.count, !patchTargets.isEmpty {
                try fh.close()
                let wf = try FileHandle(forUpdating: url)
                defer { try? wf.close() }
                let hvc1Bytes = Data("hvc1".utf8)
                for target in patchTargets {
                    try wf.seek(toOffset: target.offset)
                    try wf.write(contentsOf: hvc1Bytes)
                }
                try wf.synchronize()
                return .patchedInPlace(url, detail: patchTargets[0].detail)
            }

            // Fallback: lossless ffmpeg remux into <stem>_hvc1.<ext>
            let ffmpegCandidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
            guard let ffmpegPath = ffmpegCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                return .failed("Needs remux (\(needsRemuxReason)), install ffmpeg or run tools/fix-hev1")
            }

            let stem = url.deletingPathExtension().lastPathComponent
            let outURL = url.deletingLastPathComponent().appendingPathComponent("\(stem)_hvc1.\(url.pathExtension)")
            if FileManager.default.fileExists(atPath: outURL.path) {
                return .remuxed(outURL)
            }
            let tmpURL = url.deletingLastPathComponent().appendingPathComponent("\(stem)_hvc1.tmp.\(url.pathExtension)")
            try? FileManager.default.removeItem(at: tmpURL)

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ffmpegPath)
            proc.arguments = ["-v", "error", "-y", "-i", url.path, "-map", "0", "-c", "copy", "-tag:v:0", "hvc1", "-movflags", "+faststart", tmpURL.path]
            let errPipe = Pipe()
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0 {
                try FileManager.default.moveItem(at: tmpURL, to: outURL)
                return .remuxed(outURL)
            } else {
                try? FileManager.default.removeItem(at: tmpURL)
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "exit \(proc.terminationStatus)"
                return .failed("ffmpeg remux failed: \(errStr)")
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // Fast (< 2 ms) lossless 4-byte in-place retag when SPS & PPS are already present in hvcC.
    // Never invokes ffmpeg. Returns the parameter summary string on success, nil otherwise.
    static func tryPatchInPlace(url: URL) -> String? {
        guard url.isFileURL else { return nil }
        let ext = url.pathExtension.lowercased()
        guard ["mp4", "mov", "m4v"].contains(ext) else { return nil }
        do {
            let fh = try FileHandle(forReadingFrom: url)
            defer { try? fh.close() }
            let fileSize = try fh.seekToEnd()
            let entries = try findSampleEntries(fh: fh, start: 0, end: fileSize)
            let hev1Entries = entries.filter { $0.tag == "hev1" }
            guard !hev1Entries.isEmpty else { return nil }

            var patchTargets: [(offset: UInt64, detail: String)] = []
            for e in hev1Entries {
                guard e.size <= UInt64(maxSampleEntryBytes) else { return nil }
                try fh.seek(toOffset: e.entryOffset)
                guard let data = try fh.read(upToCount: Int(e.size)), data.count == Int(e.size) else {
                    return nil
                }
                let check = hvccParameterDetail(in: data)
                guard check.ok else { return nil }
                patchTargets.append((e.tagOffset, check.detail))
            }
            try fh.close()
            let wf = try FileHandle(forUpdating: url)
            defer { try? wf.close() }
            let hvc1Bytes = Data("hvc1".utf8)
            for target in patchTargets {
                try wf.seek(toOffset: target.offset)
                try wf.write(contentsOf: hvc1Bytes)
            }
            try wf.synchronize()
            return patchTargets.first?.detail
        } catch {
            return nil
        }
    }

    static func quickInspectUnplayable(url: URL) -> String? {
        guard url.isFileURL else { return nil }
        let ext = url.pathExtension.lowercased()
        guard ["mp4", "mov", "m4v"].contains(ext) else { return nil }
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let fileSize = try? fh.seekToEnd(),
              let entries = try? findSampleEntries(fh: fh, start: 0, end: fileSize) else {
            return nil
        }
        if entries.contains(where: { $0.tag == "hev1" }) {
            return "Codec hev1 non supportato su macOS"
        }
        return nil
    }
}

enum VideoPreflight {
    private static func decodeFourCC(_ code: OSType) -> String {
        String(bytes: [
            UInt8((code >> 24) & 0xff), UInt8((code >> 16) & 0xff),
            UInt8((code >> 8) & 0xff), UInt8(code & 0xff),
        ], encoding: .ascii) ?? "?"
    }

    // Inspects container & track headers before instantiating AVPlayer/VideoToolbox.
    // If the file is tagged hev1 but already has in-band hvcC SPS/PPS, transparently
    // patches the 4-byte tag to hvc1 in place (< 2 ms) so playback works out of the box.
    // Returns nil when playable, or a short reason string if unplayable.
    static func checkPlayability(url: URL, allowAutoPatchHev1: Bool = true) async -> String? {
        if url.isFileURL && !FileManager.default.fileExists(atPath: url.path) {
            return "File non trovato"
        }
        if let quickReason = HevcTagFixer.quickInspectUnplayable(url: url) {
            if allowAutoPatchHev1, let detail = HevcTagFixer.tryPatchInPlace(url: url) {
                print("[video] auto-patched hev1 → hvc1 in place (\(detail)): \(url.lastPathComponent)")
            } else {
                return quickReason
            }
        }
        let asset = AVURLAsset(url: url)
        do {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard let track = tracks.first else {
                return "Nessuna traccia video"
            }
            let decodable = (try? await track.load(.isDecodable)) ?? false
            let playable = (try? await track.load(.isPlayable)) ?? false
            let formats = (try? await track.load(.formatDescriptions)) ?? []
            let codec = formats.first.map { decodeFourCC(CMFormatDescriptionGetMediaSubType($0)) } ?? "?"
            if codec == "hev1" {
                return "Codec hev1 non supportato su macOS"
            }
            if !decodable {
                return "Codec \(codec) non decodificabile su macOS"
            }
            if !playable {
                return "Traccia video \(codec) non riproducibile"
            }
            return nil
        } catch {
            return "File video non leggibile"
        }
    }
}
