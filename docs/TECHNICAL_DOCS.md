# 🥽 PSVR2Player — Functional & Technical Documentation

> Complete documentation for **PSVR2Player**, a native VR video player for macOS (**Swift + Metal + AVFoundation + libusb**) designed for **PlayStation VR2 (PSVR2)**, usable either as a standalone application or controlled by an external media manager via a JSON bridge.

---

## 1. Overview & Purpose

**PSVR2Player** plays stereoscopic and panoramic videos (`180°`, `360°`, `Fisheye`, `Cinema 2D`, `Wall`) on the PlayStation VR2 headset at its native **120 Hz** refresh rate (4000×2040 side-by-side panel) with 6DoF head tracking, per-unit calibrated optical distortion correction, front-camera passthrough, and a floating in-headset control panel.

When the headset is not connected at launch, the player automatically opens a **120 Hz preview window** on the Mac display, preserving full support for controls, the file picker, and the external JSON bridge.

### Codebase Decoupling
The project lives in an independent codebase (e.g., `~/Projects/psvr2-player`) and has no runtime dependencies on external Python or web tools. External integration works exclusively through:
- resolving the `PSVR2Player.app` bundle (`PSVR2_PLAYER_APP`, `~/Applications/PSVR2Player.app`, `/Applications/PSVR2Player.app`, or a sibling checkout `../psvr2-player/player/PSVR2Player.app`);
- atomic JSON files exchanged in the bridge directory `~/Library/Application Support/PSVR2Player/` (overridable via `PSVR2_BRIDGE_DIR`).

---

## 2. Functional Documentation

### 2.1 Hardware Requirements & Connection
- **Headset**: Sony PlayStation VR2 (`054c:0cde` USB HID/bulk).
- **Mandatory Adapter**: **Sony PlayStation VR2 PC Adapter (CFI-ZAA1)** with its external **12V** power brick. The headset requires 12V VirtualLink power delivery, which Mac Thunderbolt/USB-C ports do not provide.
- **Video Connection**: DisplayPort 1.4 → USB-C (macOS extended display at `4000×2040 @ 120Hz`).
- **Data Connection**: USB-A → USB-C (2000 Hz SLAM/IMU telemetry, 60 Hz front cameras, proximity/IPD sensor state, and `Fn` button).
- **Supported Systems**: macOS (Apple Silicon recommended) with Xcode Command Line Tools (`clang`, `swiftc`) and `libusb` (`brew install libusb`).

### 2.2 Usage Modes

#### A) Standalone Usage (Finder / Local CLI)
1. **Direct Launch**: Launching `PSVR2Player.app` (or `./player/play`) with no arguments opens the in-headset **File Picker**, navigable via mouse/trackpad, complete with background-generated thumbnails, duration, resolution, `SBS` badge, and system/external-volume bookmarks.
2. **Launch with File**: `./player/play "/path/to/video.mp4"` (or drag & drop onto `PSVR2Player.app`) starts playback immediately.
3. **macOS Permissions**:
   - **External drives / protected folders**: The `PSVR2Player.app` bundle (with `Info.plist`) and launching via `open -a` allow macOS to present volume-access prompts properly rather than attributing permissions to the calling terminal.
   - **Accessibility (optional)**: Allows `WindowSweeper` to automatically move stray windows or dialogs from other apps off the headset display back to the main monitor.

#### B) External JSON Bridge Integration
External apps or scripts can drive `PSVR2Player.app` without any compile-time or import coupling:
- Write a launch payload to `vm_launch.json` (detected format, resume position, playlist, audio target, favorites/rating/bookmarks/chapters/tags) and invoke `open -a <PSVR2Player.app> <file_path>` (or update `vm_launch.json` while the player is running).
- Monitor `now_playing` and per-file state from `state.json`, and send live remote commands via `vm_command.json` without removing the headset.

### 2.3 User Controls & Player Features

