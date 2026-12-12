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


def main(quick=False):
    """quick: только проверки самой песочницы, без сети (перед каждым запуском строгой сессии). Печатает только
    то, что не так."""
    port = os.environ.get("MNRH_PROXY", "")
    results = []

    def check(ok, good, bad):
        if not quick or not ok:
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
    if quick:
        return 0 if all(results) else 1
    # DNS через proxy: dig из strict-bin спрашивает туннель mihomo этой сессии, а не систему
    dig = shutil.which("dig") or ""
    answer = ""
    if dig.endswith("/strict-bin/dig"):
        try:
            answer = subprocess.run([dig, "+short", "+time=5", "+tries=1", "example.com", "A"],
                                    capture_output=True, text=True, timeout=15).stdout.strip()
        except subprocess.TimeoutExpired:
            pass
    resolved_ip = next((line for line in answer.splitlines() if line.count(".") == 3), "")
    check(bool(resolved_ip), tr(f"DNS через proxy отвечает: dig example.com → {resolved_ip}",
                                f"DNS via proxy answers: dig example.com → {resolved_ip}"),
          tr("DNS через proxy не отвечает (dig из strict-bin). Если mihomo запущен до этой версии, перезапусти его: agentmeister proxy restart",
             "DNS via proxy doesn't answer (dig from strict-bin). If mihomo started before this version, restart it: agentmeister proxy restart"))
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
    def ssh_banner(host, ssh_port):
        """Приветствие SSH-сервера через SOCKS mihomo этой сессии. Вход и ключи не нужны."""
        if not port.isdigit():
            return b""
        try:
            return subprocess.run(["/usr/bin/nc", "-X", "5", "-x", f"127.0.0.1:{port}", "-w", "10", host, str(ssh_port)],
                                  input=b"", capture_output=True, timeout=20).stdout
        except subprocess.TimeoutExpired:
            return b""

    if ssh_banner("github.com", 22).startswith(b"SSH-"):
        check(True, tr("SSH через SOCKS mihomo доходит до github.com", "SSH via mihomo's SOCKS reaches github.com"), "")
    elif ssh_banner("ssh.github.com", 443).startswith(b"SSH-"):
        # SOCKS работает, но сервер proxy не выпускает порт 22: это ограничение выхода, а не строгого режима
        check(True, tr("SSH через SOCKS mihomo доходит до ssh.github.com:443", "SSH via mihomo's SOCKS reaches ssh.github.com:443"), "")
        print("! " + tr("порт 22 через этот выход закрыт: ssh на обычный порт не пройдет, только серверы на других портах",
                        "port 22 is closed on this exit: ssh to the usual port won't get through, only servers on other ports"))
    else:
        check(False, "", tr("SSH через SOCKS mihomo не дошел ни до github.com:22, ни до ssh.github.com:443 "
                            "(вход в GitHub для проверки не нужен, она читает только приветствие сервера)",
                            "SSH via mihomo's SOCKS reached neither github.com:22 nor ssh.github.com:443 "
                            "(no GitHub sign-in needed, the check only reads the server greeting)"))
    print(tr("Строгий режим работает." if all(results) else "Строгий режим работает не полностью, смотри строки с ✗.",
             "Strict mode works." if all(results) else "Strict mode isn't fully working, see the ✗ lines."))
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main(quick=sys.argv[1:] == ["--quick"]))
