"""Plan and run quick actions for the current macOS window with an LLM.

The script reads the frontmost window through Apple's Accessibility API, sends
only its visible controls and text to an OpenCode chat model, and displays the
model's suggested actions. With --press, choosing an action performs it and
immediately asks the model for a fresh set of actions.

Setup:
    export OPENCODE_API_KEY=...
    uv run screen_actions.py --delay 3 --press

Useful options:
    uv run screen_actions.py --model deepseek-v4.1-flash
    uv run screen_actions.py --max-candidates 80
    uv run screen_actions.py --no-interactive

Accessibility data can include private on-screen text. The visible text and
control labels are sent to OpenCode.
"""

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request
import uuid

import Quartz
from AppKit import (
    NSApplicationActivateIgnoringOtherApps,
    NSRunningApplication,
    NSWorkspace,
)
from ApplicationServices import (
    AXUIElementCopyActionNames,
    AXUIElementCreateApplication,
    AXUIElementPerformAction,
    AXUIElementSetAttributeValue,
    AXValueGetValue,
    kAXChildrenAttribute,
    kAXDescriptionAttribute,
    kAXEnabledAttribute,
    kAXErrorSuccess,
    kAXFocusedWindowAttribute,
    kAXHiddenAttribute,
    kAXPositionAttribute,
    kAXRoleAttribute,
    kAXSizeAttribute,
    kAXSubroleAttribute,
    kAXTitleAttribute,
    kAXURLAttribute,
    kAXValueAttribute,
    kAXValueTypeCGPoint,
    kAXValueTypeCGSize,
    kAXVisibleChildrenAttribute,
    kAXWindowsAttribute,
)

from accessibility_explorer import attribute, children, require_accessibility

DEFAULT_ENDPOINT = (
    "https://opencode.ai/inference/go/openai/v1/chat/completions")
DEFAULT_MODEL = os.environ.get("SCREEN_ACTIONS_MODEL", "deepseek-v4.1-flash")
USER_AGENT = "screen-actions/1.0"
SESSION_ID = (
    os.environ.get("SCREEN_ACTIONS_SESSION")
    or f"screen-actions-{uuid.uuid4().hex[:12]}"
)

INTERACTIVE_ROLES = {
    "AXButton", "AXCheckBox", "AXComboBox", "AXLink", "AXMenuButton",
    "AXMenuItem", "AXPopUpButton", "AXRadioButton", "AXSwitch",
    "AXTextArea", "AXTextField", "AXToggle",
}
IGNORED_ROLES = {
    "AXScrollArea", "AXWebArea", "AXScrollBar", "AXSplitter",
    "AXValueIndicator", "AXWindow", "AXToolbar", "AXGroup",
    "AXSplitGroup", "AXTabGroup",
}
SUBROLE_LABELS = {
    "AXCloseButton": "Close",
    "AXMinimizeButton": "Minimize",
    "AXFullScreenButton": "Full Screen",
    "AXIncrementArrow": "Increment",
    "AXDecrementArrow": "Decrement",
}

SYSTEM_PROMPT = """You plan quick actions for a hands-free desktop menu.

You receive a snapshot of the frontmost macOS window: its app, window title,
URLs, visible text snippets, and controls together with the exact Accessibility
actions each control supports.

Choose 4 to 8 genuinely useful actions for the current screen. Prefer actions
that help someone navigate or act immediately without hunting through the UI.
Examples of the kind of judgment required:
- a browser: search, reload, new tab, back, close, or useful page controls
- a terminal: focus the input or close the window
- a media site: search, play/pause, or a prominent page action

Rules:
- Use ONLY element_id values present in the controls list.
- Use ONLY action values listed for that control.
- Every action must contain element_id, action, label, and detail.
- CLICK is a real action meaning click the center of that control.
- Do not propose scrolling; a separate gesture controls scrolling.
- Do not invent IDs, actions, or controls.
- Keep labels short and human, ideally 1 to 3 words.
- Keep details under 12 words.
- Order actions by usefulness on this exact screen.
- Do not repeat the same action.
- If no useful actions exist, return an empty actions list.

Return only valid JSON with this shape:
{
  "summary": "one short sentence about the current screen",
  "actions": [
    {
      "label": "Search",
      "detail": "Focus the address bar",
      "element_id": 12,
      "action": "AXPress"
    }
  ]
}
"""


