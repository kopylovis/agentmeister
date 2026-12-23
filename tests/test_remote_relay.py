"""Ретранслятор удаленного доступа (remote/relay/relay.py): настоящий сервер на localhost и клиент WebSocket на
сокетах. Mac и телефон здесь подменены, шифрование Noise ретранслятору не видно и не нужно."""
import asyncio
import base64
import email
import email.policy
import hashlib
import io
import ipaddress
import json
import os
import socket
import struct
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
from contextlib import redirect_stderr
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "remote", "relay"))
sys.dont_write_bytecode = True
import relay as rl  # noqa: E402

ADMIN = "a" * 40
ORIGIN = "https://phone.example"
MBX = "mailbox-0123456789abcdefghij"


def token():
    return base64.urlsafe_b64encode(os.urandom(32)).rstrip(b"=").decode()


class WS:
    """Клиент WebSocket: маскирует свои кадры, как требует RFC 6455."""

    def __init__(self, port, path, origin=None, headers=None):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=5)
        key = base64.b64encode(os.urandom(16)).decode()
        lines = [f"GET {path} HTTP/1.1", "Host: relay", "Upgrade: websocket", "Connection: Upgrade",
                 f"Sec-WebSocket-Key: {key}", "Sec-WebSocket-Version: 13"]
        if origin:
            lines.append(f"Origin: {origin}")
        lines += headers or []
        self.sock.sendall(("\r\n".join(lines) + "\r\n\r\n").encode())
        raw = b""
        while b"\r\n\r\n" not in raw:
            chunk = self.sock.recv(1)
            if not chunk:
                break
            raw += chunk
        self.status = int(raw.split(b" ")[1]) if raw else 0
        if self.status == 101:
            want = base64.b64encode(hashlib.sha1(key.encode() + rl.GUID).digest()).decode()
            assert f"Sec-WebSocket-Accept: {want}".encode() in raw

    def send(self, op, data=b"", mask=True):
        n = len(data)
        head = bytes([0x80 | op])
        mbit = 0x80 if mask else 0
        if n < 126:
            head += bytes([mbit | n])
        elif n < 65536:
            head += bytes([mbit | 126]) + struct.pack("!H", n)
        else:
            head += bytes([mbit | 127]) + struct.pack("!Q", n)
        if mask:
            m = os.urandom(4)
            data = bytes(b ^ m[i % 4] for i, b in enumerate(data))
            head += m
        self.sock.sendall(head + data)

    def json(self, obj):
        import json
        self.send(1, json.dumps(obj).encode())

    def read(self, n):
        out = b""
        while len(out) < n:
            chunk = self.sock.recv(n - len(out))
            if not chunk:
                raise ConnectionError("closed")
            out += chunk
        return out

    def recv(self):
        """(opcode, данные); для close (8, код). ping сервера пропускает."""
        while True:
            b0, b1 = self.read(2)
            n = b1 & 0x7F
            if n == 126:
                n = struct.unpack("!H", self.read(2))[0]
            elif n == 127:
                n = struct.unpack("!Q", self.read(8))[0]
            data = self.read(n)
            op = b0 & 0x0F
            if op == 9:
                continue
            if op == 8:
                return 8, struct.unpack("!H", data[:2])[0] if len(data) >= 2 else 1005
            return op, data

    def close(self):
        self.sock.close()

    def stay_alive(self):
        """Дальше только отвечать на ping, как живая сторона. recv после этого не звать."""
        def run():
            try:
                while True:
                    b0, b1 = self.read(2)
                    n = b1 & 0x7F
                    if n == 126:
                        n = struct.unpack("!H", self.read(2))[0]
                    data = self.read(n)
                    if b0 & 0x0F == 9:
                        self.send(10, data)
            except Exception:
                pass
        threading.Thread(target=run, daemon=True).start()
        return self


def http(port, request):
    with socket.create_connection(("127.0.0.1", port), timeout=5) as s:
        s.sendall(request.encode())
        out = b""
        while True:
            chunk = s.recv(4096)
            if not chunk:
                return out
            out += chunk


