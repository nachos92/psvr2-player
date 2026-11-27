# 🥽 PSVR2Player — Documentazione Funzionale e Tecnica

> Documentazione completa per **PSVR2Player**, player video VR nativo per macOS (**Swift + Metal + AVFoundation + libusb**) progettato per **PlayStation VR2 (PSVR2)** e integrabile come applicazione standalone oppure via bridge JSON con **Paparazzi (CLI / VR Media Manager)**.

---

## 1. Panoramica e Scopo

**PSVR2Player** riproduce video stereoscopici e panoramici (`180°`, `360°`, `Fisheye`, `Cinema 2D`, `Wall`) sul visore PlayStation VR2 alla frequenza nativa di **120 Hz** (pannello 4000×2040 side-by-side) con head tracking 6DoF, correzione della distorsione ottica calibrata per unità, passthrough dalle telecamere frontali del visore e un pannello di controllo flottante in-headset.

Quando il visore non è collegato all'avvio, il player apre automaticamente una **finestra di anteprima a 120 Hz** sul monitor del Mac, mantenendo piena compatibilità con controlli, file picker e bridge esterno.

### Separazione della Codebase
Il progetto risiede in una codebase indipendente (es. `/Users/nico/Progetti/psvr2-player`), disaccoppiata dalla suite Python **Paparazzi**. L'integrazione con Paparazzi avviene esclusivamente tramite:
- risoluzione del bundle `PSVR2Player.app` (`PSVR2_PLAYER_APP`, `~/Applications/PSVR2Player.app`, `/Applications/PSVR2Player.app`, oppure repository fratello `../psvr2-player/player/PSVR2Player.app`);
- file JSON atomici condivisi nella directory bridge `~/Library/Application Support/PSVR2Player/` (override tramite `PSVR2_BRIDGE_DIR`).

---

## 2. Documentazione Funzionale

### 2.1 Requisiti Hardware & Connessione
- **Visore**: Sony PlayStation VR2 (`054c:0cde` USB HID/bulk).
- **Adattatore obbligatorio**: **Sony PlayStation VR2 PC Adapter (CFI-ZAA1)** con alimentatore **12V** esterno. Il visore richiede alimentazione VirtualLink a 12V non erogata dalle porte Thunderbolt/USB-C del Mac.
- **Collegamento Video**: DisplayPort 1.4 → USB-C (display esteso macOS a `4000×2040 @ 120Hz`).
- **Collegamento Dati**: USB-A → USB-C (telemetria SLAM/IMU a 2000 Hz, telecamere frontali a 60 Hz, stato sensore prossimità/IPD e tasto `Fn`).
- **Sistemi supportati**: macOS (Apple Silicon consigliato) con Xcode Command Line Tools (`clang`, `swiftc`) e `libusb` (`brew install libusb`).

### 2.2 Modalità di Utilizzo

#### A) Utilizzo Standalone (Finder / CLI locale)
1. **Avvio diretto**: lanciando `PSVR2Player.app` (o `./player/play`) senza argomenti si apre automaticamente il **File Picker** in-headset navigabile con mouse/trackpad, completo di thumbnail generate in background, durata, risoluzione, badge `SBS` e bookmark di sistema/volume esterni.
2. **Avvio su file**: `./player/play "/percorso/video.mp4"` (oppure drag & drop su `PSVR2Player.app`) avvia direttamente la riproduzione.
3. **Permessi macOS**:
   - **Accesso dischi esterni / cartelle protette**: il bundle `PSVR2Player.app` (con `Info.plist`) e l'avvio via `open -a` permettono a macOS di mostrare i prompt di accesso ai volumi esterni senza associare erroneamente il processo al terminale chiamante.
   - **Accessibilità (opzionale)**: consente a `WindowSweeper` di spostare automaticamente eventuali finestre o dialog di altre app che si aprono sul display del visore verso il monitor principale.

#### B) Integrazione con Paparazzi (CLI & VR Media Manager)
Paparazzi controlla `PSVR2Player.app` senza alcuna dipendenza di import Python dai sorgenti Swift/C:
1. **Da VR Media Manager (`python vr_manager.py` o `cli.py -m`)**:
   - Il pulsante `🥽` nella UI web invoca `POST /api/play_psvr2` (alias `/api/video/play_psvr2`).
   - Il server scrive `vm_launch.json` (formato rilevato, eventuale preset studio, posizione di resume, playlist, target audio, preferiti/rating/bookmark/capitoli) e lancia `open -a <PSVR2Player.app> <file_path>`.
