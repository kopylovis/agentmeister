"""Проверка строгого режима изнутри строгой песочницы (agentmeister proxy test --strict). Запускается через
proxy run --strict, поэтому видит ровно то, что увидит строгая сессия Claude Code."""
import errno
import os
import shutil
import socket
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import tr  # noqa: E402

OK, BAD = "✓", "✗"


def main():
    port = os.environ.get("MNRH_PROXY", "")
    results = []

    def check(ok, good, bad):
        print(f"{OK} {good}" if ok else f"{BAD} {bad}")
        results.append(ok)

    # прямой TCP наружу, в том числе на порты, которые обычный -x оставляет открытыми
    for port_out in (443, 22):
        with socket.socket() as s:
            s.settimeout(3)
            r = s.connect_ex(("1.1.1.1", port_out))
        check(r == errno.EPERM, tr(f"прямой TCP на :{port_out} закрыт", f"direct TCP to :{port_out} is closed"),
              tr(f"прямой TCP на :{port_out} не закрыт песочницей (код {r})", f"direct TCP to :{port_out} isn't closed by the sandbox (code {r})"))
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as u:
        try:
            u.sendto(b"\0" * 12, ("1.1.1.1", 53))
            closed = False
        except PermissionError:
            closed = True
    check(closed, tr("прямой DNS по UDP закрыт", "direct DNS over UDP is closed"),
          tr("прямой DNS по UDP не закрыт", "direct DNS over UDP isn't closed"))
    try:
        socket.getaddrinfo("example.com", 443)
        resolved = True
    except socket.gaierror:
        resolved = False
    check(not resolved, tr("DNS системы закрыт, имена разрешает сервер proxy", "the system DNS is closed, the proxy server resolves names"),
          tr("DNS системы отвечает: имена утекают провайдеру", "the system DNS answers: names leak to the ISP"))
    try:
        socket.getaddrinfo("localhost", 80)
        local = True
    except socket.gaierror:
        local = False
    check(local, tr("localhost разрешается", "localhost resolves"), tr("localhost не разрешается", "localhost doesn't resolve"))
    # выход через proxy: curl берет HTTPS_PROXY из окружения сессии
    url = os.environ.get("AGENTMEISTER_CHECK_URL", "https://1.1.1.1/cdn-cgi/trace")
    r = subprocess.run(["curl", "-q", "-sS", "--max-time", "15", url], capture_output=True, text=True)
    info = dict(line.split("=", 1) for line in r.stdout.splitlines() if "=" in line)
    check(r.returncode == 0 and bool(info.get("ip")),
          tr(f"выход через proxy: {info.get('ip')} ({info.get('loc', '?')})", f"exit via proxy: {info.get('ip')} ({info.get('loc', '?')})"),
          tr(f"через proxy не выйти: {r.stderr.strip()[:120]}", f"can't get out via proxy: {r.stderr.strip()[:120]}"))
    # ssh: обертка первой в PATH и SOCKS mihomo до github.com:22
    wrapper = shutil.which("ssh") or ""
    check(wrapper.endswith("/strict-bin/ssh"), tr("ssh идет через обертку strict-bin", "ssh goes through the strict-bin wrapper"),
          tr(f"ssh в PATH не обертка: {wrapper or 'нет'}", f"ssh in PATH isn't the wrapper: {wrapper or 'none'}"))
    banner = b""
    if port.isdigit():
        try:
            banner = subprocess.run(["/usr/bin/nc", "-X", "5", "-x", f"127.0.0.1:{port}", "-w", "10", "github.com", "22"],
                                    input=b"", capture_output=True, timeout=20).stdout
        except subprocess.TimeoutExpired:
            pass
    check(banner.startswith(b"SSH-"), tr("SSH через SOCKS mihomo доходит до github.com", "SSH via mihomo's SOCKS reaches github.com"),
          tr("SSH через SOCKS mihomo до github.com не дошел", "SSH via mihomo's SOCKS didn't reach github.com"))
    print(tr("Строгий режим работает." if all(results) else "Строгий режим работает не полностью, смотри строки с ✗.",
             "Strict mode works." if all(results) else "Strict mode isn't fully working, see the ✗ lines."))
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main())
