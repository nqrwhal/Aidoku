#!/usr/bin/env python3
"""Local-only fixtures for Cloudflare integration tests."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer, SimpleHTTPRequestHandler
import os
from pathlib import Path
from threading import Thread

ROOT = Path(__file__).parent
RESULTS_FILE = Path(os.environ.get("CF_RESULTS_FILE", ROOT / "integration-results.log"))

retry_count = 0
retry_requests = []

class RetryHandler(BaseHTTPRequestHandler):
    def go(self):
        global retry_count
        retry_count += 1
        retry_requests.append(f"{self.command} {self.path}")
        if retry_count == 1:
            body = '<!doctype html><html><head><title>Just a moment...</title></head><body><p>Checking browser</p><iframe src="https://challenges.cloudflare.com/cdn-cgi/challenge-platform/h/b/turnstile/f/av0/rch/test0/1x00000000000000000000AA/auto/fbE/new/normal?lang=auto"></iframe></body></html>'
            self.send_response(403)
        else:
            body = '<!doctype html><html><head><title>Fixture Ready</title></head><body>DETERMINISTIC-RETRY-OK</body></html>'
            self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", len(body.encode()))
        self.end_headers()
        self.wfile.write(body.encode())

    do_GET = go
    do_POST = go

    def log_message(self, *_):
        pass


class ResultHandler(BaseHTTPRequestHandler):
    def do_POST(self):
        data = self.rfile.read(int(self.headers.get('Content-Length', '0')))
        with RESULTS_FILE.open('ab') as f:
            f.write(data)
            f.write(b'\n')
        print(data.decode('utf-8', errors='replace'), flush=True)
        self.send_response(204)
        self.end_headers()

    def log_message(self, *_):
        pass


def serve():
    import signal

    def stop(signum, _):
        for record in retry_requests:
            print(f"Retry request: {record}", flush=True)
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)

    root = str(ROOT / "turnstile")

    class TurnstileHandler(SimpleHTTPRequestHandler):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, directory=root, **kwargs)

    turnstile = ThreadingHTTPServer(("127.0.0.1", 8765), TurnstileHandler)
    retry = ThreadingHTTPServer(("127.0.0.1", 8766), RetryHandler)
    results = ThreadingHTTPServer(("127.0.0.1", 8767), ResultHandler)
    Thread(target=turnstile.serve_forever, daemon=True).start()
    Thread(target=results.serve_forever, daemon=True).start()
    print("Fixture servers on :8765 and :8766", flush=True)
    retry.serve_forever()

if __name__ == "__main__":
    serve()
