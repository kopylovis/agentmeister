"""Session-scoped local HTTP proxy that meters the traffic of a direct agent tab.

Proxy tabs don't go through it: their traffic is counted from mihomo itself (mihomo_traffic.py)."""
import asyncio
from contextlib import ExitStack
import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import sys
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
import route_usage
from mnrhlib import tr


# how often the meter writes its counts to the database and rereads the monthly limit
FLUSH = .5
METER_PORT = "AGENTMEISTER_METER_PORT"


def attach(env, route="direct"):
    """The CLI keeps its PID across exec. The listener exits when that PID goes away.
    OSError if the meter didn't start; env is changed only on success."""
    with ExitStack() as stack:
        listener = stack.enter_context(socket.socket())
        parent, child = (stack.enter_context(sock) for sock in socket.socketpair())
        listener.bind(("127.0.0.1", 0))
        listener.listen(64)
        port = listener.getsockname()[1]
        helper = subprocess.Popen([sys.executable, "-I", str(Path(__file__).resolve()), "serve",
                                   str(listener.fileno()), str(child.fileno())],
                                  pass_fds=(listener.fileno(), child.fileno()), stdin=subprocess.DEVNULL,
                                  stdout=subprocess.DEVNULL, start_new_session=True)
        try:
            child.close()
            parent.settimeout(10)
            parent.sendall(json.dumps([os.getpid(), route]).encode() + b"\n")
            if parent.recv(1) != b"1":
                raise OSError("Agentmeister traffic meter failed to start")
        except BaseException:
            helper.terminate()
            helper.wait()
            raise
    # No credentials in the URL: CFNetwork-based tools try to save proxy credentials to the keychain, which a
    # sandboxed tab can't reach, and macOS shows a "Keychain Not Found" dialog. Without auth any local process
    # can use the meter, but it only reaches what that process reaches directly anyway; at worst it adds to the
    # "direct" count. The listener is on 127.0.0.1 only, on a random port, like mihomo's own ports.
    url = f"http://127.0.0.1:{port}"
    for name in ("HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "https_proxy", "http_proxy", "all_proxy"):
        env[name] = url
    # the status line and browse tell the meter from a real proxy by this port: the tab itself goes direct
    env[METER_PORT] = str(port)
    env.setdefault("NO_PROXY", "localhost,127.0.0.1,::1")
    env["no_proxy"] = env["NO_PROXY"]
    return port, helper


class Meter:
    def __init__(self, route):
        self.route = route
        self.db = route_usage.connect()
        self.connections = set()
        self.warned = False
        # bytes counted since the last flush. A database write per chunk would mean hundreds of commits a second
        # on a streamed answer, so the meter writes them every FLUSH seconds and when a connection closes
        self.rx = self.tx = 0
        # what the month had left at the last flush minus what passed since (None: no limit). Several tabs on one
        # limit can overshoot it by what they pass in FLUSH seconds
        self.left = None

    def flush(self):
        """Write the counts and refresh the budget. A broken or locked database keeps the counts in memory for
        the next try and the traffic flowing: metering must never take the agent's network down."""
        try:
            left = route_usage.flush(self.db, self.route, self.rx, self.tx)
        except (sqlite3.Error, OSError):
            return self.left
        self.rx = self.tx = 0
        self.left = left
        return left

    def blocked(self):
        return self.flush() == 0

    def warn(self):
        if not self.warned:
            self.warned = True
            print(tr(f"\nAgentmeister: месячный лимит {self.route} исчерпан. Измените лимит в окне Статистика.",
                     f"\nAgentmeister: monthly limit reached for {self.route}. Change the limit in Usage."),
                  file=sys.stderr, flush=True)

    async def write(self, dest, data, incoming):
        allowed = len(data) if self.left is None else min(len(data), self.left)
        if self.left is not None:
            self.left -= allowed
        if incoming:
            self.rx += allowed
        else:
            self.tx += allowed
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
            for line in headers:
                key, sep, value = line.partition(b":")
                if not sep or not key or key.strip() != key or key.startswith((b" ", b"\t")):
                    raise ValueError()
                if key.lower() not in (b"proxy-authorization", b"proxy-connection", b"connection"):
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
            remote, peer = await asyncio.wait_for(asyncio.open_connection(url.hostname, url.port or 80), 15)
            self.connections.add(peer)
            if tunnel:
                writer.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                await writer.drain()
            else:
                origin = (url.path or "/") + ("?" + url.query if url.query else "")
                line = b" ".join((method, origin.encode("ascii"), version))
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
            self.flush()

    async def serve(self, sock, control, owner):
        async with await asyncio.start_server(self.handle, sock=sock):
            control.sendall(b"1")
            control.close()
            try:
                while os.getppid() == owner:
                    await asyncio.sleep(FLUSH)
                    self.tick()
            finally:
                self.flush()

    def tick(self):
        left = self.flush()
        if left == 0:
            if self.connections:
                self.warn()
                for writer in list(self.connections):
                    writer.close()
        else:
            self.warned = False


def main():
    if sys.argv[1:2] == ["serve"]:
        try:
            with socket.socket(fileno=int(sys.argv[2])) as listener, socket.socket(fileno=int(sys.argv[3])) as ctl:
                with ctl.makefile("rb") as f:
                    owner, route = json.loads(f.readline(4096))
                asyncio.run(Meter(route).serve(listener, ctl, owner))
        except Exception:
            # the helper shares the agent's terminal: attach() reports the failure, not a traceback here
            sys.exit(1)
    elif sys.argv[1:2] == ["direct"] and len(sys.argv) > 2:
        env = dict(os.environ)
        env.pop("AGENTMEISTER_METER_AGENT", None)
        env.pop(METER_PORT, None)
        try:
            attach(env, "direct")
        except Exception as e:
            # metering is optional: without it the agent still starts, just uncounted
            print(tr(f"Agentmeister: счетчик трафика не запустился ({e}), агент работает без учета трафика.",
                     f"Agentmeister: the traffic meter didn't start ({e}), the agent runs without traffic counting."),
                  file=sys.stderr, flush=True)
        os.execvpe(sys.argv[2], sys.argv[2:], env)
    else:
        sys.exit(2)


if __name__ == "__main__":
    main()