#### In-Headset Controls (Physical `Fn` Button)
The default behavior is **PS5 mode** (switchable to **Classic** from the Remote window or via bridge `toggle_fn_mode`):
- **Single Press**: Toggles **Passthrough** using the two front cameras (60 Hz) to see your surroundings without removing the headset (in `classic` mode, performs horizontal recenter).
- **Double Press**: Instant horizontal recenter (*yaw*) keeping the horizon level (in `classic` mode, toggles Passthrough).
- **Long Press**: Full recenter including horizon and vertical tilt (*pitch*), ideal when lying down or reclining.
- **Proximity Sensor**: Auto-recenters on wear and auto-pauses/resumes playback when taking the headset off/on.

#### Floating In-Headset Panel (`UIOverlay`)
Moving the mouse/trackpad while the app is active brings up the floating panel anchored to your gaze at the moment of opening (the system cursor is captured and projected into panel space; after 3 seconds of inactivity the panel closes automatically and releases the cursor):
- **Main Controls**: Play/Pause, relative seek, interactive timeline with hover time preview, volume, audio target toggle (`headset` ↔ `mac`), recenter, passthrough, 1–5 star rating, favorite toggle, and stop (returns to file picker).
- **Catalog Tag Side Columns**: Flanking the central panel (without shrinking its `1024 pt` / `±0.50` tan-space width, thanks to the extended `1536×512` canvas with `panelHalf = (0.75, 0.25)`), two side columns display the most frequent catalog tags (`catalog_tags`) with immediate multi-select toggling (plus pagination/scrolling when >14 tags), persisted for the currently playing video.
- **Format Submenu (`Format`)**: Explicit selection of Projection (`360`, `180`, `Fisheye`, `Cinema 2D`, `Wall`), Stereo Layout (`Mono`, `SBS`, `TB`), Vertical Flip, Fisheye FOV, playback speed, stereo depth (`stereo_depth`), digital zoom, bed pitch (`pitch_deg`), and spatial audio.
- **Queue & Library Submenu (`Queue`)**: Playlist navigation, next/random, auto-next, chapters/bookmarks, favorites (`favorite`), rating (`rating` 0–5 stars), and tag side columns.

#### Keyboard Shortcuts (macOS) & Debug
- `Space`: Play / Pause
- `R`: Manual view recenter
- `F`: Cycle projection (`180°` / `360°` / `Fisheye` / `Cinema 2D` / `Wall`)
- `G`: Cycle stereo layout (`Mono` / `SBS` / `TB`)
- `V`: Vertical flip (Flip-V)
- `← / →` and `↑ / ↓`: Seek and Volume (`Shift+←/→` previous/next in queue)
- `9 / 0`: Headset display brightness (`psvr2_set_brightness`)
- `+ / -`: Fisheye FOV (or lens angle in Passthrough mode)
- `M` / `,` / `.` (in Passthrough): Camera mode (`stereo`, `mono0`, `mono1`) and convergence (`-0.15 .. +0.15`)
- `P`, `[`/`]`, `T`, `S`, `C`, `D`: Diagnostic toggles/tuning for pose prediction, look-ahead bias, scanline correction, chromatic aberration, and vsync
- `Q`: Quit

### 2.4 Local Persistence in the Player
All player-side parameters are stored in `UserDefaults` (`meta.swift`) and synced periodically or on change to `state.json`:
- **`ResumeStore`**: Per-file resume positions and `watched`/duration state (`WatchedStore`).
- **`FormatStore`**: Per-file manually selected video format (`projection`, `stereo`, `fov`, `flip`, `depth`, `zoom`, `pitch_deg`, `spatial_audio`).
- **`LibraryFeedbackStore`**: Favorites, ratings, and bookmarks with `feedback_updated_at` timestamps for deterministic conflict resolution with external databases/UIs.
- **`AudioTargetStore` / `FnButtonModeStore` / `PeekOpacityStore`**: Global preferences (`headset`/`mac`, `Fn` mode, Ctrl-Peek opacity `0.20..1.0`).

