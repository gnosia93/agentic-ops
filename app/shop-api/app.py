"""shop-api: a tiny HTTP service with built-in fault switches for the agentic-ops demo.

Fault modes (env FAULT):
  none     - healthy (default)
  memleak  - leaks ~16 MiB/s after start until the container is OOMKilled
  crash    - exits at start-up because a required setting is "missing"
"""
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = os.environ.get("APP_VERSION", "v1")
FAULT = os.environ.get("FAULT", "none")
CACHE_MAX_MB = os.environ.get("CACHE_MAX_MB", "64")


def log(msg, **kw):
    print(json.dumps({"ts": time.strftime("%Y-%m-%dT%H:%M:%S"), "msg": msg, **kw}), flush=True)


def leak_memory():
    """Simulates an unbounded in-memory cache: entries are added but never evicted."""
    cache = []
    while True:
        cache.append(bytearray(16 * 1024 * 1024))
        log("cache grew", entries=len(cache), approx_mb=len(cache) * 16, cache_max_mb=CACHE_MAX_MB)
        time.sleep(1)


class Handler(BaseHTTPRequestHandler):
    def _send(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/healthz":
            self._send(200, {"status": "ok"})
        elif self.path == "/":
            self._send(200, {"service": "shop-api", "version": VERSION, "items": ["apple", "banana", "cherry"]})
        else:
            self._send(404, {"error": "not found"})

    def log_message(self, fmt, *args):  # quiet access log
        pass


def main():
    log("starting shop-api", version=VERSION, fault=FAULT)
    if FAULT == "crash":
        log("FATAL: required setting PAYMENT_GATEWAY_URL is not set", level="error")
        sys.exit(1)
    if FAULT == "memleak":
        log("cache enabled", cache_max_mb="unbounded" if CACHE_MAX_MB == "0" else CACHE_MAX_MB)
        threading.Thread(target=leak_memory, daemon=True).start()
    ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()


if __name__ == "__main__":
    main()