class RelayTest(unittest.TestCase):
    def setUp(self):
        self.relay = rl.Relay(rl.digest(ADMIN), [ORIGIN], max_mailboxes=2, max_clients=2, auth_timeout=1.0, probe_wait=0.4)
        self.loop = asyncio.new_event_loop()
        self.server = self.loop.run_until_complete(
            asyncio.start_server(self.relay.handle, "127.0.0.1", 0, limit=16 * 1024))
        self.port = self.server.sockets[0].getsockname()[1]
        self.thread = threading.Thread(target=self.loop.run_forever, daemon=True)
        self.thread.start()
        self.socks = []

    def tearDown(self):
        for s in self.socks:
            s.close()

        async def stop():
            self.server.close()
            tasks = [t for t in asyncio.all_tasks() if t is not asyncio.current_task()]
            for t in tasks:
                t.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            await self.server.wait_closed()
        asyncio.run_coroutine_threadsafe(stop(), self.loop).result(5)
        self.loop.call_soon_threadsafe(self.loop.stop)
        self.thread.join(5)
        self.loop.close()

    def ws(self, path, **kw):
        w = WS(self.port, path, **kw)
        self.socks.append(w)
        return w

    def host(self, mbx=MBX):
        h = self.ws(f"/v1/mailbox/{mbx}/host")
        self.assertEqual(h.status, 101)
        h.json({"admin": ADMIN})
        self.assertEqual(h.recv(), (2, bytes([rl.READY, rl.READY_PROBE])))
        return h

    def add_token(self, h, tok, once=False, exp=0):
        h.send(2, bytes([rl.TOKEN_ADD]) + rl.digest(tok) + bytes([1 if once else 0]) + struct.pack("!Q", exp))

    def client(self, tok, mbx=MBX, origin=ORIGIN):
        c = self.ws(f"/v1/mailbox/{mbx}/client", origin=origin)
        self.assertEqual(c.status, 101)
        c.json({"token": tok})
        return c

    def connected(self, h, tok):
        c = self.client(tok)
        self.assertEqual(c.recv(), (1, b"ready"))
        while True:  # CLOSE прежних телефонов пропускаем
            op, data = h.recv()
            if data[0] != rl.CLOSE:
                break
        self.assertEqual((op, data[0]), (2, rl.OPEN))
        return c, struct.unpack("!I", data[1:5])[0]

    # --- HTTP ---

    def test_health_404_and_no_query_strings(self):
        self.assertIn(b"200 OK", http(self.port, "GET /healthz HTTP/1.1\r\nHost: x\r\n\r\n"))
        self.assertIn(b"404", http(self.port, "GET / HTTP/1.1\r\nHost: x\r\n\r\n"))
        self.assertIn(b"404", http(self.port, "GET /../etc/passwd HTTP/1.1\r\nHost: x\r\n\r\n"))
        self.assertIn(b"400", http(self.port, f"GET /v1/mailbox/{MBX}/client?token=x HTTP/1.1\r\nHost: x\r\n\r\n"))
        self.assertIn(b"426", http(self.port, f"GET /v1/mailbox/{MBX}/client HTTP/1.1\r\nHost: x\r\n\r\n"))
        self.assertIn(b"400", http(self.port, "garbage\r\n\r\n"))

    def test_oversized_headers_are_dropped(self):
        self.assertNotIn(b"200", http(self.port, "GET /healthz HTTP/1.1\r\nX: " + "a" * 20000 + "\r\n\r\n"))

    # --- Mac ---

    def test_host_bad_admin_and_origin(self):
        h = self.ws(f"/v1/mailbox/{MBX}/host")
        h.json({"admin": "b" * 40})
        self.assertEqual(h.recv(), (8, rl.BAD_AUTH))
        self.assertEqual(self.ws(f"/v1/mailbox/{MBX}/host", origin=ORIGIN).status, 403)
        self.assertEqual(self.ws("/v1/mailbox/short/host").status, 404)

    def test_second_host_is_refused_until_first_leaves(self):
        h = self.host().stay_alive()
        h2 = self.ws(f"/v1/mailbox/{MBX}/host")
        h2.json({"admin": ADMIN})
        self.assertEqual(h2.recv(), (8, rl.BUSY))
        h.close()
        time.sleep(0.2)
        self.host()

    def test_host_takes_over_its_dead_connection(self):
        # Mac сменил сеть: старое соединение открыто, но на ping никто не отвечает
        h, tok = self.host(), token()
        self.add_token(h, tok)
        c, _ = self.connected(h, tok)
        fresh = self.host()
        self.assertEqual(c.recv(), (8, rl.OFFLINE))
        self.add_token(fresh, tok)
        self.connected(fresh, tok)
        time.sleep(0.2)
        self.assertIn(MBX, self.relay.mailboxes)  # уход старого соединения новый ящик не стер

    def test_wrong_host_does_not_take_over(self):
        self.host()
        h2 = self.ws(f"/v1/mailbox/{MBX}/host")
        h2.json({"admin": "b" * 40})
        self.assertEqual(h2.recv(), (8, rl.BAD_AUTH))
        self.assertIn(MBX, self.relay.mailboxes)

    def test_mailbox_limit(self):
        self.host("mailbox-aaaaaaaaaaaaaaaaaaaaaa")
        self.host("mailbox-bbbbbbbbbbbbbbbbbbbbbb")
        h = self.ws("/v1/mailbox/mailbox-cccccccccccccccccccccc/host")
        h.json({"admin": ADMIN})
        self.assertEqual(h.recv(), (8, rl.LIMIT))

    def test_slow_handshakes_are_limited_from_accept(self):
        self.relay.per_ip = 2
        slow = [socket.create_connection(("127.0.0.1", self.port), timeout=5) for _ in range(2)]
        self.socks.extend(slow)
        time.sleep(0.1)
        self.assertEqual(len(self.relay.waiting), 2)
        with socket.create_connection(("127.0.0.1", self.port), timeout=5) as extra:
            self.assertEqual(extra.recv(10), b"")  # закрыто сразу, без ожидания заголовков
        for s_ in slow:
            s_.close()
        time.sleep(0.2)
        self.assertEqual(self.relay.waiting, {})
        self.assertIn(b"200 OK", http(self.port, "GET /healthz HTTP/1.1\r\nHost: x\r\n\r\n"))

    def test_strangers_do_not_hold_the_door(self):
        # соединения с разных адресов, которые открыли WebSocket и молчат: больше общего предела их не бывает
        self.relay.trusted, self.relay.max_waiting, self.relay.auth_timeout = [ipaddress.ip_network("127.0.0.1/32")], 6, 5
        h, tok = self.host(), token()
        self.add_token(h, tok)
        c, _ = self.connected(h, tok)
        self.assertEqual(self.relay.waiting, {})    # вошедшие в предел не входят

        def stranger(ip):
            return self.ws(f"/v1/mailbox/{MBX}/client", origin=ORIGIN, headers=[f"X-Forwarded-For: {ip}"])
        lone = stranger("203.0.113.9")
        crowd = [stranger(f"203.0.113.{1 + i // 4}") for i in range(12)]
        time.sleep(0.1)
        self.assertEqual(len(self.relay.waiting), 6)
        # уступают те, кого больше: одинокий, хоть и старый, остается и входит
        lone.json({"token": tok})
        self.assertEqual(lone.recv(), (1, b"ready"))
        with self.assertRaises(ConnectionError):
            crowd[0].read(1)
        c.send(2, b"still here")
        while True:
            op, data = h.recv()
            if data[0] == rl.DATA:
                break
        self.assertEqual(data[5:], b"still here")

    def test_refused_connections_do_not_free_places(self):
        self.relay.trusted, self.relay.per_ip, self.relay.auth_timeout = [ipaddress.ip_network("127.0.0.1/32")], 2, 5

        def status():
            return self.ws(f"/v1/mailbox/{MBX}/client", origin=ORIGIN, headers=["X-Forwarded-For: 203.0.113.9"]).status
        self.assertEqual([status() for _ in range(6)], [101, 101, 429, 429, 429, 429])
        self.assertEqual(self.relay.conns, {"203.0.113.9": 2})

    def test_unit_leaves_room_for_every_connection(self):
        with open(os.path.join(ROOT, "remote", "relay", "agentmeister-relay.service"), encoding="utf-8") as f:
            unit = f.read().splitlines()
        for line in ("LimitNOFILE=8192", "SystemCallFilter=@system-service", "ProtectProc=invisible", "UMask=0077"):
            self.assertIn(line, unit)

    def test_auth_timeout_and_junk(self):
        h = self.ws(f"/v1/mailbox/{MBX}/host")
        self.assertEqual(h.recv(), (8, rl.AUTH_TIMEOUT))
        h = self.ws(f"/v1/mailbox/{MBX}/host")
        h.send(1, b"not json")
        self.assertEqual(h.recv(), (8, rl.BAD_AUTH))

    # --- телефон ---

    def test_forwarding_both_ways(self):
        h, tok = self.host(), token()
        self.add_token(h, tok)
        c, sid = self.connected(h, tok)
        c.send(2, b"noise-msg-1")
        self.assertEqual(h.recv(), (2, struct.pack("!BI", rl.DATA, sid) + b"noise-msg-1"))
        big = os.urandom(rl.MAX_NOISE)
        h.send(2, struct.pack("!BI", rl.DATA, sid) + big)
        self.assertEqual(c.recv(), (2, big))
        c.close()
        self.assertEqual(h.recv(), (2, struct.pack("!BI", rl.CLOSE, sid)))

    def test_host_closes_one_client(self):
        h, tok = self.host(), token()
        self.add_token(h, tok)
        c, sid = self.connected(h, tok)
        h.send(2, struct.pack("!BI", rl.CLOSE, sid))
        self.assertEqual(c.recv(), (8, 1000))

    def test_one_time_expired_revoked_and_unknown_tokens(self):
        h = self.host()
        once, old, revoked, good = token(), token(), token(), token()
        self.add_token(h, once, once=True)
        self.add_token(h, old, exp=int(time.time()) - 1)
        self.add_token(h, revoked)
        self.add_token(h, good)
        h.send(2, bytes([rl.TOKEN_DEL]) + rl.digest(revoked))
        time.sleep(0.1)
        c, _ = self.connected(h, once)
        for tok in (once, old, revoked, token(), "short"):
            with self.subTest(tok=tok[:6]):
                self.assertEqual(self.client(tok).recv(), (8, rl.OFFLINE))
        self.connected(h, good)
        h.send(2, bytes([rl.TOKENS_CLEAR]))
        time.sleep(0.1)
        self.assertEqual(self.client(good).recv(), (8, rl.OFFLINE))

    def test_one_time_token_taken_while_waiting_lets_no_one_in(self):
        h, once = self.host(), token()
        self.add_token(h, once, once=True)
        time.sleep(0.1)
        box = self.relay.mailboxes[MBX]
        real = box.knows
        # после проверки токена, пока ретранслятор ждал старые соединения, одноразовый токен забрал другой телефон
        box.knows = lambda t: real(t) and (box.take_token(t) or True)
        self.assertEqual(self.client(once).recv(), (8, rl.OFFLINE))

    def test_mac_offline_looks_like_bad_token(self):
        self.assertEqual(self.client(token()).recv(), (8, rl.OFFLINE))

    def test_token_over_the_limit_is_skipped_and_the_mailbox_stays(self):
        h = self.host()
        toks = [token() for _ in range(rl.MAX_TOKENS + 1)]
        for tok in toks:
            self.add_token(h, tok)
        time.sleep(0.2)
        box = self.relay.mailboxes[MBX]
        self.assertEqual(len(box.tokens), rl.MAX_TOKENS)
        self.assertNotIn(rl.digest(toks[-1]), box.tokens)
        self.assertFalse(box.host.closed)
        self.connected(h, toks[0])
        # просроченные место освобождают
        box.tokens[next(iter(box.tokens))] = (int(time.time()) - 1, False)
        self.add_token(h, toks[-1])
        time.sleep(0.2)
        self.assertIn(rl.digest(toks[-1]), box.tokens)

    def test_host_leaving_drops_clients(self):
        h, tok = self.host(), token()
        self.add_token(h, tok)
        c, _ = self.connected(h, tok)
        h.close()
        self.assertEqual(c.recv(), (8, rl.OFFLINE))
        # после перезапуска Mac токены надо прислать заново
        self.host()
        self.assertEqual(self.client(tok).recv(), (8, rl.OFFLINE))

    def test_client_origin(self):
        h, tok = self.host(), token()
        self.add_token(h, tok)
        self.assertEqual(self.ws(f"/v1/mailbox/{MBX}/client", origin="https://evil.example").status, 403)
        c = self.client(tok, origin=None)  # нативный клиент без Origin
        self.assertEqual(c.recv(), (1, b"ready"))

    def test_dead_clients_give_up_their_places(self):
        self.relay.open_hosts = False
        h, tok = self.host(), token()
        self.add_token(h, tok)
        self.connected(h, tok)[0].stay_alive()
        dead, _ = self.connected(h, tok)
        self.connected(h, tok)
        self.assertEqual(dead.recv(), (8, rl.OFFLINE))

    def test_probe_tells_the_mac_about_a_silent_phone(self):
        h, tok = self.host(), token()
        self.add_token(h, tok)
        live, live_sid = self.connected(h, tok)
        live.stay_alive()
        _, dead_sid = self.connected(h, tok)    # на ping не отвечает: телефон уснул или сменил сеть
        for sid in (live_sid, dead_sid):
            h.send(2, struct.pack("!BI", rl.PROBE, sid))
        self.assertEqual(h.recv(), (2, struct.pack("!BI", rl.CLOSE, dead_sid)))
        self.assertIn(live_sid, self.relay.mailboxes[MBX].clients)

    def test_client_limit(self):
        self.relay.open_hosts = False   # хозяин открытого ретранслятора без предела: test_admin_key_is_as_good_as_the_token
        h, tok = self.host(), token()
        self.add_token(h, tok)
        self.connected(h, tok)[0].stay_alive()
        self.connected(h, tok)[0].stay_alive()
        self.assertEqual(self.client(tok).recv(), (8, rl.LIMIT))
        # одноразовый токен отказ по пределу не тратит
        once = token()
        h.send(2, bytes([rl.TOKEN_ADD]) + rl.digest(once) + b"\x01" + struct.pack("!Q", int(time.time()) + 60))
        self.assertEqual(self.client(once).recv(), (8, rl.LIMIT))
        self.assertIn(rl.digest(once), self.relay.mailboxes[MBX].tokens)

    def test_protocol_violations(self):
        h, tok = self.host(), token()
        self.add_token(h, tok)
        c, _ = self.connected(h, tok)
        c.send(2, b"x" * (rl.MAX_FRAME + 1))
        self.assertEqual(c.recv(), (8, 1009))
        c, _ = self.connected(h, tok)
        c.send(1, b"text after auth")
        self.assertEqual(c.recv(), (8, 1003))
        c = self.client(tok)
        self.assertEqual(c.recv(), (1, b"ready"))
        c.send(2, b"unmasked", mask=False)
        self.assertEqual(c.recv(), (8, 1002))
        h.send(2, bytes([0x7f]))
        while (frame := h.recv())[0] != 8:  # OPEN и CLOSE телефонов, что успели прийти раньше
            self.assertIn(frame[1][0], (rl.OPEN, rl.CLOSE))
        self.assertEqual(frame, (8, 1002))

    def test_token_file_permissions(self):
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "t")
            with open(p, "w") as f:
                f.write(ADMIN + "\n")
            os.chmod(p, 0o644)
            with self.assertRaises(SystemExit):
                rl.read_token(p)
            os.chmod(p, 0o600)
            self.assertEqual(rl.read_token(p), ADMIN)


