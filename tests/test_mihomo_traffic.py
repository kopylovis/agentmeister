from contextlib import redirect_stderr
import http.server
import io
import json
import os
from pathlib import Path
import socketserver
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import MagicMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec/agentmeister/lib"))
import mihomo_traffic  # noqa: E402
import proxy  # noqa: E402
import route_usage  # noqa: E402

# proxy.run переносит выключатели защиты в закрытый файл рядом с config: настоящие настройки тесты не трогают
_CONFIG_DIR = tempfile.TemporaryDirectory()
_CONFIG = patch.object(proxy.mnrhlib, "CONFIG", os.path.join(_CONFIG_DIR.name, "config"))


def setUpModule():
    _CONFIG.start()


def tearDownModule():
    _CONFIG.stop()
    _CONFIG_DIR.cleanup()


ROUTES = {17890: "proxy", 17892: "proxy:main", 17893: "proxy:ge"}


class Controller(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    """GET /connections and DELETE /connections/<id> like mihomo's controller socket."""
    daemon_threads = True

    def __init__(self, path):
        self.conns = []
        self.deleted = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def address_string(self):
                return "unix"

            def do_GET(handler):
                body = json.dumps({"downloadTotal": 0, "uploadTotal": 0, "connections": self.conns}).encode()
                handler.send_response(200)
                handler.send_header("Content-Type", "application/json")
                handler.send_header("Content-Length", str(len(body)))
                handler.end_headers()
                handler.wfile.write(body)

            def do_DELETE(handler):
                self.deleted.append(handler.path.rsplit("/", 1)[1])
                self.conns = [c for c in self.conns if c["id"] != self.deleted[-1]]
                handler.send_response(204)
                handler.end_headers()

        super().__init__(path, Handler)

    def set(self, *conns):
        self.conns = [{"id": cid, "upload": up, "download": down, "chains": ["DIRECT"],
                       "metadata": {"network": "tcp", "type": "HTTP Connect", "inboundPort": str(port),
                                    "inboundName": "in-x", "host": "api.example.com"}}
                      for cid, port, up, down in conns]


class MihomoTraffic(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        for obj in [patch.dict(os.environ, XDG_STATE_HOME=tmp.name), patch.object(route_usage, "STATE_HOME", tmp.name)]:
            obj.start()
            self.addCleanup(obj.stop)
        self.sock = os.path.join(tmp.name, "m.sock")
        self.ctl = Controller(self.sock)
        threading.Thread(target=self.ctl.serve_forever, daemon=True).start()
        self.addCleanup(self.ctl.server_close)
        self.addCleanup(self.ctl.shutdown)

    def poller(self, route="proxy:ge"):
        p = mihomo_traffic.Poller(route, lambda: ROUTES, self.sock)
        self.addCleanup(p.close_db)
        return p

    def limit(self, route, value):
        with route_usage.connect() as db:
            db.execute("DELETE FROM limits WHERE route=?", (route,))
            if value:
                db.execute("INSERT INTO limits VALUES(?,?)", (route, value))

    def totals(self):
        with route_usage.connect() as db:
            return {r: (rx, tx) for r, rx, tx in db.execute("SELECT route, SUM(rx), SUM(tx) FROM daily GROUP BY route")}

    def test_parses_mihomo_connections(self):
        self.ctl.set(("a", 17893, 10, 20), ("b", 17890, 1, 2))
        self.ctl.conns.append({"id": "bad", "upload": 1, "download": 1, "metadata": {"inboundPort": ""}})
        self.assertEqual(mihomo_traffic.connections(self.sock), [("a", 17893, 10, 20), ("b", 17890, 1, 2)])

    def test_pollers_of_several_sessions_charge_each_byte_once(self):
        a, b = self.poller(), self.poller("proxy")
        self.ctl.set(("c1", 17893, 100, 1000), ("c2", 17890, 5, 50), ("probe", 17939, 7, 7))
        a.step(now=1000)
        b.step(now=1000)  # the same snapshot from the other session
        self.assertEqual(self.totals(), {"proxy:ge": (1000, 100), "proxy": (50, 5)})
        self.ctl.set(("c1", 17893, 150, 1600))
        b.step(now=1002)
        a.step(now=1003)
        self.assertEqual(self.totals(), {"proxy:ge": (1600, 150), "proxy": (50, 5)})
        # a poller with an older snapshot still finds the row of c2 and charges nothing twice
        with route_usage.connect() as db:
            route_usage.count_connections(db, [("c2", "proxy", 50, 5), ("c1", "proxy:ge", 1000, 100)], 1004)
            self.assertEqual(db.execute("SELECT COUNT(*) FROM conns").fetchone()[0], 2)
        self.assertEqual(self.totals(), {"proxy:ge": (1600, 150), "proxy": (50, 5)})
        # rows of connections mihomo no longer lists go away after the TTL
        self.ctl.set()
        a.step(now=1004 + route_usage.CONN_TTL + 1)
        with route_usage.connect() as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM conns").fetchone()[0], 0)

    def test_route_over_its_limit_loses_its_connections(self):
        self.limit("proxy:ge", 100)
        p = self.poller()
        self.ctl.set(("ge1", 17893, 10, 40), ("other", 17890, 500, 500))
        with redirect_stderr(io.StringIO()) as err:
            self.assertEqual(p.step(now=1), set())
            self.ctl.set(("ge1", 17893, 30, 90), ("ge2", 17893, 0, 0), ("other", 17890, 900, 900))
            self.assertEqual(p.step(now=2), {"proxy:ge"})
            self.assertEqual(sorted(self.ctl.deleted), ["ge1", "ge2"])
            self.ctl.set(("ge3", 17893, 1, 1))
            p.step(now=3)  # still blocked: new connections are closed as well, the warning stays single
        self.assertEqual(sorted(self.ctl.deleted), ["ge1", "ge2", "ge3"])
        self.assertEqual(err.getvalue().count("proxy:ge"), 1)
        self.limit("proxy:ge", None)
        self.ctl.set(("ge4", 17893, 1, 1))
        self.assertEqual(p.step(now=4), set())
        self.assertNotIn("ge4", self.ctl.deleted)
        self.assertFalse(p.warned)

    def test_poller_survives_missing_controller_and_broken_database(self):
        p = mihomo_traffic.Poller("proxy", lambda: ROUTES, self.sock + ".missing", interval=0.02)
        p.start()
        time.sleep(0.1)
        self.assertTrue(p.is_alive())
        p.sock = self.sock
        self.ctl.set(("x", 17890, 1, 2))
        with patch.object(route_usage, "count_connections", side_effect=route_usage.sqlite3.OperationalError("locked")):
            time.sleep(0.1)
            self.assertTrue(p.is_alive())
        deadline = time.time() + 3
        while self.totals() != {"proxy": (2, 1)} and time.time() < deadline:
            time.sleep(0.02)
        p.stop()
        self.assertFalse(p.is_alive())
        self.assertEqual(self.totals(), {"proxy": (2, 1)})


class ProxyRun(unittest.TestCase):
    def test_proxy_tab_goes_straight_to_mihomo_and_starts_the_poller(self):
        child = MagicMock()
        child.wait.return_value = 0
        with tempfile.TemporaryDirectory() as tmp, \
                patch.multiple(proxy, STATE=tmp, LOCK=tmp + "/lock", HOLDERS=tmp + "/holders",
                               EXIT=tmp + "/exit", PAGE=tmp + "/page"), \
                patch.object(proxy, "configured", return_value=True), \
                patch.object(proxy, "port", return_value=17890), \
                patch.object(proxy, "start"), patch.object(proxy, "stop"), \
                patch.object(proxy, "ensure_watch"), \
                patch.object(proxy, "in_session", return_value=False), \
                patch.object(proxy, "start_traffic_poller") as poller, \
                patch.object(proxy.subprocess, "Popen", return_value=child) as popen, \
                patch.object(proxy.signal, "signal"), \
                patch.dict(os.environ, AGENTMEISTER_METER_AGENT="1", AGENTMEISTER_METER_PORT="51751"):
            self.assertEqual(proxy.run(["codex"], sandbox=False), 0)
        env = popen.call_args.kwargs["env"]
        self.assertEqual(env["HTTPS_PROXY"], "http://127.0.0.1:17890")
        self.assertEqual(env["ALL_PROXY"], "socks5h://127.0.0.1:17890")
        self.assertNotIn("AGENTMEISTER_METER_AGENT", env)
        self.assertNotIn("AGENTMEISTER_METER_PORT", env)
        poller.assert_called_once_with("proxy")
        poller.return_value.stop.assert_called_once()

    def test_routes_follow_the_listener_ports(self):
        with patch.object(proxy, "port", return_value=17890), \
                patch.object(proxy, "extra_subs", return_value={"ge": {"port": 17893}}), \
                patch.object(proxy, "main_strict_port", return_value=17892):
            self.assertEqual(proxy.traffic_routes(), ROUTES)
        # without extra subscriptions the main one has no port of its own
        with patch.object(proxy, "port", return_value=17890), patch.object(proxy, "extra_subs", return_value={}):
            self.assertEqual(proxy.traffic_routes(), {17890: "proxy"})


if __name__ == "__main__":
    unittest.main()
