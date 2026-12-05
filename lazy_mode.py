"""Lazy Mode: hands-free mouse control with a saved calibration profile.

Hold a relaxed open palm briefly to move the mouse. Movement is relative, so
you can stop, reposition your hand, and resume without a cursor jump. Make an
OK sign (thumb-index pinch with middle and ring fingers extended), hold it,
then release to click at the frozen cursor. A fist locks all controls.
Raise two fingers (index and middle) to scroll: hand above the neutral line
scrolls up, below it scrolls down, and at the line it stops.

Calibration uses the center of your open palm. Hold your hand comfortably, then
move it to each comfortable extreme. The saved range controls mouse gain; press
c to redo it. Click the camera window and press q to quit.

Environment: uv. Run with `uv sync` once, then `uv run lazy_mode.py`.
"""
import json
import math
import os
import queue
import subprocess
import time

import cv2
import mediapipe as mp
import pyautogui
import Quartz
from mediapipe.tasks import python as mp_tasks
from mediapipe.tasks.python import vision

BASE = "https://storage.googleapis.com/mediapipe-models/"
MODELS = {
    "hand_landmarker.task": BASE + "hand_landmarker/hand_landmarker/float16/latest/hand_landmarker.task",
    "face_landmarker.task": BASE + "face_landmarker/face_landmarker/float16/latest/face_landmarker.task",
}

SCROLL_ARM = 0.2       # seconds to hold two fingers before scrolling starts
SCROLL_RELEASE = 0.15  # seconds the pose may flicker before scroll mode ends
SCROLL_DEADZONE = 0.06 # fraction of frame height that counts as neutral
SCROLL_RANGE = 0.35    # displacement from neutral that reaches full speed
SCROLL_MIN = 8.0       # wheel units per second just outside the dead zone
SCROLL_MAX = 30.0      # wheel units per second at full deflection

CAMERA_HINT = "System Settings > Privacy & Security > Camera"
DARK_MEAN = 3.0        # frames darker than this look like a blocked camera
DARK_FRAMES = 45       # about 1.5 seconds of black frames before we warn

OPEN_PALM_ARM = 0.15   # stable open palm required before movement/click access
POSE_RELEASE = 0.12    # tolerate brief landmark/pose dropouts in every mode
PINCH_CLOSE = 0.45     # thumb-index distance / hand size below this = pinched
PINCH_OPEN = 0.65      # above this = released, ending the pinch state
PINCH_FREEZE = 0.65    # below this the cursor locks so a click cannot drift
PINCH_HOLD = 0.10      # valid OK pinch hold before release can click
CLICK_COOLDOWN = 0.5   # seconds between clicks

# Calibration: hold an open palm comfortably, then move it to each comfortable
# extreme (right, left, up, down). Its range sets relative mouse gain.
CALIB_STEPS = ("center", "right", "left", "up", "down")
CALIB_CENTER_SECONDS = 1.0
CALIB_HOLD_SECONDS = 0.7
CALIB_MIN_MOVE = 0.05  # palm center must leave the centre this far
CALIB_MIN_SPAN = 0.15  # minimum range, as a fraction of the frame
CALIB_STILL_TOLERANCE = 0.035  # maximum palm drift while holding a sample
CALIBRATION_VERSION = 3  # version 3 uses relative open-palm tracking
CALIBRATION_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "calibration.json")

POINTER_ENABLED = True
POINTER_MIN_CUTOFF = 1.0  # Hz: lower reduces slow/small-motion jitter
POINTER_BETA = 0.005      # higher reduces lag during fast screen-pixel motion
POINTER_D_CUTOFF = 1.0    # Hz: smoothing for the velocity estimate
FACE_ENABLED = False      # face mesh is not used yet; running it costs frame rate

pyautogui.PAUSE = 0
pyautogui.FAILSAFE = False  # the pointer can legitimately reach a screen corner


def smoothing_alpha(cutoff, dt):
    """Frame-rate-independent low-pass coefficient for a cutoff in Hz."""
    tau = 1.0 / (2.0 * math.pi * cutoff)
    return 1.0 / (1.0 + tau / dt)


class OneEuroFilter:
    """Adaptive low-pass filter: steady when slow, responsive when fast."""

    def __init__(self, min_cutoff, beta, d_cutoff):
        self.min_cutoff = min_cutoff
        self.beta = beta
        self.d_cutoff = d_cutoff
        self.reset()

    def reset(self):
        self.x = None
        self.dx = 0.0
        self.last_time = None

    def __call__(self, value, timestamp):
        # Reset stale velocity after a long gap. Cursor movement also re-anchors
        # its hand target before posting this first resumed value.
        if self.last_time is None or timestamp <= self.last_time or \
                timestamp - self.last_time > 0.25:
            self.x = float(value)
            self.dx = 0.0
            self.last_time = timestamp
            return self.x

        dt = timestamp - self.last_time
        raw_dx = (value - self.x) / dt
        dx_alpha = smoothing_alpha(self.d_cutoff, dt)
        self.dx += (raw_dx - self.dx) * dx_alpha
        cutoff = self.min_cutoff + self.beta * abs(self.dx)
        x_alpha = smoothing_alpha(cutoff, dt)
        self.x += (value - self.x) * x_alpha
        self.last_time = timestamp
        return self.x


