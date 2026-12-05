"""Print what macOS Accessibility can see in the frontmost app's window.

Run with:
    uv run accessibility_explorer.py

Show open apps, the Dock, and the frontmost window:
    uv run accessibility_explorer.py --all

Other options:
    uv run accessibility_explorer.py --apps
    uv run accessibility_explorer.py --dock
    uv run accessibility_explorer.py --delay 3  # switch to another app first
    uv run accessibility_explorer.py --max-depth 12 --max-nodes 1000

macOS will ask for Accessibility permission on the first run. Grant it to the
terminal app, then restart the terminal and run this script again. This reads
exposed UI text and structure; it does not OCR pixels or capture images.
"""

import argparse
import sys
import time

from AppKit import NSApplicationActivationPolicyRegular, NSWorkspace
from ApplicationServices import (
    AXIsProcessTrustedWithOptions,
    AXUIElementCopyAttributeValue,
    AXUIElementCreateApplication,
    AXUIElementSetAttributeValue,
    kAXChildrenAttribute,
    kAXDescriptionAttribute,
    kAXEnabledAttribute,
    kAXErrorSuccess,
    kAXFocusedAttribute,
    kAXFocusedWindowAttribute,
    kAXHelpAttribute,
    kAXHiddenAttribute,
    kAXErrorNotImplemented,
    kAXPlaceholderValueAttribute,
    kAXRoleAttribute,
    kAXSelectedTextAttribute,
    kAXSubroleAttribute,
    kAXTitleAttribute,
    kAXTrustedCheckOptionPrompt,
    kAXURLAttribute,
    kAXValueAttribute,
    kAXVisibleChildrenAttribute,
    kAXWindowsAttribute,
)


def attribute(element, name):
    """Return an Accessibility attribute, or None when it is unsupported."""
    try:
        error, value = AXUIElementCopyAttributeValue(element, name, None)
        return value if error == kAXErrorSuccess else None
    except Exception:
        return None


def printable(value, limit):
    """Keep values on one terminal line and prevent huge text dumps."""
    if isinstance(value, (list, tuple)):
        return f"[{len(value)} items]"
    text = str(value).replace("\r", "\\r").replace("\n", "\\n")
    if len(text) > limit:
        return text[:limit] + f"… ({len(text)} characters total)"
    return text


def node_description(element, text_limit):
    role = attribute(element, kAXRoleAttribute) or "UnknownRole"
    subrole = attribute(element, kAXSubroleAttribute)
    parts = [str(role)]
    if subrole:
        parts.append(f"({subrole})")

    fields = (
        ("title", kAXTitleAttribute),
        ("value", kAXValueAttribute),
        ("description", kAXDescriptionAttribute),
        ("placeholder", kAXPlaceholderValueAttribute),
        ("help", kAXHelpAttribute),
        ("selected_text", kAXSelectedTextAttribute),
        ("url", kAXURLAttribute),
    )
    for label, name in fields:
        value = attribute(element, name)
        if value is not None and value != "":
            parts.append(f"{label}={printable(value, text_limit)!r}")

    if attribute(element, kAXFocusedAttribute) is True:
        parts.append("[focused]")
    if attribute(element, kAXEnabledAttribute) is False:
        parts.append("[disabled]")
    return " ".join(parts)


def children(element):
    """Prefer visible children, falling back for elements without that attribute."""
    result = attribute(element, kAXVisibleChildrenAttribute)
    if result is None:
        result = attribute(element, kAXChildrenAttribute)
    return result or []


def print_tree(root, max_depth, max_nodes, text_limit):
    visited = 0
    truncated = False

    def visit(element, depth):
        nonlocal visited, truncated
        if visited >= max_nodes:
            truncated = True
            return

        visited += 1
        print("  " * depth + node_description(element, text_limit))
        if depth >= max_depth:
            if children(element):
                print("  " * (depth + 1) + "… (depth limit)")
            return

        for child in children(element):
            if attribute(child, kAXHiddenAttribute) is True:
                continue
            visit(child, depth + 1)
            if truncated:
                return

    visit(root, 0)
    print(f"\nPrinted {visited} accessibility element(s).")
    if truncated:
        print(f"Stopped at --max-nodes {max_nodes}; increase it to see more.")


def require_accessibility():
    options = {kAXTrustedCheckOptionPrompt: True}
    if not AXIsProcessTrustedWithOptions(options):
        print("Accessibility access is not enabled for this terminal.", file=sys.stderr)
        print("Enable it in System Settings > Privacy & Security > Accessibility,",
              file=sys.stderr)
        print("then restart the terminal and run this script again.", file=sys.stderr)
        raise SystemExit(2)


