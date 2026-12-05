"""Build a hierarchical click menu from the frontmost macOS window using Jev.

Jev is a decision model, not a text generator. This script:
1. reads visible clickable elements from the macOS Accessibility tree;
2. asks Jev whether each control is a main item, belongs under its visible
   container, or should be ignored, plus how important it is;
3. builds categories from those decisions using the controls' real labels;
4. lets you browse them in the terminal.

Only controls whose Accessibility frame intersects the frontmost window are
sent. Payloads contain just each control's label, role, and nearest container.
Use r in the menu to rescan. With --press, selecting an action performs it and
the menu refreshes automatically.

Setup:
    export OPENCODE_API_KEY=...
    uv run jev_menu.py --delay 3

Useful options:
    uv run jev_menu.py --delay 3 --press
    uv run jev_menu.py --delay 3 --model jev-1.13-free --route go
    uv run jev_menu.py --delay 3 --save menu.json
    uv run jev_menu.py --load menu.json

The accessibility tree can contain private on-screen text. Only visible
clickable labels, roles, and nearby container labels are sent to OpenCode/Jev.
"""

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request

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
    kAXValueAttribute,
    kAXValueTypeCGPoint,
    kAXValueTypeCGSize,
    kAXVisibleChildrenAttribute,
    kAXWindowsAttribute,
)

from accessibility_explorer import attribute, children, require_accessibility

MODEL = "jev-1.14"
USER_AGENT = "opencode/2.4.3"
ENDPOINTS = {
    "console": "https://opencode.ai/inference/systemone/v1/systemone",
    "go": "https://opencode.ai/inference/go/systemone/v1/systemone",
}

# The menu names come from the actual controls and their visible containers.
# Jev only decides placement and importance, so no app-specific categories live
# in this file.
LEVEL_CRITERIA = {
    "main": "A primary control that deserves its own top-level menu item.",
    "grouped": "A useful action that belongs under its visible container.",
    "ignore": "Structural, duplicate, disabled, or not useful.",
}
IMPORTANCE_CRITERIA = ["Low", "Useful", "Primary"]
SUBROLE_LABELS = {
    "AXCloseButton": "Close",
    "AXMinimizeButton": "Minimize",
    "AXFullScreenButton": "Full Screen",
    "AXIncrementArrow": "Increment",
    "AXDecrementArrow": "Decrement",
}

CLICKABLE_ROLES = {
    "AXButton", "AXCheckBox", "AXComboBox", "AXLink", "AXMenuButton",
    "AXMenuItem", "AXPopUpButton", "AXRadioButton", "AXSwitch",
    "AXTextArea", "AXTextField", "AXToggle",
}
CLICK_ACTIONS = {"AXPress", "AXOpen", "AXConfirm", "AXPick"}
IGNORED_ROLES = {
    "AXScrollBar", "AXSplitter", "AXValueIndicator", "AXWindow",
    "AXScrollArea", "AXToolbar",
}


def clipped(value, limit=180):
    """Return a compact string for JSON and terminal output."""
    text = " ".join(str(value).split())
    return text if len(text) <= limit else text[:limit] + "…"


def action_names(element):
    error, actions = AXUIElementCopyActionNames(element, None)
    if error != kAXErrorSuccess or not actions:
        return []
    return [str(action) for action in actions]


def element_label(role, subrole, title, description, value):
    for candidate in (title, description, value):
        if isinstance(candidate, str) and candidate.strip():
            return clipped(candidate)
    if subrole in SUBROLE_LABELS:
        return SUBROLE_LABELS[subrole]
    return clipped(role.removeprefix("AX") or "Unknown")


def context_label(role, title, description):
    """A short breadcrumb component for an ancestor container."""
    for candidate in (title, description):
        if isinstance(candidate, str) and candidate.strip():
            return clipped(candidate, 60)
    if role in {"AXWebArea", "AXTabPanel", "AXTabGroup", "AXToolbar", "AXWindow"}:
        return clipped(role.removeprefix("AX"), 60)
    return None


