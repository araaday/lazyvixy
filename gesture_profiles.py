"""Load per-app/site gesture mappings and execute shortcut actions.

Profiles are read from gestures.json. Lookup priority is:
    site > app/bundle > default

A mapping value can be:
    "previous_tab"
    ["ctrl", "shift", "tab"]
    {"keys": ["cmd", "shift", "["]}

The file is reloaded automatically when its modification time changes.
"""

import json
import os
import time
from collections import deque
from urllib.parse import urlparse

import Quartz
from AppKit import NSApplicationActivateIgnoringOtherApps, NSRunningApplication
from ApplicationServices import (
    AXUIElementCreateApplication,
    kAXFocusedWindowAttribute,
    kAXRoleAttribute,
    kAXURLAttribute,
    kAXWindowsAttribute,
)

from accessibility_explorer import attribute, children

PROFILE_ACTIONS = (
    "previous_tab", "next_tab", "new_tab", "close_tab", "reopen_tab",
    "go_back", "go_forward", "reload", "address_bar", "find",
    "copy", "paste", "cut", "undo", "redo", "select_all", "save",
)
ACTION_SHORTCUTS = {
    "previous_tab": ["ctrl", "shift", "tab"],
    "prev_tab": ["ctrl", "shift", "tab"],
    "left_tab": ["ctrl", "shift", "tab"],
    "tab_left": ["ctrl", "shift", "tab"],
    "next_tab": ["ctrl", "tab"],
    "right_tab": ["ctrl", "tab"],
    "tab_right": ["ctrl", "tab"],
    "new_tab": ["cmd", "t"],
    "close_tab": ["cmd", "w"],
    "reopen_tab": ["cmd", "shift", "t"],
    "go_back": ["cmd", "["],
    "back": ["cmd", "["],
    "go_forward": ["cmd", "]"],
    "forward": ["cmd", "]"],
    "reload": ["cmd", "r"],
    "refresh": ["cmd", "r"],
    "address_bar": ["cmd", "l"],
    "find": ["cmd", "f"],
    "copy": ["cmd", "c"],
    "paste": ["cmd", "v"],
    "cut": ["cmd", "x"],
    "undo": ["cmd", "z"],
    "redo": ["cmd", "shift", "z"],
    "select_all": ["cmd", "a"],
    "save": ["cmd", "s"],
}

MODIFIER_FLAGS = {
    "cmd": Quartz.kCGEventFlagMaskCommand,
    "command": Quartz.kCGEventFlagMaskCommand,
    "shift": Quartz.kCGEventFlagMaskShift,
    "ctrl": Quartz.kCGEventFlagMaskControl,
    "control": Quartz.kCGEventFlagMaskControl,
    "opt": Quartz.kCGEventFlagMaskAlternate,
    "option": Quartz.kCGEventFlagMaskAlternate,
    "alt": Quartz.kCGEventFlagMaskAlternate,
}

KEYCODES = {
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
    "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
    "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22,
    "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
    "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
    "return": 36, "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40,
    ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
    "tab": 48, "space": 49, "`": 50, "delete": 51, "backspace": 51,
    "escape": 53, "esc": 53,
    "left": 123, "right": 124, "down": 125, "up": 126,
    "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
    "forwarddelete": 117,
}


def focused_url(pid):
    """Return the first visible web URL exposed by an app, if available."""
    app = AXUIElementCreateApplication(pid)
    window = attribute(app, kAXFocusedWindowAttribute)
    if window is None:
        windows = attribute(app, kAXWindowsAttribute) or []
        window = windows[0] if windows else None
    if window is None:
        return None

    queue = deque([(window, 0)])
    visited = 0
    while queue and visited < 500:
        element, depth = queue.popleft()
        visited += 1
        if str(attribute(element, kAXRoleAttribute) or "") == "AXWebArea":
            url = attribute(element, kAXURLAttribute)
            if url:
                return str(url)
        if depth >= 12:
            continue
        for child in children(element):
            queue.append((child, depth + 1))
    return None


