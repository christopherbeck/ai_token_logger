#!/usr/bin/env bash
#
# Level 1 - Purpose
#   Start a local mock REST endpoint for AI Usage Logger smoke tests.
#
# Level 2 - Operational Flow
#   1. Resolve host, port, and output directory from environment variables or
#      local defaults.
#   2. Start an embedded Python HTTP server.
#   3. For each POST, write the raw request body to disk, print a readable JSON
#      preview when possible, and return HTTP 202.
#
# Level 3 - Implementation Notes
#   - The mock endpoint stores received payloads under mock-received/ by default
#     so logger behavior can be inspected without a real Oracle endpoint.
#   - The server intentionally accepts any POST path; tests care about payload
#     shape and delivery mechanics, not route enforcement.
#   - This process runs until interrupted by the caller.
set -euo pipefail

# Global configuration:
#   HOST/PORT define the local bind address.
#   SCRIPT_DIR/PLUGIN_DIR locate the plugin root.
#   OUT_DIR is where received request bodies are stored.
HOST="${AI_USAGE_LOGGER_MOCK_HOST:-127.0.0.1}"
PORT="${AI_USAGE_LOGGER_MOCK_PORT:-8080}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUT_DIR="${AI_USAGE_LOGGER_MOCK_OUT_DIR:-${PLUGIN_DIR}/mock-received}"

mkdir -p "${OUT_DIR}"

# Procedure: embedded Python mock server
# Inputs:
#   argv[1] host: address to bind.
#   argv[2] port: TCP port to listen on.
#   argv[3] out_dir: directory for captured payload files.
# Outputs:
#   Writes received POST bodies to out_dir and returns HTTP 202 responses.
python3 - "${HOST}" "${PORT}" "${OUT_DIR}" <<'PY'
import datetime as dt
import http.server
import json
import sys
from pathlib import Path

host = sys.argv[1]
port = int(sys.argv[2])
out_dir = Path(sys.argv[3]).resolve()

class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        """Handle one logger POST request.

        Inputs:
            HTTP request body from self.rfile.
        Outputs:
            A timestamped payload file, terminal preview, and HTTP 202 response.
        """
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        stamp = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        target = out_dir / f"{stamp}-usage-event.json"
        target.write_bytes(body)
        # if/else: print formatted JSON when possible; otherwise print a safe
        # replacement-decoded text view of the raw body.
        try:
            parsed = json.loads(body.decode("utf-8"))
            print(json.dumps(parsed, indent=2), flush=True)
        except Exception:
            print(body.decode("utf-8", errors="replace"), flush=True)
        self.send_response(202)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"status":"accepted"}')

    def log_message(self, message, *args):
        """Route BaseHTTPRequestHandler logs to stdout with immediate flushing."""
        print(f"{self.address_string()} - {message % args}", flush=True)

print(f"Mock AI Usage Logger endpoint listening on http://{host}:{port}/ai-usage-logger/v1/events", flush=True)
print(f"Writing received payloads to {out_dir}", flush=True)
# serve_forever is the main loop; the user stops it with Ctrl-C or process kill.
http.server.ThreadingHTTPServer((host, port), Handler).serve_forever()
PY
