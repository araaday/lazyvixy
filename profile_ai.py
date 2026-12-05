"""Generate app and website gesture profiles with the OpenCode chat model.

The model returns two mappings:
  app  - controls that apply across the app/browser
  site - controls specific to the current website

The site mapping overrides the app mapping at runtime. Existing user mappings
are preserved; the model only fills gestures that are not already configured.
"""

import json
import os
import shutil
import threading

from gesture_profiles import (
    ACTION_SHORTCUTS,
    KEYCODES,
    MODIFIER_FLAGS,
    PROFILE_ACTIONS,
    shortcut_keys,
    url_host,
)

import screen_actions

PROFILE_GESTURES = (
    ("point_left", "Index finger pointing left"),
    ("point_right", "Index finger pointing right"),
    ("point_up", "Index finger pointing up"),
    ("point_down", "Index finger pointing down"),
    ("two_palms", "Both hands open, held apart"),
    ("clap", "Both open hands brought together"),
    ("pinch_apart", "Both hands pinching, held apart"),
    ("pinch_together", "Both hands pinching close together"),
)
PROFILE_GESTURE_KEYS = {key for key, _ in PROFILE_GESTURES}

SYSTEM_PROMPT = f"""You create a local gesture profile for a macOS app or website.

Return JSON only:
{{
  "summary": "one short sentence",
  "app": {{"gesture": "action or key array"}},
  "site": {{"gesture": "action or key array"}}
}}

Allowed gestures:
{json.dumps({key: hint for key, hint in PROFILE_GESTURES}, indent=2)}

Allowed named actions:
{json.dumps({name: ACTION_SHORTCUTS[name] for name in PROFILE_ACTIONS}, indent=2)}

A value may also be an array of keys for a page/app-specific shortcut, for
example ["cmd", "shift", "["] or ["/"]. Allowed key names:
{json.dumps(sorted(set(KEYCODES) | set(MODIFIER_FLAGS)))}

Rules:
- The app mapping applies everywhere in that app or browser.
- The site mapping applies only to the current website hostname.
- Site mappings override app mappings.
- Put browser/window controls in app: tabs, back/forward, reload, address bar.
- Put page-specific controls in site, but only when confident.
- Do not duplicate a site action in app.
- Omit uncertain mappings rather than inventing them.
- Keep the profile small: usually 2-6 app mappings and 0-5 site mappings.
- Do not map scrolling or an AI-profile creation gesture.
- Only use the gestures and action/key names listed above.
"""


def clean_mapping(raw):
    if not isinstance(raw, dict):
        return {}
    result = {}
    for gesture, value in raw.items():
        gesture = str(gesture).strip()
        if gesture not in PROFILE_GESTURE_KEYS:
            continue
        if isinstance(value, str) and value in ACTION_SHORTCUTS:
            result[gesture] = value
            continue
        keys = shortcut_keys(value)
        if not keys or len(keys) > 8:
            continue
        if any(key not in MODIFIER_FLAGS and key not in KEYCODES for key in keys):
            continue
        if all(key in MODIFIER_FLAGS for key in keys):
            continue
        result[gesture] = {"keys": keys}
    return result


def parse_profile(response):
    try:
        content = response["choices"][0]["message"]["content"]
    except (KeyError, IndexError, TypeError):
        raise RuntimeError("Model response did not contain message content.")
    if not isinstance(content, str) or not content.strip():
        raise RuntimeError("Model returned no text.")
    try:
        raw = screen_actions.parse_json_content(content)
    except json.JSONDecodeError as error:
        raise RuntimeError(f"Model returned invalid JSON: {error}")
    return {
        "summary": str(raw.get("summary") or "").strip()[:240],
        "app": clean_mapping(raw.get("app")),
        "site": clean_mapping(raw.get("site")),
    }


