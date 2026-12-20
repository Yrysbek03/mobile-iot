#!/usr/bin/env python3
"""Lab 11: имитация ротации — HTTPS на ЗАПАСНОМ ключе (certs/api/backup.*), :8444."""
import http.server
import ssl
import sys


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b'{"status":"ok","key":"backup"}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


port = int(sys.argv[1]) if len(sys.argv) > 1 else 8444
srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain("certs/api/backup.crt", "certs/api/backup.key")
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
