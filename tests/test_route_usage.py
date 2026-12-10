import asyncio
from contextlib import redirect_stderr
from datetime import date
import io
import os
from pathlib import Path
import socket
import socketserver
import sqlite3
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

    def start_meter(self, route="direct"):
        env = {}
        _, proc = agent_traffic.attach(env, route)
        def stop():
            proc.terminate()
            proc.wait(timeout=5)
        self.addCleanup(stop)
        return urlsplit(env["HTTPS_PROXY"])

    def tunnel(self, url):
        conn = socket.create_connection(("127.0.0.1", url.port), timeout=3)
        self.addCleanup(conn.close)
        target = "127.0.0.1:" + str(self.origin.server_address[1])
        conn.sendall(("CONNECT " + target + " HTTP/1.1\r\nHost: " + target + "\r\n\r\n").encode())
        return conn, headers(conn)

    def test_limit_is_shared_and_reconnects_after_increase(self):
        a, b = self.start_meter(), self.start_meter()
        route_usage.set_limit("direct", 10)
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

    def test_meter_port_is_exported(self):
        env = {}
        port, proc = agent_traffic.attach(env, "direct")
        self.addCleanup(proc.wait, 5)
        self.addCleanup(proc.terminate)
        self.assertEqual(env["AGENTMEISTER_METER_PORT"], str(port))
        # no credentials in the URL: CFNetwork tools would try to store them in the keychain
        self.assertEqual(env["HTTPS_PROXY"], f"http://127.0.0.1:{port}")

    def test_counts_are_batched_until_flush(self):
        meter = agent_traffic.Meter("direct")
        self.addCleanup(meter.db.close)

        class Sink:
            def __init__(self):
                self.data = b""

            def write(self, data):
                self.data += data

            async def drain(self):
                pass

        sink = Sink()
        commits = []
        meter.db.set_trace_callback(lambda sql: commits.append(sql) if sql.upper().startswith("COMMIT") else None)

        async def stream():
            for _ in range(200):
                await meter.write(sink, b"x" * 10, True)
            await meter.write(sink, b"abc", False)

        asyncio.run(stream())
        self.assertEqual(len(sink.data), 2003)
        with route_usage.connect() as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM daily").fetchone()[0], 0)
        self.assertIsNone(meter.flush())
        self.assertEqual(len(commits), 1)
        with route_usage.connect() as db:
            self.assertEqual(db.execute("SELECT route,rx,tx FROM daily").fetchall(), [("direct", 2000, 3)])
        # a limit caps the batch in memory, before the database sees it
        route_usage.set_limit("direct", 2010)
        self.assertEqual(meter.flush(), 7)
        with self.assertRaises(ConnectionAbortedError), redirect_stderr(io.StringIO()):
            asyncio.run(meter.write(sink, b"y" * 10, True))
        self.assertTrue(sink.data.endswith(b"abc" + b"y" * 7))
        self.assertEqual(meter.flush(), 0)

    def test_serve_loop_survives_database_errors(self):
        meter = agent_traffic.Meter("direct")
        meter.rx = 42

        class Broken:
            def execute(self, *args):
                raise sqlite3.OperationalError("database is locked")

            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

        real, meter.db = meter.db, Broken()
        self.addCleanup(real.close)
        meter.connections.add(object())
        listener = socket.socket()
        listener.bind(("127.0.0.1", 0))
        a, b = socket.socketpair()
        for sock in (listener, a, b):
            self.addCleanup(sock.close)

        async def run():
            task = asyncio.create_task(meter.serve(listener, a, os.getppid()))
            await asyncio.sleep(agent_traffic.FLUSH * 3)
            self.assertFalse(task.done())
            meter.db = real
            await asyncio.sleep(agent_traffic.FLUSH * 2)
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

        with patch.object(agent_traffic, "FLUSH", 0.05):
            asyncio.run(run())
        self.assertEqual(meter.rx, 0)  # kept in memory while the database failed, written once it came back
        with route_usage.connect() as db:
            self.assertEqual(db.execute("SELECT rx FROM daily").fetchall(), [(42,)])

    def test_direct_tab_starts_unmetered_when_the_meter_fails(self):
        lib = Path(agent_traffic.__file__).parent
        # the meter helper can't open its database: a folder sits where the file should be
        db = Path(route_usage.app_dir(os.environ["XDG_STATE_HOME"])) / "traffic" / "usage.sqlite"
        db.mkdir(parents=True)
        # cli.sh and harness_launch clear the proxy variables before a direct tab
        env = {k: v for k, v in os.environ.items() if "proxy" not in k.lower()}
        env.update(AGENTMEISTER_LANG="en", AGENTMEISTER_METER_PORT="1")
        out = subprocess.run([sys.executable, str(lib / "agent_traffic.py"), "direct", "/bin/sh", "-c",
                              'echo "${HTTPS_PROXY:-none} ${AGENTMEISTER_METER_PORT:-none}"'],
                             env=env, capture_output=True, text=True, timeout=20)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(out.stdout.strip(), "none none")
        self.assertIn("traffic meter didn't start", out.stderr)
        self.assertNotIn("Traceback", out.stderr)
        with patch.object(agent_traffic, "attach", side_effect=OSError("boom")), \
                patch.object(agent_traffic.os, "execvpe") as execvpe, \
                patch.object(sys, "argv", ["agent_traffic.py", "direct", "claude"]), \
                redirect_stderr(io.StringIO()) as err:
            agent_traffic.main()
        self.assertEqual(execvpe.call_args[0][:2], ("claude", ["claude"]))
        self.assertIn("boom", err.getvalue())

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