def move_cursor(x, y):
    """Post a macOS mouse event without PyAutoGUI's 10 ms per-move sleep."""
    event = Quartz.CGEventCreateMouseEvent(
        None, Quartz.kCGEventMouseMoved, (x, y), Quartz.kCGMouseButtonLeft)
    Quartz.CGEventPost(Quartz.kCGHIDEventTap, event)


def click_cursor(x, y):
    """Click the frozen point directly, without another pointer movement."""
    for event_type in (Quartz.kCGEventLeftMouseDown, Quartz.kCGEventLeftMouseUp):
        event = Quartz.CGEventCreateMouseEvent(
            None, event_type, (x, y), Quartz.kCGMouseButtonLeft)
        Quartz.CGEventPost(Quartz.kCGHIDEventTap, event)


def scroll_wheel(steps):
    """Post one line-based scroll event directly through Quartz."""
    steps = max(-10, min(10, int(steps)))
    event = Quartz.CGEventCreateScrollWheelEvent(
        None, Quartz.kCGScrollEventUnitLine, 1, steps)
    Quartz.CGEventPost(Quartz.kCGHIDEventTap, event)


def download_models():
    for name, url in MODELS.items():
        if not os.path.exists(name):
            print("Downloading", name)
            subprocess.run(["curl", "-fL", "-o", name + ".part", url], check=True)
            os.replace(name + ".part", name)


def open_camera():
    """Open the first camera that works and report what we got."""
    for index in range(4):
        camera = cv2.VideoCapture(index, cv2.CAP_AVFOUNDATION)
        if not camera.isOpened():
            camera.release()
            continue
        # A modest fixed format is more consistent than a high-resolution feed.
        # LIVE_STREAM drops work when busy; buffer size is backend-dependent.
        camera.set(cv2.CAP_PROP_FRAME_WIDTH, 640)
        camera.set(cv2.CAP_PROP_FRAME_HEIGHT, 480)
        camera.set(cv2.CAP_PROP_FPS, 30)
        camera.set(cv2.CAP_PROP_BUFFERSIZE, 1)
        ok, frame = camera.read()
        if not ok or frame is None:
            camera.release()
            continue
        width = int(camera.get(cv2.CAP_PROP_FRAME_WIDTH))
        height = int(camera.get(cv2.CAP_PROP_FRAME_HEIGHT))
        print(f"Camera {index}: {width}x{height}, first frame brightness {frame.mean():.1f}")
        return camera
    return None


def draw_points(frame, points, color, radius):
    h, w = frame.shape[:2]
    for p in points:
        cv2.circle(frame, (int(p.x * w), int(p.y * h)), radius, color, -1)


def draw_label(frame, text, org, scale, color, thickness):
    """Draw text on a black box so it stays readable on light backgrounds."""
    (text_w, text_h), baseline = cv2.getTextSize(
        text, cv2.FONT_HERSHEY_SIMPLEX, scale, thickness)
    x, y = org
    pad = 6
    cv2.rectangle(frame, (x - pad, y - text_h - pad),
                  (x + text_w + pad, y + baseline + pad), (0, 0, 0), -1)
    cv2.putText(frame, text, org, cv2.FONT_HERSHEY_SIMPLEX, scale, color, thickness)


def new_calibration():
    return {"step": 0, "phase": "move", "elapsed": 0.0,
            "center": (0.5, 0.5), "samples": [], "points": {}}


def reset_calibration_hold(calib):
    """Discard partial samples after movement, loss, or a tracking stall."""
    calib["elapsed"] = 0.0
    calib["samples"] = []
    if calib["step"] > 0:
        calib["phase"] = "move"


def calibration_is_still(point, samples):
    return all(math.hypot(point[0] - sample[0], point[1] - sample[1])
               <= CALIB_STILL_TOLERANCE for sample in samples)


