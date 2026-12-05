"""Peace-sign scrolling plus automatic AI action suggestions.

Gestures:
- Show a peace sign (index and middle fingers extended, ring and pinky folded)
  to enable scrolling.
- Move the hand above its starting line to scroll up, below it to scroll down.
- Point with the index finger left, right, up, or down to run the mapping for
  that direction in gestures.json. Site rules override app rules, which
  override the default rules.
- With two hands: two_palms, clap, pinch_apart, and pinch_together are
  available as mappable gestures.
- Two fists triggers create_profile by default: AI writes an app profile and a
  website profile, then they merge at lookup time.
- Show all five fingers briefly with one hand to force an AI rescan.
- Anything else, including no hand, does nothing.

AI helper:
- A background thread reads the current frontmost window through Apple's
  Accessibility API and asks the OpenCode chat model for quick useful actions.
- Suggestions refresh automatically and can be refreshed with r.
- Briefly show an open hand with all five fingers to force an immediate AI
  rescan without waiting for the interval.
- Suggestions are displayed in the side panel.

Run:
    export OPENCODE_API_KEY=...
    uv run lazy_assist.py

Options:
    uv run lazy_assist.py --suggest-every 15
    uv run lazy_assist.py --delay 5

Point-gesture actions live in gestures.json. Edit that file while the app is
running and the next gesture reloads it. Lookup order is site, then app/bundle,
then default.
"""

import argparse
import math
import os
import queue
import threading
import time

# MediaPipe/LiteRT are noisy at startup; these do not affect recognition.
os.environ.setdefault("GLOG_minloglevel", "2")
os.environ.setdefault("TF_CPP_MIN_LOG_LEVEL", "2")
os.environ.setdefault("OPENCV_LOG_LEVEL", "ERROR")

import cv2
import mediapipe as mp
import numpy as np
from AppKit import NSWorkspace
from mediapipe.tasks import python as mp_tasks
from mediapipe.tasks.python import vision

import screen_actions
from gesture_profiles import (
    GestureProfiles,
    execute_action,
    focused_url,
)
from profile_ai import ProfileCreator
from lazy_mode import (
    PINCH_OPEN,
    SCROLL_ARM,
    SCROLL_DEADZONE,
    download_models,
    draw_label,
    draw_points,
    extended_fingers,
    is_fist,
    is_two_finger,
    open_camera,
    pinch_ratio,
    scroll_wheel,
    update_rate_scroll,
)

GESTURE_HOLD = 0.18
PANEL_WIDTH = 390
PANEL_COLOR = (24, 24, 28)
WHITE = (238, 238, 238)
MUTED = (165, 165, 170)
CYAN = (220, 220, 40)
GREEN = (80, 220, 100)
AMBER = (40, 190, 245)
RED = (70, 70, 240)


def is_five(landmarks):
    """All four fingers extended plus a reasonably straight thumb."""
    if landmarks is None:
        return False
    fingers = extended_fingers(landmarks, 640, 480)
    if not all(fingers.values()):
        return False
    mcp, joint, tip = landmarks[2], landmarks[3], landmarks[4]
    first = (mcp.x - joint.x, mcp.y - joint.y)
    second = (tip.x - joint.x, tip.y - joint.y)
    lengths = math.hypot(*first) * math.hypot(*second)
    if lengths <= 1e-9:
        return False
    cosine = max(min(
        (first[0] * second[0] + first[1] * second[1]) / lengths, 1.0), -1.0)
    angle = math.degrees(math.acos(cosine))
    return angle >= 145.0


def pointing_direction(landmarks, width, height):
    """Return point_left/right/up/down for an index-finger-only pose."""
    if landmarks is None:
        return None
    fingers = extended_fingers(landmarks, width, height)
    if not fingers["index"] or fingers["middle"] or \
            fingers["ring"] or fingers["pinky"]:
        return None

    mcp, tip = landmarks[5], landmarks[8]
    dx = (tip.x - mcp.x) * width
    dy = (tip.y - mcp.y) * height
    length = math.hypot(dx, dy)
    hand_size = math.hypot(
        (landmarks[0].x - landmarks[9].x) * width,
        (landmarks[0].y - landmarks[9].y) * height,
    )
    if hand_size <= 1e-6 or length / hand_size < 0.55:
        return None

    if abs(dx) > abs(dy) * 1.2:
        return "point_right" if dx > 0 else "point_left"
    if abs(dy) > abs(dx) * 1.2:
        return "point_down" if dy > 0 else "point_up"
    return None


