"""Traffic of proxy tabs, counted from mihomo itself rather than through a meter in front of it.

The proxy session runner polls GET /connections on mihomo's controller socket every POLL seconds and charges the
growth of every connection's upload/download to the route of the listener it came in on ("proxy" for the cascade
port, "proxy:<subscription>" for a subscription's own port). Every running proxy session polls, so the counting is
idempotent: the usage database keeps the totals already charged per connection and each poll charges only the
difference, in one transaction (route_usage.count_connections).

Limits: a connection that opens and closes between two polls is never seen, so its bytes are missed. The same goes
for the last bytes a connection moved after the poll before it closed. A route over its monthly limit has its
connections closed (DELETE /connections/<id>) on every poll while it stays over, so up to POLL seconds of traffic
can pass the limit."""
from datetime import date
import http.client
import json
import socket
import sqlite3
import sys
import threading
import time
from pathlib import Path
import urllib.parse

sys.path.insert(0, str(Path(__file__).resolve().parent))
import route_usage  # noqa: E402
from mnrhlib import tr  # noqa: E402

POLL = 1.5
TIMEOUT = 2


class UnixHTTP(http.client.HTTPConnection):
    def __init__(self, path, timeout):
        super().__init__("mihomo", timeout=timeout)
        self.unix_path = path

    def connect(self):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        try:
            sock.connect(self.unix_path)
        except OSError:
            sock.close()
            raise
        self.sock = sock


def request(sock, method, path):
    conn = UnixHTTP(sock, TIMEOUT)
    try:
        conn.request(method, path)
        r = conn.getresponse()
        return r.status, r.read()
    finally:
        conn.close()


def connections(sock):
    """[(id, inbound listener port, upload, download)] of the connections mihomo holds now."""
    status, body = request(sock, "GET", "/connections")
    if status != 200:
        raise OSError(f"mihomo /connections: HTTP {status}")
    data = json.loads(body)
    out = []
    for c in (data.get("connections") if isinstance(data, dict) else None) or []:
        if not isinstance(c, dict):
            continue
        meta = c.get("metadata") if isinstance(c.get("metadata"), dict) else {}
        cid, up, down = c.get("id"), c.get("upload"), c.get("download")
        try:
            # mihomo writes the port as a string ("inboundPort": "17890")
            port = int(meta.get("inboundPort"))
        except (TypeError, ValueError):
            continue
        if isinstance(cid, str) and cid and isinstance(up, int) and isinstance(down, int):
            out.append((cid, port, up, down))
    return out


class Poller(threading.Thread):
    """Counts proxy traffic while a proxy session runs. Never raises into the session: a missing controller or
    a broken database only skips that poll."""

    def __init__(self, route, routes, sock, interval=POLL):
        super().__init__(name="mihomo-traffic", daemon=True)
        self.route = route    # this session's own route: its limit gets the warning in this terminal
        self.routes = routes  # () -> {listener port: route}
        self.sock = sock
        self.interval = interval
        self.done = threading.Event()
        self.warned = False
        self.db = None

    def stop(self):
        self.done.set()
        self.join(timeout=1)

    def run(self):
        while not self.done.wait(self.interval):
            try:
                self.step()
            except sqlite3.Error:
                self.close_db()
            except Exception:
                pass
        self.close_db()

    def close_db(self):
        if self.db is not None:
            try:
                self.db.close()
            except sqlite3.Error:
                pass
            self.db = None

    def step(self, now=None):
        routes = self.routes()
        found = [(cid, routes[port], down, up) for cid, port, up, down in connections(self.sock) if port in routes]
        if self.db is None:
            self.db = route_usage.connect()
        route_usage.count_connections(self.db, found, time.time() if now is None else now)
        today = date.today()
        blocked = {r for r in set(routes.values()) if route_usage.remaining(self.db, r, today) == 0}
        closed = False
        for cid, route, _, _ in found:
            if route in blocked:
                request(self.sock, "DELETE", "/connections/" + urllib.parse.quote(cid, safe=""))
                closed = closed or route == self.route
        if self.route not in blocked:
            self.warned = False
        elif closed and not self.warned:
            self.warned = True
            print(tr(f"\nAgentmeister: месячный лимит {self.route} исчерпан. Измените лимит в окне Статистика.",
                     f"\nAgentmeister: monthly limit reached for {self.route}. Change the limit in Usage."),
                  file=sys.stderr, flush=True)
        return blocked