def clipped(value, limit=180):
    text = " ".join(str(value).split())
    return text if len(text) <= limit else text[:limit] + "…"


def action_names(element):
    try:
        error, actions = AXUIElementCopyActionNames(element, None)
        if error != kAXErrorSuccess or not actions:
            return []
        return [str(action) for action in actions]
    except Exception:
        return []


def element_frame(element):
    try:
        position = attribute(element, kAXPositionAttribute)
        size = attribute(element, kAXSizeAttribute)
        if position is None or size is None:
            return None
        point_ok, point = AXValueGetValue(
            position, kAXValueTypeCGPoint, None)
        size_ok, dimensions = AXValueGetValue(
            size, kAXValueTypeCGSize, None)
        if not point_ok or not size_ok:
            return None
        return (float(point.x), float(point.y),
                float(dimensions.width), float(dimensions.height))
    except Exception:
        return None


def intersects(a, b):
    ax, ay, aw, ah = a
    bx, by, bw, bh = b
    return aw > 0 and ah > 0 and ax < bx + bw and ax + aw > bx and \
        ay < by + bh and ay + ah > by


def frame_center(frame):
    x, y, width, height = frame
    return x + width / 2.0, y + height / 2.0


def element_label(role, subrole, title, description, value):
    for candidate in (title, description, value):
        if isinstance(candidate, str) and candidate.strip():
            return clipped(candidate)
    if subrole in SUBROLE_LABELS:
        return SUBROLE_LABELS[subrole]
    return clipped(role.removeprefix("AX") or "Control")


def context_label(role, title, description):
    for candidate in (title, description):
        if isinstance(candidate, str) and candidate.strip():
            return clipped(candidate, 60)
    if role in {"AXWebArea", "AXTabPanel", "AXTabGroup", "AXToolbar", "AXWindow"}:
        return clipped(role.removeprefix("AX"), 60)
    return None


class ScreenReader:
    """Collect visible text, URLs, and actionable controls."""

    def __init__(self, window_frame, max_depth, max_nodes, max_candidates,
                 max_text):
        self.window_frame = window_frame
        self.max_depth = max_depth
        self.max_nodes = max_nodes
        self.max_candidates = max_candidates
        self.max_text = max_text
        self.node_count = 0
        self.controls = []
        self.elements = {}
        self.texts = []
        self.text_seen = set()
        self.urls = []
        self.truncated = False

    def read(self, window):
        self.visit(window, 0, ())
        return self.controls

    def visit(self, element, depth, context):
        if self.node_count >= self.max_nodes or \
                len(self.controls) >= self.max_candidates:
            self.truncated = True
            return
        self.node_count += 1

        role = str(attribute(element, kAXRoleAttribute) or "UnknownRole")
        subrole = str(attribute(element, kAXSubroleAttribute) or "")
        title = attribute(element, kAXTitleAttribute)
        description = attribute(element, kAXDescriptionAttribute)
        value = attribute(element, kAXValueAttribute)
        frame = element_frame(element)
        if frame is not None and not intersects(frame, self.window_frame):
            return

        label = element_label(role, subrole, title, description, value)
        if role in {"AXStaticText", "AXHeading"} and label:
            key = label.casefold()
            if key not in self.text_seen and len(self.texts) < self.max_text:
                self.texts.append(clipped(label, 160))
                self.text_seen.add(key)

        if role == "AXWebArea":
            url = attribute(element, kAXURLAttribute)
            if url:
                url = str(url)
                if url not in self.urls:
                    self.urls.append(url)

        actions = action_names(element)
        enabled = attribute(element, kAXEnabledAttribute)
        eligible = role in INTERACTIVE_ROLES or bool(actions)
        if eligible and role not in IGNORED_ROLES and enabled is not False:
            supported = [action for action in actions
                         if action not in {"AXIncrement", "AXDecrement"}]
            if frame is not None:
                supported.append("CLICK")
            supported = list(dict.fromkeys(supported))
            if supported:
                nearest = context[-1] if context else "Window"
                control_id = len(self.controls)
                self.controls.append({
                    "id": control_id,
                    "label": label,
                    "role": role.removeprefix("AX"),
                    "near": clipped(nearest, 60),
                    "actions": supported,
                    "frame": frame,
                })
                self.elements[control_id] = element

        own_context = context_label(role, title, description)
        next_context = context + (own_context,) if own_context else context

        if depth >= self.max_depth:
            if attribute(element, kAXVisibleChildrenAttribute) or \
                    attribute(element, kAXChildrenAttribute):
                self.truncated = True
            return

        for child in children(element):
            if attribute(child, kAXHiddenAttribute) is True:
                continue
            self.visit(child, depth + 1, next_context)
            if self.node_count >= self.max_nodes or \
                    len(self.controls) >= self.max_candidates:
                self.truncated = True
                return


