"""Minimal Traefik forwardAuth server validating Authorization: Bearer <token>."""

import hmac
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOKEN = os.environ.get("VALHALLA_BEARER_TOKEN", "").strip()
if not TOKEN:
    print("FATAL: VALHALLA_BEARER_TOKEN is not set", file=sys.stderr)
    sys.exit(1)


class BearerAuthHandler(BaseHTTPRequestHandler):
    """Validates Bearer token on incoming Traefik forwardAuth requests."""

    def _authorize(self) -> None:
        auth_header = self.headers.get("Authorization", "")
        if auth_header.startswith("Bearer "):
            provided = auth_header[len("Bearer "):].strip()
            if hmac.compare_digest(provided, TOKEN):
                self.send_response(200)
                self.end_headers()
                return

        self.send_response(401)
        self.send_header("WWW-Authenticate", "Bearer")
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"error":"Unauthorized"}')

    def do_GET(self) -> None:
        self._authorize()

    def do_POST(self) -> None:
        self._authorize()

    def do_HEAD(self) -> None:
        self._authorize()

    def log_message(self, format: str, *args: object) -> None:
        # Log only failed auth attempts to keep container logs quiet.
        if len(args) >= 2 and str(args[1]) != "200":
            super().log_message(format, *args)


if __name__ == "__main__":
    server = ThreadingHTTPServer(("0.0.0.0", 8080), BearerAuthHandler)
    print("Bearer forwardAuth listening on :8080")
    server.serve_forever()
