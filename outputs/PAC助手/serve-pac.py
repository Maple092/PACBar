"""Loopback-only PAC file server. This is not a forward proxy or a TLS server."""
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import json
import socket
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parent
PORT = 18792
FILES = {"/gpt-v2-http.pac": "gpt-v2-http.pac",
         "/gpt-only.pac": "gpt-v2-http.pac"}


def event(kind, **fields):
    print(json.dumps({"time": datetime.now().astimezone().isoformat(timespec="seconds"),
                      "event": kind, **fields}, ensure_ascii=True), flush=True)


class Handler(BaseHTTPRequestHandler):
    server_version = "LocalPAC/2"
    sys_version = ""

    def setup(self):
        super().setup()
        self.connection.settimeout(10)

    def handle(self):
        try:
            first = self.connection.recv(1, socket.MSG_PEEK)
            if first == b"\x16":
                event("TLS_ON_HTTP_PORT", source_port=self.client_address[1],
                      note="HTTP only. Check the PAC URL starts with http://.")
                return
            super().handle()
        except (BrokenPipeError, ConnectionResetError, TimeoutError):
            event("CLIENT_DISCONNECTED", source_port=self.client_address[1])

    def log_message(self, fmt, *args):
        # Avoid dumping binary TLS data, query strings, credentials, or arbitrary headers.
        pass

    def do_GET(self):
        self.serve(send_body=True)

    def do_HEAD(self):
        self.serve(send_body=False)

    def serve(self, send_body):
        path = urlsplit(self.path).path
        if path == "/health":
            data = b"Local PAC server v2 is running.\n"
            mime = "text/plain; charset=utf-8"
        elif path in FILES:
            try:
                data = (ROOT / FILES[path]).read_bytes()
            except OSError:
                self.send_error(503, "PAC file unavailable")
                event("FILE_UNAVAILABLE", path=path)
                return
            mime = "application/x-ns-proxy-autoconfig; charset=utf-8"
        else:
            self.send_error(404)
            event("UNKNOWN_PATH", source_port=self.client_address[1])
            return
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store, no-cache, must-revalidate")
        self.send_header("Pragma", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        event("HTTP_REQUEST", method=self.command, path=path, status=200,
              source_port=self.client_address[1],
              user_agent=self.headers.get("User-Agent", "(not provided)")[:240])
        if send_body:
            try:
                self.wfile.write(data)
            except (BrokenPipeError, ConnectionResetError):
                event("CLIENT_DISCONNECTED", source_port=self.client_address[1], path=path)


if __name__ == "__main__":
    try:
        server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    except OSError as exc:
        raise SystemExit(f"Cannot start PAC server: {exc}\nStop the old server with Ctrl+C first.")
    server.daemon_threads = True
    print(f"HTTP PAC: http://127.0.0.1:{PORT}/gpt-v2-http.pac", flush=True)
    print(f"Health check: http://127.0.0.1:{PORT}/health", flush=True)
    print("Keep this window open. Ctrl+C stops the server. No system settings are changed.", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nPAC server stopped.", flush=True)
    finally:
        server.server_close()
