"""Edit gestures.json from a tiny local website.

Run:
    uv run gesture_editor.py

Then open http://127.0.0.1:8765. Changes are saved to gestures.json, which
lazy_assist.py reloads on the next gesture.
"""

import argparse
import json
import os
import shutil
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse

from gesture_profiles import ACTION_SHORTCUTS, PROFILE_ACTIONS

GESTURES = [
    {"key": "point_left", "label": "Point left", "hint": "Index finger points left"},
    {"key": "point_right", "label": "Point right", "hint": "Index finger points right"},
    {"key": "point_up", "label": "Point up", "hint": "Index finger points up"},
    {"key": "point_down", "label": "Point down", "hint": "Index finger points down"},
    {"key": "two_palms", "label": "Two palms", "hint": "Both open hands, held apart"},
    {"key": "clap", "label": "Clap", "hint": "Both open hands brought together"},
    {"key": "pinch_apart", "label": "Pinch apart", "hint": "Both hands pinch, held apart"},
    {"key": "pinch_together", "label": "Pinch together", "hint": "Both hands pinch close together"},
    {"key": "two_fists", "label": "Two fists", "hint": "Both hands closed"},
]
EDITABLE_GESTURES = {gesture["key"] for gesture in GESTURES}
RESERVED = [
    ("Peace sign", "Scroll up/down (fixed)"),
    ("Five fingers", "Refresh AI suggestions (fixed)"),
]
SECTIONS = ("default", "apps", "sites")


def clean_value(value):
    if isinstance(value, str):
        value = value.strip()
        return value[:120] if value else None
    if isinstance(value, (list, tuple)):
        keys = [str(key).strip()[:30] for key in value if str(key).strip()]
        return keys[:8] if keys else None
    if isinstance(value, dict):
        keys = value.get("keys")
        if isinstance(keys, str):
            keys = [part.strip() for part in keys.split("+") if part.strip()]
        if isinstance(keys, (list, tuple)):
            cleaned = [str(key).strip()[:30] for key in keys if str(key).strip()]
            return {"keys": cleaned[:8]} if cleaned else None
    return None


def clean_config(data):
    if not isinstance(data, dict):
        raise ValueError("Configuration must be a JSON object")
    result = {}
    for section in SECTIONS:
        incoming = data.get(section, {})
        if not isinstance(incoming, dict):
            raise ValueError(f"{section} must be an object")
        cleaned_section = {}
        for raw_name, mappings in incoming.items():
            name = str(raw_name).strip()[:200]
            if not name or not isinstance(mappings, dict):
                continue
            cleaned_mappings = {}
            for gesture, value in mappings.items():
                gesture = str(gesture).strip()
                if gesture not in EDITABLE_GESTURES:
                    continue
                cleaned = clean_value(value)
                if cleaned is not None:
                    cleaned_mappings[gesture] = cleaned
            if cleaned_mappings:
                cleaned_section[name] = cleaned_mappings
        result[section] = cleaned_section
    return result


class GestureEditorHandler(BaseHTTPRequestHandler):
    config_path = None
    html_path = None

    def log_message(self, format, *args):
        if "/api/" in (args[0] if args else ""):
            super().log_message(format, *args)

    def send_bytes(self, status, body, content_type):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def send_json(self, status, payload):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_bytes(status, body, "application/json; charset=utf-8")

    def read_config(self):
        if not self.config_path.exists():
            return {"default": {}, "apps": {}, "sites": {}}
        with open(self.config_path, encoding="utf-8") as file:
            data = json.load(file)
        for section in SECTIONS:
            if not isinstance(data.get(section), dict):
                data[section] = {}
        return data

    def save_config(self, config):
        self.config_path.parent.mkdir(parents=True, exist_ok=True)
        if self.config_path.exists():
            shutil.copy2(self.config_path, str(self.config_path) + ".bak")
        temporary = self.config_path.with_suffix(self.config_path.suffix + ".tmp")
        with open(temporary, "w", encoding="utf-8") as file:
            json.dump(config, file, ensure_ascii=False, indent=2)
            file.write("\n")
        os.replace(temporary, self.config_path)

    def do_GET(self):
        path = urlparse(self.path).path
        if path == "/":
            try:
                body = self.html_path.read_bytes()
            except OSError as error:
                self.send_json(500, {"error": str(error)})
                return
            self.send_bytes(200, body, "text/html; charset=utf-8")
            return
        if path == "/api/config":
            try:
                config = self.read_config()
            except (OSError, json.JSONDecodeError) as error:
                self.send_json(500, {"error": str(error)})
                return
            self.send_json(200, {
                "config": config,
                "gestures": GESTURES,
                "reserved": RESERVED,
                "actions": [
                    {"name": name, "keys": "+".join(ACTION_SHORTCUTS[name])}
                    for name in PROFILE_ACTIONS
                ] + [
                    {"name": "create_profile", "keys": "AI profile"},
                ],
                "path": str(self.config_path),
            })
            return
        self.send_json(404, {"error": "Not found"})

    def do_POST(self):
        if urlparse(self.path).path != "/api/config":
            self.send_json(404, {"error": "Not found"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length > 1_000_000:
                raise ValueError("Request too large")
            payload = json.loads(self.rfile.read(length) or b"{}")
            config = clean_config(payload.get("config"))
            self.save_config(config)
        except (ValueError, OSError, json.JSONDecodeError) as error:
            self.send_json(400, {"error": str(error)})
            return
        self.send_json(200, {"ok": True, "path": str(self.config_path)})


def main():
    base = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=8765,
                        help="local HTTP port (default: 8765)")
    parser.add_argument("--config", default=str(base / "gestures.json"),
                        help="mapping file to edit")
    parser.add_argument("--no-open", action="store_true",
                        help="do not open the browser automatically")
    args = parser.parse_args()

    GestureEditorHandler.config_path = Path(args.config).expanduser().resolve()
    GestureEditorHandler.html_path = base / "gesture_editor.html"
    server = ThreadingHTTPServer(("127.0.0.1", args.port), GestureEditorHandler)
    url = f"http://127.0.0.1:{args.port}"
    print(f"Gesture editor: {url}")
    print(f"Editing: {GestureEditorHandler.config_path}")
    print("Press Ctrl+C to stop.")
    if not args.no_open:
        webbrowser.open(url)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopped.")
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