def load_calibration():
    """Load an open-palm relative reach profile, or None if it needs rebuilding."""
    try:
        with open(CALIBRATION_PATH, encoding="utf-8") as file:
            data = json.load(file)
        if data.get("version") != CALIBRATION_VERSION:
            return None
        box = {key: float(data[key])
               for key in ("left", "right", "top", "bottom")}
    except (OSError, ValueError, KeyError, TypeError):
        return None
    if not all(0.0 <= value <= 1.0 for value in box.values()):
        return None
    if box["right"] - box["left"] < CALIB_MIN_SPAN or \
            box["bottom"] - box["top"] < CALIB_MIN_SPAN:
        return None
    return box


def save_calibration(box):
    payload = {"version": CALIBRATION_VERSION, **box}
    with open(CALIBRATION_PATH, "w", encoding="utf-8") as file:
        json.dump(payload, file, indent=2)
    print("Saved calibration to " + CALIBRATION_PATH)


def palm_center(hand_result):
    """Average stable palm landmarks instead of using a noisy fingertip."""
    if not hand_result or not hand_result.hand_landmarks:
        return None
    landmarks = hand_result.hand_landmarks[0]
    ids = (0, 5, 9, 13, 17)  # wrist and the four finger knuckles
    return (sum(landmarks[i].x for i in ids) / len(ids),
            sum(landmarks[i].y for i in ids) / len(ids))


def draw_progress(frame, progress):
    cv2.rectangle(frame, (20, 110), (320, 122), (200, 200, 200), 1)
    cv2.rectangle(frame, (20, 110), (20 + int(300 * progress), 122),
                  (0, 255, 0), -1)


def draw_direction_arrow(frame, direction):
    h, w = frame.shape[:2]
    cx, cy = w // 2, h // 2
    dx, dy = {"right": (1, 0), "left": (-1, 0),
              "up": (0, -1), "down": (0, 1)}[direction]
    cv2.arrowedLine(frame, (cx, cy), (cx + dx * 140, cy + dy * 140),
                    (0, 200, 255), 3, tipLength=0.25)


def direction_ok(point, cx, cy, direction):
    x, y = point
    if direction == "right":
        return x > cx + CALIB_MIN_MOVE
    if direction == "left":
        return x < cx - CALIB_MIN_MOVE
    if direction == "up":
        return y < cy - CALIB_MIN_MOVE
    return y > cy + CALIB_MIN_MOVE


def out_of_box_hint(point, box):
    """Which way the user must move their hand to get back in range."""
    if point is None:
        return None
    x, y = point
    overshoots = {
        "right": box["left"] - x,
        "left": x - box["right"],
        "down": box["top"] - y,
        "up": y - box["bottom"],
    }
    direction, amount = max(overshoots.items(), key=lambda item: item[1])
    return direction if amount > 0 else None


def step_calibration(frame, hand_result, calib, dt):
    """Directional open-palm calibration: centre, then each extreme."""
    h, w = frame.shape[:2]
    point = palm_center(hand_result)
    step = CALIB_STEPS[calib["step"]]

    if point is None:
        reset_calibration_hold(calib)
        draw_label(frame, "HAND NOT IN FRAME - show your hand",
                   (20, 85), 0.7, (0, 0, 255), 2)
        return "CALIBRATE: hand not in frame", None

    if dt > 0.25:
        reset_calibration_hold(calib)
        return "CALIBRATE: hold palm still (tracking paused)", None

    landmarks = hand_result.hand_landmarks[0]
    if not is_open_palm(landmarks, w, h):
        reset_calibration_hold(calib)
        draw_label(frame, "OPEN PALM: index + middle + ring extended",
                   (20, 85), 0.55, (0, 200, 255), 2)
        return f"CALIBRATE: open palm ({step})", None

    if step == "center":
        if not calibration_is_still(point, calib["samples"]):
            reset_calibration_hold(calib)
        calib["elapsed"] += dt
        calib["samples"].append(point)
        progress = min(calib["elapsed"] / CALIB_CENTER_SECONDS, 1.0)
        draw_label(frame, "Hold your open palm comfortably",
                   (20, 85), 0.6, (220, 220, 220), 1)
        draw_progress(frame, progress)
        if progress >= 1.0:
            samples = calib["samples"]
            calib["center"] = (sum(p[0] for p in samples) / len(samples),
                               sum(p[1] for p in samples) / len(samples))
            calib["step"] = 1
            calib["elapsed"] = 0.0
            calib["samples"] = []
        return f"CALIBRATE: hold palm still ({int(progress * 100)}%)", None

    cx, cy = calib["center"]
    cv2.circle(frame, (int(cx * w), int(cy * h)), 6, (0, 255, 0), -1)
    for saved_point in calib["points"].values():
        cv2.circle(frame, (int(saved_point[0] * w), int(saved_point[1] * h)),
                   5, (0, 200, 255), -1)

    if calib["phase"] == "move":
        if direction_ok(point, cx, cy, step):
            calib["phase"] = "hold"
            calib["elapsed"] = 0.0
            calib["samples"] = []
        else:
            draw_label(frame, f"Open palm and move {step}",
                       (20, 85), 0.6, (220, 220, 220), 1)
            draw_direction_arrow(frame, step)
            return f"CALIBRATE: move {step}", None

    if not direction_ok(point, cx, cy, step) or \
            not calibration_is_still(point, calib["samples"]):
        reset_calibration_hold(calib)
        draw_direction_arrow(frame, step)
        return f"CALIBRATE: hold palm still at {step}", None

    calib["elapsed"] += dt
    calib["samples"].append(point)
    progress = min(calib["elapsed"] / CALIB_HOLD_SECONDS, 1.0)
    draw_label(frame, f"Hold palm still ({step})",
               (20, 85), 0.6, (220, 220, 220), 1)
    draw_progress(frame, progress)
    if progress < 1.0:
        return f"CALIBRATE: {step} ({int(progress * 100)}%)", None

    samples = calib["samples"]
    calib["points"][step] = (sum(p[0] for p in samples) / len(samples),
                             sum(p[1] for p in samples) / len(samples))
    calib["step"] += 1
    calib["phase"] = "move"
    calib["elapsed"] = 0.0
    calib["samples"] = []
    if calib["step"] < len(CALIB_STEPS):
        return "CALIBRATE: " + CALIB_STEPS[calib["step"]], None

    left = min(cx, calib["points"]["left"][0])
    right = max(cx, calib["points"]["right"][0])
    top = min(cy, calib["points"]["up"][1])
    bottom = max(cy, calib["points"]["down"][1])
    half = CALIB_MIN_SPAN / 2.0
    left = max(0.0, min(left, cx - half))
    right = min(1.0, max(right, cx + half))
    top = max(0.0, min(top, cy - half))
    bottom = min(1.0, max(bottom, cy + half))
    if right - left < CALIB_MIN_SPAN or bottom - top < CALIB_MIN_SPAN:
        print("Calibration range too small or too near an edge; starting over.")
        calib.update(new_calibration())
        return "Calibration too small: starting over", None
    return "CALIBRATED", {"left": left, "right": right,
                          "top": top, "bottom": bottom}


