// PSVR2 Player — 180°/360° video playback on PlayStation VR2 under macOS.
//
// Video is output to the headset display (4000x2040, side-by-side), head
// orientation is read from the headset's SLAM stream over USB (see cpsvr2.c),
// lens distortion is corrected using the calibration of the specific headset unit.

import AppKit

setbuf(stdout, nil)
setbuf(stderr, nil)

// Launched from Finder/Dock: no terminal, so write the log to a file.
// One descriptor shared by both streams so Swift and C log lines stay ordered,
// mirrored into LogStream for the live log view in RemoteControlWindow.
if isatty(STDOUT_FILENO) == 0 {
    let logPath = ("~/Library/Logs/PSVR2Player.log" as NSString).expandingTildeInPath
    let fd = open(logPath, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    LogStream.install(mirrorTo: fd)
    print("[player] Started \(Date()); log: \(logPath)")
} else {
    LogStream.install(mirrorTo: dup(STDOUT_FILENO))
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

let url: URL? = initialFileArg.flatMap { arg in
    if arg.hasPrefix("http://") || arg.hasPrefix("https://") {
        guard let parsed = URL(string: arg) else {
            print("[player] Warning: invalid URL argument '\(arg)'")
            return nil
        }
        return parsed
    }
    return URL(fileURLWithPath: arg)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate(videoURL: url)
app.delegate = delegate
app.run()
