import Foundation
import Metal

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct TestRunner {
    static func main() throws {
        // 1. Duration formatting & non-finite safety
        check(FormatHelpers.formatDuration(0) == "0:00", "0s formatting")
        check(FormatHelpers.formatDuration(65) == "1:05", "65s formatting")
        check(FormatHelpers.formatDuration(3661) == "1:01:01", "3661s formatting")
        check(FormatHelpers.formatDuration(.infinity) == "0:00", "infinity duration must not trap")
        check(FormatHelpers.formatDuration(.nan) == "0:00", "nan duration must not trap")
        check(FormatHelpers.formatDuration(-10) == "0:00", "negative duration")

        // 2. PlaybackConfig clamping & detection
        let clampedCfg = PlaybackConfig(
            fisheyeFovDeg: .nan, flipV: -5, depth: 99, zoom: 0.1, pitchDeg: -200,
            blackLevel: 0.5, gamma: 9.0, saturation: 0.05)
        check(clampedCfg.fisheyeFovDeg == 190, "NaN FOV fallback")
        check(clampedCfg.flipV == -1, "negative flipV normalized")
        check(clampedCfg.depth == 0.1, "depth clamped upper")
        check(clampedCfg.zoom == 1.0, "zoom clamped lower")
        check(clampedCfg.pitchDeg == -60, "pitch clamped lower")
        check(clampedCfg.blackLevel == 0.06, "blackLevel clamped upper")
        check(clampedCfg.gamma == 1.35, "gamma clamped upper")
        check(clampedCfg.saturation == 0.5, "saturation clamped lower")

        let d180 = PlaybackConfig.detect(from: "Clip_180_SBS.mp4")
        check(d180.config.projection == .equirect180 && d180.config.stereo == .sbs, "180 SBS detection")

        let d360 = PlaybackConfig.detect(from: "Panorama_360.mp4")
        check(d360.config.projection == .equirect360 && d360.config.stereo == .mono, "untagged 360 -> mono")

        let dFps = PlaybackConfig.detect(from: "Sample_180fps_3600x1800.mp4")
        check(!dFps.projectionFromName, "180fps and 3600x1800 must not falsely trigger 180/360 projection")

        let dFish = PlaybackConfig.detect(from: "Studio_MKX200_OU.mov")
        check(dFish.config.projection == .fisheye && dFish.config.fisheyeFovDeg == 200 && dFish.config.stereo == .tb, "MKX200 OU")

        let dFlat = PlaybackConfig.detect(from: "Cinema_2D_Movie.mp4")
        check(dFlat.config.projection == .cinema2d && dFlat.config.stereo == .mono, "2D tag -> cinema2d mono")

        var dMeta = PlaybackConfig.detect(from: "UntaggedVideo.mp4")
        let changed = dMeta.apply(projectionKind: "Equirectangular", viewPacking: nil, multiview: true)
        check(changed && dMeta.config.projection == .equirect360 && dMeta.config.stereo == .mono, "metadata detection apply")

        // 3. PeekOpacityStore clamping
        check(PeekOpacityStore.clamp(0.75) == 0.75, "normalized peek opacity")
        check(PeekOpacityStore.clamp(75) == 0.75, "percentage peek opacity")
        check(PeekOpacityStore.clamp(1.5) == 1.0, "1.5 clamps to 1.0 instead of dividing by 100")
        check(PeekOpacityStore.clamp(.infinity) == PeekOpacityStore.defaultValue, "infinity opacity fallback")

        // 4. PlayerBridgeSync JSON validation & atomic claim
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("psvr2-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        setenv("PSVR2_BRIDGE_DIR", tmpDir.path, 1)

        // 4a. Disallowed stream_url scheme must be rejected and file deleted (no infinite re-parse)
        let badLaunch = tmpDir.appendingPathComponent("vm_launch.json")
        try Data(#"{"stream_url": "file:///etc/passwd", "resume_seconds": 1e30}"#.utf8).write(to: badLaunch)
        check(PlayerBridgeSync.pollPendingLaunch() == nil, "file:// stream_url rejected")
        check(!FileManager.default.fileExists(atPath: badLaunch.path), "invalid vm_launch.json must be removed")

        // 4b. Valid https stream + huge resume + invalid chapter time filtered cleanly
        let goodLaunch = tmpDir.appendingPathComponent("vm_launch.json")
        let payload = """
        {
          "launch_id": "id-1",
          "stream_url": "https://example.com/video.mp4",
          "resume_seconds": 120.5,
          "chapters": [
            {"time": -5, "label": "bad"},
            {"time": 1e30, "label": "huge"},
            {"time": 42.0, "label": "Intro"}
          ]
        }
        """
        try Data(payload.utf8).write(to: goodLaunch)
        let parsed = PlayerBridgeSync.pollPendingLaunch()
        check(parsed?.streamURL?.absoluteString == "https://example.com/video.mp4", "https stream_url accepted")
        check(parsed?.resumeSeconds == 120.5, "valid resumeSeconds parsed")
        check(parsed?.chapters.count == 1 && parsed?.chapters.first?.label == "Intro", "invalid chapters filtered")
        check(!FileManager.default.fileExists(atPath: goodLaunch.path), "consumed vm_launch.json removed")

        // 4c. Live command claim
        let cmdURL = tmpDir.appendingPathComponent("vm_command.json")
        try Data(#"{"cmd_id": "c1", "action": "seek_rel", "value": 30}"#.utf8).write(to: cmdURL)
        let cmd = PlayerBridgeSync.pollPendingCommand()
        check(cmd?.action == "seek_rel" && (cmd?.value as? Int) == 30, "command parsed")
        check(!FileManager.default.fileExists(atPath: cmdURL.path), "consumed vm_command.json removed")

        // 4d. consumeLaunchOverride matches raw_file/target_file across symlinks and preserves candidateKeys
        let realTarget = tmpDir.appendingPathComponent("real_target.mp4")
        let rawFile = tmpDir.appendingPathComponent("raw_video.mp4")
        let linkToRaw = tmpDir.appendingPathComponent("link_raw.mp4")
        try Data().write(to: realTarget)
        try Data().write(to: rawFile)
        try FileManager.default.createSymbolicLink(at: linkToRaw, withDestinationURL: rawFile)
        let launchFilePayload = """
        {
          "launch_id": "id-2",
          "target_file": "\(realTarget.path)",
          "raw_file": "\(rawFile.path)",
          "title": "Test Title"
        }
        """
        try Data(launchFilePayload.utf8).write(to: goodLaunch)
        let matched = PlayerBridgeSync.consumeLaunchOverride(for: linkToRaw)
        check(matched?.launchID == "id-2", "symlinked raw_file matched vm_launch.json")
        check(matched?.targetURL?.standardizedFileURL.path == realTarget.standardizedFileURL.path,
              "target_file preferred over raw_file")
        check(matched?.candidateKeys.contains(PlayerBridgeSync.canonicalKey(for: linkToRaw)) == true,
              "candidateKeys includes canonical raw_file")
        check(matched?.candidateKeys.contains(PlayerBridgeSync.canonicalKey(for: realTarget)) == true,
              "candidateKeys includes canonical target_file")

        // 5. HevcTagFixer: synthetic MP4 stsd/hev1/hvcC with SPS+PPS -> patched to hvc1
        func makeBox(_ type: String, payload: Data) -> Data {
            var d = Data()
            var len = UInt32(8 + payload.count).bigEndian
            d.append(Data(bytes: &len, count: 4))
            d.append(Data(type.utf8))
            d.append(payload)
            return d
        }
        var hvccWithParams = Data(repeating: 0, count: 23)
        hvccWithParams[22] = 2 // numOfArrays = 2 (SPS=33, PPS=34)
        hvccWithParams.append(contentsOf: [33, 0, 1, 0, 2, 0xAA, 0xBB])
        hvccWithParams.append(contentsOf: [34, 0, 1, 0, 2, 0xCC, 0xDD])
        var visualEntry = Data(repeating: 0, count: 78) // 8 header-less entry body + 70 VisualSampleEntry fields
        visualEntry.append(makeBox("hvcC", payload: hvccWithParams))
        let hev1Box = makeBox("hev1", payload: visualEntry)
        var stsdPayload = Data([0, 0, 0, 0, 0, 0, 0, 1]) // version/flags + count=1
        stsdPayload.append(hev1Box)
        let moov = makeBox("moov", payload: makeBox("trak", payload: makeBox("mdia", payload: makeBox("minf", payload: makeBox("stbl", payload: makeBox("stsd", payload: stsdPayload))))))
        let mp4URL = tmpDir.appendingPathComponent("test_hev1.mp4")
        try moov.write(to: mp4URL)
        check(HevcTagFixer.quickInspectUnplayable(url: mp4URL) != nil, "quickInspectUnplayable detects hev1 before playback")
        let fixRes = HevcTagFixer.fix(url: mp4URL)
        if case .patchedInPlace(let u, _) = fixRes {
            check(u == mp4URL, "HevcTagFixer patched in place")
        } else {
            check(false, "Expected patchedInPlace, got \(fixRes)")
        }
        let patchedData = try Data(contentsOf: mp4URL)
        check(String(data: patchedData, encoding: .isoLatin1)?.contains("hvc1") == true, "hev1 replaced with hvc1")
        check(HevcTagFixer.quickInspectUnplayable(url: mp4URL) == nil, "quickInspectUnplayable passes after hvc1 fix")
        check(HevcTagFixer.fix(url: mp4URL) == .alreadySupported, "re-running HevcTagFixer reports alreadySupported")

        // 6. UnplayableStore marks, detects file changes, and clears cleanly
        let badClip = tmpDir.appendingPathComponent("bad_codec.mp4")
        try Data("bad".utf8).write(to: badClip)
        defer { UnplayableStore.clear(for: badClip) }
        check(UnplayableStore.reasonIfMarkedUnplayable(for: badClip) == nil, "unmarked clip returns nil")
        UnplayableStore.markUnplayable(badClip, reason: "Codec hev1 non supportato")
        check(UnplayableStore.reasonIfMarkedUnplayable(for: badClip) == "Codec hev1 non supportato", "marked clip persists reason")
        try Data("fixed longer file".utf8).write(to: badClip)
        check(UnplayableStore.reasonIfMarkedUnplayable(for: badClip) == nil, "modified file size auto-invalidates unplayable mark")

        // 7. LibraryFeedbackStore: in-headset rating must not be overwritten by stale playlist/launch seed (0)
        let ratedClip = tmpDir.appendingPathComponent("rated_vr.mp4")
        try Data("video".utf8).write(to: ratedClip)
        LibraryFeedbackStore.setRating(4, for: ratedClip, fromHeadset: true)
        check(LibraryFeedbackStore.rating(for: ratedClip) == 4, "headset rating saved as 4")
        LibraryFeedbackStore.seedFromLaunch(
            url: ratedClip, favorite: false, rating: 0, bookmarks: [], isExternalLaunch: false)
        check(LibraryFeedbackStore.rating(for: ratedClip) == 4, "internal playlist navigation must not reset headset rating to 0")
        LibraryFeedbackStore.seedFromLaunch(
            url: ratedClip, favorite: false, rating: 0, bookmarks: [], isExternalLaunch: true)
        check(LibraryFeedbackStore.rating(for: ratedClip) == 4, "external launch with stale 0 rating must not clobber session headset rating")

        // 8. Catalog tags & multi-tag selection per video + bridge sync
        let taggedClip = tmpDir.appendingPathComponent("tagged_vr.mp4")
        try Data("video-tags".utf8).write(to: taggedClip)
        LibraryFeedbackStore.setCatalogTags(["POV", "180", "Outdoor", "pov", "  Studio  ", ""])
        check(LibraryFeedbackStore.catalogTags == ["POV", "180", "Outdoor", "Studio"],
              "catalogTags normalized, trimmed, and case-insensitively deduplicated")

        LibraryFeedbackStore.seedFromLaunch(
            url: taggedClip, favorite: nil, rating: nil, bookmarks: [], tags: ["Outdoor", "RareTag"], isExternalLaunch: true)
        check(LibraryFeedbackStore.tags(for: taggedClip) == ["Outdoor", "RareTag"], "initial tags seeded from launch")
        let avail = LibraryFeedbackStore.availableCatalogTags(for: taggedClip)
        check(avail == ["POV", "180", "Outdoor", "Studio", "RareTag"],
              "availableCatalogTags keeps catalog order and appends active video-only tags")

        let t1 = LibraryFeedbackStore.toggleTag("POV", for: taggedClip)
        check(t1.selected && t1.tags == ["Outdoor", "RareTag", "POV"], "multi-select adds second tag")
        let t2 = LibraryFeedbackStore.toggleTag("outdoor", for: taggedClip)
        check(!t2.selected && t2.tags == ["RareTag", "POV"], "case-insensitive toggle removes existing tag")

        // Stale internal/external empty seed in same session must not clobber headset edits
        LibraryFeedbackStore.seedFromLaunch(
            url: taggedClip, favorite: nil, rating: nil, bookmarks: [], tags: [], isExternalLaunch: true)
        check(LibraryFeedbackStore.tags(for: taggedClip) == ["RareTag", "POV"],
              "session headset tag edits protected from stale launch seed")

        // Clearing all tags retains explicit empty array [] under canonical key for state.json sync
        _ = LibraryFeedbackStore.toggleTag("RareTag", for: taggedClip)
        _ = LibraryFeedbackStore.toggleTag("POV", for: taggedClip)
        let canonTaggedKey = PlayerBridgeSync.canonicalKey(for: taggedClip)
        check(LibraryFeedbackStore.allTags[canonTaggedKey] == [],
              "clearing all tags retains explicit empty array in allTags for DB sync")

        // Bridge launch parsing of catalog_tags & per-video tags
        let tagLaunchPayload = """
        {
          "launch_id": "id-tags",
          "stream_url": "https://example.com/tagged.mp4",
          "tags": ["VR180", "Cinema"],
          "catalog_tags": ["VR180", "SciFi", "Nature"],
          "start_paused": true,
          "playlist": [
            {"stream_url": "https://example.com/tagged.mp4", "title": "Tagged", "tags": ["VR180", "Cinema"]},
            {"stream_url": "https://example.com/img.mp4", "title": "Img", "tags": ["img"], "start_paused": true}
          ]
        }
        """
        try Data(tagLaunchPayload.utf8).write(to: goodLaunch)
        let parsedTagsLaunch = PlayerBridgeSync.pollPendingLaunch()
        check(parsedTagsLaunch?.tags == ["VR180", "Cinema"], "vm_launch.json top-level tags parsed")
        check(parsedTagsLaunch?.catalogTags == ["VR180", "SciFi", "Nature"], "vm_launch.json catalog_tags parsed")
        check(parsedTagsLaunch?.startPaused == true, "vm_launch.json start_paused parsed")
        check(parsedTagsLaunch?.playlist.first?.tags == ["VR180", "Cinema"], "playlist entry tags parsed")
        check(parsedTagsLaunch?.playlist.first?.startPaused == nil, "playlist entry start_paused defaults to nil")
        check(parsedTagsLaunch?.playlist.last?.startPaused == true, "playlist entry start_paused parsed")

        let imgClip = tmpDir.appendingPathComponent("img_clip.mp4")
        try Data("video-img".utf8).write(to: imgClip)
        LibraryFeedbackStore.seedFromLaunch(
            url: imgClip, favorite: nil, rating: nil, bookmarks: [], tags: ["IMG"], isExternalLaunch: false)
        check(LibraryFeedbackStore.hasTag("img", for: imgClip), "hasTag matches img tag case-insensitively")

        // 9. FormatStore per-file OLED Mura Guard / Gamma / Saturation persistence & AmbilightStore toggle
        let colorClip = tmpDir.appendingPathComponent("oled_color_vr.mp4")
        try Data("video-color".utf8).write(to: colorClip)
        var customColorCfg = PlaybackConfig(projection: .cinema2d, stereo: .sbs)
        customColorCfg.blackLevel = 0.024
        customColorCfg.gamma = 1.10
        customColorCfg.saturation = 1.25
        FormatStore.set(customColorCfg, for: colorClip)
        let loadedColorCfg = FormatStore.config(for: colorClip)
        check(loadedColorCfg?.projection == .cinema2d && loadedColorCfg?.stereo == .sbs, "FormatStore projection & stereo roundtrip")
        check(abs((loadedColorCfg?.blackLevel ?? 0) - 0.024) < 1e-4, "FormatStore blackLevel roundtrip")
        check(abs((loadedColorCfg?.gamma ?? 1) - 1.10) < 1e-4, "FormatStore gamma roundtrip")
        check(abs((loadedColorCfg?.saturation ?? 1) - 1.25) < 1e-4, "FormatStore saturation roundtrip")
        FormatStore.set(nil, for: colorClip)

        let initialAmb = AmbilightStore.enabled
        let toggledAmb = AmbilightStore.toggle()
        check(toggledAmb == !initialAmb && AmbilightStore.enabled == toggledAmb, "AmbilightStore toggle")
        AmbilightStore.enabled = initialAmb

        // 10. HevcTagFixer.tryPatchInPlace fast path
        let autoMp4URL = tmpDir.appendingPathComponent("auto_hev1.mp4")
        try moov.write(to: autoMp4URL)
        check(HevcTagFixer.quickInspectUnplayable(url: autoMp4URL) != nil, "auto_hev1 initially flagged as hev1")
        let patchDetail = HevcTagFixer.tryPatchInPlace(url: autoMp4URL)
        check(patchDetail != nil, "tryPatchInPlace succeeds when SPS+PPS exist in hvcC")
        check(HevcTagFixer.quickInspectUnplayable(url: autoMp4URL) == nil, "auto_hev1 passes quickInspect after tryPatchInPlace")

        // 11. Runtime Metal Shader compilation check (ShaderTypes.h + Shader.metal)
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let typesURL = repoRoot.appendingPathComponent("player/ShaderTypes.h")
        let metalURL = repoRoot.appendingPathComponent("player/Shader.metal")
        let typesSrc = try String(contentsOf: typesURL, encoding: .utf8)
        let metalSrc = try String(contentsOf: metalURL, encoding: .utf8)
        let combinedSrc = metalSrc.replacingOccurrences(of: "#include \"ShaderTypes.h\"", with: typesSrc)
        if let device = MTLCreateSystemDefaultDevice() {
            let lib = try device.makeLibrary(source: combinedSrc, options: nil)
            check(lib.makeFunction(name: "vs_main") != nil, "vs_main compiled in Metal library")
            check(lib.makeFunction(name: "fs_main") != nil, "fs_main compiled in Metal library")
        }

        // 12. Sidecar Subtitles (.srt / .vtt) & removeBookmark
        let srtSample = """
        1
        00:00:01,500 --> 00:00:04,000
        <i>Hello</i> VR World

        2
        00:00:05.000 --> 00:00:07.500
        Second line
        """
        let cues = SubtitleTrack.parse(srtSample)
        check(cues.count == 2, "SubtitleTrack parses 2 cues")
        check(SubtitleTrack.activeCue(in: cues, at: 2.0) == "Hello VR World", "activeCue strips HTML tags and matches time")
        check(SubtitleTrack.activeCue(in: cues, at: 4.5) == nil, "activeCue returns nil in gap")

        let bmClip = tmpDir.appendingPathComponent("bm_clip.mp4")
        try Data("bm".utf8).write(to: bmClip)
        _ = LibraryFeedbackStore.addBookmark(at: 12.0, label: "Mark A", for: bmClip)
        _ = LibraryFeedbackStore.addBookmark(at: 45.0, label: "Mark B", for: bmClip)
        check(LibraryFeedbackStore.bookmarks(for: bmClip).count == 2, "2 bookmarks added")
        let remaining = LibraryFeedbackStore.removeBookmark(at: 12.0, label: "Mark A", for: bmClip)
        check(remaining.count == 1 && remaining.first?.label == "Mark B", "removeBookmark deletes matching bookmark")

        print("Swift unit tests passed!")
    }
}