def gesture_target(planner):
    """Resolve the app and URL a gesture should act on."""
    frontmost = NSWorkspace.sharedWorkspace().frontmostApplication()
    if frontmost is not None and frontmost.processIdentifier() != os.getpid():
        pid = frontmost.processIdentifier()
        app_name = frontmost.localizedName() or "Unknown app"
        bundle_id = frontmost.bundleIdentifier()
    else:
        screen = None
        if planner is not None:
            screen = planner.snapshot()["screen"]
        if not screen:
            return None
        pid = screen["pid"]
        app_name = screen["app"]
        bundle_id = screen.get("bundle_id")

    try:
        url = focused_url(pid)
    except Exception:
        url = None
    return {
        "pid": pid,
        "app": app_name,
        "bundle_id": bundle_id,
        "url": url,
    }


def hand_size(landmarks, width, height):
    return math.hypot(
        (landmarks[0].x - landmarks[9].x) * width,
        (landmarks[0].y - landmarks[9].y) * height,
    )


def two_hand_gesture(hands, width, height):
    """Recognize stable two-hand poses and their relative distance."""
    if len(hands) != 2:
        return None
    first, second = hands
    scale = (hand_size(first, width, height) +
             hand_size(second, width, height)) / 2.0
    if scale <= 1e-6:
        return None
    separation = math.hypot(
        (first[8].x - second[8].x) * width,
        (first[8].y - second[8].y) * height,
    ) / scale

    pinching = [
        pinch_ratio(hand, width, height) < PINCH_OPEN
        for hand in hands
    ]
    palms = [
        all(extended_fingers(hand, width, height).values())
        for hand in hands
    ]
    fists = [is_fist(hand, width, height) for hand in hands]

    if all(fists):
        return "two_fists"
    if all(pinching):
        return "pinch_together" if separation <= 1.6 else "pinch_apart"
    if all(palms):
        return "clap" if separation <= 1.6 else "two_palms"
    return None


def run_gesture(gesture, planner, profiles, profile_creator=None):
    target = gesture_target(planner)
    if target is None:
        return f"{gesture}: no target app"
    spec = profiles.resolve(
        gesture, target["app"], target["bundle_id"], target["url"])
    if spec is None:
        return f"{gesture}: no mapping for {target['app']}"
    if spec == "create_profile":
        if profile_creator is None:
            return "create_profile: AI is not configured"
        _, message = profile_creator.start(target)
        return message
    try:
        ok, detail = execute_action(spec, target["pid"])
    except Exception as error:
        ok, detail = False, str(error)
    if ok and planner is not None:
        planner.refresh_soon()
    return f"{gesture}: {detail}"


def wrap_text(text, limit=44):
    words = str(text).split()
    lines = []
    line = ""
    for word in words:
        candidate = word if not line else line + " " + word
        if len(candidate) <= limit:
            line = candidate
        else:
            if line:
                lines.append(line)
            line = word
    if line:
        lines.append(line)
    return lines


class SuggestionPlanner(threading.Thread):
    """Poll the current window and keep an AI suggestion plan ready."""

    def __init__(self, args, api_key, stop_event):
        super().__init__(daemon=True)
        self.args = args
        self.api_key = api_key
        self.stop_event = stop_event
        self.wake_event = threading.Event()
        self.lock = threading.Lock()
        self.status = "Waiting to read the screen…"
        self.screen = None
        self.plan = None
        self.error = None

    def snapshot(self):
        with self.lock:
            return {
                "status": self.status,
                "screen": self.screen,
                "plan": self.plan,
                "error": self.error,
            }

    def refresh_soon(self):
        self.wake_event.set()

    def set_state(self, status=None, screen=None, plan=None, error=None):
        with self.lock:
            if status is not None:
                self.status = status
            if screen is not None:
                self.screen = screen
            if plan is not None:
                self.plan = plan
            self.error = error

    def run(self):
        if self.stop_event.wait(self.args.delay):
            return
        while not self.stop_event.is_set():
            self.refresh()
            self.wake_event.wait(max(self.args.suggest_every, 1))
            self.wake_event.clear()

    def refresh(self):
        frontmost = NSWorkspace.sharedWorkspace().frontmostApplication()
        if frontmost is None:
            self.set_state("No frontmost app", error=None)
            return
        if frontmost.processIdentifier() == os.getpid():
            self.set_state("Switch to an app for suggestions", error=None)
            return

        self.set_state(
            f"Planning for {frontmost.localizedName() or 'app'}…", error=None)
        try:
            screen = screen_actions.capture_screen(
                0,
                self.args.max_depth,
                self.args.max_nodes,
                self.args.max_candidates,
                self.args.max_text,
            )
            response = screen_actions.request_plan(
                screen, self.api_key, self.args.model, self.args.endpoint)
            plan = screen_actions.parse_plan(response, screen)
            self.set_state(
                status=f"{screen['app']} · {len(plan['actions'])} suggestions",
                screen=screen,
                plan=plan,
                error=None,
            )
            print(f"\n[AI] {screen['app']} — {screen['window']}")
            if plan["summary"]:
                print(plan["summary"])
            for index, action in enumerate(plan["actions"], 1):
                detail = f" — {action['detail']}" if action["detail"] else ""
                print(f"  {index}. {action['label']}{detail}")
        except SystemExit as error:
            self.set_state(status="AI suggestions unavailable", error=str(error))
            print(f"[AI] unavailable: {error}")
        except Exception as error:
            self.set_state(status="AI suggestion error", error=str(error))
            print(f"[AI] error: {error}")