def relative_target(point, anchor_hand, anchor_cursor, box, screen_w, screen_h):
    """Map hand displacement from the activation anchor to screen movement."""
    range_x = max(box["right"] - box["left"], CALIB_MIN_SPAN)
    range_y = max(box["bottom"] - box["top"], CALIB_MIN_SPAN)
    dx = (point[0] - anchor_hand[0]) / range_x
    dy = (point[1] - anchor_hand[1]) / range_y
    x = anchor_cursor[0] + dx * (screen_w - 1)
    y = anchor_cursor[1] + dy * (screen_h - 1)
    return min(max(x, 0.0), screen_w - 1.0), \
        min(max(y, 0.0), screen_h - 1.0)


def hand_distance(a, b, w, h):
    return math.hypot((a.x - b.x) * w, (a.y - b.y) * h)


def pinch_ratio(landmarks, w, h):
    """Thumb-index distance divided by hand size, independent of distance."""
    pinch = hand_distance(landmarks[4], landmarks[8], w, h)
    size = hand_distance(landmarks[0], landmarks[9], w, h)
    return pinch / max(size, 1e-6)


def extended_fingers(landmarks, w, h):
    wrist = landmarks[0]
    pairs = {"index": (6, 8), "middle": (10, 12),
             "ring": (14, 16), "pinky": (18, 20)}
    extended = {}
    for name, (pip, tip) in pairs.items():
        d_tip = hand_distance(wrist, landmarks[tip], w, h)
        d_pip = hand_distance(wrist, landmarks[pip], w, h)
        extended[name] = d_tip > d_pip * 1.15
    return extended


def is_fist(landmarks, w, h):
    """All four fingers folded; the thumb may rest wherever is comfortable."""
    if landmarks is None:
        return False
    return not any(extended_fingers(landmarks, w, h).values())


def is_open_palm(landmarks, w, h):
    """Relaxed cursor hand: index, middle, and ring extended; pinky optional."""
    if landmarks is None:
        return False
    fingers = extended_fingers(landmarks, w, h)
    return fingers["index"] and fingers["middle"] and fingers["ring"]


def is_ok_pinch(landmarks, w, h, ratio, threshold=PINCH_CLOSE):
    """OK sign, not a distance-only pinch: middle and ring must stay extended."""
    if landmarks is None or ratio is None:
        return False
    fingers = extended_fingers(landmarks, w, h)
    return ratio < threshold and fingers["middle"] and fingers["ring"]


