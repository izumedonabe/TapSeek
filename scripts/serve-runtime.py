"""Offer only the pinned test runtime, without listing workspace files or logging clients."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import argparse, hashlib, socket
root = Path(__file__).resolve().parents[1]
data = (root / ".cache/dsh.js").read_bytes()
pin = hashlib.sha256(data).hexdigest()
if f"DSH_SHA256 = {pin}" not in (root / "ios/Runtime.xcconfig").read_text():
    raise SystemExit("Runtime pin mismatch")
class Runtime(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/dsh.js":
            return self.send_error(404)
        self.send_response(200)
        self.send_header("Content-Type", "application/javascript")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
        print("Runtime served", flush=True)
    def log_message(self, *args):
        pass
if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--lan", action="store_true", help="Serve on trusted LAN for phone setup")
    parser.add_argument("--once", action="store_true", help="Only accept a single request")
    args = parser.parse_args()
    with ThreadingHTTPServer(("0.0.0.0" if args.lan else "127.0.0.1", 8765), Runtime) as server:
        print("http://" + (socket.gethostname() if args.lan else "127.0.0.1") + ":8765/dsh.js", flush=True)
        try:
            if args.once:
                server.daemon_threads = False
                server.handle_request()
            else:
                server.serve_forever()
        except KeyboardInterrupt:
            pass
