"""LAN gateway for the answer tool.

The quiz machine can only reach the intranet, so it cannot talk to
api.deepseek.com directly. Run this on any machine on the same network that
does have internet access, and point the quiz machine at it:

    # on the machine with internet
    python lan-proxy.py --port 8787 --key sk-xxxx

    # in the quiz machine's tools/config.json
    "apiUrl": "http://192.168.1.50:8787/v1/chat/completions",
    "apiKey": "anything"          <- the real key stays on the proxy machine

Endpoints:
    GET  /health                 -> "ok" (use it to check the intranet route)
    POST /v1/chat/completions    -> forwarded to the upstream API unchanged
    any other path               -> forwarded to the same path upstream

Only the standard library is used, so this runs with a bare Python install.
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def parse_args():
    p = argparse.ArgumentParser(description="Reverse proxy to an OpenAI-compatible API, for machines without internet.")
    p.add_argument("--port", type=int, default=8787, help="port to listen on (default 8787)")
    p.add_argument("--bind", default="0.0.0.0", help="address to bind (default 0.0.0.0, i.e. visible on the LAN)")
    p.add_argument("--upstream", default="https://api.deepseek.com", help="upstream base URL")
    p.add_argument("--key", default=os.environ.get("DEEPSEEK_API_KEY", ""), help="API key to inject (or set DEEPSEEK_API_KEY)")
    p.add_argument("--timeout", type=int, default=300, help="upstream timeout seconds (reasoner can be slow)")
    return p.parse_args()


ARGS = None


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        # one short line per request, no headers, no key
        sys.stderr.write("%s  %s\n" % (self.log_date_time_string(), fmt % args))

    def _send(self, code, body, ctype="application/json"):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.split("?")[0] in ("/health", "/"):
            self._send(200, "ok", "text/plain")
            return
        self._forward("GET", None)

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        self._forward("POST", body)

    def _forward(self, method, body):
        url = ARGS.upstream.rstrip("/") + self.path
        req = urllib.request.Request(url, data=body, method=method)

        # Pass the caller's headers through, but always use the key given here:
        # the quiz machine only holds a placeholder.
        for name in ("Content-Type", "Accept"):
            if self.headers.get(name):
                req.add_header(name, self.headers.get(name))
        if not req.has_header("Content-Type"):
            req.add_header("Content-Type", "application/json")
        if ARGS.key:
            req.add_header("Authorization", "Bearer " + ARGS.key)
        elif self.headers.get("Authorization"):
            req.add_header("Authorization", self.headers.get("Authorization"))

        try:
            with urllib.request.urlopen(req, timeout=ARGS.timeout) as resp:
                payload = resp.read()
                self._send(resp.status, payload, resp.headers.get("Content-Type", "application/json"))
        except urllib.error.HTTPError as exc:
            payload = exc.read()
            self._send(exc.code, payload, exc.headers.get("Content-Type", "application/json"))
        except Exception as exc:
            # surface the real reason to the other machine instead of hanging
            self._send(502, json.dumps({"error": {"message": "proxy: " + str(exc)}}))


def main():
    global ARGS
    ARGS = parse_args()
    if not ARGS.key:
        print("warning: no --key given; the caller's Authorization header will be forwarded as-is", file=sys.stderr)

    server = ThreadingHTTPServer((ARGS.bind, ARGS.port), Handler)
    host = ARGS.bind if ARGS.bind != "0.0.0.0" else "<this-machine-ip>"
    print("listening on http://%s:%d  ->  %s" % (host, ARGS.port, ARGS.upstream), file=sys.stderr)
    print("quiz machine config: \"apiUrl\": \"http://%s:%d/v1/chat/completions\"" % (host, ARGS.port), file=sys.stderr)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("bye", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
