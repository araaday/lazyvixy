# Project brief: Lazy Mode (Gemini hackathon)

## Goal

Build something with a real wow factor to win a Gemini hackathon. Gemini must be central.

## Idea

A hands-free computer controller for lazy people. The webcam watches my gestures

and face. Gemini looks at what's on my screen and invents the gesture controls

for that page or app. A small overlay shows the menu, and doing a gesture

performs the action.

Examples:

- YouTube home: point to highlight a video, wink to open it, swipe to scroll

- Video playing: open palm to pause

- Email: one finger drafts "yes", two drafts "no", three summarizes

- Teach it: I invent a new gesture, say what it should do, and it learns it

## Architecture (planned)

- MediaPipe (on the Mac): fast hand, face and gesture tracking

- Gemini 4 Hydrogen: reads a screenshot and generates the gesture menu

- Gemini 3.8 Live: voice, held or expressive gestures, function calling.

  Its video input is max 1 frame per second, so winks and swipes use MediaPipe

- Python action runner: scrolls, clicks and types, from an approved action list

- Anything that sends or deletes needs a thumbs-up to confirm

## Hardware

- MacBook Air (main device)

- Rubik Pi 3 (optional later: its own camera, acting as a plug-in gesture box

  over USB; not yet verified)

- No other hardware

## Current status

- Starter script `lazy_mode.py` (Python, mediapipe, opencv-python, pyautogui)

- Shows hand landmarks and the active control mode (face mesh disabled for frame rate)

- Two-finger rate-control scrolling: hand above/below a neutral line scrolls up/down, distance sets speed; returning to the line stops

- Hold a relaxed open palm (index, middle, ring extended) to move with relative palm-center tracking; stop and reposition without a cursor jump

- Click with an OK sign: thumb-index pinch plus extended middle/ring fingers, held for 100 ms and released; the cursor locks and the click fires only on confirmed release

- A fist is a global safety lock, never movement or click; folded OK guard fingers, hand loss, inference stalls, or incomplete pinches cancel pending clicks

- Explicit idle/locked/move/pinch/scroll states, stable-open arming, and short release timers reject ambiguous gesture transitions

- One Euro filtering reduces stationary jitter without fixed-frame-rate lag; direct Quartz movement, click, and scroll events avoid PyAutoGUI's macOS event delays

- Hand Landmarker `LIVE_STREAM` inference keeps only the latest result and drops work when busy instead of building a stale-frame queue

- Directional open-palm calibration: centre, then right/left/up/down comfortable extremes; saved with a new profile version to `calibration.json`, `c` to redo

- Face mesh paused for now (`FACE_ENABLED = False`) to keep the pointer smooth

- Alerts when the hand leaves the frame or palm leaves the calibrated range; the overlay reports OK-guard state, camera FPS, tracking FPS, and result lag

- Camera and Accessibility permissions granted for the terminal app

- Environment managed by uv (`pyproject.toml` + `uv.lock`); no pip venv

- Gemini is not integrated yet

## Next steps

1. ~~Fix hand detection and confirm scrolling~~ (done)

2. ~~Click gesture~~ (done as guarded OK-sign release-to-click)

3. Have Gemini generate the gesture menu from a screenshot

4. Add Gemini Live voice

5. Add "teach it a new gesture"

## Preferences

- No games, plain websites, dashboards or startup-style privacy tools

- It should be visual, surprising and easy for a judge to try live

## Prior work

Gesture-plus-voice browser control already exists (Wand, a winner in Google's

Gemini Live Agent Challenge). Our difference: Gemini creates the controls

dynamically for whatever is on screen.