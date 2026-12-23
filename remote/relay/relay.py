#!/usr/bin/env python3
"""Ретранслятор удаленного доступа agentmeister (remote/PROTOCOL.md, раздел 7).

Сводит WebSocket Mac и телефонов одного почтового ящика и пересылает байты. Содержимое зашифровано Noise между
Mac и телефоном, поэтому ретранслятор ничего не расшифровывает и ключей не знает. Все в памяти: после
перезапуска Mac подключается снова и заново передает токены телефонов. Без зависимостей, Python 3.9+.

Стоит за обратным proxy с TLS (Nginx Proxy Manager и т.п.) и слушает локальный порт. Страницу телефона не
раздает: код шифрования телефона не должен приходить от того, кому мы не доверяем (PROTOCOL.md, раздел 1).

    relay.py --listen 127.0.0.1:8790 --admin-token-file /etc/agentmeister-relay/admin-token \\
             --origin https://relay.example

Открытый режим (--open): Mac без токена администратора занимает ящик своим секретом ({"claim": ...}): первый,
кто пришел с ящиком, становится его хозяином, дальше в ящик пускают только с тем же секретом. Так одним
ретранслятором пользуются разные люди. Ящиков на адрес не больше --max-mailboxes-per-ip, хозяева забываются
через 30 дней без подключений.

Ключи доступа (--keys-file): хозяин ретранслятора выдает их людям через POST /v1/admin со своим токеном, Mac
присылает ключ вместе с секретом ящика. С --require-key без ключа занять ящик нельзя. На диске только хеши ключей.
Ключ администратора (ama_) заменяет токен администратора и ничем не ограничен, у ключа пользователя (amr_) свои
пределы: Mac, телефоны, скорость. С --requests-page люди просят ключ формой на этой странице (POST /v1/request), заявки ждут решения хозяина.
С --mail-file ретранслятор сам отправляет человеку письмо с ключом, выданным по его заявке.
"""
from __future__ import annotations

import argparse
import asyncio
import base64
import hashlib
import hmac
import ipaddress
import json
import os
import re
import secrets
import struct
import sys
import threading
import time
import urllib.parse

GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
MAX_TOKENS = 64  # токенов в ящике; TOKEN_ADD сверх предела не добавляет токен
MAX_NOISE = 65535
MAX_FRAME = MAX_NOISE + 64
AUTH_LIMIT = 512
ID_RE = re.compile(r"^[A-Za-z0-9_-]{22,64}$")
TOKEN_RE = re.compile(r"^[A-Za-z0-9_-]{43}$")
OWNER_TTL = 30 * 86400
KEY_RE = re.compile(r"^am[ar]_[A-Za-z0-9_-]{43}$")
PREFIX = {"admin": "ama_", "user": "amr_"}
LIMITS = {"macs": 1000, "phones": 1000, "rate": 10 ** 9}    # пределы ключа пользователя и их потолок, 0 без предела
MAX_KEYS = 1000
MAX_BODY = 8192
EMAIL_RE = re.compile(r"^[A-Za-z0-9._%+'-]{1,64}@[A-Za-z0-9.-]{1,180}\.([A-Za-z]{2,24}|[Xx][Nn]--[A-Za-z0-9-]{1,59})$")
MAX_EMAIL = 200
MAX_ABOUT = 500
MAIL_WAIT = 8.0         # сколько выдача ключа ждет почтовый сервер: Mac ждет ответа 15 секунд, а ключ виден только в нем
MAX_REQUESTS = 200      # заявок ждут решения
REQUESTS_PER_DAY = 50   # со всех адресов
REQUESTS_PER_IP = 3     # в сутки
CLOSE_WAIT = 5.0
MAX_WAITING = 200       # соединений, которые еще не вошли: не прислали заголовки или верный токен
MAX_QUEUED = 32 << 20   # столько байт ждут все медленные телефоны вместе, дальше отключается самый отставший

# кадры почтового ящика между ретранслятором и Mac: тип (1 байт), номер потока (4 байта), данные
READY, DATA, OPEN, CLOSE = 0x00, 0x01, 0x02, 0x03
TOKEN_ADD, TOKEN_DEL, TOKENS_CLEAR = 0x10, 0x11, 0x12
# push без содержимого (--fcm-key-file): вид события (1 байт) и токен FCM телефона. READY несет флаги, бит 0: push есть
PUSH = 0x13
PROBE = 0x15            # ответит ли телефон потока: если нет, ретранслятор закрывает поток (CLOSE)
PUSH_BOX = 0x14         # push с зашифрованным текстом (box), понимает только этот ретранслятор и новее
READY_PUSH = 0x01
READY_PUSH_BOX = 0x02
READY_PROBE = 0x04
PUSH_KINDS = {1: "approval", 2: "waiting", 3: "done"}
PUSH_TOKEN_RE = re.compile(r"^[A-Za-z0-9:_-]{20,4096}$")
PUSH_QUIET = 60.0       # один вид на токен не чаще раза в минуту
PUSH_BOX_QUIET = 10.0   # у push с текстом событие видно телефону, паузу держит сам Mac
PUSH_BOX_RE = re.compile(r"^[A-Za-z0-9_-]{40,2048}$")
PUSH_PER_HOUR = 60      # на ящик
PUSH_PER_KEY_HOUR = 240 # на все ящики одного ключа

# коды закрытия WebSocket
BAD_AUTH, NO_KEY, OFFLINE, BUSY, LIMIT, AUTH_TIMEOUT = 4401, 4403, 4404, 4409, 4429, 4408


class Closed(Exception):
    def __init__(self, code=1000):
        super().__init__(code)
        self.code = code