if __name__ == "__main__":
    unittest.main()


class OpenRelayTest(RelayTest):
    """Открытый режим: Mac без токена администратора занимает ящик своим секретом."""

    def setUp(self):
        super().setUp()
        self.relay.open_hosts = True
        self.relay.max_mailboxes_per_ip = 1

    def claim(self, mbx, secret):
        h = self.ws(f"/v1/mailbox/{mbx}/host")
        h.json({"claim": secret})
        return h

    def test_mailbox_limit(self):
        """Чужие Mac занимают все места, для Mac с токеном администратора остается запас."""
        self.relay.max_mailboxes = 1
        self.assertEqual(self.claim("a" * 23, "A" * 43).recv()[0], 2)
        self.relay.max_mailboxes_per_ip = 4
        self.assertEqual(self.claim("b" * 23, "B" * 43).recv(), (8, rl.LIMIT))
        self.host("c" * 23)

    def test_first_claim_owns_the_mailbox(self):
        a, b = "A" * 43, "B" * 43
        h = self.claim(MBX, a)
        self.assertEqual(h.recv(), (2, bytes([rl.READY, rl.READY_PROBE])))
        h.close()
        time.sleep(0.2)
        self.assertEqual(self.claim(MBX, b).recv(), (8, rl.BAD_AUTH))  # чужой секрет
        h2 = self.claim(MBX, a)
        self.assertEqual(h2.recv(), (2, bytes([rl.READY, rl.READY_PROBE])))  # хозяин вернулся
        # админ входит в любой ящик, как раньше
        h2.close()
        time.sleep(0.2)
        self.host()

    def test_derived_mailbox_goes_back_to_its_mac(self):
        """id ящика выведен из секрета: чужой Mac, который занял его первым, уходит."""
        secret = "A" * 43
        mbx = rl.own_id(secret)
        self.assertRegex(mbx, rl.ID_RE)
        stranger = self.claim(mbx, "B" * 43)
        self.assertEqual(stranger.recv()[0], 2)
        mine = self.claim(mbx, secret)
        self.assertEqual(mine.recv()[0], 2)
        self.assertEqual(stranger.recv(), (8, rl.BAD_AUTH))
        mine.stay_alive()
        self.assertEqual(self.claim(mbx, "B" * 43).recv(), (8, rl.BAD_AUTH))
        self.assertEqual(self.claim(mbx, secret).recv(), (8, rl.BUSY))  # прежнее соединение живо, свое не выгоняем

    def test_mac_and_relay_agree_on_the_mailbox_id(self):
        sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "libexec", "agentmeister", "lib"))
        import remote
        self.assertEqual(remote.mailbox_id("A" * 43), rl.own_id("A" * 43))

    def test_bad_secret_and_closed_mode(self):
        self.assertEqual(self.claim(MBX, "short").recv(), (8, rl.BAD_AUTH))
        self.relay.open_hosts = False
        self.assertEqual(self.claim(MBX, "A" * 43).recv(), (8, rl.BAD_AUTH))

    def test_mailboxes_per_address(self):
        h1 = self.claim("m" * 23, "A" * 43)
        self.assertEqual(h1.recv()[0], 2)
        self.assertEqual(self.claim("n" * 23, "B" * 43).recv(), (8, rl.LIMIT))
        self.assertNotIn("n" * 23, self.relay.owners)

    def test_forgotten_owner_frees_after_ttl(self):
        self.relay.owners["x" * 22] = [rl.digest("A" * 43), time.time() - rl.OWNER_TTL - 1]
        self.assertIsNone(self.relay.claim("y" * 22, "B" * 43, "1.2.3.4"))
        self.assertNotIn("x" * 22, self.relay.owners)