def draw_ai_panel(canvas, x0, height, planner, profile_creator=None):
    cv2.rectangle(canvas, (x0, 0), (canvas.shape[1], height), PANEL_COLOR, -1)
    x = x0 + 18
    y = 32
    cv2.putText(canvas, "AI QUICK ACTIONS", (x, y),
                cv2.FONT_HERSHEY_SIMPLEX, 0.62, CYAN, 1, cv2.LINE_AA)
    y += 30
    if planner is None:
        cv2.putText(canvas, "OPENCODE_API_KEY not set", (x, y),
                    cv2.FONT_HERSHEY_SIMPLEX, 0.45, AMBER, 1, cv2.LINE_AA)
        cv2.putText(canvas, "Gesture scrolling still works", (x, y + 22),
                    cv2.FONT_HERSHEY_SIMPLEX, 0.42, MUTED, 1, cv2.LINE_AA)
        cv2.putText(canvas, "q quit", (x, height - 18),
                    cv2.FONT_HERSHEY_SIMPLEX, 0.45, MUTED, 1, cv2.LINE_AA)
        return

    state = planner.snapshot()
    screen = state["screen"]
    plan = state["plan"]
    if screen is not None:
        for line in wrap_text(f"{screen['app']} — {screen['window']}", 45)[:2]:
            cv2.putText(canvas, line, (x, y),
                        cv2.FONT_HERSHEY_SIMPLEX, 0.43, MUTED, 1, cv2.LINE_AA)
            y += 19
        y += 4
    if plan is not None:
        if plan["summary"]:
            for line in wrap_text(plan["summary"], 45)[:2]:
                cv2.putText(canvas, line, (x, y),
                            cv2.FONT_HERSHEY_SIMPLEX, 0.43, WHITE, 1, cv2.LINE_AA)
                y += 19
            y += 8
        for index, action in enumerate(plan["actions"][:7], 1):
            if y > height - 55:
                break
            cv2.putText(canvas, f"{index}. {action['label']}", (x, y),
                        cv2.FONT_HERSHEY_SIMPLEX, 0.5, GREEN, 1, cv2.LINE_AA)
            y += 20
            if action["detail"]:
                for line in wrap_text(action["detail"], 48)[:2]:
                    cv2.putText(canvas, line, (x + 16, y),
                                cv2.FONT_HERSHEY_SIMPLEX, 0.38, MUTED,
                                1, cv2.LINE_AA)
                    y += 16
            y += 7
    else:
        for line in wrap_text(state["status"], 45)[:3]:
            cv2.putText(canvas, line, (x, y),
                        cv2.FONT_HERSHEY_SIMPLEX, 0.45, AMBER, 1, cv2.LINE_AA)
            y += 19
        if state["error"]:
            for line in wrap_text(state["error"], 47)[:5]:
                cv2.putText(canvas, line, (x, y),
                            cv2.FONT_HERSHEY_SIMPLEX, 0.38, RED, 1, cv2.LINE_AA)
                y += 17

    if profile_creator is not None:
        profile_state = profile_creator.snapshot()
        if profile_state["status"] != "Idle":
            color = GREEN if "saved" in profile_state["status"] else AMBER
            if "failed" in profile_state["status"].lower():
                color = RED
            for offset, line in enumerate(
                    wrap_text(profile_state["status"], 46)[:2]):
                cv2.putText(canvas, line, (x, height - 57 + offset * 17),
                            cv2.FONT_HERSHEY_SIMPLEX, 0.38, color,
                            1, cv2.LINE_AA)

    footer = "r refresh AI   q quit"
    cv2.putText(canvas, footer, (x, height - 18),
                cv2.FONT_HERSHEY_SIMPLEX, 0.45, MUTED, 1, cv2.LINE_AA)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", default=screen_actions.DEFAULT_MODEL,
                        help=f"chat model ID (default: {screen_actions.DEFAULT_MODEL})")
    parser.add_argument("--endpoint", default=screen_actions.DEFAULT_ENDPOINT,
                        help="OpenAI-compatible chat-completions endpoint")
    parser.add_argument("--delay", type=float, default=3.0,
                        help="seconds before the first suggestion scan (default: 3)")
    parser.add_argument("--suggest-every", type=float, default=20.0,
                        help="seconds between suggestion scans (default: 20)")
    parser.add_argument(
        "--gestures",
        default=os.path.join(os.path.dirname(os.path.abspath(__file__)),
                             "gestures.json"),
        help="gesture mapping file (default: gestures.json)",
    )
    parser.add_argument("--max-depth", type=int, default=22,
                        help="maximum accessibility-tree depth (default: 22)")
    parser.add_argument("--max-nodes", type=int, default=2000,
                        help="maximum accessibility nodes to visit (default: 2000)")
    parser.add_argument("--max-candidates", type=int, default=80,
                        help="maximum visible controls per scan (default: 80)")
    parser.add_argument("--max-text", type=int, default=50,
                        help="maximum visible text snippets per scan (default: 50)")
    args = parser.parse_args()
    if args.delay < 0 or args.suggest_every <= 0 or args.max_depth < 0 or \
            args.max_nodes < 1 or args.max_candidates < 1 or args.max_text < 1:
        parser.error("limits must be positive; delay/depth must be >= 0")

    profiles = GestureProfiles(args.gestures)
    download_models()
    stop_event = threading.Event()
    api_key = os.environ.get("OPENCODE_API_KEY")
    planner = None
    profile_creator = None
    if api_key:
        planner = SuggestionPlanner(args, api_key, stop_event)
        planner.start()
        profile_creator = ProfileCreator(
            profiles.path,
            api_key,
            args.model,
            args.endpoint,
            args,
            on_complete=planner.refresh_soon,
        )
    else:
        print("OPENCODE_API_KEY is not set; running with gesture scrolling only.")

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
            base_options=mp_tasks.BaseOptions(
                model_asset_path="hand_landmarker.task"),
            running_mode=vision.RunningMode.LIVE_STREAM,
            num_hands=2,
            result_callback=on_hand_result,
        )
    )

    camera = open_camera()
    if camera is None:
        hands.close()
        raise SystemExit(
            "No camera opened. Allow camera access for your terminal app.")

    start = time.monotonic()
    last_ms = -1
    last_processed_ms = -1
    last_scroll_at = start
    latest_hand_result = None
    status = "PEACE SIGN TO SCROLL"
    scroll_center = None
    scroll_hold = start
    scroll_accum = 0.0
    scroll_offset = 0.0
    five_active = False
    five_flash_until = 0.0
    point_candidate = None
    point_since = 0.0
    point_fired = False
    two_candidate = None
    two_since = 0.0
    two_fired = False
    gesture_message = ""
    gesture_flash_until = 0.0
    camera_fps = 0.0
    camera_count = 0
    camera_fps_start = start

    try:
        while not stop_event.is_set():
            ok, frame = camera.read()
            if not ok:
                time.sleep(0.03)
                continue
            frame = cv2.flip(frame, 1)
            image = mp.Image(
                image_format=mp.ImageFormat.SRGB,
                data=cv2.cvtColor(frame, cv2.COLOR_BGR2RGB),
            )
            frame_now = time.monotonic()
            ms = max(int((frame_now - start) * 1000), last_ms + 1)
            last_ms = ms
            hands.detect_async(image, ms)

            camera_count += 1
            if frame_now - camera_fps_start >= 1.0:
                camera_fps = camera_count / (frame_now - camera_fps_start)
                camera_count, camera_fps_start = 0, frame_now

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
                now = time.monotonic()
                frame_h, frame_w = frame.shape[:2]
                hands_list = hand_result.hand_landmarks or []
                single_hand = len(hands_list) == 1
                landmarks = hands_list[0] if single_hand else None

                peace = single_hand and \
                    is_two_finger(landmarks, frame_w, frame_h)
                five = single_hand and is_five(landmarks)

                if five and not five_active:
                    five_flash_until = now + 1.5
                    if planner is not None:
                        planner.refresh_soon()
                five_active = five

                if single_hand:
                    two_candidate = None
                    two_since = 0.0
                    two_fired = False

                    point = None if peace or five else \
                        pointing_direction(landmarks, frame_w, frame_h)
                    if point is None:
                        point_candidate = None
                        point_since = 0.0
                        point_fired = False
                    else:
                        if point != point_candidate:
                            point_candidate = point
                            point_since = now
                            point_fired = False
                        elif not point_fired and \
                                now - point_since >= GESTURE_HOLD:
                            gesture_message = run_gesture(
                                point, planner, profiles, profile_creator)
                            point_fired = True
                            gesture_flash_until = now + 2.0

                    if not peace:
                        scroll_center = None
                        scroll_accum = 0.0
                        scroll_offset = 0.0
                        status = "PEACE SIGN TO SCROLL"
                        last_scroll_at = now
                    else:
                        hand_y = landmarks[9].y
                        if scroll_center is None:
                            scroll_center = hand_y
                            scroll_hold = now
                            scroll_accum = 0.0
                            scroll_offset = 0.0
                            last_scroll_at = now
                            status = "PEACE: SCROLL READY"
                        elif now - scroll_hold < SCROLL_ARM:
                            scroll_center = hand_y
                            last_scroll_at = now
                            status = "PEACE: SCROLL READY"
                        else:
                            dt = min(max(now - last_scroll_at, 0.001), 0.25)
                            last_scroll_at = now
                            scroll_offset = scroll_center - hand_y
                            steps, scroll_accum = update_rate_scroll(
                                scroll_offset, dt, scroll_accum)
                            if steps:
                                scroll_wheel(steps)
                            if abs(scroll_offset) <= SCROLL_DEADZONE:
                                status = "PEACE: MOVE UP OR DOWN"
                            elif scroll_offset > 0:
                                status = "SCROLL UP"
                            else:
                                status = "SCROLL DOWN"

                    if point is not None:
                        status = point.replace("_", " ").upper()
                else:
                    point_candidate = None
                    point_since = 0.0
                    point_fired = False
                    scroll_center = None
                    scroll_accum = 0.0
                    scroll_offset = 0.0
                    last_scroll_at = now

                    two = two_hand_gesture(
                        hands_list, frame_w, frame_h) if hands_list else None
                    if two is None:
                        two_candidate = None
                        two_since = 0.0
                        two_fired = False
                        status = ("NO HAND" if not hands_list
                                  else "TWO HANDS DETECTED")
                    else:
                        if two != two_candidate:
                            two_candidate = two
                            two_since = now
                            two_fired = False
                        elif not two_fired and now - two_since >= GESTURE_HOLD:
                            gesture_message = run_gesture(
                                two, planner, profiles, profile_creator)
                            two_fired = True
                            gesture_flash_until = now + 2.0
                        status = two.replace("_", " ").upper()

            frame_h, frame_w = frame.shape[:2]
            if latest_hand_result and latest_hand_result.hand_landmarks:
                for hand in latest_hand_result.hand_landmarks:
                    draw_points(frame, hand, (0, 255, 0), 4)

            if scroll_center is not None:
                center_y = int(scroll_center * frame_h)
                top = int((scroll_center - SCROLL_DEADZONE) * frame_h)
                bottom = int((scroll_center + SCROLL_DEADZONE) * frame_h)
                cv2.line(frame, (0, center_y), (frame_w, center_y), CYAN, 1)
                cv2.rectangle(frame, (0, top), (frame_w, bottom),
                              (0, 140, 180), 1)

            draw_label(frame, status, (20, 40),
                       0.8, CYAN if "SCROLL" in status else AMBER, 2)
            if time.monotonic() < five_flash_until:
                draw_label(frame, "5: AI RESCAN REQUESTED", (20, 78),
                           0.62, GREEN, 2)
            if time.monotonic() < gesture_flash_until:
                draw_label(frame, gesture_message.upper(), (20, 112),
                           0.5, WHITE, 1)
            draw_label(
                frame,
                f"cam {camera_fps:.0f} fps | peace: scroll | "
                "point/two-hand: action | 5: AI refresh",
                (20, frame_h - 18), 0.42, (190, 190, 70), 1,
            )

            canvas = np.zeros(
                (frame_h, frame_w + PANEL_WIDTH, 3), dtype=np.uint8)
            canvas[:, :frame_w] = frame
            draw_ai_panel(canvas, frame_w, frame_h, planner, profile_creator)
            cv2.imshow("Lazy Assist (peace = scroll, r AI, q quit)", canvas)
            key = cv2.waitKey(1) & 0xFF
            if key == ord("q"):
                stop_event.set()
                break
            if key == ord("r") and planner is not None:
                planner.refresh_soon()
    finally:
        stop_event.set()
        camera.release()
        cv2.destroyAllWindows()
        hands.close()


if __name__ == "__main__":
    main()
