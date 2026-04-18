#!/usr/bin/env python3
"""Minimal HTTP/1.1 echo server with configurable artificial delay."""

import argparse
import signal
import socketserver
import sys
import time
from http.server import BaseHTTPRequestHandler


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    delay_ms = 50
    body = b"ok"

    def log_message(self, *args, **kwargs):
        pass

    def do_GET(self):
        time.sleep(self.delay_ms / 1000.0)
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(self.body)))
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        self.wfile.write(self.body)


class ThreadedHTTPServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    allow_reuse_address = True
    daemon_threads = True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=18090)
    parser.add_argument("--delay-ms", type=int, default=50)
    parser.add_argument("--body", type=str, default="ok")
    args = parser.parse_args()

    Handler.delay_ms = args.delay_ms
    Handler.body = args.body.encode("utf-8")

    server = ThreadedHTTPServer(("127.0.0.1", args.port), Handler)

    def shutdown(signum, frame):
        server.shutdown()
        sys.exit(0)

    signal.signal(signal.SIGTERM, shutdown)
    signal.signal(signal.SIGINT, shutdown)

    try:
        server.serve_forever()
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
