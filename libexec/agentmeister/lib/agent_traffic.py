"""Authenticated, session-scoped HTTP proxy for metering an agent's configured transport."""
import asyncio
import base64
from contextlib import ExitStack
from datetime import date
import hmac
import json
import os
from pathlib import Path
import secrets
import socket
import sqlite3
import subprocess
import sys
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
import route_usage
from mnrhlib import tr


def attach(env, route, upstream=None):
    """The CLI keeps its PID across exec. The listener exits when that PID goes away."""
    with ExitStack() as stack:
        listener = stack.enter_context(socket.socket())
        parent, child = (stack.enter_context(sock) for sock in socket.socketpair())
        listener.bind(("127.0.0.1", 0))
        listener.listen(64)
        token = secrets.token_hex(24)
        port = listener.getsockname()[1]
        helper = subprocess.Popen([sys.executable, "-I", str(Path(__file__).resolve()), "serve",
                                   str(listener.fileno()), str(child.fileno())],
                                  pass_fds=(listener.fileno(), child.fileno()), stdin=subprocess.DEVNULL,
                                  stdout=subprocess.DEVNULL, start_new_session=True)
        try:
            child.close()
            parent.settimeout(10)
            parent.sendall(json.dumps([os.getpid(), route, upstream, token]).encode() + b"\n")
            if parent.recv(1) != b"1":
                raise OSError("Agentmeister traffic meter failed to start")
        except BaseException:
            helper.terminate()
            helper.wait()
            raise
    url = f"http://am:{token}@127.0.0.1:{port}"
    for name in ("HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "https_proxy", "http_proxy", "all_proxy"):
        env[name] = url
    if upstream is None:
        env.setdefault("NO_PROXY", "localhost,127.0.0.1,::1")
        env["no_proxy"] = env["NO_PROXY"]
    return port, helper


class Meter:
    def __init__(self, route, upstream, token):
        self.route = route
        self.upstream = upstream
        self.auth = b"Basic " + base64.b64encode(("am:" + token).encode())
        self.db = route_usage.connect()
        self.connections = set()
        self.warned = False

    def blocked(self):
        return route_usage.remaining(self.db, self.route, date.today()) == 0

    def warn(self):
        if not self.warned:
            self.warned = True
            print(tr(f"\nAgentmeister: месячный лимит {self.route} исчерпан. Измените лимит в окне Статистика.",
                     f"\nAgentmeister: monthly limit reached for {self.route}. Change the limit in Usage."),
                  file=sys.stderr, flush=True)

    async def write(self, dest, data, incoming):
        allowed = route_usage.charge(self.db, self.route, incoming, len(data))
        dest.write(data[:allowed])
        await dest.drain()
        if allowed < len(data):
            self.warn()
            raise ConnectionAbortedError()

    async def pipe(self, source, dest, incoming):
        while True:
            data = await source.read(65536)
            if not data:
                if dest.can_write_eof():
                    dest.write_eof()
                return
            await self.write(dest, data, incoming)

    async def upload(self, reader, peer, length, chunked):
        while True:
            if chunked:
                line = await reader.readuntil(b"\r\n")
                digits = line[:-2].split(b";", 1)[0]
                if not digits or len(digits) > 16 or any(c not in b"0123456789abcdefABCDEF" for c in digits):
                    raise ValueError("Invalid chunk length")
                length = int(digits, 16)
                if length == 0:
                    # Terminate this request at the origin and discard any trailers or pipelined requests.
                    await self.write(peer, b"0\r\n\r\n", False)
                    return
                await self.write(peer, digits + b"\r\n", False)
            while length:
                data = await reader.read(min(length, 65536))
                if not data:
                    raise ValueError("Incomplete request body")
                await self.write(peer, data, False)
                length -= len(data)
            if not chunked:
                return
            if await reader.readexactly(2) != b"\r\n":
                raise ValueError("Invalid chunk ending")
            await self.write(peer, b"\r\n", False)

    async def handle(self, reader, writer):
        started = False
        peer = None
        tasks = []
        self.connections.add(writer)
        try:
            raw = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 15)
            first, *headers = raw[:-4].split(b"\r\n")
            method, target, version = first.split(b" ")
            clean = []
            length = None
            chunked = False
            authenticated = False
            for line in headers:
                key, sep, value = line.partition(b":")
                if not sep or not key or key.strip() != key or key.startswith((b" ", b"\t")):
                    raise ValueError()
                if key.lower() == b"proxy-authorization":
                    authenticated = hmac.compare_digest(self.auth, value.strip())
                elif key.lower() not in (b"proxy-connection", b"connection"):
                    if key.lower() == b"content-length":
                        if length is not None or not value.strip().isdigit():
                            raise ValueError("Invalid Content-Length")
                        length = int(value.strip())
                    elif key.lower() == b"transfer-encoding":
                        if chunked or value.strip().lower() != b"chunked":
                            raise ValueError("Unsupported Transfer-Encoding")
                        chunked = True
                    clean.append(line)
            if length is not None and chunked:
                raise ValueError("Ambiguous request body")
            if not authenticated:
                writer.write(b'HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm="Agentmeister"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n')
                await writer.drain()
                return
            if self.blocked():
                self.warn()
                writer.write(b"HTTP/1.1 403 Agentmeister monthly traffic limit reached\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                await writer.drain()
                return
            tunnel = method == b"CONNECT"
            url = urlsplit(("//" if tunnel else "") + target.decode("ascii"))
            if not url.hostname or url.username is not None or (not tunnel and url.scheme != "http"):
                raise ValueError()
            if tunnel and (not url.port or url.path or url.query or url.fragment):
                raise ValueError()
            endpoint = ("127.0.0.1", self.upstream) if self.upstream else (url.hostname, url.port or 80)
            remote, peer = await asyncio.wait_for(asyncio.open_connection(*endpoint), 15)
            self.connections.add(peer)
            if tunnel:
                if self.upstream:
                    peer.write(b"CONNECT " + target + b" HTTP/1.1\r\nHost: " + target + b"\r\n\r\n")
                    await peer.drain()
                    reply = await asyncio.wait_for(remote.readuntil(b"\r\n\r\n"), 15)
                    if reply.split(b" ")[1:2] != [b"200"]:
                        raise OSError("upstream refused CONNECT")
                writer.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                await writer.drain()
            else:
                origin = (url.path or "/") + ("?" + url.query if url.query else "")
                line = b" ".join((method, target if self.upstream else origin.encode("ascii"), version))
                await self.write(peer, b"\r\n".join([line, *clean, b"Connection: close", b"", b""]), False)
            started = True
            upload = self.pipe(reader, peer, False) if tunnel else self.upload(reader, peer, length or 0, chunked)
            tasks = [asyncio.create_task(upload),
                     asyncio.create_task(self.pipe(remote, writer, True))]
            # A half-closed upload can still receive a response. An upstream EOF finishes the request.
            done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
            if tasks[1] not in done:
                await tasks[1]
        except (ValueError, OSError, asyncio.TimeoutError, asyncio.IncompleteReadError,
                asyncio.LimitOverrunError, sqlite3.Error):
            if not started and not writer.is_closing():
                writer.write(b"HTTP/1.1 502 Connection unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        finally:
            for task in tasks:
                task.cancel()
            if tasks:
                await asyncio.gather(*tasks, return_exceptions=True)
            self.connections.discard(writer)
            if peer:
                self.connections.discard(peer)
                peer.close()
            writer.close()

    async def serve(self, sock, control, owner):
        async with await asyncio.start_server(self.handle, sock=sock):
            control.sendall(b"1")
            control.close()
            while os.getppid() == owner:
                await asyncio.sleep(.5)
                if self.connections and self.blocked():
                    self.warn()
                    for writer in self.connections:
                        writer.close()
                elif self.warned and not self.blocked():
                    self.warned = False


def main():
    if sys.argv[1:2] == ["serve"]:
        with socket.socket(fileno=int(sys.argv[2])) as listener, socket.socket(fileno=int(sys.argv[3])) as ctl:
            with ctl.makefile("rb") as f:
                owner, route, upstream, token = json.loads(f.readline(4096))
            asyncio.run(Meter(route, upstream, token).serve(listener, ctl, owner))
    elif sys.argv[1:2] == ["direct"] and len(sys.argv) > 2:
        env = dict(os.environ)
        env.pop("AGENTMEISTER_METER_AGENT", None)
        attach(env, "direct")
        os.execvpe(sys.argv[2], sys.argv[2:], env)
    else:
        sys.exit(2)


if __name__ == "__main__":
    main()