---

## 3. Technical Documentation

### 3.1 Codebase Structure
```text
psvr2-player/
├── README.md                                  # Project overview and protocol notes
├── CLAUDE.md                                  # Quick architectural notes for development
├── LICENSE                                    # MIT License
├── THIRD-PARTY.md                             # Monado (BSL-1.0) and PSVR2Toolkit (MIT) notices
├── docs/
│   ├── TECHNICAL_DOCS.md                      # This document
│   ├── headset-panel.jpg
│   ├── headset-picker.jpg
│   └── remote.png
├── player/
│   ├── Makefile                               # Build clang + swiftc + PSVR2Player.app bundle + codesign
│   ├── Info.plist                             # Bundle metadata and macOS permissions
│   ├── play                                   # Launcher script with live log streaming (~/Library/Logs/PSVR2Player.log)
│   ├── environment.jpg                        # Idle space panorama
│   ├── cpsvr2.h                               # Public C header imported by Swift
│   ├── cpsvr2.c                               # libusb USB core: SLAM, IMU, calibration, brightness, BC4 cameras
│   ├── lut.c                                  # PSVR2 optical distortion LUT (1024x3 float, from Monado)
│   ├── ShaderTypes.h                          # Shared Swift/Metal ShaderUniforms struct and constants
│   ├── Shader.metal                           # Metal vertex/fragment shader (undistortion, YUV->RGB, UI, passthrough)
│   ├── main.swift                             # CLI bootstrap and NSApplication entry point
│   ├── AppDelegate.swift                      # App lifecycle, display, USB watchdog, bridge polling
│   ├── Renderer.swift                         # Metal pipeline, FramePacer, Fn/proximity state machines
│   ├── VideoSource.swift                      # AVFoundation decoding, CVMetalTextureCache, SpatialAudioContext
│   ├── HeadTracker.swift                      # SLAM/IMU pose integration and display brightness
│   ├── MediaFormat.swift                      # Projection/StereoLayout enums, PlaybackConfig, auto-detection
│   ├── InputController.swift                  # PlayerView, keyboard shortcuts, mouse, and UIAction dispatch
│   ├── RemoteWindow.swift                     # RemoteControlWindow on the desktop display
│   ├── overlay.swift                          # CoreGraphics UIOverlay -> Metal texture + picker + format + queue
│   ├── meta.swift                             # VideoMetaCache, local stores, PlayerBridgeSync JSON
│   ├── passthrough.swift                      # Direct BC4 camera frame upload to Metal GPU textures (.bc4_rUnorm)
│   └── sweeper.swift                          # WindowSweeper (CGWindowList + Accessibility API in background)
├── tests/
│   ├── run_tests.sh                           # C and Swift unit test runner (make -C player test)
│   ├── c_core_tests.c                         # Unit tests for C core and LUT
│   └── PlayerTests.swift                      # Unit tests for MediaFormat and PlayerBridgeSync
└── tools/
    ├── psvr2_usb_common.h                     # Shared USB constants and helpers for C tools
    ├── nebula.swift                           # Generator for environment.jpg space panorama
    ├── fix-hev1                               # ffmpeg remux for HEVC files tagged hev1
    ├── tag-hvc1                               # In-place 4-byte hev1 -> hvc1 retag when track params are present
    ├── psvr2_probe.c                          # USB protocol diagnostics
    ├── psvr2_scan.c                           # USB interface and endpoint mapper
    ├── psvr2_gaze.c                           # Eye-tracking GS stream exploration
    ├── psvr2_camera.c                         # VI/BC4 passthrough camera capture test
    └── psvr2_dump.c                           # Raw USB packet dumper
```