class KeysTest(RelayTest):
    """Ключи доступа открытого ретранслятора: выдача, вход, отзыв и пределы."""

    def setUp(self):
        super().setUp()
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.path = os.path.join(self.dir.name, "keys.json")
        self.relay.keys = rl.Keys(self.path)
        self.relay.open_hosts = self.relay.require_key = True
        self.relay.max_mailboxes = 5

    def test_mailbox_limit(self):
        self.relay.max_mailboxes = 1
        key = self.admin(op="add", name="A")[1]["key"]
        self.assertEqual(self.claim("a" * 23, key).recv()[0], 2)
        self.assertEqual(self.claim("b" * 23, key).recv(), (8, rl.LIMIT))
        self.host("c" * 23)  # для хозяина ретранслятора место есть и тогда

    def admin(self, auth=ADMIN, extra="", raw=None, **msg):
        body = json.dumps(msg).encode() if raw is None else raw
        out = http(self.port, f"POST /v1/admin HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {auth}\r\n{extra}"
                              f"Content-Length: {len(body)}\r\n\r\n" + body.decode())
        head, _, data = out.partition(b"\r\n\r\n")
        status = int(head.split(b" ")[1])
        return status, json.loads(data) if b"application/json" in head else data

    def claim(self, mbx, key=None, secret="A" * 43):
        h = self.ws(f"/v1/mailbox/{mbx}/host")
        h.json({"claim": secret} if key is None else {"claim": secret, "key": key})
        return h

    def test_key_opens_a_mailbox_and_nothing_else_does(self):
        status, got = self.admin(op="add", name="  Иван   Петров ")
        self.assertEqual((status, got["name"]), (200, "Иван Петров"))
        for bad in (None, "", 5, "amr_" + "x" * 43, got["key"][:-1]):
            self.assertEqual(self.claim(MBX, bad).recv(), (8, rl.NO_KEY))
        self.assertEqual(self.relay.owners, {})
        self.assertEqual(self.claim(MBX, got["key"]).recv()[0], 2)
        item = self.admin(op="keys")[1]["keys"][0]
        self.assertEqual((item["id"], item["online"]), (got["id"], 1))
        self.assertGreater(item["seen"], 0)

    def test_without_require_key_old_macs_still_enter(self):
        self.relay.require_key = False
        self.assertEqual(self.claim(MBX).recv()[0], 2)

    def test_file_keeps_hashes_only_and_survives_restart(self):
        key = self.admin(op="add", name="A")[1]["key"]
        with open(self.path) as f:
            self.assertNotIn(key, f.read())
        self.assertEqual(os.stat(self.path).st_mode & 0o777, 0o600)
        self.assertNotIn("sha256", self.admin(op="keys")[1]["keys"][0])
        self.assertEqual(rl.Keys(self.path).find(key)["name"], "A")

    def test_owner_survives_a_restart(self):
        got = self.admin(op="add", name="A")[1]
        h = self.claim(MBX, got["key"])
        self.assertEqual(h.recv()[0], 2)
        with open(self.path) as f:
            self.assertNotIn("A" * 43, f.read())
        again = rl.Relay(rl.digest(ADMIN), open_hosts=True, keys=rl.Keys(self.path), require_key=True)
        self.assertEqual(again.claim(MBX, "B" * 43, None), rl.BAD_AUTH)
        self.assertIsNone(again.claim(MBX, "A" * 43, None))

    def test_admin_mac_owns_its_mailbox(self):
        """Mac с ключом администратора присылает и секрет: без него ящик ждал, пока его займет любой другой ключ."""
        admin = self.admin(op="add", name="Мой", role="admin")[1]["key"]
        user = self.admin(op="add", name="A")[1]["key"]
        stranger = self.ws(f"/v1/mailbox/{MBX}/host")
        stranger.json({"claim": "B" * 43, "key": user})
        self.assertEqual(stranger.recv()[0], 2)
        mine = self.ws(f"/v1/mailbox/{MBX}/host")
        mine.json({"admin": admin, "claim": "A" * 43})
        self.assertEqual(mine.recv()[0], 2)
        self.assertEqual(stranger.recv(), (8, rl.BAD_AUTH))
        mine.close()
        time.sleep(0.2)
        again = self.ws(f"/v1/mailbox/{MBX}/host")
        again.json({"claim": "B" * 43, "key": user})
        self.assertEqual(again.recv(), (8, rl.BAD_AUTH))
        self.assertEqual(rl.Keys(self.path).owners[MBX][0], rl.digest("A" * 43).hex())
        # тот же Mac перешел на ключ пользователя
        self.assertEqual(self.claim(MBX, user).recv()[0], 2)

    def test_own_key_has_the_seat_but_not_the_rights(self):
        """Ключ, которым входит Mac хозяина вместо ключа администратора: место есть всегда, ключами управлять нельзя."""
        self.relay.max_mailboxes = 1
        admin = self.admin(op="add", name="Мой", role="admin")[1]["key"]
        first = self.ws(f"/v1/mailbox/{MBX}/host")
        first.json({"admin": admin, "claim": "A" * 43})
        self.assertEqual(first.recv()[0], 2)
        self.assertTrue(self.admin(op="keys")[1]["open"])
        got = self.admin(auth=admin, op="add", name="Mac", role="user", own=True, macs=0, phones=0, rate=0)[1]
        self.assertTrue(got["key"].startswith("amr_"))
        # тот же Mac возвращается уже с ним, ящик его
        first.close()
        time.sleep(0.2)
        self.assertEqual(self.claim(MBX, got["key"]).recv()[0], 2)
        other = self.ws(f"/v1/mailbox/{'b' * 23}/host")
        other.json({"claim": "C" * 43, "key": got["key"]})
        self.assertEqual(other.recv()[0], 2)     # мест на ретрансляторе одно
        self.assertIsNone(self.relay.mailboxes[MBX].meter)
        self.assertEqual(self.admin(auth=got["key"], op="keys")[0], 401)
        h = self.ws(f"/v1/mailbox/{'c' * 23}/host")
        h.json({"admin": got["key"]})
        self.assertEqual(h.recv(), (8, rl.BAD_AUTH))
        self.assertTrue(rl.Keys(self.path).find(got["key"])["own"])
        # с пределами это уже обычный ключ
        self.assertEqual(self.admin(op="set", id=got["id"], macs=1)[0], 200)
        self.assertFalse(self.relay.keys.find(got["key"])["own"])
        self.assertEqual(self.admin(op="add", name="A", role="admin", own=True)[0], 400)

    def test_revoke_drops_the_mac_at_once(self):
        got = self.admin(op="add", name="A")[1]
        h = self.claim(MBX, got["key"])
        self.assertEqual(h.recv()[0], 2)
        self.assertEqual(self.admin(op="revoke", id=got["id"])[0], 200)
        self.assertEqual(h.recv(), (8, rl.NO_KEY))
        self.assertEqual(self.claim(MBX, got["key"]).recv(), (8, rl.NO_KEY))
        self.assertEqual(self.admin(op="revoke", id=got["id"])[0], 404)

    def test_unsaved_revoke_can_be_repeated(self):
        """Диск полон: ключ остается в списке, иначе он вернулся бы после перезапуска, а повторить было бы нечего."""
        got = self.admin(op="add", name="A")[1]
        keys = self.relay.keys
        with mock.patch.object(keys, "save", side_effect=OSError(28, "full")), self.assertRaises(OSError):
            keys.revoke(got["id"])
        self.assertIsNotNone(keys.find(got["key"]))
        self.assertTrue(keys.revoke(got["id"]))

    def test_push_limit_of_a_key_covers_its_new_mailboxes(self):
        import types
        sent = []
        self.relay.fcm = types.SimpleNamespace(send=lambda *a: sent.append(a))
        loop = types.SimpleNamespace(run_in_executor=lambda _, f, *a: f(*a))
        with mock.patch.object(rl.asyncio, "get_running_loop", lambda: loop):
            for n in range(rl.PUSH_PER_KEY_HOUR + 50):
                box = types.SimpleNamespace(id=f"box{n}", key="k1", admin=False)
                self.relay.send_push(box, 1, f"token-{n:030d}".encode(), None, rl.PUSH_QUIET)
        self.assertEqual(len(sent), rl.PUSH_PER_KEY_HOUR)

    def test_admin_key_is_as_good_as_the_token(self):
        self.relay.max_mailboxes = self.relay.max_clients = 1
        got = self.admin(op="add", name="Мой", role="admin")[1]
        self.assertTrue(got["key"].startswith("ama_"))
        self.assertEqual(self.admin(auth=got["key"], op="keys")[1]["keys"][0]["role"], "admin")
        macs = []
        for mbx in ("a" * 23, "b" * 23, "c" * 23):      # мест на ретрансляторе одно, администратору хватает
            h = self.ws(f"/v1/mailbox/{mbx}/host")
            h.json({"admin": got["key"]})
            self.assertEqual(h.recv()[0], 2)
            macs.append(h)
        tok = token()
        self.add_token(macs[0], tok)
        for _ in range(3):
            c = self.client(tok, "a" * 23)
            self.assertEqual(c.recv(), (1, b"ready"))
            c.stay_alive()
        item = self.admin(op="keys")[1]["keys"][0]
        self.assertEqual((item["online"], item["onlinePhones"]), (3, 3))
        self.assertIsNone(self.relay.mailboxes["a" * 23].meter)
        self.assertEqual(self.admin(auth=got["key"], op="revoke", id=got["id"])[0], 200)
        self.assertEqual(macs[1].recv(), (8, rl.NO_KEY))
        self.assertEqual(self.admin(auth=got["key"], op="keys")[0], 401)
        h = self.ws(f"/v1/mailbox/{'a' * 23}/host")
        h.json({"admin": got["key"]})
        self.assertEqual(h.recv(), (8, rl.NO_KEY))

    def test_user_key_is_not_an_admin(self):
        key = self.admin(op="add", name="A")[1]["key"]
        self.assertEqual(self.admin(auth=key, op="keys")[0], 401)
        h = self.ws(f"/v1/mailbox/{MBX}/host")
        h.json({"admin": key})
        self.assertEqual(h.recv(), (8, rl.BAD_AUTH))

    def test_limits_belong_to_the_key(self):
        status, got = self.admin(op="add", name="A", macs=2, phones=1, rate=5000)
        self.assertEqual(status, 200)
        tok = token()
        for mbx in ("a" * 23, "b" * 23):
            h = self.claim(mbx, got["key"])
            self.assertEqual(h.recv()[0], 2)
            self.add_token(h, tok)
        self.assertIs(self.relay.mailboxes["a" * 23].meter, self.relay.mailboxes["b" * 23].meter)  # скорость на двоих
        time.sleep(0.1)
        c = self.client(tok, "a" * 23)
        self.assertEqual(c.recv(), (1, b"ready"))
        c.stay_alive()
        self.assertEqual(self.client(tok, "b" * 23).recv(), (8, rl.LIMIT))     # телефоны считаются на ключ
        self.assertEqual(self.admin(op="set", id=got["id"], phones=0, rate=0, name="Б")[0], 200)
        self.assertEqual(self.client(tok, "b" * 23).recv(), (1, b"ready"))
        self.assertIsNone(self.relay.mailboxes["a" * 23].meter)
        item = rl.Keys(self.path).items[0]
        self.assertEqual((item["name"], item["macs"], item["phones"], item["rate"]), ("Б", 2, 0, 0))

    def test_bad_limits(self):
        for bad in ({"macs": -1}, {"macs": "3"}, {"phones": True}, {"rate": 1.5}, {"rate": 10 ** 12}, {"role": "root"},
                    {"role": "admin", "macs": 1}):
            self.assertEqual(self.admin(op="add", name="A", **bad)[0], 400, bad)
        got = self.admin(op="add", name="A", role="admin")[1]
        self.assertEqual(self.admin(op="set", id=got["id"], rate=1)[0], 400)
        self.assertEqual(self.admin(op="set", id=got["id"], name="")[0], 400)
        self.assertEqual(self.admin(op="set", id="zz", name="B")[0], 404)

    def test_keys_from_the_first_version_get_the_defaults(self):
        with open(self.path, "w") as f:
            json.dump({"keys": [{"id": "a", "name": "A", "sha256": "00", "added": 1, "seen": 0}]}, f)
        item = rl.Keys(self.path, macs=5, phones=6, rate=7).items[0]
        self.assertEqual((item["role"], item["macs"], item["phones"], item["rate"]), ("user", 5, 6, 7))

    def test_macs_per_key(self):
        key = self.admin(op="add", name="A", macs=1)[1]["key"]
        self.assertEqual(self.claim("a" * 23, key).recv()[0], 2)
        self.assertEqual(self.claim("b" * 23, key).recv(), (8, rl.LIMIT))
        self.assertNotIn("b" * 23, self.relay.owners)

    def test_admin_requests_are_checked(self):
        self.assertEqual(self.admin(auth="b" * 40, op="keys")[0], 401)
        self.assertEqual(self.admin(extra="Origin: https://evil.example\r\n", op="keys")[0], 401)
        self.assertEqual(self.admin(op="add", name=" ")[0], 400)
        self.assertEqual(self.admin(op="add", name=["x"])[0], 400)
        self.assertEqual(self.admin(op="revoke", id={})[0], 404)
        self.assertEqual(self.admin(raw=b"[1]")[0], 400)
        self.assertEqual(self.admin(raw=b"{")[0], 400)
        self.assertEqual(self.admin(raw=b" " * (rl.MAX_BODY + 1))[0], 413)
        self.assertIn(b" 405 ", http(self.port, "GET /v1/admin HTTP/1.1\r\nHost: x\r\n\r\n"))
        self.relay.keys = None
        self.assertEqual(self.admin(op="keys")[0], 404)

    def test_status_shows_how_the_relay_is_doing(self):
        got = self.admin(op="keys")[1]["status"]
        with open(os.path.join(ROOT, "VERSION"), encoding="utf-8") as f:
            self.assertEqual(got["version"], f.read().strip())
        self.assertRegex(got["build"], r"^[0-9a-f]{12}$")
        self.assertEqual((got["macs"], got["phones"], got["waiting"]), (0, 0, 0))
        self.assertNotIn("push", got)   # не настроено
        h, tok = self.host(), token()
        self.add_token(h, tok)
        self.connected(h, tok)
        self.relay.fcm = self.relay.mail = object()
        self.relay.started -= 90
        for error in (None, None, "HTTPError 404"):
            self.relay.tally.add("push", error)
        got = self.admin(op="keys")[1]["status"]
        self.assertEqual((got["macs"], got["phones"]), (1, 1))
        self.assertGreaterEqual(got["uptime"], 90)
        self.assertEqual({k: got["push"][k] for k in ("sent", "failed", "error")}, {"sent": 2, "failed": 1, "error": "HTTPError 404"})
        self.assertAlmostEqual(got["push"]["at"], time.time(), delta=5)
        self.assertEqual(got["mail"], {"sent": 0, "failed": 0})