2. **Da CLI Paparazzi (`handle_psvr2_remote` / post-download VR)**:
   - Al termine di un download VR (`core/downloader.py` → `cli/viewer.py`), il video può essere registrato in `VRDatabase` (con auto-riparazione opzionale tag `hev1` → `hvc1`) e inviato al visore tramite `vr_manager.psvr2_bridge.launch_in_psvr2()`.
   - La console remota CLI consente di monitorare `now_playing` da `state.json`, inviare comandi live (`vm_command.json`) e cambiare video senza togliere il visore.

### 2.3 Controlli Utente & Funzionalità Player

#### Controlli In-Headset (Tasto Fisico `Fn`)
Il comportamento di default è la modalità **PS5** (commutabile in **Classic** dalla finestra Remote o via bridge `toggle_fn_mode`):
- **Click Singolo**: Attiva/disattiva il **Passthrough** tramite le due telecamere frontali (60 Hz) per orientarsi nella stanza senza togliere il visore (in modalità `classic` esegue il ricentramento orizzontale).
- **Doppio Click**: Ricentramento orizzontale istantaneo (*yaw*) mantenendo l'orizzonte perfettamente in bolla (in modalità `classic` attiva/disattiva il Passthrough).
- **Pressione Prolungata**: Ricentramento completo di orizzonte e inclinazione verticale (*pitch*), ideale da sdraiati o su poltrone reclinate.
- **Sensore di Prossimità**: Auto-ricentramento quando il visore viene indossato.

#### Pannello Flottante In-Headset (`UIOverlay`)
Muovendo il mouse/trackpad mentre l'app è attiva compare il pannello flottante ancorato allo sguardo al momento dell'apertura (il cursore di sistema viene catturato e proiettato nello spazio del pannello; dopo 3 secondi di inattività il pannello si chiude automaticamente e rilascia il cursore):
- **Controlli principali**: Play/Pause, seek relativo, timeline interattiva con anteprima temporale al passaggio del cursore, volume, cambio target audio (`headset` ↔ `mac`), ricentramento, passthrough, valutazione 1–5 stelle, preferiti e stop con ritorno al file picker.
- **Colonne Laterali Tag Catalogo**: ai lati del pannello centrale (senza ridurne la larghezza di `1024 pt` / `±0.50` tan space, grazie al canvas esteso `1536×512` con `panelHalf = (0.75, 0.25)`) compaiono due colonne con i tag più frequenti del catalogo (`catalog_tags`), con selezione multipla immediata (toggle attivo/inattivo e paginazione/scroll se >14 tag) salvata per il video in riproduzione.
- **Sottomenu Formato (`Format`)**: selezione esplicita di Proiezione (`360`, `180`, `Fisheye`, `Cinema 2D`, `Wall`), Layout Stereo (`Mono`, `SBS`, `TB`), Vertical Flip, Fisheye FOV, velocità di riproduzione, profondità stereo (`stereo_depth`), zoom digitale, pitch da letto (`pitch_deg`), audio spaziale.
- **Sottomenu Coda & Libreria (`Queue`)**: navigazione playlist, next/random, auto-next, capitoli/bookmark, preferiti (`favorite`), valutazione (`rating` 0–5 stelle) e colonne laterali tag.

#### Scorciatoie da Tastiera (macOS) & Debug
- `Space`: Play / Pausa
- `R`: Recenter vista manuale
- `F`: Cicla proiezione (`180°` / `360°` / `Fisheye` / `Cinema 2D` / `Wall`)
- `G`: Cicla layout stereo (`Mono` / `SBS` / `TB`)
- `V`: Inverti verticalmente (Flip-V)
- `Frecce ← / →` e `↑ / ↓`: Seek e Volume
- `9 / 0`: Luminosità display visore (`psvr2_set_brightness`)
- `+ / -`: FOV Fisheye (oppure angolo lente in modalità Passthrough)
- `M` / `,` / `.` (in Passthrough): modalità camera (`stereo`, `mono0`, `mono1`) e convergenza (`-0.15 .. +0.15`)
- `P`, `[`/`]`, `T`, `S`, `C`, `D`: toggle/tuning diagnostici di predizione posa, look-ahead, correzione scanline, aberrazione cromatica e vsync
- `Q`: Esci

