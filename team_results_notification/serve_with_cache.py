#!/usr/bin/env python
"""
Serve Flutter web build with selective HTTP caching for LAN game nights.

Heavy static assets (CanvasKit WASM, fonts, images) are cached on player phones.
Entry files (index.html, main.dart.js, service worker) stay no-cache so deploys
still pick up new builds after refresh.

Use for production / CM_Quiz. For dev iteration use serve_no_cache.py instead.

Run: cd team_results_notification && python serve_with_cache.py
Frozen: serve_with_cache.exe next to web\\ (same layout as serve_no_cache.exe).
"""
from __future__ import annotations

import http.server
import os
import socketserver
import sys

PORT = 8080

# 1 day — covers multiple game runs same day; static assets refresh daily after deploy
LONG_CACHE = "public, max-age=86400"
NO_CACHE = "no-store, no-cache, must-revalidate, max-age=0"

_NO_CACHE_NAMES = frozenset(
    {
        "index.html",
        "flutter_bootstrap.js",
        "flutter.js",
        "main.dart.js",
        "flutter_service_worker.js",
        "version.json",
        "manifest.json",
    }
)

_LONG_CACHE_PREFIXES = (
    "canvaskit/",
    "assets/",
    "icons/",
)


def cache_control_for_path(url_path: str) -> str:
    """Return Cache-Control value for a request path (no query string)."""
    path = url_path.split("?", 1)[0]
    if path.startswith("/"):
        path = path[1:]
    name = path.rsplit("/", 1)[-1] if path else ""

    if name in _NO_CACHE_NAMES:
        return NO_CACHE

    for prefix in _LONG_CACHE_PREFIXES:
        if path.startswith(prefix):
            return LONG_CACHE

    if name in ("favicon.png",):
        return LONG_CACHE

    if path.endswith((".wasm", ".symbols", ".frag")):
        return LONG_CACHE

    # Root or unknown — do not cache (safe default)
    return NO_CACHE


class CachedHTTPRequestHandler(http.server.SimpleHTTPRequestHandler):
    def end_headers(self) -> None:
        cc = cache_control_for_path(self.path)
        self.send_header("Cache-Control", cc)
        if cc == NO_CACHE:
            self.send_header("Pragma", "no-cache")
            self.send_header("Expires", "0")
        super().end_headers()


def resolve_web_root() -> str:
    """EXE: web\\ next to executable; dev: build\\web under project."""
    if getattr(sys, "frozen", False):
        base = os.path.dirname(os.path.abspath(sys.executable))
        return os.path.join(base, "web")
    base = os.path.dirname(os.path.abspath(__file__))
    return os.path.join(base, "build", "web")


def main() -> None:
    build_dir = resolve_web_root()
    if not os.path.isdir(build_dir):
        print(f"Error: Web directory not found: {build_dir}")
        if getattr(sys, "frozen", False):
            print("Expected a 'web' folder next to this EXE (with index.html inside).")
        else:
            print("Run 'flutter build web --release' first")
        return
    os.chdir(build_dir)

    with socketserver.TCPServer(("", PORT), CachedHTTPRequestHandler) as httpd:
        print(f"Serving with selective cache on http://0.0.0.0:{PORT}")
        print("Long cache (1 day): canvaskit/, assets/, icons/, .wasm")
        print("No cache: index.html, main.dart.js, flutter_bootstrap.js, version.json")
        print("\nAccess at: http://YOUR_PC_IP:8080/")
        print("Press Ctrl+C to stop")
        httpd.serve_forever()


if __name__ == "__main__":
    main()