class RequestsTest(RelayTest):
    """Заявка на ключ с сайта: форма, пределы, выдача и отказ."""

    class FakeNotify:
        def __init__(self):
            self.sent = []

        def send(self, waiting):
            self.sent.append(waiting)

    def setUp(self):
        super().setUp()
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.relay.keys = rl.Keys(os.path.join(self.dir.name, "keys.json"))
        self.relay.requests_page = ORIGIN
        self.notify = self.relay.notify = self.FakeNotify()

    admin = KeysTest.admin

    def post(self, **fields):
        body = urllib.parse.urlencode(fields)
        out = http(self.port, "POST /v1/request HTTP/1.1\r\nHost: x\r\nOrigin: null\r\n"
                              f"Content-Type: application/x-www-form-urlencoded\r\nContent-Length: {len(body)}\r\n\r\n{body}")
        self.assertIn(b" 303 ", out.split(b"\r\n")[0])
        return next(line.split(": ", 1)[1] for line in out.decode().split("\r\n") if line.startswith("Location: "))

    def test_request_waits_for_the_owner(self):
        self.assertEqual(self.post(email="anna@example.com", about="Пишу\r\nна \x1b[31mKotlin", lang="ru"), ORIGIN + "/ru/access/sent/")
        self.assertEqual(self.post(email="Anna@Example.com"), ORIGIN + "/access/sent/")  # второй раз не записывается
        time.sleep(0.1)
        self.assertEqual(self.notify.sent, [1])
        got = self.admin(op="keys")[1]["requests"]
        self.assertEqual([(r["email"], r["about"]) for r in got], [("anna@example.com", "Пишу на [31mKotlin")])
        self.assertEqual(len(rl.Keys(self.relay.keys.path).requests), 1)
        status, issued = self.admin(op="add", name="anna@example.com", request=got[0]["id"])
        self.assertEqual(status, 200)
        self.assertEqual(self.admin(op="add", name="anna@example.com", request=got[0]["id"])[0], 404)
        after = self.admin(op="keys")[1]
        self.assertEqual((len(after["keys"]), after["requests"]), (1, []))

    class FakeMail:
        def __init__(self, ok=True, wait=0):
            self.sent, self.ok, self.wait = [], ok, wait

        def send(self, email, lang, key):
            time.sleep(self.wait)
            self.sent.append((email, lang, key))
            return self.ok

    def issue(self, email="a@example.com", lang="en", **extra):
        self.post(email=email, lang=lang)
        return self.admin(op="add", name=email, request=self.relay.keys.requests[-1]["id"], **extra)[1]

    def test_key_is_mailed_only_when_asked(self):
        self.assertIs(self.admin(op="keys")[1]["mail"], False)
        self.assertIs(self.issue(mail=True)["mailed"], False)       # почты нет, а ключ выдан
        mail = self.relay.mail = self.FakeMail()
        self.assertIs(self.admin(op="keys")[1]["mail"], True)
        got = self.issue("b@example.com", "ru", mail=True)
        self.assertIs(got["mailed"], True)
        self.assertEqual(mail.sent, [("b@example.com", "ru", got["key"])])
        self.assertNotIn("mailed", self.issue("c@example.com"))     # прежний Mac письма не просит
        self.assertNotIn("mailed", self.admin(op="add", name="d@example.com", mail=True)[1])  # без заявки адреса нет
        self.assertEqual(len(mail.sent), 1)

    def test_admin_key_is_never_mailed(self):
        mail = self.relay.mail = self.FakeMail()
        self.assertNotIn("mailed", self.issue(role="admin", mail=True))
        self.assertEqual(mail.sent, [])

    def test_slow_or_broken_mail_still_gives_the_key(self):
        self.relay.mail = self.FakeMail(ok=False)
        got = self.issue(mail=True)
        self.assertEqual((got["mailed"], got["key"][:4]), (False, "amr_"))
        self.relay.mail = self.FakeMail(wait=0.5)
        with mock.patch.object(rl, "MAIL_WAIT", 0.1), redirect_stderr(io.StringIO()):
            got = self.issue("b@example.com", mail=True)
        self.assertEqual((got["mailed"], got["key"][:4]), (False, "amr_"))
        time.sleep(0.5)     # пусть поток с письмом закончит до остановки сервера

    def test_dismiss(self):
        self.post(email="a@example.com")
        rid = self.relay.keys.requests[0]["id"]
        self.assertEqual(self.admin(op="dismiss", id=rid)[0], 200)
        self.assertEqual(self.admin(op="dismiss", id=rid)[0], 404)
        self.assertEqual(self.relay.keys.requests, [])

    def test_bad_requests_and_robots(self):
        for email in ("", "no", "a@b", "a b@example.com", "a@example.com\r\nBcc: b@example.com", "x" * 250 + "@example.com"):
            self.assertEqual(self.post(email=email), ORIGIN + "/access/error/")
        self.assertEqual(self.post(email="a@example.com", website="http://spam"), ORIGIN + "/access/sent/")
        self.assertEqual(self.relay.keys.requests, [])
        self.post(email="a@example.com", about="y" * 2000)
        self.assertEqual(len(self.relay.keys.requests[0]["about"]), rl.MAX_ABOUT)

    def test_address_in_a_cyrillic_zone(self):
        """Chrome присылает домен уже в виде xn--…, другие браузеры буквами. Письмо уходит на один и тот же адрес."""
        self.assertEqual(self.post(email="anna@xn--80a1acny.xn--p1ai"), ORIGIN + "/access/sent/")
        self.assertEqual(self.post(email="ivan@Почта.рф"), ORIGIN + "/access/sent/")
        self.assertEqual([r["email"] for r in self.relay.keys.requests], ["anna@xn--80a1acny.xn--p1ai", "ivan@xn--80a1acny.xn--p1ai"])
        for email in ("иван@почта.рф", "a@почта", "a@.рф", "a@example.xn--", "a@" + "п" * 70 + ".рф", "почта.рф"):
            with self.subTest(email):
                self.assertEqual(self.post(email=email), ORIGIN + "/access/error/")
        # длинный домен не переводится: на это ушла бы секунда, и все это время ретранслятор никому не отвечал бы
        long = "a@" + "п." * rl.MAX_EMAIL + "рф"
        self.assertEqual(rl.ascii_email(long), long)

    def test_limit_per_address(self):
        got = [self.post(email=f"a{i}@example.com") for i in range(rl.REQUESTS_PER_IP + 1)]
        self.assertEqual(got[-2:], [ORIGIN + "/access/sent/", ORIGIN + "/access/error/"])

    def test_closed_unless_asked_for(self):
        self.relay.requests_page = None
        self.assertIn(b" 404 ", http(self.port, "POST /v1/request HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n"))