### 3.2 C USB & Tracking Core (`cpsvr2.c` / `cpsvr2.h` / `lut.c`)
- **USB Communication**: Managed via `libusb-1.0` on device `054c:0cde`. All lifecycle and control-transfer operations (`psvr2_start`, `psvr2_stop`, `psvr2_restart`, `psvr2_set_brightness`, `psvr2_get_distortion_calibration`, `psvr2_camera_start`, `psvr2_camera_stop`) are serialized internally via `g_lifecycle_lock` in `cpsvr2.c` (and dispatched on `psvr2ControlQueue` in Swift to avoid blocking the render thread). Status and pose getters (`psvr2_get_pose`, `psvr2_get_status`, `psvr2_get_motion`, `psvr2_get_predicted_quat`, `psvr2_get_button`, `psvr2_connected`, `psvr2_link_lost`) are thread-safe for high-frequency lock-free/atomic reads from the render thread.
- **SLAM & Pose Prediction (`psvr2_get_predicted_quat`)**: Integrates the latest valid SLAM pose with subsequent IMU gyro samples (aligned via shared VTS timestamps) plus `lookahead_s` extrapolation (already remapped to Monado axes: `x-right, y-up, -z-forward`). Poses older than `0.5 s` are treated as invalid (`psvr2_connected() == 0`).
- **Passthrough Cameras (`psvr2_camera_*`)**: Enabled via vendor command `0x0B` *after* claiming interface 6; frames arrive on endpoint `0x87` (`'V','I'` signature) as two **BC4**-compressed `1024×1016` planes (`PSVR2_CAM_PLANE_BYTES = 1024 * 1016 / 2` bytes each, 4 bits/pixel) at 60 Hz.
- **Optics & Distortion (`lut.c` + `psvr2_get_distortion_calibration`)**: Provides the 8 unit-specific calibration parameters and a `1024×3` float `(r, g, b)` LUT used by the Metal shader to correct barrel/pincushion distortion and chromatic aberration.

### 3.3 Graphics & Audio Pipeline (`Renderer.swift`, `Shader.metal`, `passthrough.swift`, `overlay.swift`, `sweeper.swift`)
- **Video Decoding (`AVFoundation` / `VideoToolbox` / `MediaToolbox`)**: Extracts video frames preferably in native planar YUV format (avoiding CPU conversion) or BGRA, signaled to the shader via uniform `p4` (`has video`, `full-range YUV`, `BT.2020`, `BGRA frame`). Note: HEVC videos tagged `hev1` are not natively decoded by AVFoundation and can be converted with `tools/tag-hvc1` or `tools/fix-hev1`.
- **Metal Rendering & Frame Pacing**:
  - The shader (`vs_main` + fragment shader in `Shader.metal`) renders the entire headset frame in a single fullscreen triangle pass, applying the rotation matrix `rot` + gyro scanout compensation (`p1`), video projection (`mode 0..4`), stereo packing (`mono`/`sbs`/`tb`), calibrated optical distortion (`calibL`, `calibR`), world-anchored UI overlay (`panelInv`, `p2`, `p3`), and passthrough (`p5`, `p6.x`, `p8`).
  - `PassthroughSource` (`passthrough.swift`) uploads BC4 payloads directly to GPU `.bc4_rUnorm` textures with zero CPU decompression.
- **Stray Window Watchdog (`WindowSweeper` in `sweeper.swift`)**: Polls `CGWindowListCopyWindowInfo` every `2 s` for windows belonging to other PIDs (layers `0..8`, size > `60×40`) centered on `vrFrame`. When `AXIsProcessTrusted()` is granted, it safely checks the `CFGetTypeID` of `AXValue` before moving them onto `targetFrame` (the Mac monitor).

### 3.4 External JSON Bridge Protocol (`PlayerBridgeSync`)
Exchange directory: `$PSVR2_BRIDGE_DIR` or `~/Library/Application Support/PSVR2Player/`. All writes are atomic (temporary file + rename/replace).

