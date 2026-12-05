"""Send a minimal request to OpenCode/Jev and print the raw result.

This does not use the macOS Accessibility API. It isolates the API/key problem.

Run:
    export OPENCODE_API_KEY=...
    uv run jev_probe.py

Try specific routes or models:
    uv run jev_probe.py --route console
    uv run jev_probe.py --route go
    uv run jev_probe.py --model jev-1.13-free

The API key is read from OPENCODE_API_KEY and is never printed.
"""

import argparse
import json
import os
import sys
import urllib.error
import urllib.request

ENDPOINTS = {
    "console": "https://opencode.ai/inference/systemone/v1/systemone",
    "go": "https://opencode.ai/inference/go/systemone/v1/systemone",
}
USAGE_URL = "https://opencode.ai/inference/go/v1/usage"
USER_AGENT = "opencode/2.4.3"


def request_json(url, api_key, payload=None):
    """Return (status, parsed JSON or raw text) for a request."""
    data = None
    headers = {
        "Authorization": f"Bearer {api_key}",
        "Accept": "application/json",
        "User-Agent": USER_AGENT,
    }
    method = "GET"
    if payload is not None:
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        headers["Content-Type"] = "application/json"
        method = "POST"

    request = urllib.request.Request(
        url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            raw = response.read().decode("utf-8", "replace")
            status = response.status
    except urllib.error.HTTPError as error:
        raw = error.read().decode("utf-8", "replace")
        status = error.code
    except urllib.error.URLError as error:
        return None, f"Network error: {error.reason}"

    try:
        return status, json.loads(raw)
    except json.JSONDecodeError:
        return status, raw or "(empty response body)"


def print_result(label, status, result):
    print(f"\n=== {label} ===")
    if status is None:
        print(result)
        return False
    print(f"HTTP {status}")
    if isinstance(result, str):
        print(result)
    else:
        print(json.dumps(result, ensure_ascii=False, indent=2))
    return 200 <= status < 300


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", default="jev-1.14",
                        help="Jev model ID (default: jev-1.14)")
    parser.add_argument("--route", choices=("auto", "console", "go"),
                        default="auto",
                        help="endpoint to test (default: auto, console then go)")
    parser.add_argument("--usage", action="store_true",
                        help="also check the Go usage endpoint for this key")
    args = parser.parse_args()

    api_key = os.environ.get("OPENCODE_API_KEY")
    if not api_key:
        raise SystemExit(
            "OPENCODE_API_KEY is not set. Export your OpenCode API key first.")

    payload = {
        "model": args.model,
        "state": {
            "application": "Firefox",
            "clickable_element": {
                "role": "AXButton",
                "label": "Reload",
                "context": "Navigation toolbar",
                "actions": ["AXPress"],
            },
        },
        "questions": {
            "category": {
                "type": "choice",
                "instructions": (
                    "Which hands-free menu category best describes this "
                    "clickable element?"
                ),
                "criteria": {
                    "reload": "Refresh or reload the current page.",
                    "search": "Focus an address bar or search control.",
                    "bookmarks": "Open or manage a saved bookmark.",
                    "close": "Close a tab or window.",
                    "ignore": "Not a useful hands-free action.",
                },
            },
            "useful": {
                "type": "noul",
                "instructions": (
                    "Is this a useful clickable action for a hands-free menu?"
                ),
            },
        },
    }

    routes = ["console", "go"] if args.route == "auto" else [args.route]
    succeeded = False
    for route in routes:
        status, result = request_json(ENDPOINTS[route], api_key, payload)
        ok = print_result(f"Jev request via {route}", status, result)
        succeeded = succeeded or ok

    if args.usage:
        status, result = request_json(USAGE_URL, api_key)
        print_result("Go usage check", status, result)

    if not succeeded:
        print("\nNo Jev request succeeded.", file=sys.stderr)
        print("HTTP 403 usually means the key has no Console credits or is not "
              "covered by an active Go subscription.", file=sys.stderr)
        raise SystemExit(1)


if __name__ == "__main__":
    main()