class WebSocket:
    """Серверная сторона RFC 6455 без расширений. Сообщение одним кадром: дробленых кадров ни браузеры,
    ни URLSession для таких размеров не шлют, и ретранслятору их собирать незачем."""

    def __init__(self, reader, writer, max_message=MAX_FRAME):
        self.reader, self.writer, self.max = reader, writer, max_message
        self.lock = asyncio.Lock()
        self.closed = False
        self.last_seen = time.monotonic()

    async def recv(self):
        """(opcode, данные) следующего текстового или двоичного сообщения. ping, pong и close разбирает сам."""
        while True:
            head = await self.reader.readexactly(2)
            fin, rsv, op = head[0] & 0x80, head[0] & 0x70, head[0] & 0x0F
            masked, n = head[1] & 0x80, head[1] & 0x7F
            if rsv or not masked:
                raise Closed(1002)
            if n == 126:
                n = struct.unpack("!H", await self.reader.readexactly(2))[0]
            elif n == 127:
                n = struct.unpack("!Q", await self.reader.readexactly(8))[0]
            if op >= 8 and (not fin or n > 125):
                raise Closed(1002)
            if n > self.max:
                raise Closed(1009)
            mask = await self.reader.readexactly(4)
            data = await self.reader.readexactly(n)
            if n:
                key = (mask * (n // 4 + 1))[:n]
                data = (int.from_bytes(data, "big") ^ int.from_bytes(key, "big")).to_bytes(n, "big")
            self.last_seen = time.monotonic()
            if op in (1, 2):
                if not fin:
                    raise Closed(1009)
                return op, data
            if op == 9:
                await self.send(10, data)
            elif op == 10:
                continue
            elif op == 8:
                raise Closed(1000)
            else:
                raise Closed(1002)

    async def send(self, op, data=b""):
        n = len(data)
        if n < 126:
            head = struct.pack("!BB", 0x80 | op, n)
        elif n < 65536:
            head = struct.pack("!BBH", 0x80 | op, 126, n)
        else:
            head = struct.pack("!BBQ", 0x80 | op, 127, n)
        async with self.lock:
            if self.closed:
                raise Closed(1000)
            self.writer.write(head + data)
            await self.writer.drain()

    async def alive(self, wait):
        """Ответит ли та сторона за wait секунд. После сна или смены сети соединение выглядит открытым, но мертво."""
        since = time.monotonic()
        try:
            await asyncio.wait_for(self.send(9), wait)
        except (Closed, ConnectionError, asyncio.TimeoutError):
            return False
        while time.monotonic() - since < wait:
            if self.closed:
                return False
            if self.last_seen > since:
                return True
            await asyncio.sleep(0.05)
        return False

    async def close(self, code=1000):
        if self.closed:
            return
        try:
            await asyncio.wait_for(self.send(8, struct.pack("!H", code)), 2)
        except (Exception, asyncio.CancelledError):
            pass
        self.closed = True
        self.writer.close()
        # та сторона не читает: закрытие ждало бы отправки буфера без конца, и соединение осталось бы в памяти
        asyncio.get_running_loop().call_later(CLOSE_WAIT, self.writer.transport.abort)


def digest(token):
    return hashlib.sha256(token.encode()).digest()


def own_id(secret):
    """id ящика, выведенный из его секрета (remote.mailbox_id на Mac). Занять такой ящик может только тот, кто знает
    секрет, и доказывать это ретранслятору не нужно помнить."""
    return base64.urlsafe_b64encode(hashlib.sha256(b"agentmeister-mailbox/1\0" + secret.encode()).digest()[:24]).decode()


class Keys:
    """Ключи доступа: {"keys": [{"id", "name", "role", "macs", "phones", "rate", "sha256", "added", "seen"}], "requests": [{"id", "email", "about",
    "lang", "at"}]} в файле с правами 600. Сам ключ виден один раз, в ответе на выдачу. Заявка удаляется, когда хозяин
    выдал по ней ключ или отклонил ее."""

    def __init__(self, path, macs=3, phones=4, rate=0):
        self.path, self.items, self.requests = path, [], []
        self.owners = {}    # хозяева ящиков, вошедшие с ключом: {id: [sha256 секрета, когда подключался]}
        self.defaults = {"macs": macs, "phones": phones, "rate": rate}
        try:
            with open(path, encoding="utf-8") as f:
                data = json.load(f)
            self.items, self.requests = data["keys"], data.get("requests", [])
            self.owners = data.get("owners", {})
            for k in self.items:
                if k.setdefault("role", "user") == "user":
                    for f, v in self.defaults.items():
                        k.setdefault(f, v)
        except FileNotFoundError:
            self.save()     # нет прав на папку: узнать при запуске, а не при первой выдаче

    def save(self):
        tmp = f"{self.path}.tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump({"keys": self.items, "requests": self.requests, "owners": self.owners}, f, ensure_ascii=False, indent=1)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, self.path)

    def add(self, name, role="user", limits=None, own=False):
        key = PREFIX[role] + secrets.token_urlsafe(32)
        item = {"id": secrets.token_hex(4), "name": name, "role": role, "sha256": digest(key).hex(),
                "added": int(time.time()), "seen": 0}
        if role == "user":
            item.update(self.defaults, **(limits or {}))
        if own:     # Mac хозяина входит им вместо ключа администратора: пределов нет, но и управлять ключами он не может
            item["own"] = True
        self.items.append(item)
        try:
            self.save()
        except OSError:
            self.items.remove(item)
            raise
        return item, key

    def change(self, kid, fields):
        item = next((k for k in self.items if k["id"] == kid), None)
        if item:
            old = dict(item)
            item.update(fields)
            try:
                self.save()
            except OSError:
                item.update(old)
                raise
        return item

    def ask(self, email, about, lang="en"):
        self.requests.append({"id": secrets.token_hex(4), "email": email, "about": about, "lang": lang, "at": int(time.time())})
        try:
            self.save()
        except OSError:
            self.requests.pop()
            raise

    def dismiss(self, rid):
        left = [r for r in self.requests if r["id"] != rid]
        if len(left) == len(self.requests):
            return False
        self.requests = left
        self.save()
        return True

    def revoke(self, kid):
        left = [k for k in self.items if k["id"] != kid]
        if len(left) == len(self.items):
            return False
        old, self.items = self.items, left
        try:
            self.save()
        except OSError:
            self.items = old    # не записано: ключ вернулся бы после перезапуска, пусть админ видит его и повторит
            raise
        return True

    def find(self, key):
        if not isinstance(key, str) or not KEY_RE.match(key):
            return None
        h = digest(key).hex()
        return next((k for k in self.items if hmac.compare_digest(k["sha256"], h)), None)

    def own(self, mid, secret, forget=()):
        """Запомнить хозяина ящика на диске: после перезапуска ретранслятора ящик иначе взял бы первый, кто знает id."""
        now, h = int(time.time()), digest(secret).hex()
        old = self.owners.get(mid)
        if old and old[0] == h and now - old[1] < 3600 and not any(m in self.owners for m in forget):
            return
        for m in forget:
            self.owners.pop(m, None)
        self.owners[mid] = [h, now]
        try:
            self.save()
        except OSError as e:    # связь важнее: хозяин остается в памяти
            print(f"keys not saved: {type(e).__name__}", file=sys.stderr, flush=True)

    def touch(self, item):
        now = int(time.time())
        if now - item["seen"] < 3600:
            return
        item["seen"] = now
        try:
            self.save()
        except OSError as e:    # когда подключался, не важнее самой связи
            print(f"keys not saved: {type(e).__name__}", file=sys.stderr, flush=True)


def version():
    """(версия Agentmeister, первые знаки sha256 самого relay.py). VERSION кладет рядом установка, в репозитории он
    в корне. Хеш отличает файл, который поправили на сервере или забыли обновить."""
    here = os.path.dirname(os.path.abspath(__file__))
    number = ""
    for path in (os.path.join(here, "VERSION"), os.path.join(here, "..", "..", "VERSION")):
        try:
            with open(path, encoding="utf-8") as f:
                number = f.read().strip()[:20]
            break
        except OSError:
            pass
    with open(os.path.abspath(__file__), "rb") as f:
        return number, hashlib.sha256(f.read()).hexdigest()[:12]


def ascii_email(email):
    """Адрес с доменом вроде почта.рф в виде xn--…, который понимает почта. Одни браузеры переводят его сами, другие
    шлют как есть. Слишком длинный адрес все равно не пройдет, а перевод длинного домена занял бы ретранслятор надолго."""
    name, at, domain = email.rpartition("@")
    if domain.isascii() or len(email) > MAX_EMAIL:
        return email
    try:
        return name + at + domain.encode("idna").decode()
    except UnicodeError:
        return email


def reason(e):
    """Почему не ушло, без адресов, токенов и текста ответа."""
    code = getattr(e, "code", None) or getattr(e, "smtp_code", None)
    return f"{type(e).__name__} {code}" if isinstance(code, int) else type(e).__name__


class Tally:
    """Сколько push, писем и уведомлений ушло и не ушло за сутки, по часам. Пишут потоки, которые их отправляют."""

    def __init__(self):
        self.lock = threading.Lock()
        self.hours, self.last = {}, {}  # (час, вид) -> [ушло, не ушло]; вид -> (когда, почему)

    def add(self, kind, error=None):
        now = time.time()
        with self.lock:
            hour = int(now // 3600)
            self.hours.setdefault((hour, kind), [0, 0])[1 if error else 0] += 1
            self.hours = {k: v for k, v in self.hours.items() if k[0] > hour - 24}
            if error:
                self.last[kind] = (now, error)

    def day(self, kind):
        now = time.time()
        with self.lock:
            got = [v for (hour, k), v in self.hours.items() if k == kind and hour > int(now // 3600) - 24]
            at, error = self.last.get(kind, (0, None))
        out = {"sent": sum(v[0] for v in got), "failed": sum(v[1] for v in got)}
        if out["failed"]:
            out.update(error=error, at=int(at))
        return out


class Meter:
    """Предел скорости: занимает в долг и говорит, сколько подождать. Секунда простоя копит секунду трафика."""

    def __init__(self, rate):
        self.rate, self.left, self.at = rate, float(rate), time.monotonic()

    def wait(self, n):
        now = time.monotonic()
        self.left = min(self.rate, self.left + (now - self.at) * self.rate) - n
        self.at = now
        return max(0.0, -self.left / self.rate)


class Mailbox:
    def __init__(self, mid, host):
        self.id, self.host = mid, host
        self.key = None     # id ключа доступа
        self.admin = False  # токен или ключ администратора: без пределов
        self.meter = None   # Meter, у Mac с токеном администратора предела нет
        self.tokens = {}  # sha256 токена -> (истекает в, одноразовый)
        self.clients = {}  # номер потока -> Client
        self.next_sid = 1

    def knows(self, token):
        return self.take_token(token, keep=True)

    def take_token(self, token, keep=False):
        h = digest(token)
        for known in list(self.tokens):
            exp, once = self.tokens[known]
            if exp and exp < time.time():
                del self.tokens[known]
            elif hmac.compare_digest(known, h):
                if once and not keep:
                    del self.tokens[known]
                return True
        return False


class Client:
    def __init__(self, ws, sid):
        self.ws, self.sid = ws, sid
        self.queue = asyncio.Queue(maxsize=64)
        self.queued = 0     # байт в очереди
        self.probing = False


class Relay:
    def __init__(self, admin_hash, origins=(), max_mailboxes=8, max_clients=4, per_ip=32,
                 trusted_proxies=(), auth_timeout=10.0, idle_timeout=50.0, ping_every=20.0, probe_wait=3.0,
                 open_hosts=False, max_mailboxes_per_ip=4, max_owners=None, keys=None, require_key=False,
                 max_rate=0, max_queued=MAX_QUEUED, max_waiting=MAX_WAITING):
        self.admin_hash, self.origins = admin_hash, set(origins)
        self.open_hosts, self.max_mailboxes_per_ip = open_hosts, max_mailboxes_per_ip
        self.max_owners = max_owners or max_mailboxes * 4
        self.owners = {}  # ящик открытого режима -> [sha256 секрета, когда подключался последний раз]
        self.fcm = None  # Fcm, если задан --fcm-key-file
        self.pushed = {}  # (токен, вид) -> когда отправлен
        self.push_hour = {}  # ящик -> [начало часа, отправлено]
        self.max_mailboxes, self.max_clients, self.per_ip = max_mailboxes, max_clients, per_ip
        self.trusted = [ipaddress.ip_network(p) for p in trusted_proxies]
        self.auth_timeout, self.idle_timeout, self.ping_every = auth_timeout, idle_timeout, ping_every
        self.probe_wait = probe_wait  # сколько ждать ответа от старого соединения, прежде чем отдать его место
        self.version, self.started, self.tally = version(), time.monotonic(), Tally()
        self.mailboxes = {}
        self.conns = {}  # адрес -> число открытых соединений
        # соединения, которые еще не вошли (до auth_timeout секунд на заголовки и столько же на токен), старые первыми:
        # writer -> адрес, None у соединения через прокси до заголовков. Считаются с accept, иначе чужие медленные
        # соединения заняли бы все дескрипторы, и вошедшие телефоны и Mac после обрыва уже не вернулись бы
        self.max_waiting, self.waiting = max_waiting, {}
        self.keys, self.require_key = keys, require_key
        if self.keys:   # срок считаем заново: пока ретранслятор не работал, хозяин и не мог прийти
            self.owners = {m: [bytes.fromhex(h), time.time()] for m, (h, _) in self.keys.owners.items()}
        self.max_rate, self.max_queued, self.queued = max_rate, max_queued, 0
        self.meters = {}  # id ключа -> Meter, один на все Mac этого ключа
        self.closing = set()
        self.requests_page = None   # адрес страницы с формой, если заявки принимаются
        self.notify = None          # Notify: сказать хозяину о новой заявке
        self.mail = None            # Mail: письмо с ключом тому, кто его просил
        self.asked = []             # (когда, адрес) принятых за сутки

    # --- HTTP ---

    def trusted_peer(self, peer):
        try:
            return any(ipaddress.ip_address(peer) in n for n in self.trusted)
        except ValueError:
            return False

    async def handle(self, reader, writer):
        ip = None
        peer = (writer.get_extra_info("peername") or ("?",))[0]
        # за обратным прокси все соединения с одного адреса: для него общий предел, без предела с адреса
        own = None if self.trusted_peer(peer) else peer
        if own and sum(1 for a in self.waiting.values() if a == own) >= self.per_ip:
            writer.close()
            return
        self.waiting[writer] = own
        self.make_room()
        try:
            try:
                raw = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), self.auth_timeout)
            except (asyncio.TimeoutError, asyncio.IncompleteReadError, asyncio.LimitOverrunError, ConnectionError):
                return
            try:
                method, target, headers = self.parse(raw)
            except ValueError:
                return await self.respond(writer, 400, b"bad request\n")
            addr = self.client_ip(writer, headers)
            if self.conns.get(addr, 0) >= self.per_ip:
                return await self.respond(writer, 429, b"too many connections\n")
            ip = addr  # отказанное соединение не посчитано, и вычитать его в finally нельзя
            self.conns[ip] = self.conns.get(ip, 0) + 1
            if writer in self.waiting:
                self.waiting[writer] = ip
            await self.route(reader, writer, method, target, headers, ip)
        except (ConnectionError, asyncio.IncompleteReadError):
            pass
        finally:
            self.waiting.pop(writer, None)
            if ip is not None:
                self.conns[ip] -= 1
                if not self.conns[ip]:
                    del self.conns[ip]
            if not writer.is_closing():
                writer.close()

    def make_room(self):
        """Не вошедших слишком много: закрыть самое старое соединение адреса, у которого их больше всех. Новым не
        отказываем: иначе хватило бы нескольких адресов, чтобы держать все места, а настоящему входу нужна секунда."""
        while len(self.waiting) > self.max_waiting:
            by = {}
            for a in self.waiting.values():
                by[a] = by.get(a, 0) + 1
            worst = max(by, key=by.get)
            old = next(w for w, a in self.waiting.items() if a == worst)
            del self.waiting[old]
            old.transport.abort()

    @staticmethod
    def parse(raw):
        lines = raw.decode("latin-1").split("\r\n")
        parts = lines[0].split(" ")
        if len(parts) != 3 or not parts[2].startswith("HTTP/1."):
            raise ValueError
        headers = {}
        for line in lines[1:]:
            if not line:
                continue
            k, sep, v = line.partition(":")
            if not sep or not k or k != k.strip():
                raise ValueError
            headers[k.lower()] = v.strip()
        return parts[0], parts[1], headers

    def client_ip(self, writer, headers):
        peer = (writer.get_extra_info("peername") or ("?",))[0]
        if self.trusted_peer(peer) and headers.get("x-forwarded-for"):
            return headers["x-forwarded-for"].split(",")[-1].strip()
        return peer

    async def respond(self, writer, status, body=b"", kind="text/plain", location=None):
        reason = {200: "OK", 303: "See Other", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
                  405: "Method Not Allowed", 413: "Content Too Large", 500: "Internal Server Error", 426: "Upgrade Required", 429: "Too Many Requests"}.get(status, "Error")
        head = [f"HTTP/1.1 {status} {reason}", f"Content-Type: {kind}; charset=utf-8",
                f"Content-Length: {len(body)}", "Cache-Control: no-store", "X-Content-Type-Options: nosniff",
                "Connection: close"]
        if location:
            head.append(f"Location: {location}")
        writer.write(("\r\n".join(head) + "\r\n\r\n").encode() + body)
        try:
            await writer.drain()
        except ConnectionError:
            pass

    async def route(self, reader, writer, method, target, headers, ip=None):
        if "?" in target or "#" in target:
            # токены и id в строке запроса оседали бы в журналах обратного proxy
            return await self.respond(writer, 400, b"no query strings\n")
        if target == "/healthz":
            return await self.respond(writer, 200, b"ok\n")
        if target == "/v1/admin" and self.keys is not None:
            return await self.admin(reader, writer, method, headers)
        if target == "/v1/request" and self.keys is not None and self.requests_page:
            return await self.request(reader, writer, method, headers, ip)
        m = re.match(r"^/v1/mailbox/([^/]+)/(host|client)$", target)
        if m:
            if method != "GET":
                return await self.respond(writer, 405)
            return await self.upgrade(reader, writer, headers, m.group(1), m.group(2), ip)
        return await self.respond(writer, 404, b"not found\n")

    async def body(self, reader, writer, headers):
        """Тело запроса или None, если ответ уже отправлен."""
        n = headers.get("content-length", "")
        if not re.match(r"^[0-9]{1,9}$", n):
            await self.respond(writer, 400, b"content-length required\n")
            return None
        if int(n) > MAX_BODY:
            await self.respond(writer, 413, b"too large\n")
            return None
        try:
            return await asyncio.wait_for(reader.readexactly(int(n)), self.auth_timeout)
        except asyncio.TimeoutError:
            return None

    async def request(self, reader, writer, method, headers, ip):
        """Форма заявки на ключ. Ответ всегда переход на готовую страницу: своих страниц у ретранслятора нет."""
        if method != "POST":
            return await self.respond(writer, 405)
        raw = await self.body(reader, writer, headers)
        if raw is None:
            return
        fields = {k: v[0] for k, v in urllib.parse.parse_qs(raw.decode("utf-8", "replace"), max_num_fields=8).items()} \
            if raw.count(b"&") < 8 else {}
        try:
            ok = self.take_request(fields, ip)
        except OSError as e:
            print(f"request not saved: {type(e).__name__}", file=sys.stderr, flush=True)
            ok = False
        lang = "/ru" if fields.get("lang") == "ru" else ""
        await self.respond(writer, 303, location=f"{self.requests_page}{lang}/access/{'sent' if ok else 'error'}/")

    def take_request(self, fields, ip):
        email = ascii_email(fields.get("email", "").strip())
        # текст увидят в терминале хозяина: управляющие символы убрать
        about = "".join(c if c.isprintable() else " " for c in fields.get("about", ""))
        about = " ".join(about.split())[:MAX_ABOUT]
        if fields.get("website"):
            return True     # поле скрыто от людей, его заполняют только роботы: пусть считают, что получилось
        if len(email) > MAX_EMAIL or not EMAIL_RE.match(email):
            return False
        if any(r["email"].lower() == email.lower() for r in self.keys.requests):
            return True     # уже ждет решения
        now = time.time()
        self.asked = [a for a in self.asked if now - a[0] < 86400]
        if (len(self.keys.requests) >= MAX_REQUESTS or len(self.asked) >= REQUESTS_PER_DAY
                or sum(1 for a in self.asked if a[1] == ip) >= REQUESTS_PER_IP):
            return False
        self.keys.ask(email, about, "ru" if fields.get("lang") == "ru" else "en")
        self.asked.append((now, ip))
        if self.notify:
            asyncio.get_running_loop().run_in_executor(None, self.notify.send, len(self.keys.requests))
        return True

    def is_admin(self, token):
        """(пускать ли, ключ администратора или None для токена из --admin-token-file)."""
        if not isinstance(token, str):
            return False, None
        if hmac.compare_digest(digest(token), self.admin_hash):
            return True, None
        item = self.keys.find(token) if self.keys else None
        return (True, item) if item and item["role"] == "admin" else (False, None)

    async def admin(self, reader, writer, method, headers):
        """Выдать, показать и отозвать ключи: POST с Authorization: Bearer <токен администратора> и {"op": ...}."""
        if method != "POST":
            return await self.respond(writer, 405)
        scheme, _, token = headers.get("authorization", "").partition(" ")
        # Origin есть только у браузера, а страницам здесь делать нечего
        if headers.get("origin") is not None or scheme.lower() != "bearer" \
                or not self.is_admin(token.strip())[0]:
            await asyncio.sleep(0.5)
            return await self.respond(writer, 401, b"unauthorized\n")
        self.waiting.pop(writer, None)
        raw = await self.body(reader, writer, headers)
        if raw is None:
            return
        try:
            msg = json.loads(raw)
        except ValueError:
            msg = None
        try:
            status, out = await self.admin_op(msg if isinstance(msg, dict) else {})
        except OSError as e:
            print(f"keys not saved: {type(e).__name__}", file=sys.stderr, flush=True)
            status, out = 500, {"error": "not saved"}
        await self.respond(writer, status, json.dumps(out, ensure_ascii=False).encode() + b"\n", "application/json")

    async def admin_op(self, msg):
        op = msg.get("op")
        if op == "keys":
            def shown(k):
                boxes = [b for b in self.mailboxes.values() if b.key == k["id"]]
                return {**{f: v for f, v in k.items() if f != "sha256"}, "online": len(boxes),
                        "onlinePhones": sum(len(b.clients) for b in boxes)}
            return 200, {"status": self.status(), "required": self.require_key, "defaults": self.keys.defaults,
                         "keys": [shown(k) for k in self.keys.items],
                         "requests": self.keys.requests, "mail": self.mail is not None, "open": self.open_hosts}
        if op == "add":
            name, role, limits = self.key_name(msg), msg.get("role", "user"), self.key_limits(msg)
            if not name:
                return 400, {"error": "name"}
            own = msg.get("own") is True
            if role not in ("user", "admin") or limits is None or (role == "admin" and (limits or own)):
                return 400, {"error": "limits"}
            if len(self.keys.items) >= MAX_KEYS:
                return 429, {"error": "limit"}
            rid = msg.get("request")
            asked = next((r for r in self.keys.requests if r["id"] == rid), None) if rid is not None else None
            if rid is not None and asked is None:
                return 404, {"error": "request"}    # по этой заявке ключ уже выдан на другом Mac
            item, key = self.keys.add(name, role, limits, own)
            if rid is not None:
                self.keys.dismiss(rid)
            out = {"id": item["id"], "name": name, "role": role, "key": key}
            if msg.get("mail") is True and asked and role == "user":
                out["mailed"] = await self.mail_key(asked, key)
            return 200, out
        if op == "set":
            item = next((k for k in self.keys.items if k["id"] == msg.get("id")), None)
            if item is None:
                return 404, {"error": "id"}
            fields = self.key_limits(msg)
            if fields is None or (item["role"] == "admin" and fields):
                return 400, {"error": "limits"}
            if "name" in msg:
                fields["name"] = self.key_name(msg)
                if not fields["name"]:
                    return 400, {"error": "name"}
            if item.get("own") and self.key_limits(msg):    # пределы задали явно: дальше это обычный ключ
                fields["own"] = False
            self.keys.change(item["id"], fields)
            if "rate" in fields:    # скорость меняется сразу, Mac и телефоны сверх нового предела остаются до переподключения
                self.meters.pop(item["id"], None)
                meter = self.key_meter(item)
                for b in self.mailboxes.values():
                    if b.key == item["id"]:
                        b.meter = meter
            return 200, {"ok": True}
        if op == "dismiss":
            return (200, {"ok": True}) if self.keys.dismiss(msg.get("id")) else (404, {"error": "id"})
        if op == "revoke":
            if not self.keys.revoke(msg.get("id")):
                return 404, {"error": "id"}
            self.meters.pop(msg["id"], None)
            for b in [b for b in self.mailboxes.values() if b.key == msg["id"]]:
                self.drop(b.host, NO_KEY)
            return 200, {"ok": True}
        return 400, {"error": "op"}

    def status(self):
        """Как дела у самого ретранслятора. Старый этого поля не присылает."""
        out = {"version": self.version[0], "build": self.version[1], "uptime": int(time.monotonic() - self.started),
               "macs": len(self.mailboxes), "phones": sum(len(b.clients) for b in self.mailboxes.values()),
               "waiting": len(self.waiting)}
        for kind, sender in (("push", self.fcm), ("mail", self.mail), ("notify", self.notify)):
            if sender:      # не настроено, и показывать нечего
                out[kind] = self.tally.day(kind)
        return out

    async def mail_key(self, asked, key):
        """Письмо с ключом. Ключ уже выдан, поэтому любая ошибка почты это только mailed: false."""
        if self.mail is None:
            return False
        sending = asyncio.get_running_loop().run_in_executor(None, self.mail.send, asked["email"], asked.get("lang", "en"), key)
        try:
            return await asyncio.wait_for(asyncio.shield(sending), MAIL_WAIT)
        except asyncio.TimeoutError:    # чем кончится, посчитает сама отправка
            print("mail failed: timeout", file=sys.stderr, flush=True)
            return False

    @staticmethod
    def key_name(msg):
        name = msg.get("name")
        return " ".join("".join(c if c.isprintable() else " " for c in name).split())[:80] if isinstance(name, str) else ""

    @staticmethod
    def key_limits(msg):
        """Присланные пределы или None, если хоть один не годится."""
        got = {f: msg[f] for f in LIMITS if f in msg}
        ok = all(type(v) is int and 0 <= v <= LIMITS[f] for f, v in got.items())
        return got if ok else None

    def key_meter(self, item):
        return self.meters.setdefault(item["id"], Meter(item["rate"])) if item["rate"] else None

    def drop(self, ws, code):
        """Закрыть чужое соединение, не дожидаясь: та сторона может и не читать."""
        task = asyncio.ensure_future(ws.close(code))
        self.closing.add(task)
        task.add_done_callback(self.closing.discard)

    async def upgrade(self, reader, writer, headers, mid, role, ip=None):
        key = headers.get("sec-websocket-key", "")
        try:
            key_ok = len(base64.b64decode(key, validate=True)) == 16
        except ValueError:
            key_ok = False
        if (headers.get("upgrade", "").lower() != "websocket" or "upgrade" not in headers.get("connection", "").lower()
                or headers.get("sec-websocket-version") != "13" or not key_ok):
            return await self.respond(writer, 426, b"websocket required\n")
        if not ID_RE.match(mid):
            return await self.respond(writer, 404, b"not found\n")
        origin = headers.get("origin")
        # Mac подключается не из браузера: Origin у него нет. Телефону можно только со своей страницы
        if (role == "host" and origin is not None) or (role == "client" and origin is not None
                                                        and origin not in self.origins):
            return await self.respond(writer, 403, b"origin not allowed\n")
        accept = base64.b64encode(hashlib.sha1(key.encode() + GUID).digest()).decode()
        writer.write(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                      f"Sec-WebSocket-Accept: {accept}\r\n\r\n").encode())
        await writer.drain()
        ws = WebSocket(reader, writer)
        keepalive = asyncio.ensure_future(self.keepalive(ws))
        try:
            auth = await self.auth(ws)
            if auth is not None:
                if role == "host":
                    await self.serve_host(ws, mid, auth, ip)
                else:
                    await self.serve_client(ws, mid, auth)
        except Closed as e:
            await ws.close(e.code)
        except (ConnectionError, asyncio.IncompleteReadError):
            pass
        finally:
            keepalive.cancel()
            await ws.close()

    async def keepalive(self, ws):
        try:
            while not ws.closed:
                await asyncio.sleep(self.ping_every)
                if time.monotonic() - ws.last_seen > self.idle_timeout:
                    await ws.close(1001)
                    return
                try:
                    await asyncio.wait_for(ws.send(9, b""), self.idle_timeout)
                except asyncio.TimeoutError:
                    await ws.close(1001)  # за все это время не прочитано ничего
                    return
        except (Closed, ConnectionError):
            pass

    async def auth(self, ws):
        """Первое сообщение: {"admin": ...} от Mac или {"token": ...} от телефона. Заголовок Authorization браузер
        в WebSocket не передает, а в строке запроса токен оседал бы в журналах."""
        try:
            op, data = await asyncio.wait_for(ws.recv(), self.auth_timeout)
        except asyncio.TimeoutError:
            await ws.close(AUTH_TIMEOUT)
            return None
        try:
            msg = json.loads(data) if len(data) <= AUTH_LIMIT else None
        except ValueError:
            msg = None
        if not isinstance(msg, dict):
            await ws.close(BAD_AUTH)
            return None
        return msg

    async def reject(self, ws, code):
        await asyncio.sleep(0.5)  # перебор токенов медленнее
        await ws.close(code)

    # --- Mac ---

    def claim(self, mid, secret, ip):
        """Открытый режим: ящик занимает первый пришедший с секретом, дальше только он. None или код закрытия."""
        if not isinstance(secret, str) or not TOKEN_RE.match(secret):
            return BAD_AUTH
        now = time.time()
        for m in [m for m, (_, seen) in self.owners.items() if now - seen > OWNER_TTL and m not in self.mailboxes]:
            del self.owners[m]
        known = self.owners.get(mid)
        if known is not None and mid == own_id(secret):
            known[:] = [digest(secret), now]    # ящик его по построению, даже если раньше успел кто-то другой
            return None
        if known is not None:
            if not hmac.compare_digest(known[0], digest(secret)):
                return BAD_AUTH
            known[1] = now
            return None
        # с ключом Mac считаются по ключу, а не по адресу: за одним адресом может сидеть целый офис
        if ip is not None and sum(1 for b in self.mailboxes.values() if b.ip == ip) >= self.max_mailboxes_per_ip:
            return LIMIT
        if len(self.owners) >= self.max_owners:
            # место под нового хозяина: забыть того, кто дольше всех не подключался и сейчас не в сети
            idle = [m for m in self.owners if m not in self.mailboxes]
            if not idle:
                return LIMIT
            del self.owners[min(idle, key=lambda m: self.owners[m][1])]
        self.owners[mid] = [digest(secret), now]
        return None

    async def serve_host(self, ws, mid, auth, ip=None):
        admin, key = False, None
        if isinstance(auth.get("admin"), str):
            admin, key = self.is_admin(auth["admin"])
            if not admin:
                # отозванный ключ администратора: сказать то же, что и про ключ пользователя
                return await self.reject(ws, NO_KEY if auth["admin"].startswith(PREFIX["admin"]) else BAD_AUTH)
            secret = auth.get("claim")
            if self.open_hosts and isinstance(secret, str) and TOKEN_RE.match(secret):
                # хозяин ящика и здесь: иначе, пока Mac администратора не в сети, его ящик занял бы первый, кто знает id
                before = (self.owners.get(mid) or [None])[0]
                self.owners[mid] = [digest(secret), time.time()]
                if self.keys:
                    self.keys.own(mid, secret, [m for m in self.keys.owners if m not in self.owners])
                squatter = self.mailboxes.get(mid)
                if squatter is not None and not squatter.admin and before != self.owners[mid][0]:
                    await asyncio.gather(squatter.host.close(BAD_AUTH), self.evict(squatter))
        elif self.open_hosts and "claim" in auth:
            if mid in self.mailboxes and mid not in self.owners:
                return await ws.close(BUSY)  # ящик занят Mac с токеном администратора
            key = self.keys.find(auth.get("key")) if self.keys else None
            if key is None and self.require_key:
                return await self.reject(ws, NO_KEY)
            admin = key is not None and (key["role"] == "admin" or key.get("own") is True)
            if key and not admin and key["macs"] and \
                    sum(1 for b in self.mailboxes.values() if b.key == key["id"] and b.id != mid) >= key["macs"]:
                return await ws.close(LIMIT)
            before = list(self.owners.get(mid) or [None])[0]
            code = self.claim(mid, auth.get("claim"), None if key else ip)
            if code == BAD_AUTH:
                return await self.reject(ws, BAD_AUTH)
            if code:
                return await ws.close(code)
            if key:
                self.keys.own(mid, auth["claim"], [m for m in self.keys.owners if m not in self.owners])
            squatter = self.mailboxes.get(mid)
            if squatter is not None and before != self.owners[mid][0]:
                await asyncio.gather(squatter.host.close(BAD_AUTH), self.evict(squatter))
        else:
            return await self.reject(ws, BAD_AUTH)
        old = self.mailboxes.get(mid)
        if old is not None:
            # тот же Mac вернулся после сна или смены сети, а прежнее соединение еще не истекло. Ответило, значит занято
            if await old.host.alive(self.probe_wait) or self.mailboxes.get(mid) not in (old, None):
                return await ws.close(BUSY)
            await asyncio.gather(old.host.close(1001), self.evict(old))
            if mid in self.mailboxes:
                return await ws.close(BUSY)
        # на открытом ретрансляторе чужие Mac могут занять все места, хозяину место есть всегда
        if len(self.mailboxes) >= self.max_mailboxes and not (admin and self.open_hosts):
            return await ws.close(LIMIT)
        if key and key not in self.keys.items:
            return await ws.close(NO_KEY)  # отозвали, пока ждали прежнее соединение
        self.waiting.pop(ws.writer, None)
        box = self.mailboxes[mid] = Mailbox(mid, ws)
        box.ip, box.admin = ip, admin
        if key:
            box.key = key["id"]
            self.keys.touch(key)
        if not admin:
            box.meter = self.key_meter(key) if key else Meter(self.max_rate) if self.max_rate else None
        try:
            await ws.send(2, bytes([READY, READY_PROBE | ((READY_PUSH | READY_PUSH_BOX) if self.fcm else 0)]))
            while True:
                op, data = await ws.recv()
                if op != 2 or not data:
                    raise Closed(1003)
                await self.pace(box, len(data))
                await self.host_frame(box, data)
        finally:
            await self.evict(box)

    @staticmethod
    async def pace(box, n):
        """Лишнее ждет в сокете отправителя: он сам притормозит, ничего не теряется."""
        wait = box.meter.wait(n) if box.meter else 0
        if wait:
            await asyncio.sleep(wait)

    def enqueue(self, box, client, data):
        try:
            client.queue.put_nowait(data)
        except asyncio.QueueFull:
            return self.shed(box, client)  # телефон не успевает читать
        client.queued += len(data)
        self.queued += len(data)
        if self.queued > self.max_queued:
            self.shed(*max(((b, c) for b in self.mailboxes.values() for c in b.clients.values()), key=lambda x: x[1].queued))

    def shed(self, box, client):
        box.clients.pop(client.sid, None)
        self.forget_queue(client)
        self.drop(client.ws, 1008)

    def forget_queue(self, client):
        self.queued -= client.queued
        client.queued = 0
        while not client.queue.empty():
            client.queue.get_nowait()

    async def evict(self, box):
        if self.mailboxes.get(box.id) is box:
            del self.mailboxes[box.id]
        await asyncio.gather(*(c.ws.close(OFFLINE) for c in list(box.clients.values())))

    async def host_frame(self, box, data):
        kind, body = data[0], data[1:]
        if kind in (DATA, CLOSE):
            if len(body) < 4:
                raise Closed(1002)
            sid = struct.unpack("!I", body[:4])[0]
            client = box.clients.get(sid)
            if client is None:
                return
            if kind == CLOSE:
                await client.ws.close(1000)
            elif len(body) - 4 > MAX_NOISE:
                raise Closed(1009)
            else:
                self.enqueue(box, client, body[4:])
        elif kind == TOKEN_ADD:
            if len(body) != 41:
                raise Closed(1002)
            exp = struct.unpack("!Q", body[33:41])[0]
            if len(box.tokens) >= MAX_TOKENS and body[:32] not in box.tokens:
                now = time.time()
                box.tokens = {k: v for k, v in box.tokens.items() if not v[0] or v[0] >= now}
            # сверх предела токен не добавляется, а ящик остается: телефоны в нем ни при чем
            if len(box.tokens) < MAX_TOKENS or body[:32] in box.tokens:
                box.tokens[body[:32]] = (exp, bool(body[32] & 1))
        elif kind == TOKEN_DEL:
            if len(body) != 32:
                raise Closed(1002)
            box.tokens.pop(body, None)
        elif kind == TOKENS_CLEAR:
            box.tokens.clear()
        elif kind == PUSH:
            self.push(box, body)
        elif kind == PUSH_BOX:
            self.push_box(box, body)
        elif kind == PROBE:
            if len(body) != 4:
                raise Closed(1002)
            client = box.clients.get(struct.unpack("!I", body)[0])
            if client is not None and not client.probing:
                client.probing = True
                task = asyncio.ensure_future(self.probe(box, client))
                self.closing.add(task)
                task.add_done_callback(self.closing.discard)
        else:
            raise Closed(1002)

    async def probe(self, box, client):
        """Телефон, который ушел молча, держал бы поток до idle_timeout, и Mac думал бы, что его слушают."""
        if await client.ws.alive(self.probe_wait):
            client.probing = False
        elif box.clients.get(client.sid) is client:
            self.shed(box, client)
            if not box.host.closed:
                try:
                    await box.host.send(2, struct.pack("!BI", CLOSE, client.sid))
                except (Closed, ConnectionError):
                    pass

    def push(self, box, body):
        """Push без содержимого телефону этого ящика. Ошибки и лишние push молча отбрасываются: Mac не ждет ответа,
        а телефон узнает подробности по каналу."""
        if not self.fcm or len(body) < 2 or body[0] not in PUSH_KINDS:
            return
        self.send_push(box, body[0], body[1:], None, PUSH_QUIET)

    def push_box(self, box, body):
        """Push с текстом, зашифрованным ключом телефона: вид, длина токена (2 байта), токен, box. Ретранслятор
        текст не видит и передает как есть."""
        if not self.fcm or len(body) < 4 or body[0] not in PUSH_KINDS:
            return
        n = int.from_bytes(body[1:3], "big")
        if len(body) < 3 + n + 1:
            return
        sealed = body[3 + n:].decode("ascii", "replace")
        if not PUSH_BOX_RE.match(sealed):
            return
        self.send_push(box, body[0], body[3:3 + n], sealed, PUSH_BOX_QUIET)

    def send_push(self, box, code, raw_token, sealed, quiet):
        token = raw_token.decode("ascii", "replace")
        if not PUSH_TOKEN_RE.match(token):
            return
        now = time.time()
        kind = PUSH_KINDS[code]
        if now - self.pushed.get((token, kind), 0) < quiet:
            return
        # имя ящика Mac выбирает сам, поэтому у ключа есть и общий предел: новый ящик его не обнуляет
        hours = [(box.id, PUSH_PER_HOUR)] + ([("key " + box.key, PUSH_PER_KEY_HOUR)] if box.key else [])
        for name, _ in hours:
            if now - self.push_hour.get(name, (0, 0))[0] > 3600:
                self.push_hour[name] = [now, 0]
        if any(self.push_hour[name][1] >= most for name, most in hours) and not (box.admin and self.open_hosts):
            return
        for name, _ in hours:
            self.push_hour[name][1] += 1
        if len(self.push_hour) > 10000:
            self.push_hour = {k: h for k, h in self.push_hour.items() if now - h[0] <= 3600}
        self.pushed[(token, kind)] = now
        if len(self.pushed) > 10000:
            self.pushed = {k: t for k, t in self.pushed.items() if now - t < PUSH_QUIET}
        asyncio.get_running_loop().run_in_executor(None, self.fcm.send, token, kind, sealed)

    # --- телефон ---

    def sharing(self, box):
        """Ящики, у которых предел телефонов общий: все Mac одного ключа, а без ключа только этот."""
        return [b for b in self.mailboxes.values() if b.key == box.key] if box.key else [box]

    def full(self, box):
        # на закрытом ретрансляторе хозяин сам выбрал --max-clients, на открытом он стоит для остальных
        if box.admin and self.open_hosts:
            return False
        key = next((k for k in self.keys.items if k["id"] == box.key), None) if box.key else None
        limit = key["phones"] if key else self.max_clients
        return bool(limit) and sum(len(b.clients) for b in self.sharing(box)) >= limit

    async def serve_client(self, ws, mid, auth):
        token = auth.get("token")
        box = self.mailboxes.get(mid)
        # ящика нет, Mac не в сети или токен чужой: телефону одно и то же, без подсказки, что именно
        if not isinstance(token, str) or not TOKEN_RE.match(token) or box is None or not box.knows(token):
            return await self.reject(ws, OFFLINE)
        if self.full(box):
            # мертвые соединения место не занимают
            old = [(b, c) for b in self.sharing(box) for c in b.clients.values()]
            for (b, c), ok in zip(old, await asyncio.gather(*(c.ws.alive(self.probe_wait) for _, c in old))):
                if not ok:
                    b.clients.pop(c.sid, None)
                    await c.ws.close(OFFLINE)
        if box.host.closed or self.mailboxes.get(mid) is not box:
            return await ws.close(OFFLINE)
        if self.full(box):
            return await ws.close(LIMIT)  # одноразовый токен при этом остается
        # пока ждали старые соединения, токен могли удалить или забрать (одноразовый): проверяем еще раз
        if not box.take_token(token):
            return await self.reject(ws, OFFLINE)
        self.waiting.pop(ws.writer, None)
        sid = box.next_sid
        box.next_sid += 1
        client = box.clients[sid] = Client(ws, sid)
        writer = asyncio.ensure_future(self.client_writer(client))
        try:
            await box.host.send(2, struct.pack("!BI", OPEN, sid))
            await ws.send(1, b"ready")
            while True:
                op, data = await ws.recv()
                if op != 2 or len(data) > MAX_NOISE:
                    raise Closed(1003)
                if box.host.closed:
                    raise Closed(OFFLINE)
                await self.pace(box, len(data))
                await box.host.send(2, struct.pack("!BI", DATA, sid) + data)
        finally:
            writer.cancel()
            box.clients.pop(sid, None)
            self.forget_queue(client)
            if not box.host.closed:
                try:
                    await box.host.send(2, struct.pack("!BI", CLOSE, sid))
                except (Closed, ConnectionError):
                    pass

    async def client_writer(self, client):
        try:
            while True:
                data = await client.queue.get()
                client.queued -= len(data)
                self.queued -= len(data)
                await client.ws.send(2, data)
        except (Closed, ConnectionError):
            await client.ws.close(1001)


def read_token(path, shortest=32):
    st = os.stat(path)
    if st.st_mode & 0o077:
        raise SystemExit(f"{path}: доступен не только владельцу, нужно chmod 600")
    with open(path) as f:
        token = f.read().strip()
    if len(token) < shortest or re.search(r"\s", token):
        raise SystemExit(f"{path}: токен короче {shortest} символов или с пробелами")
    return token


class Fcm:
    """Firebase Cloud Messaging HTTP v1 ключом сервисного аккаунта. Нужен пакет cryptography (подпись RS256),
    остальной ретранслятор без зависимостей."""

    def __init__(self, path, tally):
        self.tally = tally
        with open(path) as f:
            key = json.load(f)
        from cryptography.hazmat.primitives import serialization
        self.project, self.email, self.token_uri = key["project_id"], key["client_email"], key["token_uri"]
        self.key = serialization.load_pem_private_key(key["private_key"].encode(), password=None)
        self.access, self.until = None, 0.0

    def jwt(self, now):
        from cryptography.hazmat.primitives import hashes
        from cryptography.hazmat.primitives.asymmetric import padding

        def b64(data):
            return base64.urlsafe_b64encode(data).rstrip(b"=").decode()
        head = b64(json.dumps({"alg": "RS256", "typ": "JWT"}).encode())
        claims = b64(json.dumps({"iss": self.email, "scope": "https://www.googleapis.com/auth/firebase.messaging",
                                 "aud": self.token_uri, "iat": int(now), "exp": int(now) + 3600}).encode())
        sig = self.key.sign(f"{head}.{claims}".encode(), padding.PKCS1v15(), hashes.SHA256())
        return f"{head}.{claims}.{b64(sig)}"

    def post(self, url, data, headers):
        import urllib.request
        req = urllib.request.Request(url, data=data, headers=headers, method="POST")
        with urllib.request.urlopen(req, timeout=15) as r:
            return json.loads(r.read() or b"{}")

    @staticmethod
    def message(token, kind, sealed, now):
        """Сообщение FCM для любого телефона. Android берет data и сам рисует уведомление. iOS показывает alert из
        apns: общий текст по ключу push.<kind> на языке телефона, а расширение уведомлений (mutable-content)
        расшифровывает box и подставляет настоящий текст. Блок чужой платформы FCM не передает."""
        data = {"kind": kind}
        android = {"priority": "high", "ttl": "600s"}
        headers = {"apns-priority": "10", "apns-push-type": "alert", "apns-expiration": str(int(now) + 600)}
        if sealed:
            data["box"] = sealed
        else:
            # без текста события одного вида не различить: телефону хватит последнего
            android["collapse_key"] = kind
            headers["apns-collapse-id"] = kind
        aps = {"alert": {"loc-key": f"push.{kind}"}, "mutable-content": 1, "sound": "default"}
        return {"message": {"token": token, "data": data, "android": android,
                            "apns": {"headers": headers, "payload": {"aps": aps}}}}

    def send(self, token, kind, sealed=None):
        try:
            now = time.time()
            if not self.access or self.until - now < 60:
                import urllib.parse
                body = urllib.parse.urlencode({"grant_type": "urn:ietf:params:oauth:grant-type:jwt-bearer",
                                               "assertion": self.jwt(now)}).encode()
                got = self.post(self.token_uri, body, {"Content-Type": "application/x-www-form-urlencoded"})
                self.access, self.until = got["access_token"], now + float(got.get("expires_in", 3600))
            msg = self.message(token, kind, sealed, now)
            self.post(f"https://fcm.googleapis.com/v1/projects/{self.project}/messages:send",
                      json.dumps(msg).encode(),
                      {"Authorization": "Bearer " + self.access, "Content-Type": "application/json"})
            self.tally.add("push")
        except Exception as e:  # сеть, отозванный токен: push не обязателен
            self.tally.add("push", reason(e))
            print(f"push failed: {reason(e)}", file=sys.stderr, flush=True)


class Notify:
    """Сообщение хозяину о новой заявке: JSON-публикация ntfy, ее же понимает Tossling. Почты и текста заявки в
    нем нет, они остаются на ретрансляторе."""

    def __init__(self, url, topic, token, tally):
        self.url, self.topic, self.token, self.tally = url, topic, token, tally

    def send(self, waiting):
        import urllib.request
        body = {"topic": self.topic, "title": "Agentmeister", "tags": ["key"],
                "message": f"Новая заявка на ключ ретранслятора, ждут решения: {waiting}. Настройки › Удаленный доступ"}
        headers = {"Content-Type": "application/json", "User-Agent": "agentmeister-relay"}
        if self.token:
            headers["Authorization"] = "Bearer " + self.token
        try:
            req = urllib.request.Request(self.url, data=json.dumps(body).encode(), headers=headers, method="POST")
            urllib.request.urlopen(req, timeout=15).close()
            self.tally.add("notify")
        except Exception as e:  # заявка сохранена и без уведомления
            self.tally.add("notify", reason(e))
            print(f"notify failed: {reason(e)}", file=sys.stderr, flush=True)


class Mail:
    """Письмо с ключом через SMTP. Файл с правами 600: {"host", "port": 465, "user", "password", "from", "reply_to",
    "relay": адрес ретранслятора, "shared": true у общего}. Порт 465 сразу с TLS, остальные через STARTTLS: без
    шифрования ключ не уходит."""

    # те же ссылки стоят в README.md и на страницах remote/page
    IPHONE = "https://testflight.apple.com/join/vsGDyrRV"
    ANDROID = "https://github.com/kopylovis/agentmeister-mobile-releases/releases/latest/download/agentmeister.apk"

    def __init__(self, path, page, tally):
        self.tally = tally
        if os.stat(path).st_mode & 0o077:
            raise SystemExit(f"{path}: доступен не только владельцу, нужно chmod 600")
        with open(path, encoding="utf-8") as f:
            c = json.load(f)
        missing = [k for k in ("host", "user", "password", "from") if not c.get(k)]
        if not c.get("shared") and not c.get("relay"):
            missing.append("relay")
        if missing:
            raise SystemExit(f"{path}: не хватает {', '.join(missing)}")
        self.c, self.page = c, page
        try:    # иконка лежит рядом с relay.py и уходит внутри письма; нет файла, письмо будет без нее
            with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "letter-icon.png"), "rb") as f:
                self.icon = f.read()
        except OSError:
            self.icon = None

    def letter(self, email, lang, key):
        from email.message import EmailMessage
        from email.utils import formatdate, make_msgid, parseaddr
        c, shared = self.c, self.c.get("shared")
        if lang == "ru":
            page = self.page + "/ru/"
            subject, title = "Ключ доступа Agentmeister", "Твой ключ к ретранслятору"
            hello = "Привет! Вот твой ключ к ретранслятору Agentmeister:"
            steps = ["На Mac открой Agentmeister › Настройки › Удаленный доступ.",
                     'Раскрой "Ретранслятор" и в строке с адресом нажми "Общий", если такая кнопка есть.' if shared
                     else f'Раскрой "Ретранслятор" и укажи адрес {c["relay"]}',
                     'В строке "Ключ ретранслятора" вставь ключ.', "Включи доступ и подключи телефон по QR."]
            apps = (("Приложение для iPhone", self.IPHONE, "TestFlight"), ("Приложение для Android", self.ANDROID, "скачать APK")) if shared else ()
            button = "Приложение для телефона"
            note = "Ключ только для тебя, никому его не передавай. Если ты не просил ключ, просто удали это письмо."
        else:
            page = self.page + "/"
            subject, title = "Your Agentmeister access key", "Your relay key"
            hello = "Hi! Here's your key to the Agentmeister relay:"
            steps = ["On the Mac open Agentmeister › Settings › Remote access.",
                     "Open Relay and press Shared in the address row if the button is there." if shared
                     else f"Open Relay and enter the address {c['relay']}",
                     "Paste the key in the Relay key row.", "Turn access on and connect your phone with the QR code."]
            apps = (("iPhone app", self.IPHONE, "TestFlight"), ("Android app", self.ANDROID, "download the APK")) if shared else ()
            button = "Get the phone app"
            note = "The key is only for you, so please don't pass it on. If you didn't ask for a key, just delete this email."
        m = EmailMessage()
        m["From"], m["To"], m["Subject"], m["Date"] = c["from"], email, subject, formatdate()
        domain = parseaddr(c["from"])[1].rpartition("@")[2] or None
        m["Message-ID"] = make_msgid(domain=domain)
        m["Auto-Submitted"] = "auto-generated"
        if c.get("reply_to"):
            m["Reply-To"] = c["reply_to"]
        listed = "\n".join(f"{i}. {s}" for i, s in enumerate(steps, 1))
        phone = "\n".join(f"{name}: {url}" for name, url, _ in apps)
        m.set_content("\n\n".join(p for p in (hello, key, listed, phone, f"{button}: {page}", note) if p) + "\n")
        cid = make_msgid(domain=domain) if self.icon else None
        m.add_alternative(self.html(lang, title, key, steps, apps, button, page, note, cid), subtype="html")
        if cid:
            m.get_payload()[1].add_related(self.icon, "image", "png", cid=cid, filename="agentmeister.png", disposition="inline")
        return m

    @staticmethod
    def html(lang, title, key, steps, apps, button, page, note, cid):
        """Таблицы и стили в самих тегах: почта понимает только их. Темные цвета в <style>, где почта его читает.
        Снаружи ничего не грузится."""
        from html import escape as e
        font = "font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Arial,sans-serif"
        icon = f'<td width="60"><img src="cid:{e(cid[1:-1])}" width="48" height="48" alt="" style="display:block;border:0"></td>' if cid else ""
        rows = "".join(f'<tr><td class="n" width="30" valign="top" style="padding:0 0 10px;color:#1B57C2;font-weight:600">{i}.</td>'
                       f'<td valign="top" style="padding:0 0 10px">{e(s)}</td></tr>' for i, s in enumerate(steps, 1))
        links = "<br>".join(f'{e(name)}: <a class="n" href="{e(url)}" style="color:#1B57C2">{e(label)}</a>' for name, url, label in apps)
        extra = f'<p style="margin:14px 0 0">{links}</p>' if apps else ""
        return f"""<!DOCTYPE html>
<html lang="{e(lang)}"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<meta name="color-scheme" content="light dark"><meta name="supported-color-schemes" content="light dark"><title>{e(title)}</title>
<style>:root{{color-scheme:light dark}}
@media (prefers-color-scheme:dark){{.bg{{background:#0A0B0F!important}}.card{{background:#1B1E27!important;border-color:#2F333F!important;color:#F2F3F7!important}}
.key{{background:#0A0B0F!important;border-color:#3A3F4E!important;color:#F2F3F7!important}}.n{{color:#8DB8FF!important}}.soft{{color:#AEB2BF!important}}}}</style></head>
<body class="bg" style="margin:0;padding:0;background:#F1F3F8">
<table role="presentation" class="bg" width="100%" cellpadding="0" cellspacing="0" style="background:#F1F3F8"><tr><td align="center" style="padding:24px 12px">
<table role="presentation" class="card" width="100%" cellpadding="0" cellspacing="0" style="max-width:560px;background:#FFFFFF;border:1px solid #DFE2EA;border-radius:24px;color:#15171C;{font};font-size:16px;line-height:1.5">
<tr><td style="padding:28px">
<table role="presentation" cellpadding="0" cellspacing="0"><tr>{icon}<td style="font-size:18px;font-weight:600">Agentmeister</td></tr></table>
<h1 style="margin:24px 0 16px;font-size:26px;line-height:1.2;font-weight:700">{e(title)}</h1>
<div class="key" style="padding:16px;background:#F1F3F8;border:1px solid #DFE2EA;border-radius:14px;font-family:ui-monospace,Menlo,Consolas,monospace;font-size:15px;line-height:1.45;word-break:break-all">{e(key)}</div>
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin:22px 0 0">{rows}</table>{extra}
<table role="presentation" cellpadding="0" cellspacing="0" style="margin:20px 0 0"><tr><td style="background:#2468DB;border-radius:24px">
<a href="{e(page)}" style="display:inline-block;padding:12px 22px;color:#FFFFFF;text-decoration:none;font-weight:600">{e(button)}</a></td></tr></table>
<p class="soft" style="margin:24px 0 0;color:#555A67;font-size:14px">{e(note)}</p>
</td></tr></table></td></tr></table></body></html>
"""

    def send(self, email, lang, key):
        """Принял ли письмо почтовый сервер. В журнал не попадают ни адрес, ни ключ."""
        import smtplib
        import ssl
        c, tls = self.c, ssl.create_default_context()
        port = int(c.get("port", 465))
        try:
            smtp = smtplib.SMTP_SSL(c["host"], port, timeout=MAIL_WAIT, context=tls) if port == 465 \
                else smtplib.SMTP(c["host"], port, timeout=MAIL_WAIT)
            with smtp:
                if port != 465:
                    smtp.starttls(context=tls)
                smtp.login(c["user"], c["password"])
                smtp.send_message(self.letter(email, lang, key))
            self.tally.add("mail")
            return True
        except Exception as e:
            self.tally.add("mail", reason(e))
            print(f"mail failed: {reason(e)}", file=sys.stderr, flush=True)
            return False


