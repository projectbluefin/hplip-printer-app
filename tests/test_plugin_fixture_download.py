"""The HP plugin fixture download survives a transfer that is cut off part way.

curl's --retry alone does not cover a partial file (exit 18).
"""

import re
import shlex
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
WORKFLOW = ROOT / ".github/workflows/plugin-verification.yml"
BODY = b"complete"


def curl_options():
    steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["verify"]["steps"]
    script = next(s["run"] for s in steps if s.get("name", "").startswith("Fetch official"))
    options = re.search(r'curl (.*?)"https://', script, re.DOTALL).group(1)
    # The test server is plain HTTP on the loopback address.
    return shlex.split(options.replace("=https", "=http"))


class PluginFixtureDownloadTests(unittest.TestCase):
    def test_cut_off_transfer_is_retried(self):
        requests = []

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                requests.append(self.path)
                self.send_response(200)
                self.send_header("Content-Length", str(len(BODY)))
                self.end_headers()
                self.wfile.write(BODY[:3] if len(requests) == 1 else BODY)

            def log_message(self, *args):
                pass

        server = HTTPServer(("127.0.0.1", 0), Handler)
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "plugin.run"
            result = subprocess.run(
                ["curl", *curl_options(), "--noproxy", "*",
                 f"http://127.0.0.1:{server.server_port}/", "-o", str(output)],
                capture_output=True, text=True, check=False, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(output.read_bytes(), BODY)
        self.assertEqual(len(requests), 2)


if __name__ == "__main__":
    unittest.main()