def element_frame(element):
    """Return the element's (x, y, width, height), or None if unavailable."""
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
    except (AttributeError, TypeError, ValueError):
        return None


def intersects(a, b):
    """Whether two (x, y, width, height) rectangles overlap."""
    ax, ay, aw, ah = a
    bx, by, bw, bh = b
    return aw > 0 and ah > 0 and ax < bx + bw and ax + aw > bx and \
        ay < by + bh and ay + ah > by


class ScreenReader:
    """Collect clickable controls and a small breadcrumb for each one."""

    def __init__(self, max_depth, max_nodes, max_candidates, window_frame=None):
        self.max_depth = max_depth
        self.max_nodes = max_nodes
        self.max_candidates = max_candidates
        self.window_frame = window_frame
        self.node_count = 0
        self.candidates = []
        self.elements = {}
        self.truncated = False

    def read(self, root):
        self.visit(root, 0, ())
        return self.candidates

    def visit(self, element, depth, context):
        if self.node_count >= self.max_nodes or \
                len(self.candidates) >= self.max_candidates:
            self.truncated = True
            return
        self.node_count += 1

        role = str(attribute(element, kAXRoleAttribute) or "UnknownRole")
        subrole = str(attribute(element, kAXSubroleAttribute) or "")
        title = attribute(element, kAXTitleAttribute)
        description = attribute(element, kAXDescriptionAttribute)
        value = attribute(element, kAXValueAttribute)
        actions = action_names(element)
        enabled = attribute(element, kAXEnabledAttribute)

        visible_actions = [action for action in actions if action in CLICK_ACTIONS]
        eligible = role in CLICKABLE_ROLES or bool(visible_actions)
        if eligible and role not in IGNORED_ROLES and enabled is not False:
            frame = element_frame(element)
            on_screen = self.window_frame is None or frame is None or \
                intersects(frame, self.window_frame)
            label = element_label(role, subrole, title, description, value)
            if label and on_screen:
                nearest = context[-1] if context else "General"
                candidate_id = len(self.candidates)
                self.candidates.append({
                    "id": candidate_id,
                    "role": role,
                    "subrole": subrole,
                    "label": label,
                    "description": clipped(description or title or label),
                    "context": clipped(" / ".join(context[-4:]) or "General", 240),
                    "container": clipped(nearest, 50),
                    "ax_actions": actions,
                })
                self.elements[candidate_id] = element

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
                    len(self.candidates) >= self.max_candidates:
                self.truncated = True
                return


def request_firefox_accessibility(app):
    # Firefox may expose only native window chrome until a client asks for its
    # full accessibility engine. The setter is optional, so ignore failures.
    AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface", True)
    attribute(app, kAXRoleAttribute)
    time.sleep(0.75)


