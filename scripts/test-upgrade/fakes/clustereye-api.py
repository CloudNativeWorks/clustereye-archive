#!/usr/bin/env python3
"""Fake API binary; helpers.sh fake_api fills in the version.

Serves /health and /version on 8080 and answers every gRPC call on 50051. Its
behaviour is the first word of /run/ce-test/api-behaviour.<version>, else of
/run/ce-test/api-behaviour, else ok:
  ok           serve at once
  crash        exit 1
  hang         run without ever opening a port
  slow_schema  report "schema" in the startup phase file for
               /run/ce-test/slow-schema-seconds (default 5), then serve
  schema_crash like slow_schema, then exit 1 with the file left at "schema"
  stale_schema serve, with "schema" left in the file
  wrong_version report another version than its own
  flap         serve for 3 seconds, then exit 1
  health_flap  serve, but /health fails every other 2 seconds, and "schema" stays
               in the file
  slow         run for /run/ce-test/slow-start-seconds without opening a port, as
               old versions do with a large database, then serve
  slow_crash   the same, then exit 1
  slow_unready like slow, but the port opens first, and /health is ok 3 s later
  index        start the long CREATE INDEX of tests/sessions.sh as psql, kill that
               client, which leaves the server at work, then exit 1
  index_hang   the same, then run without a port, with "schema" in the file
  alter        change the table users as a start does, then serve
  no_grpc      serve, but nothing listens on 50051
  hostile_phase make the phase file an endless one, and never serve
"""
import http.server
import json
import os
import socket
import subprocess
import sys
import threading
import time

VERSION = "@VERSION@"
# The release build leaves this stamp in the binary: buildinfo.Version=@VERSION@
# So does one that has the subcommand upgrade-helper: clustereye-upgrade-helper/1
CTL = "/run/ce-test/"
if sys.argv[1:] == ["upgrade-helper"]:  # started without a request
    with open(CTL + "helper-runs", "a") as f:
        f.write("run\n")
    sys.exit(0)
PHASE = "/var/lib/clustereye/startup-phase"


def read(path, default):
    try:
        with open(path) as f:
            return f.read().split()[0]
    except (OSError, IndexError):
        return default


def phase(name):
    with open(PHASE + ".tmp", "w") as f:
        f.write(name)
    os.replace(PHASE + ".tmp", PHASE)


SERVED = VERSION
READY = 0
PSQL = ["psql", "-Xq", "-h", "127.0.0.1", "-p", "5433", "-U", "clustereye", "-d", "clustereye", "-c"]


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if mode == "health_flap" and self.path == "/health" and int(time.monotonic()) % 4 < 2:
            self.send_error(503)
            return
        if mode == "slow_unready" and self.path == "/health" and time.monotonic() < READY:
            self.send_error(503)
            return
        body = {"/health": {"status": "ok"}, "/version": {"version": SERVED}}.get(self.path)
        data = json.dumps(body or {}, separators=(",", ":")).encode()  # as Go prints it
        self.send_response(200 if body else 404)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


mode = read(CTL + "api-behaviour." + VERSION, read(CTL + "api-behaviour", "ok"))
print("fake api", VERSION, mode, flush=True)
if mode == "crash":
    sys.exit(1)
if mode == "hang":
    time.sleep(86400)
if mode == "hostile_phase":
    os.symlink("/dev/zero", PHASE)
    time.sleep(86400)
if mode == "wrong_version":
    SERVED = "1.6.80" if VERSION == "1.6.81" else "1.6.81"
if mode in ("slow_schema", "schema_crash"):
    phase("schema")
    time.sleep(float(read(CTL + "slow-schema-seconds", "5")))
if mode in ("index", "index_hang"):
    phase("schema")
    client = subprocess.Popen(PSQL + ["CREATE INDEX ON users (slow(id))"])
    time.sleep(1.5)
    client.kill()
    client.wait()
    if mode == "index":
        sys.exit(1)
    time.sleep(86400)
if mode == "alter":
    subprocess.run(PSQL + ["ALTER TABLE users ADD COLUMN IF NOT EXISTS seen int"], check=True)
if mode in ("slow", "slow_crash", "slow_unready"):
    time.sleep(float(read(CTL + "slow-start-seconds", "5")))
READY = time.monotonic() + 3
if mode in ("schema_crash", "slow_crash"):
    sys.exit(1)
phase("schema" if mode in ("stale_schema", "health_flap") else "starting")
if mode == "flap":
    threading.Timer(3, os._exit, (1,)).start()


def receive(conn, size):
    data = b""
    while len(data) < size:
        part = conn.recv(size - len(data))
        if not part:
            raise EOFError
        data += part
    return data


def frame(kind, flags, stream, payload=b""):
    return len(payload).to_bytes(3, "big") + bytes([kind, flags]) + stream.to_bytes(4, "big") + payload


def grpc_connection(conn):
    """Just enough HTTP/2 for nginx: each request gets ":status 200" and no body."""
    try:
        receive(conn, 24)  # the client's preface
        conn.sendall(frame(4, 0, 0))  # SETTINGS
        while True:
            head = receive(conn, 9)
            receive(conn, int.from_bytes(head[:3], "big"))
            stream = int.from_bytes(head[5:], "big")
            if head[3] == 4 and not head[4] & 1:
                conn.sendall(frame(4, 1, 0))
            if head[3] == 1:  # HEADERS
                conn.sendall(frame(1, 5, stream, b"\x88\x0f\x10\x10application/grpc"))
    except (EOFError, OSError):
        conn.close()


def grpc_server(server):
    while True:
        threading.Thread(target=grpc_connection, args=(server.accept()[0],), daemon=True).start()


if mode != "no_grpc":
    grpc = socket.create_server(("127.0.0.1", 50051), backlog=64)
    threading.Thread(target=grpc_server, args=(grpc,), daemon=True).start()
http.server.ThreadingHTTPServer.allow_reuse_address = True
http.server.ThreadingHTTPServer(("127.0.0.1", 8080), Handler).serve_forever()
