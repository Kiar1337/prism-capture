# Prism Capture — Architecture & Project Map

Overview of how Prism Capture moves video, audio, GPU effects, and recordings through the app with minimal preview latency.

![Prism Capture System Architecture & Project Map](docs/architecture-map.svg)

---

## 1. Runtime Data-Flow & Pipeline

Video and audio run in separate `AVCaptureSession` instances so USB audio drift never stalls video pacing. Preview, recording, Instant Replay, and snapshots use isolated queues and CoreVideo texture caches.

```mermaid
flowchart LR
    subgraph HW["Hardware & macOS"]
        UVC["USB-C / UVC Video Feed"]
        UAC["USB / UAC Audio Feed"]
        IOK["IOKit USB Registry"]
    end

    subgraph CAP["Capture Layer"]
        CE["CaptureEngine (@MainActor)"]
        FP["FormatPolicy + USBLinkInspector"]
        VSD["VideoSampleDelegate (1-slot latest-frame mailbox)"]
        AE["AudioEngine + AudioRingBuffer (wait-free C11 SPSC)"]
        LT["LatencyTracker"]
    end

    subgraph GPU["Zero-Copy Metal GPU Layer"]
        MR["MetalRenderer (4 isolated RenderPaths)"]
        STG["Shaders.metal (Stage A Unpack / MetalFX / Stage B Effects & HDR / Stage C Ghosting)"]
        LUT["CubeLUTParser (.cube 3D LUTs & .metal shaders)"]
    end

    subgraph OUT["Outputs"]
        PV["MetalVideoView (CAMetalLayer SDR / P3 / EDR HDR)"]
        RM["RecordingManager (H.264 / HEVC / ProRes 422)"]
        RBM["ReplayBufferManager (15s / 30s / 60s Raw or GPU)"]
        SNAP["Screenshots & Clipboard (PNG / JPEG / HEIC / AVIF)"]
        SPK["CoreAudio Output (Speakers / DAC)"]
    end

    subgraph UI["UI & Persistence"]
        APP["PrismApp + SettingsModel"]
        VIEWS["ContentView / HomeLauncherView / ControlBar / Popovers / Settings"]
        STORE["AppPreferencesStore + CaptureProfileStore"]
    end

    IOK --> FP --> CE
    UVC --> VSD
    UAC --> AE

    VSD -->|"latest frame"| MR
    VSD -->|"raw or processed"| RM
    VSD -->|"rolling segments"| RBM
    VSD -->|"frame stats"| LT
    VSD -->|"stills"| SNAP

    AE -->|"live audio"| SPK
    AE -->|"clock-retimed PCM"| RM
    AE -->|"clock-retimed PCM"| RBM

    LUT --> MR
    MR <--> STG
    MR --> PV
    MR -->|"offscreen GPU"| RM
    MR -->|"offscreen GPU"| RBM
    MR -->|"offscreen GPU"| SNAP

    LT --> CE
    CE <--> VIEWS
    APP --> CE
    APP --> VIEWS
    STORE <--> APP
    STORE <--> VIEWS
```

---

## 2. Project File Map