def capture_screen(delay, max_depth, max_nodes, max_candidates,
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
    reader = ScreenReader(
        max_depth, max_nodes, max_candidates, element_frame(window))
    candidates = reader.read(window)
    if not candidates:
        raise SystemExit(
            "No visible clickable controls were found. Let the app fully load "
            "or increase --max-depth/--max-nodes.")

    print(f"Captured {len(candidates)} visible control(s) from "
          f"{app_name}: {window_title}")
    if reader.truncated:
        print("Traversal hit a local node/control limit.")
    return {
        "app": app_name,
        "bundle_id": frontmost.bundleIdentifier(),
        "pid": pid,
        "window": window_title,
        "truncated": reader.truncated,
        "candidates": candidates,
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


def call_jev(api_key, model, batch, route):
    url = ENDPOINTS[route]
    body = json.dumps(batch, ensure_ascii=False).encode("utf-8")
    request = urllib.request.Request(
        url,
        data=body,
        headers={
            "Authorization": f"Bearer {api_key}",
            "Content-Type": "application/json",
            "Accept": "application/json",
            "User-Agent": USER_AGENT,
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=90) as response:
            return json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as error:
        raise RuntimeError(
            f"OpenCode {route} endpoint returned HTTP {error.code}: "
            f"{api_error_detail(error)}") from error
    except urllib.error.URLError as error:
        raise RuntimeError(
            f"Could not reach the OpenCode {route} endpoint: {error.reason}") from error


def llm_candidate(candidate):
    """Only send the minimum needed for one classification decision."""
    return {
        "id": candidate["id"],
        "label": candidate["label"],
        "role": candidate["role"].removeprefix("AX"),
        "near": candidate["container"],
    }


def classify_batch(api_key, model, screen, batch, preferred_route, route_option):
    questions = {}
    for candidate in batch:
        questions[f"level_{candidate['id']}"] = {
            "type": "choice",
            "instructions": (
                f"Where should control {candidate['id']} appear in a hands-free "
                "menu for this screen? Promote only a few primary controls to "
                "main; group secondary actions under their nearby container."
            ),
            "criteria": LEVEL_CRITERIA,
        }
        questions[f"importance_{candidate['id']}"] = {
            "type": "score",
            "instructions": (
                f"How important is control {candidate['id']} on this screen?"
            ),
            "criteria": IMPORTANCE_CRITERIA,
        }

    payload = {
        "model": model,
        "state": {
            "app": screen["app"],
            "window": screen["window"],
            "controls": [llm_candidate(candidate) for candidate in batch],
        },
        "questions": questions,
    }

    if route_option != "auto":
        routes = [route_option]
    elif preferred_route:
        routes = [preferred_route] + [
            name for name in ("console", "go") if name != preferred_route]
    else:
        routes = ["console", "go"]

    errors = []
    for route in routes:
        try:
            response = call_jev(api_key, model, payload, route)
            return response, route
        except RuntimeError as error:
            errors.append(str(error))
            if route_option != "auto" or "HTTP 401" not in str(error) and \
                    "HTTP 403" not in str(error) and "HTTP 402" not in str(error):
                break
    raise SystemExit("\n".join(errors))


def classify(screen, api_key, model, batch_size, route_option):
    answers = {}
    preferred_route = None
    candidates = screen["candidates"]
    for start in range(0, len(candidates), batch_size):
        batch = candidates[start:start + batch_size]
        print(f"Classifying {start + len(batch)}/{len(candidates)} visible "
              f"controls with {model}...", flush=True)
        response, preferred_route = classify_batch(
            api_key, model, screen, batch, preferred_route, route_option)
        response_answers = response.get("answers") or {}
        for candidate in batch:
            level_answer = response_answers.get(f"level_{candidate['id']}")
            if not isinstance(level_answer, dict):
                continue
            level = level_answer.get("choice")
            if level not in LEVEL_CRITERIA or level == "ignore":
                continue
            importance_answer = response_answers.get(
                f"importance_{candidate['id']}")
            score = 0.0
            if isinstance(importance_answer, dict):
                try:
                    score = min(max(float(importance_answer.get("score", 0)), 0), 2)
                except (TypeError, ValueError):
                    score = 0.0
            answers[candidate["id"]] = {
                "level": level,
                "importance": score,
            }

    if not answers:
        raise SystemExit("Jev did not keep any controls for the menu.")
    return answers, preferred_route


def preferred_action(actions):
    for action in ("AXPress", "AXOpen", "AXConfirm", "AXPick", "AXShowMenu"):
        if action in actions:
            return action
    return actions[0] if actions else None


def action_entry(candidate, decision):
    return {
        "element_id": candidate["id"],
        "label": candidate["label"],
        "description": candidate["description"],
        "role": candidate["role"],
        "subrole": candidate.get("subrole", ""),
        "context": candidate["context"],
        "container": candidate["container"],
        "ax_actions": candidate["ax_actions"],
        "ax_action": preferred_action(candidate["ax_actions"]),
        "level": decision["level"],
        "importance": decision["importance"],
    }


def disambiguate_labels(actions):
    """Make repeated labels selectable without inventing new categories."""
    counts = {}
    for action in actions:
        counts[action["label"]] = counts.get(action["label"], 0) + 1
    used = {}
    for action in actions:
        base = action["label"]
        label = base
        if counts[base] > 1:
            container = action.get("container", "")
            if container and container.casefold() not in label.casefold():
                label = f"{base} — {container}"
        used[label] = used.get(label, 0) + 1
        if used[label] > 1:
            label = f"{label} #{used[label]}"
        action["label"] = clipped(label, 160)


def build_menu(screen, classifications, model):
    categories = {}
    order = 0
    for candidate in screen["candidates"]:
        decision = classifications.get(candidate["id"])
        if not decision:
            continue
        if decision["level"] == "main":
            name = candidate["label"]
        else:
            name = candidate["container"] or candidate["label"]
        name = clipped(name, 80)
        if not name:
            continue

        key = name.casefold()
        if key not in categories:
            categories[key] = {
                "name": name,
                "actions": [],
                "_importance": 0.0,
                "_order": order,
            }
            order += 1
        category = categories[key]
        category["actions"].append(action_entry(candidate, decision))
        category["_importance"] = max(
            category["_importance"], decision["importance"])

    visible_categories = [category for category in categories.values()
                          if category["actions"]]
    if not visible_categories:
        raise SystemExit("Jev did not keep any controls for the menu.")

    visible_categories.sort(key=lambda item: (-item["_importance"], item["_order"]))
    for category in visible_categories:
        category["actions"].sort(
            key=lambda action: -action["importance"])
        disambiguate_labels(category["actions"])
        del category["_importance"]
        del category["_order"]

    action_count = sum(len(category["actions"]) for category in visible_categories)
    return {
        "app": screen["app"],
        "window": screen["window"],
        "model": model,
        "summary": (
            f"{action_count} clickable action(s) in {len(visible_categories)} "
            f"group{'s' if len(visible_categories) != 1 else ''}, "
            "organized by Jev."
        ),
        "categories": visible_categories,
    }


def pretty_action(action):
    label = action["label"]
    description = action.get("description", "")
    if description and description.casefold() != label.casefold():
        return f"{label} — {description}"
    return label


def needs_confirmation(action):
    label = action.get("label", "").casefold()
    return any(word in label for word in (
        "close", "delete", "remove", "send", "submit", "buy", "purchase",
        "pay", "quit", "discard", "confirm"))


def print_full_menu(menu):
    print(f"\n=== {menu.get('app', 'App')} — {menu.get('window', '')} ===")
    print(menu.get("summary", ""))
    for category in menu["categories"]:
        description = category.get("description", "")
        heading = category["name"]
        if description:
            heading += f": {description}"
        print(f"\n{heading}")
        for action in category.get("actions", []):
            print(f"  • {pretty_action(action)}")
        for group in category.get("groups", []):
            print(f"  [{group['name']}]")
            for action in group["actions"]:
                print(f"    • {pretty_action(action)}")


def count_actions(category):
    return len(category.get("actions", [])) + sum(
        len(group.get("actions", [])) for group in category.get("groups", []))


def resolve_choice(items, raw):
    raw = raw.strip()
    if raw.isdigit():
        index = int(raw) - 1
        if 0 <= index < len(items):
            return items[index]
        return None
    query = raw.casefold()
    exact = [item for item in items if item["name"].casefold() == query]
    if len(exact) == 1:
        return exact[0]
    matches = [item for item in items if query in item["name"].casefold()]
    if len(matches) == 1:
        return matches[0]
    if len(matches) > 1:
        names = ", ".join(item["name"] for item in matches)
        print(f"Ambiguous: {names}")
    return None


def resolve_action(actions, raw):
    raw = raw.strip()
    if raw.isdigit():
        index = int(raw) - 1
        if 0 <= index < len(actions):
            return actions[index]
        return None
    query = raw.casefold()
    exact = [action for action in actions
             if action["label"].casefold() == query]
    if len(exact) == 1:
        return exact[0]
    matches = [action for action in actions
               if query in action["label"].casefold()]
    if len(matches) == 1:
        return matches[0]
    if len(matches) > 1:
        names = ", ".join(action["label"] for action in matches)
        print(f"Ambiguous: {names}")
    return None


def print_actions(actions):
    for index, action in enumerate(actions, 1):
        print(f"{index}. {pretty_action(action)}")


def browse(menu, refresh=None, press=None):
    stack = []

    def run_action(action):
        nonlocal menu
        if press is None:
            print("Actions are read-only; restart with --press to execute them.")
            return
        if not press(action):
            return
        if refresh is not None:
            menu = refresh()
            stack.clear()

    while True:
        try:
            if not stack:
                print(f"\n=== Jev menu: {menu.get('app', 'App')} — "
                      f"{menu.get('window', '')} ===")
                print(menu.get("summary", ""))
                categories = menu["categories"]
                for index, category in enumerate(categories, 1):
                    print(f"{index}. {category['name']} ({count_actions(category)})")
                print("\nChoose a category by number or name, r to rescan, q to quit.")
                raw = input("> ").strip()
                if raw.casefold() in {"q", "quit", "exit"}:
                    return
                if raw.casefold() in {"r", "refresh", "rescan"}:
                    if refresh is not None:
                        menu = refresh()
                    else:
                        print("No live screen to refresh.")
                    continue
                chosen = resolve_choice(categories, raw)
                if chosen:
                    stack.append(chosen)
                else:
                    print("No matching category. Try a number or name.")
                continue

            category = stack[0]
            if len(stack) == 1:
                print(f"\n=== {category['name']} ===")
                description = category.get("description", "")
                if description:
                    print(description)
                groups = category.get("groups", [])
                if groups:
                    print("\nSubcategories:")
                    for index, group in enumerate(groups, 1):
                        print(f"{index}. {group['name']} ({len(group['actions'])})")
                    print("\nChoose a subcategory, r to rescan, b to go back, "
                          "or q to quit.")
                else:
                    actions = category.get("actions", [])
                    print_actions(actions)
                    print("\nChoose an action by number or name, r to rescan, "
                          "b to go back, or q to quit.")
                raw = input("> ").strip()
                if raw.casefold() in {"q", "quit", "exit"}:
                    return
                if raw.casefold() in {"r", "refresh", "rescan"}:
                    if refresh is not None:
                        menu = refresh()
                        stack.clear()
                    else:
                        print("No live screen to refresh.")
                    continue
                if raw.casefold() in {"b", "back"}:
                    stack.clear()
                    continue
                if groups:
                    chosen = resolve_choice(groups, raw)
                    if chosen:
                        stack.append(chosen)
                    else:
                        print("No matching subcategory.")
                else:
                    action = resolve_action(actions, raw)
                    if action:
                        run_action(action)
                    else:
                        print("No matching action.")
                continue

            group = stack[-1]
            print(f"\n=== {category['name']} / {group['name']} ===")
            actions = group["actions"]
            print_actions(actions)
            print("\nChoose an action by number or name, r to rescan, "
                  "b to go back, or q to quit.")
            raw = input("> ").strip()
            if raw.casefold() in {"q", "quit", "exit"}:
                return
            if raw.casefold() in {"r", "refresh", "rescan"}:
                if refresh is not None:
                    menu = refresh()
                    stack.clear()
                else:
                    print("No live screen to refresh.")
                continue
            if raw.casefold() in {"b", "back"}:
                stack.pop()
                continue
            action = resolve_action(actions, raw)
            if action:
                run_action(action)
            else:
                print("No matching action.")
        except (EOFError, KeyboardInterrupt):
            print()
            return


def load_menu(path):
    try:
        with open(path, encoding="utf-8") as file:
            menu = json.load(file)
    except (OSError, json.JSONDecodeError) as error:
        raise SystemExit(f"Could not load menu {path}: {error}")
    if not isinstance(menu.get("categories"), list):
        raise SystemExit(f"{path} does not contain a valid Jev menu.")
    return menu


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", default=MODEL,
                        help=f"Jev model ID (default: {MODEL})")
    parser.add_argument("--route", choices=("auto", "console", "go"),
                        default="auto",
                        help="OpenCode inference route (default: auto)")
    parser.add_argument("--delay", type=float, default=3.0,
                        help="seconds to wait before capture (default: 3)")
    parser.add_argument("--max-depth", type=int, default=22,
                        help="maximum accessibility-tree depth (default: 22)")
    parser.add_argument("--max-nodes", type=int, default=2000,
                        help="maximum accessibility elements to visit (default: 2000)")
    parser.add_argument("--max-candidates", type=int, default=60,
                        help="maximum visible controls to classify (default: 60)")
    parser.add_argument("--batch-size", type=int, default=40,
                        help="visible controls per Jev request (default: 40)")
    parser.add_argument("--press", action="store_true",
                        help="perform selected accessibility actions and refresh")
    parser.add_argument("--save", metavar="PATH",
                        help="save the generated menu as JSON")
    parser.add_argument("--load", metavar="PATH",
                        help="browse a saved menu instead of capturing the screen")
    parser.add_argument("--no-interactive", action="store_true",
                        help="print the whole menu and exit")
    args = parser.parse_args()
    if args.delay < 0 or args.max_depth < 0 or args.max_nodes < 1 or \
            args.max_candidates < 1 or args.batch_size < 1:
        parser.error("limits must be positive and delay/depth must be >= 0")

    api_key = os.environ.get("OPENCODE_API_KEY")
    screen = None

    def generate(delay, target_pid=None):
        current_screen = capture_screen(
            delay, args.max_depth, args.max_nodes, args.max_candidates,
            target_pid=target_pid)
        classifications, route = classify(
            current_screen, api_key, args.model, args.batch_size, args.route)
        print(f"Jev classification complete via the {route} endpoint.")
        new_menu = build_menu(current_screen, classifications, args.model)
        if args.save:
            with open(args.save, "w", encoding="utf-8") as file:
                json.dump(new_menu, file, ensure_ascii=False, indent=2)
            print(f"Saved menu to {args.save}")
        return new_menu, current_screen

    def refresh():
        nonlocal screen
        print("\nRescanning the visible window...")
        new_menu, screen = generate(
            0, target_pid=screen["pid"] if screen is not None else None)
        return new_menu

    def press_action(action):
        if screen is None:
            print("No live screen is available for this action.")
            return False
        element = screen["elements"].get(action["element_id"])
        ax_action = action.get("ax_action")
        if element is None or ax_action is None:
            print("This control has no supported Accessibility action.")
            return False
        if needs_confirmation(action):
            answer = input(
                f'Press "{action["label"]}" using {ax_action}? [y/N] ').strip()
            if answer.casefold() not in {"y", "yes"}:
                return False
        target_app = NSRunningApplication.runningApplicationWithProcessIdentifier_(
            screen["pid"])
        if target_app is not None:
            target_app.activateWithOptions_(NSApplicationActivateIgnoringOtherApps)
            time.sleep(0.1)
        error = AXUIElementPerformAction(element, ax_action)
        if error != kAXErrorSuccess:
            print(f"Accessibility action failed with error {error}.")
            return False
        print(f'Pressed "{action["label"]}" using {ax_action}.')
        time.sleep(0.9)
        return True

    if args.load:
        menu = load_menu(args.load)
        print(f"Loaded {len(menu['categories'])} categories from {args.load}")
    else:
        if not api_key:
            raise SystemExit(
                "OPENCODE_API_KEY is not set. Create a key in the OpenCode "
                "Console and export it before running this script.")
        menu, screen = generate(args.delay)

    if args.no_interactive or not sys.stdin.isatty():
        print_full_menu(menu)
    else:
        browse(
            menu,
            refresh=refresh if screen is not None else None,
            press=press_action if args.press and screen is not None else None,
        )


if __name__ == "__main__":
    main()