### 2.4 Persistenza Locale nel Player
Tutti i parametri lato visore sono salvati in `UserDefaults` (`meta.swift`) e sincronizzati periodicamente/su variazione in `state.json`:
- **`ResumeStore`**: posizioni di ripresa per file e stato `watched`/durata (`WatchedStore`).
- **`FormatStore`**: formato video personalizzato scelto manualmente per singolo file (`projection`, `stereo`, `fov`, `flip`, `depth`, `zoom`, `pitch_deg`, `spatial_audio`).
- **`LibraryFeedbackStore`**: preferiti, rating e bookmark con timestamp `feedback_updated_at` per risoluzione conflitti con il DB web/CLI.
- **`AudioTargetStore` / `FnButtonModeStore` / `PeekOpacityStore`**: preferenze globali (`headset`/`mac`, modalità `Fn`, opacità Ctrl-Peek `0.20..1.0`).

---

## 3. Documentazione Tecnica

### 3.1 Struttura della Codebase
```text
psvr2-player/
├── README.md                                  # Overview progetto e note protocollo
├── CLAUDE.md                                  # Note architetturali rapide per sviluppo
├── LICENSE                                    # Licenza MIT
├── THIRD-PARTY.md                             # Licenze Monado (BSL-1.0) e PSVR2Toolkit (MIT)
├── docs/
│   ├── DOCUMENTAZIONE_TECNICA_FUNZIONALE.md   # Questo documento
│   ├── headset-panel.jpg
│   ├── headset-picker.jpg
│   └── remote.png
├── player/
│   ├── Makefile                               # Build clang + swiftc + bundle PSVR2Player.app + codesign
│   ├── Info.plist                             # Bundle metadata e permessi macOS
│   ├── play                                   # Script launcher con streaming log (~/Library/Logs/PSVR2Player.log)
│   ├── environment.jpg                        # Panorama spaziale idle
│   ├── cpsvr2.h                               # Header C pubblico importato da Swift
│   ├── cpsvr2.c                               # Core USB libusb: SLAM, IMU, calibrazione, luminosità, camere BC4
│   ├── lut.c                                  # Tabella LUT distorsione ottica PSVR2 (1024x3 float, da Monado)
│   ├── ShaderTypes.h                          # Struct ShaderUniforms e costanti condivise Swift/Metal
│   ├── Shader.metal                           # Fragment/Vertex shader Metal (distorsione, YUV->RGB, UI, passthrough)
│   ├── main.swift                             # Bootstrap CLI e avvio NSApplication
│   ├── AppDelegate.swift                      # Ciclo di vita app, display, watchdog USB, polling bridge
│   ├── Renderer.swift                         # Pipeline Metal, FramePacer, state machine Fn/proximity
│   ├── VideoSource.swift                      # Decodifica AVFoundation, CVMetalTextureCache, SpatialAudioContext
│   ├── HeadTracker.swift                      # Integrazione SLAM/IMU e luminosità display
│   ├── MediaFormat.swift                      # Enum Projection/StereoLayout, PlaybackConfig e auto-detection
│   ├── InputController.swift                  # PlayerView, scorciatoie tastiera, mouse e UIAction
│   ├── RemoteWindow.swift                     # Finestra RemoteControlWindow sul monitor desktop
│   ├── overlay.swift                          # UIOverlay CoreGraphics -> texture Metal + picker + format + queue
│   ├── meta.swift                             # VideoMetaCache, Store locali, PlayerBridgeSync JSON
│   ├── passthrough.swift                      # Upload diretto frame camere BC4 in texture GPU Metal (.bc4_rUnorm)
│   └── sweeper.swift                          # WindowSweeper (CGWindowList + Accessibility API in background)
├── tests/
│   ├── run_tests.sh                           # Runner test unitari C e Swift (make -C player test)
│   ├── c_core_tests.c                         # Test unitari sul core C e LUT
│   └── PlayerTests.swift                      # Test unitari su MediaFormat e PlayerBridgeSync
└── tools/
    ├── psvr2_usb_common.h                     # Costanti e helper USB condivisi dai tool C
    ├── nebula.swift                           # Generatore panorama environment.jpg
    ├── fix-hev1                               # Remux ffmpeg per file HEVC marcati hev1
    ├── tag-hvc1                               # Retag in-place hev1 -> hvc1 (4 byte) se i parametri traccia sono presenti
    ├── psvr2_probe.c                          # Diagnostica protocollo USB
    ├── psvr2_scan.c                           # Mappatura interfacce ed endpoint USB
    ├── psvr2_gaze.c                           # Esplorazione stream GS eye-tracking
    ├── psvr2_camera.c                         # Test acquisizione camere passthrough VI/BC4
    └── psvr2_dump.c                           # Dump pacchetti USB grezzi
```