class MailTest(unittest.TestCase):
    """Письмо с ключом: настройки, текст и отправка."""

    CONF = {"host": "smtp.example", "user": "noreply@example.com", "password": "secret", "from": "Agentmeister <noreply@example.com>",
            "reply_to": "support@example.com", "shared": True}

    def mail(self, mode=0o600, **conf):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        path = os.path.join(d.name, "mail.json")
        with open(path, "w", encoding="utf-8") as f:
            json.dump({k: v for k, v in {**self.CONF, **conf}.items() if v is not None}, f)
        os.chmod(path, mode)
        return rl.Mail(path, ORIGIN, rl.Tally())

    def test_file_is_private_and_complete(self):
        for bad in ({"mode": 0o644}, {"password": None}, {"from": ""}, {"shared": False}):
            with self.assertRaises(SystemExit) as e:
                self.mail(**bad)
            self.assertNotIn("secret", str(e.exception))
        self.mail(shared=False, relay="https://relay.example")

    @staticmethod
    def parts(letter):
        letter = email.message_from_bytes(bytes(letter), policy=email.policy.default)
        return letter, letter.get_body(("plain",)).get_content(), letter.get_body(("html",)).get_content()

    def test_letter_in_both_languages(self):
        en, text, html = self.parts(self.mail().letter("a@example.com", "en", "amr_x"))
        self.assertEqual((en["To"], en["Reply-To"], en["Auto-Submitted"]), ("a@example.com", "support@example.com", "auto-generated"))
        self.assertTrue(en["Message-ID"].endswith("@example.com>"))
        ru, ru_text, ru_html = self.parts(self.mail().letter("a@example.com", "ru", "amr_x"))
        self.assertEqual(ru["Subject"], "Ключ доступа Agentmeister")
        for body, page in ((text, "/\n"), (html, '/"'), (ru_text, "/ru/\n"), (ru_html, '/ru/"')):
            self.assertIn("amr_x", body)
            self.assertIn(ORIGIN + page, body)
        self.assertIn("\namr_x\n", text)      # ключ отдельной строкой, чтобы его было легко выделить
        own = self.mail(shared=False, relay="https://relay.example/?a=1&b=<2>").letter("a@example.com", "en", "amr_x")
        _, text, html = self.parts(own)
        self.assertIn("https://relay.example/?a=1&b=<2>", text)
        self.assertIn("https://relay.example/?a=1&amp;b=&lt;2&gt;", html)
        self.assertNotIn("TestFlight", text + html)

    def test_letter_and_site_give_the_android_app_right_away(self):
        """Раньше письмо и страницы велели ждать приглашение, которое никто не обещал прислать."""
        def read(*path):
            with open(os.path.join(ROOT, *path), encoding="utf-8") as f:
                return f.read()

        self.assertIn(rl.Mail.ANDROID, read("README.md"))
        self.assertIn(rl.Mail.ANDROID, read("app", "Sources", "Agentmeister", "RemoteKeys.swift"))
        places = {f"{lang} {kind}": body for lang in ("en", "ru") for kind, body in
                  zip(("text", "html"), self.parts(self.mail().letter("a@example.com", lang, "amr_x"))[1:])}
        for page in ("index.html", "access/index.html", "access/sent/index.html"):
            for lang in ("", "ru/"):
                places[lang + page] = read("remote", "page", lang + page)
        for name, body in places.items():
            with self.subTest(name):
                self.assertIn(rl.Mail.IPHONE, body)
                self.assertIn(rl.Mail.ANDROID, body)
                self.assertNotRegex(body, "(?i)invite|приглаш|firebase")

    def test_letter_carries_its_icon_and_loads_nothing(self):
        mail = self.mail()
        letter, _, html = self.parts(mail.letter("a@example.com", "en", "amr_x"))
        image = next(p for p in letter.walk() if p.get_content_type() == "image/png")
        self.assertEqual(image.get_content(), mail.icon)
        self.assertIn(f'src="cid:{image["Content-ID"][1:-1]}"', html)
        self.assertNotIn('src="http', html)
        mail.icon = None    # relay.py скопировали без картинки
        letter, text, html = self.parts(mail.letter("a@example.com", "en", "amr_x"))
        self.assertNotIn("<img", html)
        self.assertIn("amr_x", text)

    def test_send_needs_tls_and_keeps_secrets_out_of_the_log(self):
        with mock.patch("smtplib.SMTP_SSL") as ssl_smtp:
            self.assertTrue(self.mail().send("a@example.com", "en", "amr_x"))
        ssl_smtp.return_value.login.assert_called_once_with("noreply@example.com", "secret")
        with mock.patch("smtplib.SMTP") as smtp:
            self.assertTrue(self.mail(port=587).send("a@example.com", "en", "amr_x"))
        names = [c[0] for c in smtp.return_value.method_calls]
        self.assertLess(names.index("starttls"), names.index("login"))
        log = io.StringIO()
        with mock.patch("smtplib.SMTP_SSL", side_effect=OSError("a@example.com amr_x secret")), redirect_stderr(log):
            self.assertFalse(self.mail().send("a@example.com", "en", "amr_x"))
        self.assertEqual(log.getvalue(), "mail failed: OSError\n")

    def test_deliveries_are_counted_for_a_day(self):
        import smtplib
        import urllib.error
        mail, log = self.mail(), io.StringIO()
        with mock.patch("smtplib.SMTP_SSL"):
            mail.send("a@example.com", "en", "amr_x")
        refused = smtplib.SMTPAuthenticationError(535, b"a@example.com secret")
        with mock.patch("smtplib.SMTP_SSL", side_effect=refused), redirect_stderr(log):
            mail.send("a@example.com", "en", "amr_x")
        self.assertEqual(log.getvalue(), "mail failed: SMTPAuthenticationError 535\n")
        day = mail.tally.day("mail")
        self.assertEqual((day["sent"], day["failed"], day["error"]), (1, 1, "SMTPAuthenticationError 535"))
        notify = rl.Notify("https://ntfy.example", "t", None, mail.tally)
        with mock.patch("urllib.request.urlopen", side_effect=urllib.error.HTTPError("u", 403, "no", {}, io.BytesIO())), redirect_stderr(log):
            notify.send(1)
        self.assertEqual(mail.tally.day("notify")["error"], "HTTPError 403")
        with mock.patch.object(rl.time, "time", return_value=time.time() + 25 * 3600):
            self.assertEqual(mail.tally.day("mail"), {"sent": 0, "failed": 0})
            mail.tally.add("mail")
            self.assertEqual(len(mail.tally.hours), 1)  # прошлые сутки не копятся