async def serve(relay, host, port):
    server = await asyncio.start_server(relay.handle, host, port, limit=16 * 1024)
    print(f"agentmeister relay listening on {host}:{port}", file=sys.stderr, flush=True)
    async with server:
        await server.serve_forever()


def main(argv=None):
    ap = argparse.ArgumentParser(description="agentmeister remote relay")
    ap.add_argument("--listen", default="127.0.0.1:8790")
    ap.add_argument("--version", action="version", version=" ".join(version()))
    ap.add_argument("--admin-token-file", required=True)
    ap.add_argument("--open", action="store_true", help="Mac без токена администратора занимает ящик своим секретом")
    ap.add_argument("--max-mailboxes-per-ip", type=int, default=4)
    ap.add_argument("--fcm-key-file", help="ключ сервисного аккаунта Firebase: push без содержимого для телефонов")
    ap.add_argument("--origin", action="append", default=[], help="origin страницы телефона, https://...")
    ap.add_argument("--trusted-proxy", action="append", default=[], help="сеть обратного proxy для X-Forwarded-For")
    ap.add_argument("--max-mailboxes", type=int, default=8)
    ap.add_argument("--max-clients", type=int, default=4)
    ap.add_argument("--keys-file", help="ключи доступа, которые выдает администратор; папка должна быть доступна для записи")
    ap.add_argument("--require-key", action="store_true", help="с --open: занять ящик можно только с ключом доступа")
    ap.add_argument("--max-mailboxes-per-key", type=int, default=3, help="сколько Mac у нового ключа пользователя, если не задать другое")
    ap.add_argument("--max-rate", type=int, default=0,
                    help="байт в секунду у нового ключа пользователя, если не задать другое, и у ящика без ключа; 0 без предела")
    ap.add_argument("--requests-page", help="принимать заявки на ключ с этого сайта, https://... (форма в /access/)")
    ap.add_argument("--notify-url", help="сервер ntfy или Tossling: сказать хозяину о новой заявке")
    ap.add_argument("--notify-topic", default="agentmeister-relay")
    ap.add_argument("--notify-token-file")
    ap.add_argument("--mail-file", help="JSON с доступом к SMTP: письмо с ключом тому, кто просил его на --requests-page")
    a = ap.parse_args(argv)
    if a.requests_page and not (a.keys_file and re.match(r"^https://[a-z0-9.-]+(:\d{1,5})?$", a.requests_page)):
        ap.error("--requests-page нужен вместе с --keys-file, адрес вида https://phone.example")
    if a.mail_file and not a.requests_page:
        ap.error("--mail-file нужен вместе с --requests-page")
    if a.require_key and not (a.open and a.keys_file):
        ap.error("--require-key нужен вместе с --open и --keys-file")
    host, _, port = a.listen.rpartition(":")
    relay = Relay(digest(read_token(a.admin_token_file)), a.origin, a.max_mailboxes, a.max_clients,
                  trusted_proxies=a.trusted_proxy, open_hosts=a.open, max_mailboxes_per_ip=a.max_mailboxes_per_ip,
                  keys=Keys(a.keys_file, a.max_mailboxes_per_key, a.max_clients, a.max_rate) if a.keys_file else None,
                  require_key=a.require_key, max_rate=a.max_rate)
    relay.requests_page = a.requests_page
    if a.notify_url:
        relay.notify = Notify(a.notify_url, a.notify_topic, read_token(a.notify_token_file, 8) if a.notify_token_file else None,
                              relay.tally)
    if a.mail_file:
        relay.mail = Mail(a.mail_file, a.requests_page, relay.tally)
    if a.fcm_key_file:
        relay.fcm = Fcm(a.fcm_key_file, relay.tally)
    try:
        asyncio.run(serve(relay, host.strip("[]"), int(port)))
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
