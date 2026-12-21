#!/usr/bin/env python3
"""Local archive.clustereye.com: serves the current directory on port 9000.

While /run/ce-test/sidecar-status exists, requests for *.sha256 get that HTTP
status, or a closed connection when it says "drop".
"""
import http.server

CTL = "/run/ce-test/sidecar-status"


class Handler(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        try:
            with open(CTL) as f:
                status = f.read().strip()
        except OSError:
            status = ""
        if status and self.path.endswith(".sha256"):
            if status == "drop":
                self.close_connection = True
                return
            self.send_error(int(status))
            return
        super().do_GET()

    def log_message(self, *args):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", 9000), Handler).serve_forever()