class LimitsTest(RelayTest):
    def test_slowest_phone_gives_way_when_memory_runs_out(self):
        self.relay.max_queued = 600_000
        h, tok = self.host(), token()
        self.add_token(h, tok)
        slow, slow_sid = self.connected(h, tok)
        fast, fast_sid = self.connected(h, tok)
        fast.stay_alive()
        box = self.relay.mailboxes[MBX]
        sent = 0
        while slow_sid in box.clients and sent < 400:
            h.send(2, bytes([rl.DATA]) + struct.pack("!I", slow_sid) + bytes(60_000))
            h.send(2, bytes([rl.DATA]) + struct.pack("!I", fast_sid) + b"tick")
            sent += 1
            time.sleep(0.005)
        self.assertNotIn(slow_sid, box.clients)
        self.assertIn(fast_sid, box.clients)
        time.sleep(0.2)
        self.assertLess(self.relay.queued, 1000)

    def test_meter_lets_a_burst_through_and_then_slows_down(self):
        m = rl.Meter(1000)
        self.assertEqual(m.wait(1000), 0)
        self.assertAlmostEqual(m.wait(500), 0.5, delta=0.05)

    def test_rate_limit_is_for_everyone_but_the_admin(self):
        self.relay.max_rate, self.relay.open_hosts = 100_000, True
        self.host()
        self.assertIsNone(self.relay.mailboxes[MBX].meter)
        h = self.ws(f"/v1/mailbox/{'m' * 23}/host")
        h.json({"claim": "A" * 43})
        self.assertEqual(h.recv()[0], 2)
        started = time.monotonic()
        for _ in range(3):
            h.send(2, bytes([rl.DATA]) + struct.pack("!I", 99) + bytes(50_000))
        h.send(2, bytes([0x7f]))  # ответ на этот кадр придет, когда пройдут все прежние
        self.assertEqual(h.recv(), (8, 1002))
        self.assertGreater(time.monotonic() - started, 0.4)