### 3.2 Core C USB & Tracking (`cpsvr2.c` / `cpsvr2.h` / `lut.c`)
- **Comunicazione USB**: gestita via `libusb-1.0` su dispositivo `054c:0cde`. Tutte le operazioni di ciclo di vita e trasferimenti di controllo (`psvr2_start`, `psvr2_stop`, `psvr2_restart`, `psvr2_set_brightness`, `psvr2_get_distortion_calibration`, `psvr2_camera_start`, `psvr2_camera_stop`) sono serializzate internamente tramite `g_lifecycle_lock` in `cpsvr2.c` (e invocate su `psvr2ControlQueue` lato Swift per non bloccare il thread di rendering); i getter di stato e posa (`psvr2_get_pose`, `psvr2_get_status`, `psvr2_get_motion`, `psvr2_get_predicted_quat`, `psvr2_get_button`, `psvr2_connected`, `psvr2_link_lost`) sono thread-safe per lettura ad alta frequenza dal thread di rendering.
- **SLAM & Predizione Posa (`psvr2_get_predicted_quat`)**: integra l'ultima posa SLAM valida usando i campioni giroscopici IMU successivi (allineati tramite timestamp VTS condivisi) più l'estrapolazione `lookahead_s` (già rimappata negli assi Monado `x-right, y-up, -z-forward`). Pose più vecchie di `0.5 s` vengono considerate non valide (`psvr2_connected() == 0`).
- **Camere Passthrough (`psvr2_camera_*`)**: abilitate con comando vendor `0x0B` *dopo* aver effettuato il claim dell'interfaccia 6; lo stream arriva su endpoint `0x87` (signature `'V','I'`), producendo due piani `1024×1016` compressi **BC4** (`PSVR2_CAM_PLANE_BYTES = 1024 * 1016 / 2` byte ciascuno, 4 bit/pixel) a 60 Hz.
- **Ottica & Distorsione (`lut.c` + `psvr2_get_distortion_calibration`)**: fornisce gli 8 parametri di calibrazione specifici dell'unità e una LUT `1024×3` float `(r, g, b)` usata dallo shader Metal per correggere distorsione a barile/cuscino e aberrazione cromatica.

### 3.3 Pipeline Grafica & Audio (`main.swift`, `passthrough.swift`, `overlay.swift`, `sweeper.swift`)
- **Decodifica Video (`AVFoundation` / `VideoToolbox` / `MediaToolbox`)**: estrae frame video preferibilmente in formato YUV planare nativo (riducendo conversioni CPU) oppure BGRA, con segnalazione allo shader tramite uniform `p4` (`has video`, `full-range YUV`, `BT.2020`, `BGRA frame`). Nota: i video HEVC con tag `hev1` non supportati nativamente da AVFoundation possono essere convertiti con `tools/tag-hvc1` o `tools/fix-hev1` (e auto-gestiti da Paparazzi `hev1_utils.py`).
- **Rendering Metal & Frame Pacing**:
  - Lo shader (`vs_main` + fragment shader in `main.swift`) renderizza l'intero frame visore in un unico triangolo full-screen, applicando matrice di rotazione `rot` + compensazione scanout giroscopica (`p1`), proiezione video (`mode 0..4`), stereo packing (`mono`/`sbs`/`tb`), distorsione ottica calibrata (`calibL`, `calibR`), overlay UI ancorato (`panelInv`, `p2`, `p3`) e passthrough (`p5`, `p6.x`, `p8`).
  - `PassthroughSource` (`passthrough.swift`) carica direttamente i payload BC4 su GPU in texture `.bc4_rUnorm` senza decompressione CPU.
- **Finestra Strana / Watchdog (`WindowSweeper` in `sweeper.swift`)**: ogni `2 s` interroga `CGWindowListCopyWindowInfo` cercando finestre di altri PID (layer `0..8`, dimensioni > `60×40`) centrate su `vrFrame`. Se `AXIsProcessTrusted()` è attivo, verifica in modo sicuro il `CFGetTypeID` dell'`AXValue` prima di spostarle su `targetFrame` (monitor Mac).

### 3.4 Protocollo JSON Bridge con Paparazzi (`PlayerBridgeSync` ↔ `vr_manager/psvr2_bridge.py`)
Directory di scambio: `$PSVR2_BRIDGE_DIR` oppure `~/Library/Application Support/PSVR2Player/`. Tutte le scritture avvengono in modalità atomica (file temporaneo + rename/replace).