def print_open_apps(running_apps):
    """List regular GUI apps, which generally have icons in the Dock."""
    apps = [app for app in running_apps
            if app.activationPolicy() == NSApplicationActivationPolicyRegular]
    apps.sort(key=lambda app: (app.localizedName() or "").lower())

    print("\n=== Open applications ===")
    for app in apps:
        name = app.localizedName() or "Unknown app"
        bundle = app.bundleIdentifier() or "no bundle identifier"
        states = []
        if app.isActive():
            states.append("active")
        if app.isHidden():
            states.append("hidden")
        suffix = f" [{', '.join(states)}]" if states else ""
        print(f"- {name} (pid {app.processIdentifier()}, {bundle}){suffix}")
    print(f"\nFound {len(apps)} open GUI application(s).")


def print_dock(running_apps, max_depth, max_nodes, text_limit):
    dock = next((app for app in running_apps
                 if app.bundleIdentifier() == "com.apple.dock"), None)
    print("\n=== Dock accessibility tree ===")
    if dock is None:
        print("Could not find the Dock process.")
        return
    root = AXUIElementCreateApplication(dock.processIdentifier())
    print_tree(root, max_depth, max_nodes, text_limit)


def print_frontmost(max_depth, max_nodes, text_limit):
    frontmost = NSWorkspace.sharedWorkspace().frontmostApplication()
    if frontmost is None:
        print("\nCould not find a frontmost application.")
        return

    pid = frontmost.processIdentifier()
    app = AXUIElementCreateApplication(pid)
    app_name = frontmost.localizedName() or attribute(app, kAXTitleAttribute) or "Unknown app"
    print(f"\n=== Frontmost window: {app_name} (pid {pid}) ===")

    if frontmost.bundleIdentifier() == "org.mozilla.firefox":
        # Firefox may expose only native window controls until an assistive
        # client explicitly asks it to start its accessibility engine.
        error = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface", True)
        if error == kAXErrorSuccess:
            print("Requested Firefox's full accessibility tree; letting it initialize...")
            time.sleep(0.75)
        elif error != kAXErrorNotImplemented:
            print(f"Could not request Firefox enhanced accessibility (error {error}).")

    window = attribute(app, kAXFocusedWindowAttribute)
    if window is None:
        windows = attribute(app, kAXWindowsAttribute) or []
        window = windows[0] if windows else None

    if window is None:
        print("No accessible window found; printing the application element instead.\n")
        root = app
    else:
        window_title = attribute(window, kAXTitleAttribute) or "Untitled window"
        print(f"Window: {window_title}\n")
        root = window

    print_tree(root, max_depth, max_nodes, text_limit)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--all", action="store_true",
                        help="show open apps, the Dock, and the frontmost window")
    parser.add_argument("--apps", action="store_true",
                        help="list open GUI applications without reading their UI")
    parser.add_argument("--dock", action="store_true",
                        help="print the Dock's accessibility tree")
    parser.add_argument("--delay", type=float, default=0.0,
                        help="seconds to wait before reading, so you can switch apps")
    parser.add_argument("--max-depth", type=int, default=8,
                        help="maximum tree depth to print (default: 8)")
    parser.add_argument("--max-nodes", type=int, default=500,
                        help="maximum elements to print per tree (default: 500)")
    parser.add_argument("--text-length", type=int, default=300,
                        help="maximum characters printed per value (default: 300)")
    args = parser.parse_args()
    if args.max_depth < 0 or args.max_nodes < 1 or args.text_length < 1:
        parser.error("depth must be >= 0; nodes and text length must be >= 1")
    if args.delay < 0:
        parser.error("delay must be >= 0")

    show_frontmost = args.all or not (args.apps or args.dock)
    if show_frontmost or args.dock:
        require_accessibility()
    if args.delay:
        print(f"Waiting {args.delay:g} seconds; switch to the app you want to inspect...",
              flush=True)
        time.sleep(args.delay)

    running_apps = NSWorkspace.sharedWorkspace().runningApplications()
    if args.all or args.apps:
        print_open_apps(running_apps)
    if args.all or args.dock:
        print_dock(running_apps, args.max_depth, args.max_nodes, args.text_length)
    if show_frontmost:
        print_frontmost(args.max_depth, args.max_nodes, args.text_length)


if __name__ == "__main__":
    main()