class PushTest(RelayTest):
    """Push без содержимого через ретранслятор: ключ Firebase только у него, Mac шлет вид и токен телефона."""

    class FakeFcm:
        def __init__(self):
            self.sent = []

        def send(self, token, kind, sealed=None):
            self.sent.append((token, kind) if sealed is None else (token, kind, sealed))

    def setUp(self):
        super().setUp()
        self.fcm = self.relay.fcm = self.FakeFcm()

    def push(self, h, kind, token):
        h.send(2, bytes([rl.PUSH, kind]) + token.encode())

    def test_ready_says_push_and_kinds_go_out_once_a_minute(self):
        h = self.ws(f"/v1/mailbox/{MBX}/host")
        h.json({"admin": ADMIN})
        self.assertEqual(h.recv(), (2, bytes([rl.READY, rl.READY_PROBE | rl.READY_PUSH | rl.READY_PUSH_BOX])))
        tok = "fcm-token-" + "x" * 30
        self.push(h, 1, tok)
        self.push(h, 1, tok)            # тот же вид в ту же минуту
        self.push(h, 3, tok)
        self.push(h, 9, tok)            # неизвестный вид
        self.push(h, 2, "bad token!")   # не токен FCM
        time.sleep(0.3)
        self.assertEqual(self.fcm.sent, [(tok, "approval"), (tok, "done")])
        # ящик не закрыт: кривой push не обрывает связь
        self.add_token(h, "t" * 43)
        self.assertEqual(self.relay.mailboxes[MBX].host, self.relay.mailboxes[MBX].host)

    def test_hourly_cap_per_mailbox(self):
        h = self.host()
        for i in range(rl.PUSH_PER_HOUR + 5):
            self.push(h, 2, f"token-{i:04d}-" + "y" * 20)
        time.sleep(0.5)
        self.assertEqual(len(self.fcm.sent), rl.PUSH_PER_HOUR)

    def test_box_push_carries_the_sealed_text(self):
        h = self.host()
        tok = "fcm-token-" + "z" * 30
        sealed = "A" * 60

        def box(kind, token, body):
            h.send(2, bytes([rl.PUSH_BOX, kind]) + len(token).to_bytes(2, "big") + token.encode() + body.encode())
        box(1, tok, sealed)
        box(1, tok, sealed)                 # пауза 10 секунд на вид
        box(2, tok, "bad box!")             # не base64url
        box(3, tok, "")                     # пустой
        h.send(2, bytes([rl.PUSH_BOX, 3, 0, 200]) + tok.encode())   # длина токена больше кадра
        time.sleep(0.3)
        self.assertEqual(self.fcm.sent, [(tok, "approval", sealed)])
        self.add_token(h, "t" * 43)

    def host(self, mbx=MBX):
        h = self.ws(f"/v1/mailbox/{mbx}/host")
        self.assertEqual(h.status, 101)
        h.json({"admin": ADMIN})
        self.assertEqual(h.recv(), (2, bytes([rl.READY, rl.READY_PROBE | rl.READY_PUSH | rl.READY_PUSH_BOX])))
        return h


@unittest.skipUnless(__import__("importlib").util.find_spec("cryptography"), "нет пакета cryptography")
class FcmJwtTest(unittest.TestCase):
    def test_jwt_is_signed_with_the_service_account_key(self):
        import json as _json
        import tempfile
        from cryptography.hazmat.primitives import hashes, serialization
        from cryptography.hazmat.primitives.asymmetric import padding, rsa
        key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        pem = key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                serialization.NoEncryption()).decode()
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            _json.dump({"project_id": "agentmeister", "client_email": "push@x.iam.gserviceaccount.com",
                        "private_key": pem, "token_uri": "https://oauth2.googleapis.com/token"}, f)
        fcm = rl.Fcm(f.name, rl.Tally())
        os.unlink(f.name)
        head, claims, sig = fcm.jwt(1_765_500_000).split(".")
        pad = lambda s: base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))
        self.assertEqual(_json.loads(pad(claims))["exp"], 1_765_503_600)
        key.public_key().verify(pad(sig), f"{head}.{claims}".encode(), padding.PKCS1v15(), hashes.SHA256())
        sent = []
        fcm.post = lambda url, data, headers: sent.append((url, data, headers)) or {"access_token": "ya29", "expires_in": 3600}
        fcm.send("tok-" + "z" * 30, "waiting")
        self.assertEqual(fcm.tally.day("push"), {"sent": 1, "failed": 0})
        self.assertEqual(sent[1][0], "https://fcm.googleapis.com/v1/projects/agentmeister/messages:send")
        body = _json.loads(sent[1][1])
        self.assertEqual(body["message"]["data"], {"kind": "waiting"})
        self.assertNotIn("notification", body["message"])
        # iOS: общий текст по ключу, расширение уведомлений подставит настоящий; без box одинаковые схлопываются
        apns = body["message"]["apns"]
        self.assertEqual(apns["payload"]["aps"], {"alert": {"loc-key": "push.waiting"}, "mutable-content": 1, "sound": "default"})
        self.assertEqual(apns["headers"]["apns-collapse-id"], "waiting")
        boxed = rl.Fcm.message("tok", "approval", "b" * 40, 1_765_500_000)["message"]
        self.assertEqual(boxed["data"], {"kind": "approval", "box": "b" * 40})
        self.assertNotIn("apns-collapse-id", boxed["apns"]["headers"])
        self.assertEqual(boxed["apns"]["headers"]["apns-expiration"], "1765500600")
