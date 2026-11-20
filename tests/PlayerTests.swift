import Foundation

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
        let clampedCfg = PlaybackConfig(fisheyeFovDeg: .nan, flipV: -5, depth: 99, zoom: 0.1, pitchDeg: -200)
        check(clampedCfg.fisheyeFovDeg == 190, "NaN FOV fallback")
        check(clampedCfg.flipV == -1, "negative flipV normalized")
        check(clampedCfg.depth == 0.1, "depth clamped upper")
        check(clampedCfg.zoom == 1.0, "zoom clamped lower")
        check(clampedCfg.pitchDeg == -60, "pitch clamped lower")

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

        print("Swift unit tests passed!")
    }
}