```mermaid
flowchart TD
    ROOT["prism-capture"]

    ROOT --> ATOM["Sources/PrismAtomics (C11 atomics)"]
    ROOT --> STYPES["Sources/PrismShaderTypes (shared C/Metal header)"]
    ROOT --> SRC["Sources/Prism"]
    ROOT --> RES["Resources"]
    ROOT --> TESTS["Tests/PrismTests"]
    ROOT --> META["Build, CI & Docs"]

    ATOM --> A1["include/PrismAtomics.h / PrismAtomics.c"]
    STYPES --> S1["include/PrismShaderTypes.h / PrismShaderTypes.c"]

    SRC --> ENTRY["PrismApp.swift (App entry, menus, Help & Quit lifecycle)"]
    SRC --> CAPD["Capture/ (21)"]
    SRC --> REND["Rendering/ (14)"]
    SRC --> MODD["Models/ (14)"]
    SRC --> UID["UI/ (27)"]

    CAPD --> C1["CaptureEngine*.swift (Core, Session, Media & Monitoring)"]
    CAPD --> C2["CaptureDeviceDiscovery.swift / BandwidthMonitor.swift / LauncherPreviewController.swift"]
    CAPD --> C3["FormatPolicy.swift / USBLinkInspector.swift"]
    CAPD --> C4["VideoSampleDelegate.swift (Hot-path ingest & 1-slot mailbox)"]
    CAPD --> C5["AudioEngine*.swift / AudioRingBuffer.swift / AdaptiveAudioLatencyController.swift (CoreAudio, PCM & ring buffer)"]
    CAPD --> C6["RecordingManager.swift / ReplayBufferManager*.swift / AssetWriterBridge.swift"]
    CAPD --> C7["DemoMode.swift (#if PRISM_DEMO looping video & mock telemetry)"]

    REND --> R1["MetalRenderer*.swift (Core, Preview, FrameEncoding, PassHelpers, Offscreen & Assets) + PipelineArchiveStore.swift"]
    REND --> R2["Shaders.metal (YUV unpack, CRT/LCD/Picture, HDR/EDR, Ghosting)"]
    REND --> R3["MetalVideoView.swift / VSyncQueueGuard.swift / DisplayLeadTime.swift / PresentProbe.swift / DisplayDelayLog.swift (CAMetalLayer colorspace, VSync queue & EDR)"]
    REND --> R4["CubeLUTParser.swift (3D .cube LUT parser & 3D texture upload)"]

    MODD --> M1["DisplaySettings.swift / EffectSettings.swift / RecordingConfig.swift"]
    MODD --> M2["CaptureDeviceInfo.swift (Formats & pixel format classifiers)"]
    MODD --> M3["CaptureProfileStore.swift (Atomic presets & USB port matching)"]
    MODD --> M4["AppPreferences.swift (Global UserDefaults JSON store)"]
    MODD --> M5["LatencyStats.swift / LatencyMeasurement.swift / CaptureNotice.swift (Telemetry, loopback & notices)"]
    MODD --> M6["ConcurrencyPrimitives.swift (MutexBox & QueueIsolated wrappers)"]
    MODD --> M7["SecurityBookmark.swift / Log.swift / QuitRequestPolicy.swift / DiagnosticsReport.swift"]

    UID --> U1["ContentView*.swift / LatencyHUDView.swift / StatusBadge.swift / NoticeCard.swift / DiagnosticsSheetView.swift / WindowChromeAccessor.swift"]
    UID --> U2["HomeLauncherView/PreviewPanel/Panels.swift / LauncherPreviewView.swift / PrismAuroraBackgroundView.swift"]
    UID --> U3["ControlBarView.swift (Floating bar & source/format pills)"]
    UID --> U4["Audio/Display/Effects/RecordingPopoverView.swift + EffectPictures.swift + CustomEffectLoader.swift + RecordingStepperControls.swift"]
    UID --> U5["PrismSettingsView.swift + PrismSettingsTabs.swift (General, Sources, Recording & Advanced) + LatencyMeasurementView.swift"]
    UID --> U6["GlassUIHelpers.swift / GlassControls.swift / AdaptiveScrollContainer.swift / FormatSelectorViews.swift"]

    RES --> RES1["prismcapture.icon/ (Liquid Glass icon.json + artwork) + prismcapture-giticon.png"]
    RES --> RES2["Help/ (Apple Help Book HTML, CSS, JXL screenshots, SVGs & sidebar script)"]

    TESTS --> T1["21 Test Files + Support/TestMediaFactories.swift (255 standard + 4 PRISM_DEMO tests, PRISM_SOAK=1)"]

    META --> B1["Package.swift (Swift 6 manifest, zero third-party dependencies)"]
    META --> B2["build_app.sh (Release build, actool, metallib, hiutil, codesign)"]
    META --> B3[".github/workflows/ (ci.yml 3-job parallel + soak.yml weekly; runs-on: xcode-27 self-hosted)"]
    META --> B4["Info.plist / README.md / USER_GUIDE.md / ARCHITECTURE.md / scripts/ / LICENSE"]
```

