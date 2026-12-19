# Prism Capture — Architecture & Project Map

A visual overview of how Prism Capture is organized and how video, audio, GPU effects, and recordings move through the app without adding preview latency.

![Prism Capture System Architecture & Project Map](docs/architecture-map.svg)

---

## 1. Runtime Data-Flow & Pipeline

Video and audio run in **separate `AVCaptureSession` instances** so USB audio crystal drift never stalls video frame pacing. Live preview, hardware recording, Instant Replay, and snapshots each use their own queue and CoreVideo texture cache so encoding never blocks gameplay.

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
        AE["AudioEngine + AudioRingBuffer (non-blocking real-time)"]
        LT["LatencyTracker"]
    end

    subgraph GPU["Zero-Copy Metal GPU Layer"]
        MR["MetalRenderer (3 isolated RenderPaths)"]
        STG["Shaders.metal (Stage A Unpack / MetalFX / Stage B Effects & HDR / Stage C Ghosting)"]
        LUT["CubeLUTParser (.cube 3D LUTs & .metal shaders)"]
    end

    subgraph OUT["Outputs"]
        PV["MetalVideoView (CAMetalLayer SDR / P3 / EDR HDR)"]
        RM["RecordingManager (H.264 / HEVC / ProRes 422)"]
        RBM["ReplayBufferManager (15s / 30s / 60s Raw or GPU)"]
        SNAP["Screenshots & Clipboard (PNG / JPEG / HEIC)"]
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

Every visible source, resource, test, and build file in the repository:

```mermaid
flowchart TD
    ROOT["prism-capture"]

    ROOT --> SRC["Sources/Prism"]
    ROOT --> RES["Resources"]
    ROOT --> TESTS["Tests/PrismTests"]
    ROOT --> META["Build & Docs"]

    SRC --> ENTRY["PrismApp.swift (App entry, menus, Help & Quit lifecycle)"]
    SRC --> CAPD["Capture/"]
    SRC --> REND["Rendering/"]
    SRC --> MODD["Models/"]
    SRC --> UID["UI/"]

    CAPD --> C1["CaptureEngine*.swift (Core, Session, Media & Monitoring)"]
    CAPD --> C2["CaptureDeviceDiscovery.swift / BandwidthMonitor.swift / LauncherPreviewController.swift"]
    CAPD --> C3["FormatPolicy.swift / USBLinkInspector.swift"]
    CAPD --> C4["VideoSampleDelegate.swift (Hot-path ingest & 1-slot mailbox)"]
    CAPD --> C5["AudioEngine*.swift / AudioRingBuffer.swift (CoreAudio, PCM & ring buffer)"]
    CAPD --> C6["RecordingManager.swift / ReplayBufferManager*.swift / AssetWriterBridge.swift"]

    REND --> R1["MetalRenderer*.swift (Core, Preview, FrameEncoding, PassHelpers, Offscreen & Assets)"]
    REND --> R2["Shaders.metal (YUV unpack, CRT/LCD/Picture, HDR/EDR, Ghosting)"]
    REND --> R3["MetalVideoView.swift (CAMetalLayer colorspace, VSync & EDR)"]
    REND --> R4["CubeLUTParser.swift (3D .cube LUT parser & 3D texture upload)"]

    MODD --> M1["DisplaySettings.swift / EffectSettings.swift / RecordingConfig.swift"]
    MODD --> M2["CaptureDeviceInfo.swift (Formats & pixel format classifiers)"]
    MODD --> M3["CaptureProfileStore.swift (Atomic presets & USB port matching)"]
    MODD --> M4["AppPreferences.swift (Global UserDefaults JSON store)"]
    MODD --> M5["LatencyStats.swift / CaptureNotice.swift (Telemetry & notices)"]
    MODD --> M6["ConcurrencyPrimitives.swift (MutexBox & QueueIsolated wrappers)"]
    MODD --> M7["SecurityBookmark.swift / Log.swift / QuitRequestPolicy.swift"]

    UID --> U1["ContentView*.swift / LatencyHUDView.swift / WindowChromeAccessor.swift"]
    UID --> U2["HomeLauncherView.swift / LauncherPreviewView.swift / PrismAuroraBackgroundView.swift"]
    UID --> U3["ControlBarView.swift (Floating bar & source/format pills)"]
    UID --> U4["*PopoverView.swift (Audio, Display, Effects, Recording popovers)"]
    UID --> U5["PrismSettingsView.swift (General, Permissions & Recording tabs)"]
    UID --> U6["GlassUIHelpers.swift / GlassControls.swift / AdaptiveScrollContainer.swift / FormatSelectorViews.swift"]

    RES --> RES1["prismcapture.icon/ (Liquid Glass icon.json + artwork)"]
    RES --> RES2["Help/ (Apple Help Book HTML, CSS & sidebar script)"]

    TESTS --> T1["Tests/PrismTests/*.swift (Subsystem unit, GPU & battle test suites)"]

    META --> B1["Package.swift (Swift 6 manifest, zero dependencies)"]
    META --> B2["build_app.sh (Release build, actool, metallib, hiutil, codesign)"]
    META --> B3["Info.plist (Bundle metadata, permissions & Help Book)"]
    META --> B4["README.md / USER_GUIDE.md / ARCHITECTURE.md / LICENSE"]
```