def request_firefox_accessibility(app):
    try:
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface", True)
        attribute(app, kAXRoleAttribute)
    except Exception:
        pass
    time.sleep(0.75)


def capture_screen(delay, max_depth, max_nodes, max_candidates, max_text,
                   target_pid=None):
    require_accessibility()
    if delay:
        print(f"Waiting {delay:g} seconds; switch to the app you want to inspect...",
              flush=True)
        time.sleep(delay)

    if target_pid is not None:
        frontmost = NSRunningApplication.runningApplicationWithProcessIdentifier_(
            target_pid)
        if frontmost is None:
            print("The selected app closed; using the current frontmost app.")
    else:
        frontmost = None
    if frontmost is None:
        frontmost = NSWorkspace.sharedWorkspace().frontmostApplication()
    if frontmost is None:
        raise SystemExit("Could not find a frontmost application.")

    pid = frontmost.processIdentifier()
    app = AXUIElementCreateApplication(pid)
    app_name = frontmost.localizedName() or "Unknown app"
    if frontmost.bundleIdentifier() == "org.mozilla.firefox":
        request_firefox_accessibility(app)

    window = attribute(app, kAXFocusedWindowAttribute)
    if window is None:
        windows = attribute(app, kAXWindowsAttribute) or []
        window = windows[0] if windows else None
    if window is None:
        raise SystemExit(f"{app_name} does not expose an accessible window.")

    window_title = str(attribute(window, kAXTitleAttribute) or "Untitled window")
    window_frame = element_frame(window)
    if window_frame is None:
        raise SystemExit("Could not read the window's screen position.")

    reader = ScreenReader(
        window_frame, max_depth, max_nodes, max_candidates, max_text)
    reader.read(window)
    if not reader.controls:
        # Firefox and freshly opened tabs can briefly expose an empty tree while
        # their accessibility engine finishes starting.
        time.sleep(0.6)
        reader = ScreenReader(
            window_frame, max_depth, max_nodes, max_candidates, max_text)
        reader.read(window)
    if not reader.controls:
        raise SystemExit("No visible actionable controls were found.")

    print(f"Captured {len(reader.controls)} visible control(s), "
          f"{len(reader.texts)} text snippet(s) from {app_name}.")
    if reader.truncated:
        print("Capture reached a local limit; the screen context was truncated.")
    return {
        "app": app_name,
        "bundle_id": frontmost.bundleIdentifier(),
        "pid": pid,
        "window": window_title,
        "urls": reader.urls[:3],
        "texts": reader.texts,
        "controls": reader.controls,
        "elements": reader.elements,
    }