---

## 3. Threading & Latency Boundaries

Core types conform to Swift 6 `Sendable` or `@MainActor`, using `OSAllocatedUnfairLock`, `MutexBox`, or `QueueIsolated` (`Sources/Prism/Models/ConcurrencyPrimitives.swift`). `AudioRingBuffer` is `@unchecked Sendable` and uses wait-free C11 acquire/release and sequentially consistent atomics from `Sources/PrismAtomics/` — zero locks, zero spinning, and zero heap allocations on CoreAudio's real-time render thread, with a wait-free Dekker guard protecting wrap-around reads.

- **4 Isolated GPU `RenderPath`s:** `previewPath`, `snapshotPath`, `recordingPath`, and `replayPath` each own independent intermediate textures and temporal state (such as LCD Ghosting history), preventing cross-talk between live preview, stills, recordings, and Instant Replay.
- **Background Pipeline Compilation:** When effect or display settings require a new Metal pipeline specialization, it compiles asynchronously off the hot path via per-key `KeyedSingleFlight` deduplication (backed by `PipelineArchiveStore`), while each output keeps rendering with its previous pipeline until ready.
- **HDR10 & MetalFX Accuracy:** `convertGamut` writes linear BT.2020 directly (`dstTarget == 3u`) without a P3 round-trip, `sampleRGBBicubicHalf` preserves extended-range highlights (`max(..., half(0.0))`), and `metalFXActive` is updated post-encoding so the UI/HUD report `MetalFX` only when 2× upscaling actually runs (otherwise `MetalFX (1:1)`).

| Queue / Thread | Owner | Responsibility | Latency Guarantee |
| :--- | :--- | :--- | :--- |
| `@MainActor` | `CaptureEngine`, `LauncherPreviewController`, Views | UI state, discovery, Home preview, 1 Hz HUD updates, Latency Compensator; teardown uses `AudioEngine.stopAsync()` | Never blocks on I/O, GPU, disk, or audio stop |
| `com.prism.launcher.preview` (`.userInitiated`) | `LauncherPreviewController` | Muted `AVCaptureSession` for Home preview card | Stopped on occlusion or capture launch |
| `com.prism.capture.video` (`.userInteractive`) | `VideoSampleDelegate` | Ingests `CMSampleBuffer`, updates 1-slot mailbox, dispatches recording/replay | Never waits on Metal or `nextDrawable()` |
| `com.prism.metal.render` (`.userInteractive`) | `VideoSampleDelegate` → `MetalRenderer` | Encodes latest mailbox frame (max 2 in flight) | Drops stale frames immediately |
| `com.prism.capture.audio` (`.userInteractive`) | `AudioEngine` | Retimes PCM to video clock and fills stereo ring buffer | Isolated from video session |
| CoreAudio Render Thread | `AudioRingBuffer` | Reads stereo PCM via wait-free C11 atomics, contiguous-run loop, gain & limiter | Zero locks, zero spinning, zero allocations |
| `com.prism.recording` (`.userInitiated`) | `RecordingManager` | Bounded raw/GPU encoding to 2 s fragmented MP4/MOV | Dedicated texture cache & command queue |
| `com.prism.replay.writer` & `com.prism.replay.segment-prep` (`.userInitiated`) | `ReplayBufferManager` | Rolling 5 s MP4 segments, GPU drain, PCM history, passthrough save | Isolated from preview and recording |
| `com.prism.capture.snapshot-convert` & `com.prism.screenshot` (`.utility`) | `VideoSampleDelegate` / `RecordingManager` | Offscreen snapshots, clipboard PNGs, overscan scan | Dedicated texture cache; zero preview contention |
