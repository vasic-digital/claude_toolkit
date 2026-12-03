#!/usr/bin/env python3
"""jev_failover_server.py - GATE-LOGIC TEST FIXTURE (constitution 11.4.289 class: gate-logic unit test double).
It answers POST /v1/systemone with a FIXED HTTP status chosen by env JEV_FO_CODE (default 200) so the failover tests can
prove classification + cascade decisions. It is NOT evidence that any real Jev endpoint works (see the LIVE test in
test_jev_gate_failover.sh for that). Usage: jev_failover_server.py PORT_FILE ; appends one line per request to JEV_FO_LOG."""
import json, os, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
CODE = int(os.environ.get("JEV_FO_CODE", "200"))
LOG = os.environ.get("JEV_FO_LOG", "")
TAG = os.environ.get("JEV_FO_TAG", "x")
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0); self.rfile.read(n)
        if LOG:
            with open(LOG, "a") as f: f.write("%s %s\n" % (TAG, self.path))
        if CODE == 200:
            body = {"model": "fo-" + TAG, "answers": {"gate": {"type": "choice", "choice": "allow", "confidence": 0.9},
                    "risky": {"type": "noul", "noul": 0.1}, "ask": {"type": "choice", "choice": "allow", "confidence": 0.9}}}
        else:
            body = {"error": {"message": "fixture status %d" % CODE}}
        b = json.dumps(body).encode()
        self.send_response(CODE); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
s = HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(s.server_address[1]))
s.serve_forever()