def request_profile(screen, api_key, model, endpoint):
    context = {
        "app": screen["app"],
        "bundle_id": screen["bundle_id"],
        "window": screen["window"],
        "url": screen["urls"][0] if screen["urls"] else None,
        "visible_text": screen["texts"][:40],
        "controls": [
            {
                "label": control["label"],
                "role": control["role"],
                "near": control["near"],
                "actions": control["actions"],
            }
            for control in screen["controls"][:60]
        ],
    }
    payload = {
        "model": model,
        "messages": [
            {"role": "system", "content": SYSTEM_PROMPT},
            {"role": "user", "content": json.dumps(context, ensure_ascii=False)},
        ],
        "temperature": 0.1,
        "max_tokens": 3000,
        "response_format": {"type": "json_object"},
    }
    try:
        return screen_actions.post_chat(api_key, model, endpoint, payload)
    except RuntimeError as error:
        if "HTTP 400" not in str(error):
            raise
        payload.pop("response_format", None)
        return screen_actions.post_chat(api_key, model, endpoint, payload)


def load_config(path):
    try:
        with open(path, encoding="utf-8") as file:
            config = json.load(file)
    except (OSError, json.JSONDecodeError):
        config = {}
    for section in ("default", "apps", "sites"):
        if not isinstance(config.get(section), dict):
            config[section] = {}
    return config


def save_config(path, config):
    if os.path.exists(path):
        shutil.copy2(path, path + ".bak")
    temporary = path + ".tmp"
    with open(temporary, "w", encoding="utf-8") as file:
        json.dump(config, file, ensure_ascii=False, indent=2)
        file.write("\n")
    os.replace(temporary, path)


def merge_missing(existing, generated):
    added = 0
    for gesture, spec in generated.items():
        if gesture not in existing:
            existing[gesture] = spec
            added += 1
    return added


class ProfileCreator:
    """Build a profile in the background so the camera loop keeps running."""

    def __init__(self, config_path, api_key, model, endpoint, args,
                 on_complete=None):
        self.config_path = config_path
        self.api_key = api_key
        self.model = model
        self.endpoint = endpoint
        self.args = args
        self.on_complete = on_complete
        self.lock = threading.Lock()
        self.running = False
        self.status = "Idle"
        self.summary = ""

    def snapshot(self):
        with self.lock:
            return {
                "running": self.running,
                "status": self.status,
                "summary": self.summary,
            }

    def start(self, target):
        with self.lock:
            if self.running:
                return False, "AI profile already being created"
            self.running = True
            self.summary = ""
            self.status = f"Creating AI profile for {target['app']}…"
        thread = threading.Thread(
            target=self._run, args=(target,), daemon=True)
        thread.start()
        return True, self.status

    def _set(self, status, summary=None):
        with self.lock:
            self.status = status
            if summary is not None:
                self.summary = summary

    def _run(self, target):
        try:
            screen = screen_actions.capture_screen(
                0,
                self.args.max_depth,
                self.args.max_nodes,
                self.args.max_candidates,
                self.args.max_text,
                target_pid=target["pid"],
            )
            self._set("Asking AI for this app and website…")
            response = request_profile(
                screen, self.api_key, self.model, self.endpoint)
            profile = parse_profile(response)
            app_map = profile["app"]
            site_map = profile["site"]

            if not app_map and not site_map:
                self._set("AI did not return any confident mappings.")
                return

            config = load_config(self.config_path)
            app_key = target.get("bundle_id") or target["app"]
            app_existing = config["apps"].setdefault(app_key, {})
            app_added = merge_missing(app_existing, app_map)

            site_key = url_host(
                target.get("url") or (screen["urls"][0] if screen["urls"] else None))
            site_added = 0
            if site_key and site_map:
                site_existing = config["sites"].setdefault(site_key, {})
                site_added = merge_missing(site_existing, site_map)

            if app_added or site_added:
                save_config(self.config_path, config)

            label = target["app"]
            if site_key:
                label += f" + {site_key}"
            status = (
                f"Profile saved for {label}: "
                f"{app_added} app + {site_added} site mapping(s)."
            )
            if not app_added and not site_added:
                status = f"Profile already complete for {label}."
            self._set(status, profile["summary"])
            print(f"[profile] {status}")
            if profile["summary"]:
                print(f"[profile] {profile['summary']}")
            if self.on_complete is not None:
                self.on_complete()
        except Exception as error:
            self._set(f"Profile generation failed: {error}")
            print(f"[profile] error: {error}")
        finally:
            with self.lock:
                self.running = False