def api_error_detail(error):
    try:
        raw = error.read().decode("utf-8", "replace")
        data = json.loads(raw)
        message = data.get("error", {}).get("message") or data.get("message")
        if message:
            return clipped(message, 600)
        return clipped(raw, 600)
    except Exception:
        return clipped(str(error), 600)


def post_chat(api_key, model, endpoint, payload):
    body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    request = urllib.request.Request(
        endpoint,
        data=body,
        headers={
            "Authorization": f"Bearer {api_key}",
            "Content-Type": "application/json",
            "Accept": "application/json",
            "User-Agent": USER_AGENT,
            "x-opencode-session": SESSION_ID,
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=90) as response:
            return json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as error:
        raise RuntimeError(
            f"OpenCode returned HTTP {error.code}: {api_error_detail(error)}"
        ) from error
    except urllib.error.URLError as error:
        raise RuntimeError(
            f"Could not reach OpenCode: {error.reason}") from error


def request_plan(screen, api_key, model, endpoint, retry=False):
    context = {
        "app": screen["app"],
        "window": screen["window"],
        "urls": screen["urls"],
        "visible_text": screen["texts"],
        "controls": [
            {
                "id": control["id"],
                "label": control["label"],
                "role": control["role"],
                "near": control["near"],
                "actions": control["actions"],
            }
            for control in screen["controls"]
        ],
    }
    system_prompt = SYSTEM_PROMPT
    if retry:
        system_prompt += (
            "\nYour previous answer was invalid or incomplete. Return a shorter, "
            "strictly valid JSON object with no commentary."
        )
    payload = {
        "model": model,
        "messages": [
            {"role": "system", "content": system_prompt},
            {
                "role": "user",
                "content": json.dumps(context, ensure_ascii=False),
            },
        ],
        "temperature": 0.2,
        "max_tokens": 4096,
        "response_format": {"type": "json_object"},
    }
    try:
        return post_chat(api_key, model, endpoint, payload)
    except RuntimeError as error:
        if "HTTP 400" not in str(error):
            raise
        # Some OpenAI-compatible routes reject response_format. The prompt
        # already requires JSON, so retry without that optional parameter.
        payload.pop("response_format", None)
        return post_chat(api_key, model, endpoint, payload)


def parse_json_content(content):
    text = content.strip()
    if text.startswith("```"):
        lines = text.splitlines()
        if lines and lines[0].startswith("```"):
            lines = lines[1:]
        if lines and lines[-1].startswith("```"):
            lines = lines[:-1]
        text = "\n".join(lines).strip()
    start = text.find("{")
    end = text.rfind("}")
    if start >= 0 and end > start:
        text = text[start:end + 1]
    try:
        return json.loads(text)
    except json.JSONDecodeError:
        # Some models emit literal control characters inside strings.
        return json.loads(text, strict=False)


def normalize_action(requested, control):
    """Map model wording onto an action this control actually supports."""
    allowed = control["actions"]
    raw = str(requested or "").strip()
    if raw in allowed:
        return raw
    compact = "".join(
        character if character.isalnum() else "_"
        for character in raw.upper()).strip("_")
    compact = "_".join(part for part in compact.split("_") if part)
    aliases = {
        "CLICK": "CLICK",
        "TAP": "CLICK",
        "PRESS": "AXPress",
        "AXPRESS": "AXPress",
        "AX_OPEN": "AXOpen",
        "OPEN": "AXOpen",
        "AXCONFIRM": "AXConfirm",
        "CONFIRM": "AXConfirm",
        "AXPICK": "AXPick",
        "PICK": "AXPick",
        "AXSHOWMENU": "AXShowMenu",
        "SHOW_MENU": "AXShowMenu",
    }
    candidate = aliases.get(compact)
    if candidate in allowed:
        return candidate
    if candidate and candidate.startswith("AX") and "CLICK" in allowed:
        return "CLICK"
    if not raw:
        for preferred in ("AXPress", "CLICK", "AXOpen", "AXConfirm",
                          "AXPick", "AXShowMenu"):
            if preferred in allowed:
                return preferred
        return None
    # Models often say AXPress even when only a synthetic click is available.
    if compact.startswith("AX") and "CLICK" in allowed:
        return "CLICK"
    return None


def parse_element_id(value):
    if isinstance(value, int):
        return value
    match = None
    import re
    match = re.search(r"\d+", str(value))
    return int(match.group()) if match else None


def parse_plan(response, screen):
    try:
        content = response["choices"][0]["message"]["content"]
    except (KeyError, IndexError, TypeError):
        raise SystemExit("The model response did not contain message content.")
    if not isinstance(content, str) or not content.strip():
        raise SystemExit("The model returned no text.")
    try:
        raw = parse_json_content(content)
    except json.JSONDecodeError as error:
        raise SystemExit(f"The model did not return valid JSON: {error}")

    controls = screen["controls"]
    by_id = {control["id"]: control for control in controls}
    actions = []
    seen = set()
    for item in raw.get("actions", []):
        if not isinstance(item, dict):
            continue
        element_id = parse_element_id(item.get("element_id"))
        control = by_id.get(element_id)
        if control is None:
            wanted_label = str(item.get("label") or "").strip().casefold()
            if wanted_label:
                matches = [
                    candidate for candidate in controls
                    if candidate["label"].casefold() == wanted_label
                ]
                if len(matches) == 1:
                    control = matches[0]
                    element_id = control["id"]
        if control is None:
            continue
        action = normalize_action(item.get("action"), control)
        if action is None:
            continue
        key = (element_id, action)
        if key in seen:
            continue
        seen.add(key)
        label = clipped(item.get("label") or control["label"], 60)
        detail = clipped(item.get("detail") or "", 100)
        actions.append({
            "element_id": element_id,
            "action": action,
            "label": label,
            "detail": detail,
            "role": control["role"],
            "frame": control["frame"],
        })
        if len(actions) >= 10:
            break

    if not actions:
        raise SystemExit("The model returned no valid actions for this screen.")
    return {
        "summary": clipped(raw.get("summary") or "", 180),
        "actions": actions,
    }


def plan_screen(screen, api_key, model, endpoint):
    last_error = None
    for attempt in range(2):
        response = request_plan(
            screen, api_key, model, endpoint, retry=attempt > 0)
        try:
            return parse_plan(response, screen)
        except SystemExit as error:
            last_error = error
            if attempt == 0:
                print("[AI] Invalid model response; retrying once...")
    raise last_error


def print_plan(plan, screen):
    print(f"\n=== {screen['app']} — {screen['window']} ===")
    if plan["summary"]:
        print(plan["summary"])
    if screen["urls"]:
        print(screen["urls"][0])
    for index, action in enumerate(plan["actions"], 1):
        detail = f" — {action['detail']}" if action["detail"] else ""
        print(f"{index}. {action['label']}{detail}")


def needs_confirmation(action):
    text = f"{action['label']} {action['detail']}".casefold()
    return any(word in text for word in (
        "close", "delete", "remove", "send", "submit", "buy", "purchase",
        "pay", "quit", "discard", "confirm"))


def click_at(x, y):
    for event_type in (Quartz.kCGEventLeftMouseDown, Quartz.kCGEventLeftMouseUp):
        event = Quartz.CGEventCreateMouseEvent(
            None, event_type, (x, y), Quartz.kCGMouseButtonLeft)
        Quartz.CGEventPost(Quartz.kCGHIDEventTap, event)


def perform_action(action, element):
    if action["action"] == "CLICK" or action["frame"] is None:
        if action["frame"] is None:
            return False
        x, y = frame_center(action["frame"])
        click_at(x, y)
        return True
    return AXUIElementPerformAction(element, action["action"]) == kAXErrorSuccess


def browse_plan(screen, plan, args, api_key):
    while True:
        try:
            print_plan(plan, screen)
            prompt = "\nChoose an action by number or name"
            if args.press:
                prompt += ", Enter to press"
            prompt += ", r to rescan, q to quit: "
            raw = input(prompt).strip()
            if raw.casefold() in {"q", "quit", "exit"}:
                return
            if raw.casefold() in {"r", "refresh", "rescan"}:
                print("\nRescanning...")
                screen = capture_screen(
                    0, args.max_depth, args.max_nodes, args.max_candidates,
                    args.max_text, target_pid=screen["pid"])
                plan = plan_screen(screen, api_key, args.model, args.endpoint)
                continue

            action = None
            if raw.isdigit():
                index = int(raw) - 1
                if 0 <= index < len(plan["actions"]):
                    action = plan["actions"][index]
            else:
                query = raw.casefold()
                matches = [
                    item for item in plan["actions"]
                    if query and (
                        query == item["label"].casefold()
                        or query in item["label"].casefold())
                ]
                if len(matches) == 1:
                    action = matches[0]
                elif len(matches) > 1:
                    print("That matches more than one action.")
            if action is None:
                print("No matching action.")
                continue
            if not args.press:
                print("Actions are read-only; restart with --press to execute.")
                continue

            if needs_confirmation(action):
                answer = input(
                    f'Perform "{action["label"]}"? [y/N] ').strip()
                if answer.casefold() not in {"y", "yes"}:
                    continue

            target = NSRunningApplication.runningApplicationWithProcessIdentifier_(
                screen["pid"])
            if target is not None:
                target.activateWithOptions_(NSApplicationActivateIgnoringOtherApps)
                time.sleep(0.1)
            element = screen["elements"].get(action["element_id"])
            if element is None:
                print("That control is no longer available; rescanning.")
            elif perform_action(action, element):
                print(f'Performed "{action["label"]}".')
                time.sleep(0.9)
            else:
                print("The action failed; rescanning.")
            print("\nRescanning...")
            screen = capture_screen(
                0, args.max_depth, args.max_nodes, args.max_candidates,
                args.max_text, target_pid=screen["pid"])
            plan = plan_screen(screen, api_key, args.model, args.endpoint)
        except (EOFError, KeyboardInterrupt):
            print()
            return


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", default=DEFAULT_MODEL,
                        help=f"chat model ID (default: {DEFAULT_MODEL})")
    parser.add_argument("--endpoint", default=DEFAULT_ENDPOINT,
                        help="OpenAI-compatible chat-completions endpoint")
    parser.add_argument("--delay", type=float, default=3.0,
                        help="seconds to wait before capture (default: 3)")
    parser.add_argument("--max-depth", type=int, default=22,
                        help="maximum accessibility-tree depth (default: 22)")
    parser.add_argument("--max-nodes", type=int, default=2000,
                        help="maximum accessibility nodes to visit (default: 2000)")
    parser.add_argument("--max-candidates", type=int, default=80,
                        help="maximum visible controls to send (default: 80)")
    parser.add_argument("--max-text", type=int, default=50,
                        help="maximum visible text snippets to send (default: 50)")
    parser.add_argument("--press", action="store_true",
                        help="perform selected actions and refresh automatically")
    parser.add_argument("--no-interactive", action="store_true",
                        help="print the model's actions and exit")
    args = parser.parse_args()
    if args.delay < 0 or args.max_depth < 0 or args.max_nodes < 1 or \
            args.max_candidates < 1 or args.max_text < 1:
        parser.error("limits must be positive and delay/depth must be >= 0")

    api_key = os.environ.get("OPENCODE_API_KEY")
    if not api_key:
        raise SystemExit(
            "OPENCODE_API_KEY is not set. Create a key in the OpenCode "
            "Console and export it before running this script.")

    screen = capture_screen(
        args.delay, args.max_depth, args.max_nodes, args.max_candidates,
        args.max_text)
    plan = plan_screen(screen, api_key, args.model, args.endpoint)

    if args.no_interactive or not sys.stdin.isatty():
        print_plan(plan, screen)
    else:
        browse_plan(screen, plan, args, api_key)


if __name__ == "__main__":
    main()