1. **`vm_launch.json` (External Controller → `PSVR2Player`)**
   Read both on file open (`consumeLaunchOverride`) and during live periodic polling (`pollPendingLaunch`) to switch video/stream while the player is already running:
   - Identifiers/source: `launch_id`, `target_file`, `raw_file`, `stream_url`, `title`.
   - Playback/Audio: `audio_target` (`"headset"` | `"mac"`), `peek_opacity` (`0.20..1.0`), `resume_seconds`, `reset_resume`.
   - Format (`vr_format`): `projection` (`0=360, 1=180, 2=fisheye, 3=cinema2d, 4=wall`), `stereo` (`0=mono, 1=sbs, 2=tb`), `fov`, `flip` (`-1`/`1`), `depth`, `zoom`, `pitch_deg`, `spatial_audio`.
   - Metadata & Playlist: `chapters` / `bookmarks` (`[{time, label}]`), `favorite`, `rating` (`0..5`), `tags` (`[String]`), `catalog_tags` (`[String]`, most frequent tags sorted by descending frequency), `auto_next`, `playlist` (`[{path|stream_url, title, vr_format, chapters, bookmarks, favorite, rating, tags}]`).
   - Stale handling: If `vm_launch.json` does not match a file opened manually via CLI/Finder, it is removed while preserving at most `audio_target`.

2. **`vm_command.json` (External Controller → `PSVR2Player`)**
   Live remote commands:
   - Payload: `{"cmd_id": "<uuid>", "action": "<action>", "value": <optional>}`.
   - Supported actions: `play_pause`, `seek_rel`, `next`, `prev`, `recenter`, `full_recenter`, `toggle_passthrough`, `exit_passthrough`, `set_audio_target`, `set_peek_opacity`, `toggle_fn_mode`, `set_catalog_tags`, `set_tags`, `stop` (plus optional `catalog_tags.json`).

3. **`state.json` (`PSVR2Player` → External Controller)**
   Exported by `PlayerBridgeSync.syncState(nowPlaying:)` on serial queue `local.psvr2player.bridge`:
   - Active preferences: `audio_target`, `fn_mode` (`"ps5"` | `"classic"`), `peek_opacity`.
   - Current state: `now_playing` (active file, position, duration, paused, passthrough, format, `tags`), `updated_at`.
   - Per-file maps: `resume_positions`, `watched`, `durations`, `formats`, `favorites`, `ratings`, `bookmarks`, `tags` (`{canonical_path: [tag, ...]}`), `feedback_updated_at` (for deterministic merging between in-headset edits and external UI/database updates).

---

## 4. Build, Installation & Diagnostics

### Building the Player
```bash
# Prerequisite: libusb via Homebrew
brew install libusb

# Compile and ad-hoc codesign player/PSVR2Player.app
cd player
make
```
The `Makefile` compiles `cpsvr2.o` and `lut.o` with `clang -O2`, links all `.swift` files with `swiftc -O` against `libusb-1.0` and macOS frameworks (`AppKit`, `Metal`, `MetalKit`, `AVFoundation`, `CoreAudio`, `CoreVideo`, `MediaToolbox`), assembles the `PSVR2Player.app` bundle, and runs `codesign --force --deep --sign -`.

### Installing / Linking the App Bundle
To make the built app easily discoverable from any working directory:
```bash
mkdir -p ~/Applications
ln -sfn "$(pwd)/PSVR2Player.app" ~/Applications/PSVR2Player.app
```
Alternatively, set `export PSVR2_PLAYER_APP="/path/to/PSVR2Player.app"`.

### Logging & Diagnostic Tools
- **Application Log**: `~/Library/Logs/PSVR2Player.log` (automatically written when launched without stdout from Finder/Open; `./player/play` tails it live with `tail -F`).
- **USB Diagnostics (`tools/`)**: Quit `PSVR2Player.app` first (USB interfaces are claimed exclusively), then compile/run `psvr2_probe.c` or `psvr2_scan.c` to inspect PSVR2 adapter enumeration and endpoints.
