# lazyvixy

> [!TIP]
> ### 🌐 Live Showcase & Interactive Demo: **[https://lazyvixy.vercel.app/](https://lazyvixy.vercel.app/)**
> Visit **[lazyvixy.vercel.app](https://lazyvixy.vercel.app/)** for the interactive visual walkthrough of every gesture, notch mode, and voice command.

A notch-blended macOS hand-gesture controller and real-time **Gemini Live** voice + vision assistant.

`lazyvixy` lives inside the MacBook notch strip — taking zero extra vertical space until you hover or click it — and lets you scroll, move your cursor, click, run custom per-app/per-site shortcuts, or talk to a live visual assistant that sees what you're pointing at and controls your Mac.

---

## Features

- **Notch-Blended HUD**
  - Sits flush in the menu-bar strip on the right side of the MacBook notch with live status indicators and zero wasted space on the left.
  - Hover to expand smoothly into the control panel, click to pin, press `Esc` to collapse.
- **On-Device Hand Tracking (Apple Vision)**
  - Runs locally via `VNDetectHumanHandPoseRequest` with adaptive frame pacing (10 fps idle, 20 fps gestures, 30 fps pointer mode) — camera video never leaves your Mac.
  - Built-in **3-step hand calibration** tunes scroll range and pinch thresholds to your hand.
- **Precision Air Pointer**
  - **One Euro (1€) filter** kills stationary hand tremor while keeping fast sweeps responsive.
  - Tracks a stabilized knuckle/fingertip anchor with sticky hand-lock, asymmetric ergonomic active zone, 2 pt micro-deadzone, and **off-hand pinch clicking** (with cursor freeze on contact and automatic double-click snapping).
  - Supports **one-hand peace scrolling** right inside cursor mode.
- **Gemini Live Voice + Vision Assistant (`AI LIVE`)**
  - Persistent bidirectional **Gemini 4 Live** WebSocket session (`BidiGenerateContent`) with native 24 kHz streamed voice playback and 16 kHz live mic input (choose from `Kore`, `Aoede`, `Puck`, `Zephyr`, `Charon`, or `Fenrir`).
  - Streams screen frames with a **Retina magnifier loupe** around your live cursor plus macOS Accessibility inspection (`inspect_pointer`) so Gemini accurately reads small text, buttons, links, and code under your pointer.
  - **Voice-driven Mac control** via Gemini Live function calling: open/quit apps, open websites, play YouTube videos directly, send keyboard shortcuts (including repeated counts like *"close 2 tabs"*), type text, click, scroll, and control system volume/media.
  - API key is stored securely in your macOS login **Keychain** (never written to disk or repo).
- **Per-Site, Per-App & Default Gesture Profiles**
  - Manually bind any mappable gesture to named actions or custom shortcuts (`Site` overrides `App`, `App` overrides `Default`), persisted to `gestures.json`.

---

## Gesture Reference

### Global Commands *(always active)*

| Gesture | Hands | Action |
| --- | --- | --- |
| **Two-hand 1 (`11`)** | Two hands | Toggle **Ask AI Live** voice + vision assistant |
| **Two-hand 2 (`22`)** | Two hands | Toggle **Pointer / Cursor mode** |
| **Two-hand 5 (`55`)** | Two hands | **Pause / Resume** gesture detection |
| **Peace sign (`✌`)** | One hand | Continuous **scroll up / down** (also works inside Pointer mode) |
| **Five fingers (`5`)** | One hand | Refresh active app / website context |

### Inside Pointer Mode (`22`)
- **Point with one hand (index finger)** → move cursor
- **Pinch thumb + index on your other hand** → left-click (pinch twice quickly to double-click)
- **One-hand peace (`✌`)** → scroll up / down
- **Two-hand peace (`22`)** → exit Pointer mode

### Mappable Gestures *(assign in the expanded notch panel)*
- **One hand**: `Point left`, `Point right`, `Point up`, `Point down`
- **Two hands**: `Two palms`, `Clap`, `Pinch apart`, `Pinch together`, `Two fists`

---

## Voice Control Examples *(while AI LIVE is active)*

- *"What am I pointing at?"* / *"Read this"*
- *"Open Firefox"* / *"Quit Spotify"*
- *"Open github.com"* / *"Play lofi hip hop on YouTube"*
- *"Close 2 tabs"* / *"Undo 3 times"* / *"New tab"*
- *"Click here"* / *"Click that video"* / *"Scroll down"*
- *"Type hello world and hit enter"*
- *"Volume up"* / *"Mute"* / *"Pause music"* / *"Next track"*
- *"Stop listening"* (exits AI Live)

---

## Project Structure

```text
.
├── index.html                           # Interactive static showcase page (GitHub Pages ready)
├── README.md
├── LICENSE
└── lazyvixy/
    ├── lazyvixy.xcodeproj               # macOS Xcode project
    └── lazyvixy/
        ├── lazyvixyApp.swift            # Accessory app entry point
        ├── NotchWindowController.swift  # Floating notch NSPanel, hover/pin & engine wiring
        ├── NotchShape.swift             # InsettableShape notch geometry & metrics
        ├── ContentView.swift            # Collapsed notch bar, AI Live loader & expanded layout
        ├── MeshBackdrop.swift           # Animated expanded panel backdrop
        ├── GestureMappingView.swift     # Gesture editor, calibration flow & Gemini settings
        ├── GestureEngine.swift          # Vision hand tracking, One Euro pointer, pinch & scroll
        ├── GestureCalibration.swift     # Persisted hand calibration model
        ├── GestureProfiles.swift        # Site / app / default shortcut resolver & CGEvent sender
        ├── AskAIEngine.swift            # Persistent Gemini Live assistant & screen feed loop
        ├── GeminiLiveClient.swift       # Bidirectional Gemini Live WebSocket client
        ├── GeminiKeychain.swift         # macOS Keychain storage for Gemini API key
        ├── LiveAudioPlayer.swift        # 24 kHz PCM playback & 16 kHz AVCaptureSession mic input
        ├── ScreenRegionCapture.swift    # ScreenCaptureKit capture + Retina magnifier loupe
        ├── VoiceCommandExecutor.swift   # Gemini Live tool declarations & macOS action executor
        ├── AILogger.swift               # Temp-directory session diagnostics
        ├── gestures.json                # Default empty gesture profile seed
        └── lazyvixy.entitlements        # Camera & microphone entitlements (App Sandbox off)
```

---

## Build & Run

### Requirements
- **macOS 15.6+** (Apple Silicon recommended)
- **Xcode 17+** (Swift 5)
- A **Gemini API key** from [aistudio.google.com/apikey](https://aistudio.google.com/apikey) *(optional — only needed for Ask AI Live)*

### Building from Xcode
1. Open `lazyvixy/lazyvixy.xcodeproj` in Xcode.
2. Select the `lazyvixy` target → **Signing & Capabilities** → select your Apple Development team.
3. Build & run (`⌘R`), or build via CLI:

```bash
xcodebuild -project lazyvixy/lazyvixy.xcodeproj -scheme lazyvixy -configuration Debug build
```

> **Note:** App Sandbox is intentionally disabled (`ENABLE_APP_SANDBOX = NO`) because macOS sandboxing silently blocks synthetic `CGEvent` input injection for scrolling, clicking, and keyboard shortcuts.

### Permissions
On first run, grant the macOS permissions as prompted (or under **System Settings → Privacy & Security**):
- **Camera** — local hand gesture detection
- **Accessibility** — scrolling, cursor movement, clicking, shortcuts, and pointer element inspection
- **Screen & System Audio Recording** — lets Ask AI Live see what you're pointing at
- **Microphone** — lets you talk to Ask AI Live

To enable **Ask AI Live**, hover/click the notch, paste your Gemini API key into **ASK AI · LIVE**, and click **Save** (stored in Keychain).
