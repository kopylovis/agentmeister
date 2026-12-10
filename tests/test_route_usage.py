import base64
from datetime import date
import os
from pathlib import Path
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec/agentmeister/lib"))
import agent_traffic
import route_usage


class Echo(socketserver.BaseRequestHandler):
    def handle(self):
        while True:
            data = self.request.recv(4096)
            if not data:
                break
            self.request.sendall(data)


def headers(conn):
    value = b""
    while not value.endswith(b"\r\n\r\n"):
        b = conn.recv(1)
        if not b:
            break
        value += b
    return value


class Traffic(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        for obj in [patch.dict(os.environ, XDG_STATE_HOME=tmp.name), patch.object(route_usage, "STATE_HOME", tmp.name)]:
            obj.start()
            self.addCleanup(obj.stop)
        self.origin = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Echo)
        threading.Thread(target=self.origin.serve_forever, daemon=True).start()
        self.addCleanup(self.origin.server_close)
        self.addCleanup(self.origin.shutdown)

    def start_meter(self, route="direct", upstream=None):
        env = {}
        _, proc = agent_traffic.attach(env, route, upstream)
        def stop():
            proc.terminate()
            proc.wait(timeout=5)
        self.addCleanup(stop)
        return urlsplit(env["HTTPS_PROXY"])

    def tunnel(self, url, credentials=True):
        conn = socket.create_connection(("127.0.0.1", url.port), timeout=3)
        self.addCleanup(conn.close)
        auth = base64.b64encode((url.username + ":" + url.password).encode())
        target = "127.0.0.1:" + str(self.origin.server_address[1])
        request = "CONNECT " + target + " HTTP/1.1\r\nHost: " + target + "\r\n"
        conn.sendall(request.encode() + (b"Proxy-Authorization: Basic " + auth + b"\r\n" if credentials else b"") + b"\r\n")
        return conn, headers(conn)

    def test_limit_is_shared_and_reconnects_after_increase(self):
        a, b = self.start_meter(), self.start_meter()
        route_usage.set_limit("direct", 10)
        _, refused = self.tunnel(a, credentials=False)
        self.assertIn(b"407", refused)
        conn, status = self.tunnel(a)
        self.assertIn(b"200", status)
        idle, _ = self.tunnel(b)
        conn.sendall(b"hello")
        self.assertEqual(conn.recv(5), b"hello")
        self.assertEqual(idle.recv(1), b"")
        self.assertIn(b"403", self.tunnel(b)[1])
        r = next(r for r in route_usage.snapshot(7) if r["id"] == "direct")
        self.assertEqual((r["received"], r["sent"], r["month"]), (5, 5, 10))
        route_usage.set_limit("direct", 0)
        self.assertIn(b"200", self.tunnel(a)[1])

    def test_named_route_only_uses_its_upstream(self):
        class Upstream(socketserver.StreamRequestHandler):
            def handle(self):
                req = self.rfile.readline()
                while self.rfile.readline() not in (b"\r\n", b""):
                    pass
                self.wfile.write(b"HTTP/1.1 200 OK\r\n\r\n")
                if req.startswith(b"CONNECT "):
                    self.wfile.write(self.rfile.read(3).upper())

        with socketserver.ThreadingTCPServer(("127.0.0.1", 0), Upstream) as upstream:
            threading.Thread(target=upstream.serve_forever, daemon=True).start()
            try:
                url = self.start_meter("proxy:ge", upstream.server_address[1])
                conn, status = self.tunnel(url)
                self.assertIn(b"200", status)
                conn.sendall(b"abc")
                self.assertEqual(conn.recv(3), b"ABC")
                with route_usage.connect() as db:
                    self.assertEqual(db.execute("SELECT route,rx,tx FROM daily").fetchall(), [("proxy:ge",3,3)])
            finally:
                upstream.shutdown()

    def test_direct_harness_keeps_command_running_after_refusal(self):
        class Origin(socketserver.StreamRequestHandler):
            def handle(self):
                self.server.request_line = self.rfile.readline()
                self.server.headers = []
                while True:
                    line = self.rfile.readline()
                    if line in (b"\r\n", b""):
                        break
                    self.server.headers.append(line.lower())
                self.wfile.write(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")

        with socketserver.ThreadingTCPServer(("127.0.0.1", 0), Origin) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            self.addCleanup(server.shutdown)
            lib = str(Path(agent_traffic.__file__).parent)
            code = ("import sys; sys.path.insert(0,sys.argv[1]); import harness_launch; "
                    "harness_launch.exec_session(sys.argv[2:],None,None,'direct')")
            env = dict(os.environ, AGENTMEISTER_METER_AGENT="1")
            args = [sys.executable, "-c", code, lib, "/bin/sh", "-c",
                    '/usr/bin/curl -q --noproxy "" -sS --max-time 3 -w " %{http_code}" "$1"; echo " shell OK"',
                    "sh", f"http://127.0.0.1:{server.server_address[1]}/test"]
            def request():
                return subprocess.check_output(args, env=env, text=True, timeout=8).strip()

            self.assertEqual(request(), "ok 200 shell OK")
            self.assertEqual(server.request_line, b"GET /test HTTP/1.1\r\n")
            self.assertFalse(any(h.startswith(b"proxy-authorization:") for h in server.headers))
            route_usage.set_limit("direct", 1)
            self.assertEqual(request(), "403 shell OK")

    def test_month_and_route_boundaries(self):
        with route_usage.connect() as db:
            db.execute("INSERT INTO limits VALUES('direct',100)")
            db.executemany("INSERT INTO daily VALUES(?,?,?,?)", [
                ("direct","2026-11-30",40,60), ("direct","2026-12-01",20,10), ("proxy:ge","2026-12-01",95,90)])
            self.assertEqual(route_usage.remaining(db,"direct",date(2026,12,10)),70)
            self.assertEqual(route_usage.remaining(db,"direct",date(2027,1,1)),100)