def shortcut_keys(spec):
    """Turn a profile value into a concrete key sequence."""
    if isinstance(spec, str):
        if spec in ACTION_SHORTCUTS:
            return list(ACTION_SHORTCUTS[spec])
        if "+" in spec:
            return [part.strip().lower() for part in spec.split("+") if part.strip()]
        return None
    if isinstance(spec, (list, tuple)):
        return [str(key).lower() for key in spec]
    if isinstance(spec, dict):
        keys = spec.get("keys")
        if isinstance(keys, str):
            return [part.strip().lower() for part in keys.split("+") if part.strip()]
        if isinstance(keys, (list, tuple)):
            return [str(key).lower() for key in keys]
    return None


def send_keys(keys):
    """Post one shortcut through Quartz after validating every key name."""
    modifiers = []
    main_key = None
    for key in keys:
        if key in MODIFIER_FLAGS:
            modifiers.append(key)
        else:
            main_key = key
    if main_key is None or main_key not in KEYCODES:
        return False

    flags = 0
    for modifier in modifiers:
        flags |= MODIFIER_FLAGS[modifier]

    keycode = KEYCODES[main_key]
    for down in (True, False):
        event = Quartz.CGEventCreateKeyboardEvent(None, keycode, down)
        Quartz.CGEventSetFlags(event, flags)
        Quartz.CGEventPost(Quartz.kCGHIDEventTap, event)
    return True


def execute_action(spec, pid):
    """Activate the target app and execute a mapping value."""
    keys = shortcut_keys(spec)
    if not keys:
        return False, "unknown action"
    if any(key not in MODIFIER_FLAGS and key not in KEYCODES for key in keys):
        return False, "unknown key"

    app = NSRunningApplication.runningApplicationWithProcessIdentifier_(pid)
    if app is None:
        return False, "app not running"
    app.activateWithOptions_(NSApplicationActivateIgnoringOtherApps)
    time.sleep(0.08)
    if not send_keys(keys):
        return False, "shortcut failed"

    if isinstance(spec, str) and spec in ACTION_SHORTCUTS:
        return True, spec.replace("_", " ")
    return True, "+".join(keys)


def url_host(url):
    if not url:
        return None
    parsed = urlparse(url if "://" in url else "https://" + url)
    host = (parsed.hostname or "").lower().strip(".")
    return host or None


class GestureProfiles:
    def __init__(self, path):
        self.path = os.path.abspath(os.path.expanduser(path))
        self.mtime = None
        self.config = {"default": {}, "apps": {}, "sites": {}}
        self.last_error = None
        self.reload()

    def reload(self):
        try:
            mtime = os.stat(self.path).st_mtime_ns
        except OSError as error:
            self.last_error = f"Could not read {self.path}: {error}"
            return
        if mtime == self.mtime:
            return
        try:
            with open(self.path, encoding="utf-8") as file:
                data = json.load(file)
        except (OSError, json.JSONDecodeError) as error:
            self.mtime = mtime
            self.last_error = f"Invalid {self.path}: {error}"
            print(f"[gestures] {self.last_error}")
            return
        config = {}
        for section in ("default", "apps", "sites"):
            value = data.get(section)
            config[section] = value if isinstance(value, dict) else {}
        self.config = config
        self.mtime = mtime
        self.last_error = None
        print(f"[gestures] Loaded {self.path}")

    def maybe_reload(self):
        try:
            if os.stat(self.path).st_mtime_ns != self.mtime:
                self.reload()
        except OSError:
            pass

    def matching_app(self, app_name, bundle_id):
        apps = self.config["apps"]
        exact = {}
        folded = {str(key).casefold(): value
                  for key, value in apps.items()
                  if isinstance(value, dict)}
        for key in (bundle_id, app_name):
            if key and key in apps and isinstance(apps[key], dict):
                exact.update(apps[key])
            elif key and key.casefold() in folded:
                exact.update(folded[key.casefold()])
        return exact

    def matching_site(self, url):
        host = url_host(url)
        if not host:
            return {}
        sites = self.config["sites"]
        best_key = None
        for raw_key, value in sites.items():
            if not isinstance(value, dict):
                continue
            key = url_host(str(raw_key))
            if key and (host == key or host.endswith("." + key)):
                if best_key is None or len(key) > len(best_key):
                    best_key = key
                    best_value = value
        return best_value if best_key else {}

    def resolve(self, gesture, app_name, bundle_id, url):
        self.maybe_reload()
        mapping = {}
        mapping.update(self.config["default"])
        mapping.update(self.matching_app(app_name, bundle_id))
        mapping.update(self.matching_site(url))
        return mapping.get(gesture)