---

## 3. Threading & Latency Boundaries

All capture, audio, recording, replay, and Metal rendering types conform to compiler-checked Swift 6 `Sendable` (or `@MainActor`), isolating mutable state behind `OSAllocatedUnfairLock`, `MutexBox`, or `QueueIsolated` (`Sources/Prism/Models/ConcurrencyPrimitives.swift`). The only `@unchecked Sendable` runtime class is `AudioRingBuffer`, which uses a non-blocking C `os_unfair_lock_trylock` over a raw audio buffer on the CoreAudio render thread.

| Queue / Thread | Owner | Responsibility | Latency Guarantee |
| :--- | :--- | :--- | :--- |
| `@MainActor` | `CaptureEngine`, `LauncherPreviewController`, SwiftUI Views | UI state, device discovery, Home live preview & occlusion pause, 10 Hz HUD polling, Automatic Latency Compensator | Never blocks on capture I/O, GPU rendering, or disk writes |
| `com.prism.launcher.preview` (`.userInitiated`) | `LauncherPreviewController` | Dedicated muted `AVCaptureSession` for the Home launcher preview card; torn down cleanly before live capture hand-off | Completely stopped when window is occluded or capture starts |
| `com.prism.capture.video` (`.userInteractive`) | `VideoSampleDelegate` | Receives `CMSampleBuffer`, pushes newest frame to 1-slot mailbox, dispatches recording/replay | Never waits on Metal or `nextDrawable()` |
| `com.prism.metal.render` (`.userInteractive`) | `VideoSampleDelegate` → `MetalRenderer` | Drains latest mailbox frame, encodes preview GPU command buffer (max 2 in flight) | Drops stale frames immediately; zero queue buildup |
| `com.prism.capture.audio` (`.userInteractive`) | `AudioEngine` | Retimes PCM to video clock for recording/replay and writes stereo ring buffer | Decoupled `AVCaptureSession` isolates audio clock from video |
| CoreAudio Real-Time Render Thread | `AudioRingBuffer` | Reads stereo frames with `os_unfair_lock_trylock`, applies de-zipped gain & soft-knee limiter | Strictly non-blocking; outputs silence on rare lock contention |
| `com.prism.recording` (`.userInitiated`) | `RecordingManager` | Bounded raw/offscreen-GPU encoding to 2 s fragmented H.264, HEVC (10-bit HDR), or ProRes 422 | Dedicated `CVMetalTextureCache` & offscreen `MTLCommandQueue` |
| `com.prism.replay.writer` & `com.prism.replay.segment-prep` (`.userInitiated`) | `ReplayBufferManager` | Pre-warmed rolling 5 s MP4 video segments + per-segment GPU drain + PCM history; passthrough export on save | Independent from live preview and main recording |
| `com.prism.capture.snapshot-convert` & `com.prism.screenshot` (`.utility`) | `VideoSampleDelegate` / `RecordingManager` | Offscreen GPU snapshots, clipboard PNG encoding, overscan edge scan | Dedicated `CVMetalTextureCache`; zero live-frame contention |