1. **`vm_launch.json` (Paparazzi Python → `PSVR2Player`)**
   Letto sia all'apertura del file (`consumeLaunchOverride`) sia dal polling periodico live (`pollPendingLaunch`) per cambiare video/stream a player già avviato:
   - Identificativi/sorgente: `launch_id`, `target_file`, `raw_file`, `stream_url`, `title`.
   - Playback/Audio: `audio_target` (`"headset"` | `"mac"`), `peek_opacity` (`0.20..1.0`), `resume_seconds`, `reset_resume`.
   - Formato (`vr_format`): `projection` (`0=360, 1=180, 2=fisheye, 3=cinema2d, 4=wall`), `stereo` (`0=mono, 1=sbs, 2=tb`), `fov`, `flip` (`-1`/`1`), `depth`, `zoom`, `pitch_deg`, `spatial_audio`.
   - Metadati & Playlist: `chapters` / `bookmarks` (`[{time, label}]`), `favorite`, `rating` (`0..5`), `tags` (`[String]`), `catalog_tags` (`[String]`, tag più frequenti ordinati per frequenza decrescente), `auto_next`, `playlist` (`[{path|stream_url, title, vr_format, chapters, bookmarks, favorite, rating, tags}]`).
   - Gestione stale: se `vm_launch.json` non corrisponde al file aperto manualmente da CLI/Finder, viene rimosso preservando al più `audio_target`.

2. **`vm_command.json` (Paparazzi Python → `PSVR2Player`)**
   Comandi remoti live validati (`VALID_REMOTE_ACTIONS` in `psvr2_bridge.py`):
   - Payload: `{"cmd_id": "<uuid>", "action": "<azione>", "value": <opzionale>}`.
   - Azioni supportate: `play_pause`, `seek_rel`, `next`, `prev`, `recenter`, `full_recenter`, `toggle_passthrough`, `exit_passthrough`, `set_audio_target`, `set_peek_opacity`, `toggle_fn_mode`, `set_catalog_tags`, `set_tags`, `stop` (oltre al file opzionale `catalog_tags.json`).

3. **`state.json` (`PSVR2Player` → Paparazzi Python)**
   Esportato da `PlayerBridgeSync.syncState(nowPlaying:)` su coda seriale `local.psvr2player.bridge`:
   - Preferenze attive: `audio_target`, `fn_mode` (`"ps5"` | `"classic"`), `peek_opacity`.
   - Stato corrente: `now_playing` (file attivo, posizione, durata, pausa, passthrough, formato, `tags`), `updated_at`.
   - Mappe per-file: `resume_positions`, `watched`, `durations`, `formats`, `favorites`, `ratings`, `bookmarks`, `tags` (`{percorso_canonico: [tag, ...]}`), `feedback_updated_at` (usato da `psvr2_bridge.py` per fondere in modo deterministico gli aggiornamenti tra visore e UI web/DB).

---

## 4. Build, Installazione e Diagnostica

### Compilazione del Player
```bash
# Prerequisito: libusb tramite Homebrew
brew install libusb

# Compilazione e codesign ad-hoc di player/PSVR2Player.app
cd player
make
```
Il `Makefile` compila `cpsvr2.o` e `lut.o` con `clang -O2`, linka tutti i file `.swift` con `swiftc -O` contro `libusb-1.0` e i framework macOS (`AppKit`, `Metal`, `MetalKit`, `AVFoundation`, `CoreAudio`, `CoreVideo`, `MediaToolbox`), assembla il bundle `PSVR2Player.app` e applica `codesign --force --deep --sign -`.

### Collegamento con Paparazzi
Per consentire a Paparazzi di trovare sempre il player compilato da qualsiasi directory di esecuzione:
```bash
mkdir -p ~/Applications
ln -sfn "$(pwd)/PSVR2Player.app" ~/Applications/PSVR2Player.app
```
In alternativa è possibile esportare `export PSVR2_PLAYER_APP="/percorso/a/PSVR2Player.app"`.

### Logging e Tool di Verifica
- **Log applicazione**: `~/Library/Logs/PSVR2Player.log` (generato automaticamente quando l'app è avviata senza stdout da Finder/Open; `./player/play` lo mostra in live con `tail -F`).
- **Diagnostica USB (`tools/`)**: chiudere prima `PSVR2Player.app` (le interfacce USB sono rivendicate in esclusiva), quindi compilare/eseguire `psvr2_probe.c` o `psvr2_scan.c` per verificare enumerazione ed endpoint dell'adattatore PSVR2.