def is_two_finger(landmarks, w, h):
    """Index and middle extended, ring and pinky folded: a scroll pose."""
    if landmarks is None:
        return False
    fingers = extended_fingers(landmarks, w, h)
    return fingers["index"] and fingers["middle"] and \
        not (fingers["ring"] or fingers["pinky"])


def update_rate_scroll(offset, dt, accum):
    """Scroll at a speed set by distance from neutral (rate control)."""
    direction = 1 if offset > 0 else -1
    if accum * direction < 0:
        accum = 0.0
    distance = abs(offset)
    if distance <= SCROLL_DEADZONE:
        return 0, accum
    span = max(SCROLL_RANGE - SCROLL_DEADZONE, 1e-6)
    amount = min((distance - SCROLL_DEADZONE) / span, 1.0)
    speed = SCROLL_MIN + amount * (SCROLL_MAX - SCROLL_MIN)
    accum += speed * dt * direction
    steps = int(accum)
    if steps:
        accum -= steps
    return steps, accum


def main():
    download_models()

    # MediaPipe invokes this serially. Keep only the newest completed result so
    # the tracking loop never works through a queue of stale camera frames.
    hand_results = queue.Queue(maxsize=1)

    def on_hand_result(result, output_image, timestamp_ms):
        item = (timestamp_ms, result)
        try:
            hand_results.put_nowait(item)
        except queue.Full:
            try:
                hand_results.get_nowait()
            except queue.Empty:
                pass
            try:
                hand_results.put_nowait(item)
            except queue.Full:
                pass

    hands = vision.HandLandmarker.create_from_options(
        vision.HandLandmarkerOptions(
            base_options=mp_tasks.BaseOptions(model_asset_path="hand_landmarker.task"),
            running_mode=vision.RunningMode.LIVE_STREAM,
            num_hands=1,
            result_callback=on_hand_result,
        )
    )
    face = None
    if FACE_ENABLED:
        face = vision.FaceLandmarker.create_from_options(
            vision.FaceLandmarkerOptions(
                base_options=mp_tasks.BaseOptions(
                    model_asset_path="face_landmarker.task"),
                running_mode=vision.RunningMode.VIDEO,
                num_faces=1,
            )
        )

    camera = open_camera()
    if camera is None:
        hands.close()
        if face is not None:
            face.close()
        raise SystemExit(
            "No camera opened. Allow camera access for your terminal app in " + CAMERA_HINT
        )

    start = time.monotonic()
    last_ms = -1
    last_tracking_now = start
    last_processed_ms = -1
    latest_hand_result = None

    box = load_calibration()
    calib = None if box is not None else new_calibration()
    if box is not None:
        print("Loaded open-palm calibration:",
              {key: round(value, 2) for key, value in box.items()})
    else:
        print("Open-palm calibration needed: follow the directions.")

    screen_w, screen_h = pyautogui.size()
    current = pyautogui.position()
    pointer = [float(current[0]), float(current[1])]
    filter_x = OneEuroFilter(POINTER_MIN_CUTOFF, POINTER_BETA, POINTER_D_CUTOFF)
    filter_y = OneEuroFilter(POINTER_MIN_CUTOFF, POINTER_BETA, POINTER_D_CUTOFF)

    mode = "idle"  # idle/locked, move, pinch, scroll: one mouse owner
    status = "READY" if calib is None else "CALIBRATE"
    open_candidate_since = None
    last_open_seen = start
    move_anchor_hand = None
    move_anchor_cursor = None

    pinch = 1.0
    ok_guard = False
    frozen_point = None
    pinch_close_since = None
    pinch_release_since = None
    pinch_ready = False  # valid OK hold completed; release may click once
    pinch_armed = False  # stable open palm required after lock/loss/scroll
    last_click = 0.0

    scroll_center = None
    scroll_hand_y = None
    scroll_hold = start
    scroll_seen = start
    scroll_accum = 0.0
    scroll_offset = 0.0
    scroll_active = False

    failures = 0
    dark_frames = 0
    warned_dark = False
    camera_fps = 0.0
    camera_count = 0
    camera_fps_start = start
    hand_fps = 0.0
    hand_count = 0
    hand_fps_start = start
    result_age_ms = 0.0

    while True:
        ok, frame = camera.read()
        if not ok:
            failures += 1
            if failures > 100:
                print("Stopped: the camera is not sending any picture.")
                break
            time.sleep(0.05)
            continue
        failures = 0
        frame = cv2.flip(frame, 1)  # mirror view
        dark_frames = dark_frames + 1 if frame.mean() < DARK_MEAN else 0
        image = mp.Image(image_format=mp.ImageFormat.SRGB,
                         data=cv2.cvtColor(frame, cv2.COLOR_BGR2RGB))
        frame_now = time.monotonic()
        ms = max(int((frame_now - start) * 1000), last_ms + 1)
        last_ms = ms
        hands.detect_async(image, ms)
        if face is not None:
            face_result = face.detect_for_video(image, ms)
            for points in face_result.face_landmarks:
                draw_points(frame, points, (180, 180, 180), 1)

        camera_count += 1
        if frame_now - camera_fps_start >= 1.0:
            camera_fps = camera_count / (frame_now - camera_fps_start)
            camera_count, camera_fps_start = 0, frame_now

        # Drop all but the latest result. State transitions happen only for a
        # fresh inference, not repeatedly for the same landmarks.
        fresh = None
        while True:
            try:
                item = hand_results.get_nowait()
            except queue.Empty:
                break
            if fresh is None or item[0] > fresh[0]:
                fresh = item
        if fresh is not None and fresh[0] > last_processed_ms:
            result_ms, hand_result = fresh
            last_processed_ms = result_ms
            latest_hand_result = hand_result
            now = start + result_ms / 1000.0
            # Use real elapsed time for calibration and rate scrolling. Long
            # interruptions are handled by re-anchoring their respective mode.
            dt = max(now - last_tracking_now, 0.001)
            last_tracking_now = now
            result_age_ms = max(0.0, (time.monotonic() - now) * 1000.0)
            hand_count += 1
            if now - hand_fps_start >= 1.0:
                hand_fps = hand_count / (now - hand_fps_start)
                hand_count, hand_fps_start = 0, now

            frame_h, frame_w = frame.shape[:2]
            hand_landmarks = None
            current_pinch = None
            point = palm_center(hand_result)
            if hand_result.hand_landmarks:
                hand_landmarks = hand_result.hand_landmarks[0]
                current_pinch = pinch_ratio(hand_landmarks, frame_w, frame_h)
                pinch = current_pinch
            fingers = extended_fingers(hand_landmarks, frame_w, frame_h) \
                if hand_landmarks is not None else None
            open_pose = fingers is not None and \
                fingers["index"] and fingers["middle"] and fingers["ring"]
            fist_pose = fingers is not None and not any(fingers.values())
            ok_guard = fingers is not None and fingers["middle"] and fingers["ring"]
            pinch_candidate = ok_guard and current_pinch is not None and \
                current_pinch < PINCH_FREEZE
            full_ok_pinch = ok_guard and current_pinch is not None and \
                current_pinch < PINCH_CLOSE
            scroll_pose = fingers is not None and not full_ok_pinch and \
                fingers["index"] and fingers["middle"] and \
                not (fingers["ring"] or fingers["pinky"])

            if calib is not None:
                mode = "idle"
                open_candidate_since = None
                move_anchor_hand = None
                scroll_center = None
                scroll_active = False
                pinch_armed = False
                status, finished = step_calibration(frame, hand_result, calib, dt)
                if finished is not None:
                    box = finished
                    calib = None
                    save_calibration(box)
                    filter_x.reset()
                    filter_y.reset()
                    print("Calibrated open-palm reach:",
                          {key: round(value, 2) for key, value in box.items()})
                    status = "CALIBRATED: open palm moves, OK release clicks"

            elif fist_pose:
                # Fist is a global safety lock and always cancels a pending
                # click. Its naturally small thumb-index distance is irrelevant.
                mode = "locked"
                open_candidate_since = None
                move_anchor_hand = None
                move_anchor_cursor = None
                frozen_point = None
                pinch_close_since = None
                pinch_release_since = None
                pinch_ready = False
                pinch_armed = False
                scroll_center = None
                scroll_active = False
                scroll_offset = 0.0
                scroll_accum = 0.0
                status = "LOCKED: show open palm"

            elif mode in ("idle", "locked"):
                scroll_active = False
                scroll_offset = 0.0
                if hand_landmarks is None:
                    open_candidate_since = None
                    pinch_armed = False
                    status = "LOCKED: show open palm" if mode == "locked" else "no hand"
                elif scroll_pose:
                    mode = "scroll"
                    pinch_armed = False
                    open_candidate_since = None
                    scroll_center = hand_landmarks[9].y
                    scroll_hand_y = scroll_center
                    scroll_hold = now
                    scroll_seen = now
                    scroll_accum = 0.0
                    scroll_offset = 0.0
                    scroll_active = False
                    status = "SCROLL READY"
                elif open_pose:
                    if open_candidate_since is None:
                        open_candidate_since = now
                    if now - open_candidate_since >= OPEN_PALM_ARM:
                        mode = "move"
                        last_open_seen = now
                        move_anchor_hand = point
                        current = pyautogui.position()
                        pointer = [float(current[0]), float(current[1])]
                        move_anchor_cursor = tuple(pointer)
                        filter_x.reset()
                        filter_y.reset()
                        pinch_armed = True
                        status = "MOVE: OK sign then release to click"
                    else:
                        status = "OPEN PALM: keep holding"
                else:
                    open_candidate_since = None
                    pinch_armed = False
                    status = "LOCKED: show open palm" if mode == "locked" else \
                        "READY: open palm to move"

            elif mode == "move":
                if pinch_armed and pinch_candidate:
                    # Freeze immediately, but only a sustained full OK pinch
                    # followed by a confirmed release may produce a click.
                    mode = "pinch"
                    pinch_armed = False
                    frozen_point = tuple(pointer)
                    pinch_close_since = None
                    pinch_release_since = None
                    pinch_ready = False
                    status = "HOLD OK PINCH"
                elif open_pose and point is not None and move_anchor_hand is not None:
                    if now - last_open_seen > 0.25:
                        # Re-anchor after a stall instead of posting a raw jump.
                        move_anchor_hand = point
                        move_anchor_cursor = tuple(pointer)
                        filter_x.reset()
                        filter_y.reset()
                    last_open_seen = now
                    target_x, target_y = relative_target(
                        point, move_anchor_hand, move_anchor_cursor,
                        box, screen_w, screen_h)
                    pointer[0] = filter_x(target_x, now)
                    pointer[1] = filter_y(target_y, now)
                    if POINTER_ENABLED:
                        move_cursor(pointer[0], pointer[1])
                    status = "MOVE: OK sign then release to click"
                elif now - last_open_seen >= POSE_RELEASE:
                    mode = "locked"
                    move_anchor_hand = None
                    move_anchor_cursor = None
                    open_candidate_since = None
                    pinch_armed = False
                    status = "LOCKED: show open palm"

            elif mode == "pinch":
                if hand_landmarks is None or dt > POSE_RELEASE:
                    # A pending action must not survive an empty result or an
                    # inference gap and fire when tracking resumes in a new pose.
                    mode = "locked"
                    frozen_point = None
                    pinch_close_since = None
                    pinch_release_since = None
                    pinch_ready = False
                    pinch_armed = False
                    open_candidate_since = None
                    status = "LOCKED: show open palm"
                elif not ok_guard:
                    # Folding the middle/ring guard fingers cancels the click.
                    mode = "locked"
                    frozen_point = None
                    pinch_close_since = None
                    pinch_release_since = None
                    pinch_ready = False
                    pinch_armed = False
                    open_candidate_since = None
                    status = "LOCKED: show open palm"
                else:
                    released = False
                    if full_ok_pinch:
                        pinch_release_since = None
                        # One delayed frame must not satisfy the whole hold.
                        if pinch_close_since is None or dt > PINCH_HOLD:
                            pinch_close_since = now
                        if now - pinch_close_since >= PINCH_HOLD:
                            pinch_ready = True
                    elif current_pinch < PINCH_FREEZE:
                        pinch_release_since = None
                        if not pinch_ready:
                            pinch_close_since = None
                    elif current_pinch > PINCH_OPEN:
                        pinch_close_since = None
                        if pinch_release_since is None:
                            pinch_release_since = now
                        released = now - pinch_release_since >= POSE_RELEASE

                    if released:
                        fired = False
                        if pinch_ready and now - last_click >= CLICK_COOLDOWN:
                            if frozen_point is not None:
                                click_cursor(frozen_point[0], frozen_point[1])
                            else:
                                current = pyautogui.position()
                                click_cursor(current[0], current[1])
                            last_click = now
                            fired = True
                        mode = "idle"
                        frozen_point = None
                        pinch_close_since = None
                        pinch_release_since = None
                        pinch_ready = False
                        pinch_armed = False
                        open_candidate_since = now if open_pose else None
                        status = "CLICK" if fired else "READY: open palm to move"
                    else:
                        status = "RELEASE TO CLICK" if pinch_ready else "HOLD OK PINCH"

            elif mode == "scroll":
                if scroll_pose and dt > 0.5:
                    # A long inference stall is not reliable scroll deflection.
                    scroll_seen = now
                    scroll_hand_y = hand_landmarks[9].y
                    scroll_center = scroll_hand_y
                    scroll_hold = now
                    scroll_accum = 0.0
                    scroll_active = False
                    scroll_offset = 0.0
                    status = "SCROLL READY"
                elif scroll_pose:
                    scroll_seen = now
                    scroll_hand_y = hand_landmarks[9].y
                    if now - scroll_hold < SCROLL_ARM:
                        scroll_center = scroll_hand_y  # let the hand settle
                        scroll_active = False
                        scroll_offset = 0.0
                        status = "SCROLL READY"
                    else:
                        scroll_active = True
                        scroll_offset = scroll_center - scroll_hand_y
                        steps, scroll_accum = update_rate_scroll(
                            scroll_offset, dt, scroll_accum)
                        if steps:
                            scroll_wheel(steps)
                        status = "SCROLL UP" if scroll_offset > 0 else "SCROLL DOWN"
                else:
                    # Stop motion during a doubtful pose, but allow a brief
                    # dropout without destroying the scroll neutral point.
                    scroll_active = False
                    scroll_offset = 0.0
                    if now - scroll_seen >= SCROLL_RELEASE:
                        mode = "idle"
                        scroll_center = None
                        scroll_hand_y = None
                        scroll_accum = 0.0
                        open_candidate_since = None
                        pinch_armed = False
                        status = "READY: open palm to move"
                    else:
                        status = "SCROLL READY"

        frame_h, frame_w = frame.shape[:2]
        display_point = palm_center(latest_hand_result)
        if latest_hand_result and latest_hand_result.hand_landmarks:
            draw_points(frame, latest_hand_result.hand_landmarks[0],
                        (0, 255, 0), 4)

        if box is not None:
            cv2.rectangle(frame,
                          (int(box["left"] * frame_w), int(box["top"] * frame_h)),
                          (int(box["right"] * frame_w), int(box["bottom"] * frame_h)),
                          (255, 0, 255), 1)

        if mode == "move" and move_anchor_hand is not None:
            anchor = (int(move_anchor_hand[0] * frame_w),
                      int(move_anchor_hand[1] * frame_h))
            cv2.circle(frame, anchor, 8, (0, 200, 255), 2)
            if display_point is not None:
                current_point = (int(display_point[0] * frame_w),
                                 int(display_point[1] * frame_h))
                cv2.line(frame, anchor, current_point, (0, 200, 255), 2)

        if mode == "scroll" and scroll_center is not None:
            center_y = int(scroll_center * frame_h)
            top = int((scroll_center - SCROLL_DEADZONE) * frame_h)
            bottom = int((scroll_center + SCROLL_DEADZONE) * frame_h)
            cv2.line(frame, (0, center_y), (frame_w, center_y), (0, 200, 255), 1)
            cv2.rectangle(frame, (0, top), (frame_w, bottom), (0, 140, 180), 1)

        if mode == "move" and display_point is not None and box is not None:
            hint = out_of_box_hint(display_point, box)
            if hint:
                draw_label(frame, "MOVE " + hint.upper(),
                           (20, 85), 0.7, (0, 200, 255), 2)
        elif calib is None and not latest_hand_result:
            draw_label(frame, "HAND NOT IN FRAME - show your hand",
                       (20, 85), 0.7, (0, 0, 255), 2)
        elif calib is None and latest_hand_result is not None and \
                not latest_hand_result.hand_landmarks:
            draw_label(frame, "HAND NOT IN FRAME - show your hand",
                       (20, 85), 0.7, (0, 0, 255), 2)

        if calib is None and frame_now - last_click < 0.6:
            status = "CLICK"
        if dark_frames >= DARK_FRAMES:
            status = "CAMERA BLOCKED"
            draw_label(frame, "Allow camera in " + CAMERA_HINT,
                       (20, 85), 0.6, (0, 0, 255), 2)
            if not warned_dark:
                print("The camera is sending black frames. Allow camera access for "
                      "your terminal app in " + CAMERA_HINT + ", then quit and reopen it.")
                warned_dark = True

        draw_label(frame, status, (20, 40), 0.8, (0, 255, 255), 2)
        draw_label(frame,
                   f"{mode.upper()} pinch {pinch:.2f} OK{int(ok_guard)} | "
                   f"cam {camera_fps:.0f} hand {hand_fps:.0f} fps | "
                   f"lag {result_age_ms:.0f}ms",
                   (20, frame_h - 20), 0.45, (200, 200, 0), 1)
        cv2.imshow("Lazy Mode (q quit, c recalibrate)", frame)
        key = cv2.waitKey(1) & 0xFF
        if key == ord("q"):
            print("Stopped: you pressed q.")
            break
        if key == ord("c"):
            calib = new_calibration()
            box = None
            mode = "idle"
            status = "CALIBRATE"
            move_anchor_hand = None
            move_anchor_cursor = None
            frozen_point = None
            pinch_armed = False
            pinch_ready = False
            pinch_close_since = None
            pinch_release_since = None
            open_candidate_since = None
            scroll_center = None
            scroll_active = False
            filter_x.reset()
            filter_y.reset()
            print("Recalibrating with open-palm relative control.")

    camera.release()
    cv2.destroyAllWindows()
    hands.close()
    if face is not None:
        face.close()


if __name__ == "__main__":
    main()
