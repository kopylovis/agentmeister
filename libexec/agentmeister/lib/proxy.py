"""Прокси для сессий Claude Code и Codex.

mihomo слушает HTTP/SOCKS на 127.0.0.1 и отправляет всё через подписку (VLESS, Hysteria2: какой жив).
К серверу он ходит через физический интерфейс, мимо TUN-туннелей VPN вроде Happ.
Внешний веб-трафик Claude Code идет через mihomo. Для Codex действует отдельный строгий профиль.
mihomo запускается с первой такой сессией и останавливается после последней.

Песочница сессии ограничивает сеть и защищает файлы, через которые agentmeister выпускает команды из нее:
список и сокет host-run и папки над ними, настройку и подписку mihomo и его сокет управления (через него
mihomo загрузил бы любой конфиг), папку состояния proxy (записи о сессиях, замок, pid mihomo, журналы) и папки
над ними. Замок сессия не может даже открыть: flock берется и на файле, открытом только для чтения. В папку
состояния пишут лаунчер сессии до песочницы, сторож и команды из обычного терминала. Запись о сессии лаунчер
делает под своим pid, а живой ли он, проверяют сторож и лаунчеры. Поэтому изнутри сессии mihomo не
перезапустить и текущий сервер не узнать: это делается в обычном терминале. proxy test и вложенный proxy run
в сессии обходятся без замка: mihomo для них держит лаунчер этой сессии. Задание перезапуска сессия пишет
сама, поэтому оно только данные (restart_job.py). Границей для кода песочница не служит: сессия может
писать ~/.zshrc, хуки git, настройки Claude и другие файлы, которые потом выполнятся вне нее.
"""
import base64
import fcntl
import ipaddress
import json
import os
import re
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
from pathlib import Path
import time
import urllib.parse
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from menu import secret  # noqa: E402
from mnrhlib import BAD, HOME, OK, WARN, paint, tilde, tr  # noqa: E402
import mnrhlib  # noqa: E402
import host_run  # noqa: E402
import shared_rules  # noqa: E402

from mnrhlib import CACHE_HOME, CONFIG_HOME, LOCAL_CLI, STATE_HOME, app_dir  # noqa: E402
CONF_DIR = os.path.join(app_dir(CONFIG_HOME), "proxy")
# ключ Mac, токен ретранслятора и телефоны удаленного доступа (remote.py): сессии не читают и не пишут
REMOTE_DIR = mnrhlib.REMOTE_DIR
REMOTE_ANSWERS_DIR = mnrhlib.REMOTE_ANSWERS_DIR
CONFIG = os.path.join(CONF_DIR, "config.yaml")
STATE = os.path.join(app_dir(STATE_HOME), "proxy")
HOLDERS = os.path.join(STATE, "holders")
PIDFILE = os.path.join(STATE, "mihomo.pid")
LOCK = os.path.join(STATE, "lock")
LOG = os.path.join(STATE, "mihomo.log")
LAST = os.path.join(STATE, "last")
# свой маршрут по умолчанию у агента, терминала или браузера приложения: {"codex": "vps:kz", "browser": "ask"}
ROUTES = os.path.join(STATE, "routes.json")
ROUTE_TARGETS = ("claude", "codex", "agy", "ori", "terminal", "browser")
# маршрут обновления самих агентов (agent-update) там же. Спрашивать его негде, без него обновление идет как сессия
UPDATES = "updates"
EXIT = os.path.join(STATE, "exit.json")
# через сокет mnrh спрашивает mihomo, какой сервер из подписки сейчас выбран и по какому протоколу
SOCK = os.path.join(STATE, "mihomo.sock")
# страница с подробностями о выходе: на нее ведет метка proxy в promptsill, если терминал умеет ссылки
PAGE = os.path.join(STATE, "exit.html")
WATCH_PID = os.path.join(STATE, "watch.pid")
WATCH_LOG = os.path.join(STATE, "watch.log")
WATCH_POLL = 2        # как часто сторож смотрит на сеть, группы и серверы: смену сервера он ловит за эти секунды
GUARD_TTL = 1800      # столько сторож верит проверке страны сервера
GUARD_RETRY = 300     # закрытая подписка: так часто сторож заново ищет в ней сервер нужной страны
GUARD_UNKNOWN = 30    # страну узнать не вышло (сеть моргнула): столько помнить неудачу и первый повтор поиска
RESTART_AFTER = 30    # столько секунд группа может стоять на REJECT при живой сети, потом перезапуск mihomo
RESTART_GAP = 300     # если сервер и правда лежит, перезапускать не чаще раза в пять минут
SUB_URL = os.path.join(CONF_DIR, "subscription.url")
SUB_FILE = os.path.join(CONF_DIR, "subscription.txt")
DEFAULT_PORT = 17890
PORT_WINDOW = 50  # порты mihomo выбираются из DEFAULT_PORT..DEFAULT_PORT+49
PROBE_PORT = DEFAULT_PORT + PORT_WINDOW - 1  # порт проверки сторожа, последний в окне; подпискам его не дают
CHECK_URL = "https://1.1.1.1/cdn-cgi/trace"
PROBE_URL = "https://www.gstatic.com/generate_204"


def check_url():
    """Адрес, по которому видно IP и страну выхода: proxy_check_url в выключателях защиты, ответ в формате Cloudflare
    /cdn-cgi/trace (строки ip= и loc=). Нужен, если 1.1.1.1 в сети закрыт."""
    url = mnrhlib.read_switches().get("proxy_check_url", "").strip()
    return url if re.match(r"^https?://\S+$", url) else CHECK_URL


def probe_url():
    """Адрес проверки живости серверов в mihomo: proxy_probe_url там же, отвечает 204 или 200. Нужен, если
    gstatic.com в сети закрыт. Меняется после agentmeister proxy restart."""
    url = mnrhlib.read_switches().get("proxy_probe_url", "").strip()
    return url if re.match(r"^https?://\S+$", url) else PROBE_URL
SESSION_PROFILE = """(version 1)
(allow default)
(deny network*)
(deny system-socket)
(deny mach-lookup
    (global-name "com.apple.dnssd.service")
    (global-name "com.apple.nsurlsessiond")
    (global-name "com.apple.nsurlsessiond.privileged"))
(allow network-outbound (remote tcp "localhost:{port}"))
"""

CLAUDE_PROFILE = """(version 1)
(allow default)
(deny mach-lookup
    (global-name "com.apple.nsurlsessiond")
    (global-name "com.apple.nsurlsessiond.privileged"))
(deny network-outbound
    (require-all
        (require-any (remote ip "*:80") (remote ip "*:443"))
        (require-not (remote ip "localhost:*"))))
"""

# Строгий режим Claude Code (-x --strict, proxy strict on): прямой сети нет совсем, кроме localhost. DNS системы
# тоже закрыт, имена разрешает сервер proxy. ssh, scp и sftp идут через SOCKS mihomo (strict-bin), локальная сеть
# выходит из mihomo напрямую по правилам LAN_NETS.
CLAUDE_STRICT_PROFILE = """(version 1)
(allow default)
(deny mach-lookup
    (global-name "com.apple.dnssd.service")
    (global-name "com.apple.nsurlsessiond")
    (global-name "com.apple.nsurlsessiond.privileged"))
(deny network-outbound (remote ip "*:*"))
(deny network-outbound (literal "/private/var/run/mDNSResponder") (literal "/var/run/mDNSResponder"))
"""

# Что еще выводит строгую сессию в сеть мимо mihomo. Unix-сокеты строгий профиль не закрывает целиком (их берут
# host-run, ssh-agent, gpg-agent, tmux, базы и dev-серверы в /tmp), закрыты только сокеты движков контейнеров:
# docker run из сессии дал бы контейнер с прямой сетью. lsopen: open https://... и open -a уводят ссылку или
# программу в LaunchServices, а браузер и другие программы запускаются вне песочницы с прямой сетью.
CONTAINER_SOCKETS = ("~/.docker", "~/.colima", "~/.orbstack", "~/.rd", "~/.lima",
                     "~/.local/share/containers", "~/Library/Containers/com.docker.docker",
                     "~/Library/Group Containers/group.com.docker", "/var/run/docker.sock")


def container_socket_paths():
    out = []
    for path in CONTAINER_SOCKETS:
        for form in both_forms(os.path.expanduser(path)):
            if form not in out:
                out.append(form)
    return out


def strict_escape_lines():
    refs = " ".join(f'(subpath (param "STRICT_SOCK{i}"))' for i in range(len(container_socket_paths())))
    return [f"(deny network-outbound {refs})",
            "(deny network-outbound " + " ".join(f'(remote unix-socket (subpath (param "STRICT_SOCK{i}")))'
                                                for i in range(len(container_socket_paths()))) + ")",
            "(deny lsopen)"]


def strict_escape_params():
    return [a for i, path in enumerate(container_socket_paths()) for a in ("-D", f"STRICT_SOCK{i}={path}")]


# localhost строгой сессии. Стоит после запретов сокета mihomo (иначе sandbox-exec закрывает и localhost, проверено),
# но до запретов чужих портов mihomo, чтобы они побеждали
STRICT_LOCALHOST = '(allow network-outbound (remote ip "localhost:*"))\n'


# Частные сети: из mihomo напрямую, а не на сервер proxy, иначе строгая сессия не дойдет до роутера и машин дома.
# no-resolve: имя хоста mihomo для этих правил не разрешает, иначе каждое имя ушло бы в DNS провайдера. Петлевых
# адресов здесь нет: через mihomo сессия добралась бы до закрытых ей портов на этом Mac
LAN_NETS = ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16")
LAN_MARK = "# mnrh-lan"


def lan_rules(target):
    return f"  {LAN_MARK}\n" + "".join(f"  - IP-CIDR,{net},DIRECT,no-resolve\n" for net in LAN_NETS) + f"  - MATCH,{target}\n"


TEMPLATE = """# agentmeister proxy: через proxy идут только сессии agentmeister -x. Файл создаёт agentmeister proxy setup.
# mnrh-country: {country}
mixed-port: {port}
bind-address: 127.0.0.1
allow-lan: false
mode: rule
log-level: warning
interface-name: en0
ipv6: false
# выбор в группах после перезапуска сбрасывается: сторож заново проверяет страну, а не верит старому выбору
profile:
  store-selected: false
proxy-providers:
  vps:
    type: file
    path: ./subscription.txt{filter}
    health-check:
      enable: true
      url: {probe_url}
      interval: 300
{providers}proxy-groups:
  - name: VPS
    type: fallback
    use: [{chain}]
    proxies: [REJECT]
    url: {probe_url}
    interval: 300
  - name: GATE
    type: select
    proxies: [VPS, REJECT]
    use: [{chain}]
{groups}  - name: PROBE
    type: select
    proxies: [REJECT]
    use: [{every}]
listeners:
{listeners}{dns}  - name: in-probe
    type: mixed
    port: {probe}
    listen: 127.0.0.1
    proxy: PROBE
{subrules}rules:
{rules}"""

# Дополнительная подписка: свой провайдер, своя группа и свой порт. Группа VPS на основном порту идет по всем
# подпискам по очереди (сначала основная), а порт подписки ведет только через ее серверы.
PROVIDER = """  {name}:
    type: file
    path: ./subs/{name}.txt{filter}{override}
    health-check:
      enable: true
      url: {probe_url}
      interval: 300
"""

# Ворота GATE перед каждой группой: обычно в них VPS (выбор fallback), а если сервер вывел не в ту страну, сторож
# ставит в них сервер нужной страны или REJECT. Выбор в группе fallback mihomo через API закрепить не дает.
# PROBE со своим портом в закрытом для сессий окне нужен сторожу, чтобы проверить страну сервера без трафика сессий.
GROUP = """  - name: VPS-{name}
    type: fallback
    use: [{provider}]
    proxies: [REJECT]
    url: {probe_url}
    interval: 300
  - name: GATE-{name}
    type: select
    proxies: [VPS-{name}, REJECT]
    use: [{provider}]
"""

LISTENER = """  - name: in-{name}
    type: mixed
    port: {port}
    listen: 127.0.0.1
    rule: sub-{name}
"""

# DNS сессии через proxy: у каждого порта mihomo рядом свой порт DNS (порт + PORT_WINDOW), туннель к DNS_TARGET
# через ту же подписку. Строгой сессии системный DNS закрыт, dig и nslookup из strict-bin спрашивают этот порт
DNS_LISTENER = """  - name: dns-{name}
    type: tunnel
    port: {port}
    listen: 127.0.0.1
    network: [tcp, udp]
    target: {target}
{rule}"""
DNS_TARGET = "1.1.1.1:53"
DNS_MARK = "type: tunnel"


def dns_port(p):
    """Порт DNS для порта сессии p."""
    return p + PORT_WINDOW


def dns_listener(name, p, sub_rule=None):
    return DNS_LISTENER.format(name=name, port=dns_port(p), target=DNS_TARGET,
                               rule=f"    rule: sub-{sub_rule}\n" if sub_rule else "")


MAIN = "main"  # основная подписка (из proxy setup); в mihomo ее провайдер vps
SUB_NAME = re.compile(r"^[a-z][a-z0-9-]{0,19}$")
# cascade и probe заняты именами слушателей mihomo (dns-cascade, in-probe): подписка с таким именем их бы перекрыла
RESERVED = {MAIN, "vps", "direct", "reject", "all", "cascade", "probe"}


class ProxyError(Exception):
    pass


def mihomo_bin():
    found = shutil.which("mihomo")
    if found:
        return found
    for path in ("/opt/homebrew/bin/mihomo", "/usr/local/bin/mihomo"):
        if os.access(path, os.X_OK):
            return path
    return None


def configured():
    return os.path.isfile(CONFIG)


def setting(name):
    try:
        with open(CONFIG) as f:
            m = re.search(r"^# mnrh-" + name + r":[ \t]*(\S*)", f.read(), re.M)
        return m.group(1) if m else ""
    except OSError:
        return ""


def port():
    try:
        with open(CONFIG) as f:
            m = re.search(r"^mixed-port:\s*(\d+)", f.read(), re.M)
        return int(m.group(1)) if m else DEFAULT_PORT
    except OSError:
        return DEFAULT_PORT


def subs_meta():
    return os.path.join(CONF_DIR, "subs.json")


def read_subs():
    """subs.json: {"main": {"port"}, "<имя>": {"port", "country", "only"}}. Порядок ключей задает каскад."""
    try:
        with open(subs_meta()) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def good_port(p):
    return isinstance(p, int) and not isinstance(p, bool) and 1 <= p <= 65535


def extra_subs():
    """Дополнительные подписки по порядку каскада: {имя: {"port", "country", "only"}}, у цепочки еще "via"."""
    out = {}
    for name, v in read_subs().items():
        if name in RESERVED or not SUB_NAME.match(name) or not isinstance(v, dict) or not good_port(v.get("port")):
            continue
        out[name] = {"port": v["port"], "country": str(v.get("country") or "").upper(), "only": str(v.get("only") or "")}
        if isinstance(v.get("via"), str) and SUB_NAME.match(v["via"]):
            out[name]["via"] = v["via"]
    return out


def main_strict_port():
    """Порт только основной подписки. Он есть, пока есть дополнительные: без них каскад и есть основная."""
    v = read_subs().get(MAIN)
    p = v.get("port") if isinstance(v, dict) else None
    return p if good_port(p) and extra_subs() else None


def sub_names():
    return [MAIN] + list(extra_subs())


def cascade_subs(extras=None):
    """Подписки каскада (просто -x) по порядку. Если у основной задана страна, в каскад идут только подписки
    с той же страной: иначе mihomo посреди сессии перешел бы на запасную в другой стране, а страну проверяют
    только при запуске. Остальные доступны через -x <имя>."""
    extras = extra_subs() if extras is None else extras
    want = setting("country").upper()
    return [MAIN] + [n for n, v in extras.items() if not want or (v.get("country") or "").upper() == want]


def resolve_sub(name):
    """-x <имя>: None (каскад по всем подпискам), MAIN или имя дополнительной. -x main запоминается как выбор
    только основной и без дополнительных подписок: перезапуск после proxy add пойдет через ее отдельный порт."""
    if name in (None, ""):
        return None
    if name == MAIN or name in extra_subs():
        return name
    raise ProxyError(tr(f'нет подписки "{name}", есть {", ".join(sub_names())}',
                          f'no subscription "{name}", available: {", ".join(sub_names())}'))


def sub_port(sub=None):
    if sub is None:
        return port()
    if sub == MAIN:
        return main_strict_port() or port()
    extra = extra_subs().get(sub)
    if not extra:
        raise ProxyError(tr(f'нет подписки "{sub}"', f'no subscription "{sub}"'))
    return extra["port"]


def sub_files(sub=None):
    """(файл со ссылкой, скачанная подписка)."""
    if sub in (None, MAIN):
        return SUB_URL, SUB_FILE
    folder = os.path.join(CONF_DIR, "subs")
    return os.path.join(folder, f"{sub}.url"), os.path.join(folder, f"{sub}.txt")


def port_key(sub):
    """Чей порт у подписки: у основной без дополнительных своего порта нет, она идет через порт каскада."""
    return None if sub == MAIN and not main_strict_port() else sub


def sub_group(sub=None):
    key = port_key(sub)
    return "VPS" if key is None else f"VPS-{key}"


def gate_group(sub=None):
    key = port_key(sub)
    return "GATE" if key is None else f"GATE-{key}"


def sub_providers(sub=None):
    """Провайдеры mihomo, через которые идет sub: у каскада все по порядку."""
    names = cascade_subs() if sub is None else [sub]
    return ["vps" if name == MAIN else name for name in names]


def sub_country(sub):
    if sub in (None, MAIN):
        return setting("country").upper()
    return (extra_subs().get(sub) or {}).get("country", "")


def exit_file(sub=None):
    key = port_key(sub)
    return EXIT if key is None else os.path.join(STATE, f"exit-{key}.json")


def page_file(sub=None):
    key = port_key(sub)
    return PAGE if key is None else os.path.join(STATE, f"exit-{key}.html")


def read_exit(sub=None):
    try:
        with open(exit_file(sub)) as f:
            info = json.load(f)
    except (OSError, ValueError):
        return {}
    return info if isinstance(info, dict) else {}


def country_problem(sub):
    """Текст, если выход подписки не в стране из ее настройки, иначе None. Берется из exit-файлов, которые
    start пишет для каждого порта. У каскада проверяется его выход, а еще каждая подписка очереди со своим
    портом: если она уже выходит не там, mihomo перешел бы на нее посреди сессии."""
    def where(info):
        """"выход через main 203.0.113.7 (GE)" или "выход через main не открылся"."""
        if info.get("ip"):
            got = fmt((info["ip"], info.get("loc")))
            return tr(got, "is " + got)
        return tr("не открылся", "didn't open")

    for key in {sub, port_key(sub)}:
        if read_exit(key).get("blocked"):
            return tr(f"сторож закрыл {sub or 'очередь подписок'}: ни один живой сервер не выходит в нужной стране",
                      f"the watcher closed {sub or 'the subscription order'}: no live server exits in the required country")
    if sub is not None:
        want, info = sub_country(sub), read_exit(sub)
        if want and (info.get("loc") or "").upper() != want:
            return tr(f"выход через {sub} {where(info)}, а нужен {want}",
                      f"the exit via {sub} {where(info)}, but {want} is required")
        return None
    info = read_exit(None)
    want = sub_country(info.get("sub") or MAIN)
    if want and (info.get("loc") or "").upper() != want:
        return tr(f"выход {where(info)}, а нужен {want}", f"the exit {where(info)}, but {want} is required")
    if main_strict_port():
        for name in cascade_subs():
            need, one = sub_country(name), read_exit(name)
            # подписка без ответа не опасна: mihomo на нее не перейдет, пока ее серверы лежат
            if need and one.get("loc") and one["loc"].upper() != need:
                return tr(f"выход подписки {name} из очереди {where(one)}, а нужен {need}",
                          f"the exit of subscription {name} in the order {where(one)}, but {need} is required")
    return None


def guarded_ports(own):
    """Порты mihomo, закрытые для сессии Claude Code, кроме ее собственного: настроенные сейчас и окно, из
    которого proxy add берет порты новым подпискам. Иначе сессия только через home вышла бы через каскад, а
    каскадная через подписку другой страны."""
    ports = set(range(DEFAULT_PORT, DEFAULT_PORT + PORT_WINDOW)) | set(all_ports().values())
    # и порты DNS при них: DNS чужой подписки ушел бы через ее сервер
    ports |= {dns_port(q) for q in ports}
    return sorted(ports - {own, dns_port(own)} if own else ports)


def all_ports():
    """{подписка: порт} для всех портов mihomo: None (каскад) на mixed-port и порты отдельных подписок."""
    out = {None: port()}
    if main_strict_port():
        out[MAIN] = main_strict_port()
    for name, v in extra_subs().items():
        out[name] = v["port"]
    return out


def owned_by_mihomo(q, pid):
    """Порт слушает именно mihomo с этим pid, а не программа, которая заняла его, пока mihomo перезапускался.
    None: lsof не запустился, проверить нечем."""
    try:
        r = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-p", str(pid), f"-iTCP:{q}", "-sTCP:LISTEN", "-t"],
                           capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return r.stdout.split() == [str(pid)]


def check_owner(sub):
    """Порт каскада и порт подписки сессии слушает mihomo. Иначе трафик сессии ушел бы чужой программе."""
    pid = read_pid()
    for q in sorted({port(), sub_port(sub)}):
        if pid and owned_by_mihomo(q, pid) is False:
            raise ProxyError(tr(f"порт {q} слушает не mihomo. Сессию через proxy не запускаю: agentmeister proxy restart",
                                f"something other than mihomo listens on port {q}. Not starting the proxied session: "
                                "agentmeister proxy restart"))


def listening(p):
    with socket.socket() as s:
        s.settimeout(1.0)
        return s.connect_ex(("127.0.0.1", p)) == 0


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def written_pid():
    try:
        with open(PIDFILE) as f:
            return int(f.read().strip())
    except (OSError, ValueError):
        return None


def current_pid(known):
    """read_pid для сторожа, который спрашивает каждые две секунды: известный pid, пока он в файле и процесс жив,
    ps не запускает."""
    if known and written_pid() == known and alive(known):
        return known
    return read_pid()


def read_pid():
    pid = written_pid()
    if pid is None:
        return None
    try:
        cmd = subprocess.run(["ps", "-o", "comm=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    except OSError:
        # в песочнице proxy-сессии ps не запустить: имя не проверить, остается только узнать, жив ли процесс
        return pid if alive(pid) else None
    return pid if os.path.basename(cmd) == "mihomo" else None


def holders():
    try:
        names = os.listdir(HOLDERS)
    except OSError:
        return []
    live = []
    for name in names:
        if name.isdigit() and any(alive(pid) for pid in (int(name), holder_child(int(name))) if pid):
            live.append(int(name))
        else:
            try:
                os.remove(os.path.join(HOLDERS, name))
            except OSError:
                pass
    return live


def holder_mark(pid):
    """Запись держателя: (подписка или "", держит ли окно браузера). Первая строка подписка, вторая "browser"."""
    try:
        with open(os.path.join(HOLDERS, str(pid))) as f:
            lines = f.read().split("\n")
    except OSError:
        lines = [""]
    return lines[0].strip(), len(lines) > 1 and lines[1].strip() == BROWSER_MARK


def holder_child(pid):
    """Процесс сессии, третья строка записи. Лаунчер могли убить, а сессия идет дальше, и mihomo ей нужен."""
    try:
        with open(os.path.join(HOLDERS, str(pid))) as f:
            return int(f.read().split("\n")[2])
    except (OSError, ValueError, IndexError):
        return None


BROWSER_MARK = "browser"


def session_holders():
    """Держатели без окон браузера (proxy hold): сессии, про которые спрашивают setup, remove и приложение."""
    return [pid for pid in holders() if not holder_mark(pid)[1]]


def held_subs():
    """Через какие подписки идут сессии: None у каскада, иначе имя. Подписку пишет в запись о сессии лаунчер."""
    used = set()
    for pid in holders():
        name = holder_mark(pid)[0]
        used.add(name if name == MAIN or SUB_NAME.match(name) else None)
    return used


class locked:
    def __enter__(self):
        if in_session():
            raise ProxyError(in_session_note())  # папка состояния и замок для сессии закрыты
        os.makedirs(STATE, exist_ok=True)
        os.chmod(STATE, 0o700)  # тут сокет управления mihomo, другим пользователям Mac он ни к чему
        self.f = open(LOCK, "w")
        fcntl.flock(self.f, fcntl.LOCK_EX)
        return self

    def __exit__(self, *exc):
        fcntl.flock(self.f, fcntl.LOCK_UN)
        self.f.close()


def kernel_route():
    """Интерфейс маршрута по умолчанию из ядра, тем же сообщением RTM_GET, что шлет route -n get default. "", если
    маршрута нет. Сторож спрашивает каждые две секунды, и отдельный процесс на это не нужен."""
    seq = os.getpid() & 0x7fffffff
    anywhere = struct.pack("=BB14x", 16, socket.AF_INET)  # sockaddr_in с нулевым адресом: и сеть, и маска
    # rt_msghdr: длина, версия 5, тип 4 (RTM_GET), флаги UP|GATEWAY|STATIC, адреса DST|NETMASK, номер запроса
    head = struct.pack("=HBBHxxiiii68x", 92 + 2 * len(anywhere), 5, 4, 0, 0x803, 0x5, 0, seq)
    with socket.socket(socket.AF_ROUTE, socket.SOCK_RAW, 0) as s:
        s.settimeout(1)
        try:
            s.send(head + anywhere * 2)
        except ProcessLookupError:
            return ""  # ESRCH: маршрута по умолчанию нет
        while True:
            answer = s.recv(4096)
            _, _, kind, index, _, _, pid, number, error = struct.unpack_from("=HBBHxxiiiii", answer)
            if (kind, pid, number) == (4, os.getpid(), seq):
                return socket.if_indextoname(index) if index and not error else ""


def default_route():
    """Интерфейс маршрута по умолчанию или None, если сети нет."""
    try:
        return kernel_route() or None
    except (OSError, struct.error):
        pass  # ядро ответило не так, как ждем: спросим команду
    out = subprocess.run(["route", "-n", "get", "default"], capture_output=True, text=True).stdout
    m = re.search(r"interface:\s*(\S+)", out)
    return m.group(1) if m else None


def physical_interface(route=None):
    """Интерфейс маршрута по умолчанию. VPN вроде Happ в режиме TUN ставят свои маршруты 0/1 и 128.0/1,
    а default оставляют на Wi-Fi или Ethernet: его и берём, чтобы ходить к серверу мимо их туннеля."""
    route = default_route() if route is None else route
    return route if route and not route.startswith("utun") else None


def pinned_interface():
    try:
        with open(CONFIG) as f:
            m = re.search(r"(?m)^interface-name:\s*(\S+)", f.read())
    except OSError:
        return None
    return m.group(1) if m else None


def yaml_str(value):
    """Строка для конфига mihomo. Символы как есть: эмодзи json.dumps пишет парой \\ud83c\\uddf0, а YAML ее не знает,
    и mihomo не поднялся бы."""
    return json.dumps(value, ensure_ascii=False)


def set_line(text, key, line):
    """Заменить строку key: в конфиге на line (пустая line убирает ее) или добавить после log-level."""
    if re.search(rf"^{key}:", text, re.M):
        return re.sub(rf"^{key}:.*$\n?", lambda _: line + "\n" if line else "", text, flags=re.M)
    return text.replace("log-level: warning\n", f"log-level: warning\n{line}\n") if line else text


def pin_config():
    """Перед стартом mihomo: интерфейс маршрута по умолчанию и сокет управления (в старых конфигах его нет)."""
    iface = physical_interface()
    with open(CONFIG) as f:
        text = f.read()
    new = set_line(text, "interface-name", f"interface-name: {iface}" if iface else "")
    # путь к unix-сокету в macOS не длиннее 104 байт; длиннее mihomo его не откроет, и протокола просто не будет
    sock = f"external-controller-unix: {yaml_str(SOCK)}" if len(SOCK.encode()) < 104 else ""
    new = set_line(new, "external-controller-unix", sock)
    if new != text:
        fd = os.open(CONFIG + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(new)
        os.replace(CONFIG + ".tmp", CONFIG)


# схемы ссылок на серверы в подписке; http(s):// сюда не входит, такие ссылки есть в любой странице
PROXY_SCHEMES = ("vless", "vmess", "trojan", "ss", "ssr", "hysteria", "hysteria2", "hy2", "tuic", "wireguard", "wg",
                 "anytls", "socks", "socks5")


def subscription_text(raw):
    """Текст подписки: как есть или раскодированный base64, если в нем нет ни YAML, ни ссылок."""
    text = raw.decode("utf-8", "replace")
    if "proxies:" not in text and "://" not in text:
        packed = re.sub(rb"\s", b"", raw)
        for decode in (base64.b64decode, base64.urlsafe_b64decode):
            try:
                text = decode(packed + b"=" * (-len(packed) % 4)).decode("utf-8", "replace")
                break
            except ValueError:
                pass
    return text


def proxy_links(text):
    links = []
    for word in text.split():
        scheme = word.partition("://")[0].lower()
        if scheme in PROXY_SCHEMES:
            try:
                if urllib.parse.urlsplit(word).hostname:
                    links.append(word)
            except ValueError:
                pass
    return links


def subscription_ok(raw):
    """В ответе есть хоть один сервер: ссылка vless://, hysteria2:// и т. п. (можно в base64) или YAML mihomo
    с proxies: и server:. Страница входа в Wi-Fi или ошибка с кодом 200 подпиской не считаются."""
    text = subscription_text(raw)
    if proxy_links(text):
        return True
    block = re.search(r"(?m)^proxies:", text)
    return bool(block and re.search(r"\bserver:\s*['\"]?[\w.:-]+", text[block.end():]))


def subscription_servers():
    """Имена серверов из скачанных подписок: YAML mihomo (server: ...) или base64 со ссылками vless://, hysteria2://."""
    names = []
    for name in sub_names():
        try:
            with open(sub_files(name)[1], "rb") as f:
                raw = f.read()
        except OSError:
            continue
        text = subscription_text(raw)
        names += re.findall(r"\bserver:\s*['\"]?([\w.-]+)", text)
        for word in text.split():
            if "://" in word:
                try:
                    names.append(urllib.parse.urlsplit(word).hostname or "")
                except ValueError:
                    pass
    found = set()
    for name in names:
        try:
            ipaddress.ip_address(name)
        except ValueError:
            if re.match(r"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$", name):
                found.add(name.lower())
    return sorted(found)


def pin_hosts():
    """Адреса серверов подписки в hosts mihomo. mihomo ходит к DNS через Wi-Fi, мимо VPN, и если DNS в системе
    корпоративный (доступен только через туннель), имя сервера он не узнает. Системный резолвер знает его всегда."""
    with open(CONFIG) as f:
        text = f.read()
    block = re.search(r"(?m)^hosts:\n((?:[ \t]+.*\n?)*)", text)
    old = dict(re.findall(r"(?m)^[ \t]+['\"]?([\w.-]+)['\"]?:[ \t]*['\"]?([\d.]+)", block.group(1))) if block else {}
    mapping = {}
    for name in subscription_servers():
        try:
            mapping[name] = socket.getaddrinfo(name, None, socket.AF_INET, socket.SOCK_STREAM)[0][4][0]
        except (OSError, IndexError):
            if name in old:
                mapping[name] = old[name]  # сейчас не узнали: остается прошлый адрес
    new = re.sub(r"(?m)^# mnrh-hosts:.*\n", "", text)
    new = re.sub(r"(?m)^hosts:\n(?:[ \t]+.*\n?)*", "", new)
    if mapping:
        new = new.rstrip("\n") + "\n# mnrh-hosts: адреса серверов подписки, agentmeister узнает их через DNS системы при запуске mihomo\n" \
            + "hosts:\n" + "".join(f"  {yaml_str(k)}: {v}\n" for k, v in sorted(mapping.items()))
    if new != text:
        fd = os.open(CONFIG + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(new)
        os.replace(CONFIG + ".tmp", CONFIG)


def mihomo_api(path, method="GET", body=None, timeout=2):
    """Ответ mihomo через сокет управления. {}, если он не ответил или ответил не словарем."""
    from http.client import HTTPException

    from mihomo_traffic import UnixHTTP
    conn = UnixHTTP(SOCK, timeout)
    try:
        if body is None:
            conn.request(method, path)
        else:
            conn.request(method, path, json.dumps(body), {"Content-Type": "application/json"})
        data = json.loads(conn.getresponse().read())
    except (OSError, HTTPException, ValueError):
        return {}
    finally:
        conn.close()
    return data if isinstance(data, dict) else {}


def node_info(sub=None):
    """Сервер в группе подписки sub сейчас: {"node", "proto", "sub"}, где sub — подписка, из которой он взят.
    None, если mihomo не ответил или живых серверов нет."""
    # трафик идет через ворота: в них выбор fallback, закрепленный сторожем сервер или REJECT
    gate = mihomo_api(f"/proxies/{gate_group(sub)}").get("now")
    name = mihomo_api(f"/proxies/{sub_group(sub)}").get("now") if gate in (None, "", sub_group(sub)) else gate
    if not isinstance(name, str) or not name or name == "REJECT":
        return None
    # серверы из подписки mihomo по /proxies/<имя> не отдает, только списком провайдера
    for provider in sub_providers(sub):
        nodes = mihomo_api(f"/providers/proxies/{provider}").get("proxies")
        for n in nodes if isinstance(nodes, list) else []:
            if isinstance(n, dict) and n.get("name") == name:
                kind = n.get("type")
                return {"node": name, "proto": kind.lower() if isinstance(kind, str) and kind else None,
                        "sub": MAIN if provider == "vps" else provider}
    return {"node": name, "proto": None, "sub": None}


def active_node(sub=None):
    """(имя сервера, протокол) в группе подписки сейчас; (None, None), если mihomo не ответил или живых нет."""
    info = node_info(sub)
    return (info["node"], info["proto"]) if info else (None, None)


def html(text):
    return str(text).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def write_page(info, p, path=None):
    rows = [(tr("Страна", "Country"), info.get("loc")), (tr("IP выхода", "Exit IP"), info.get("ip")),
            (tr("Протокол", "Protocol"), info.get("proto")),
            (tr("Подписка", "Subscription"), info.get("sub") if info.get("subs", 1) > 1 else None),
            (tr("Сервер из подписки", "Subscription server"), info.get("node")),
            (tr("Порт на этом Mac", "Port on this Mac"), f"127.0.0.1:{p}"),
            (tr("mihomo запущен", "mihomo started"), info.get("since"))]
    body = "".join(f"<tr><th>{html(k)}</th><td>{html(v)}</td></tr>" for k, v in rows if v)
    title = tr("Прокси agentmeister", "agentmeister proxy")
    heading = tr("Сессия идет через proxy", "The session goes through the proxy")
    note = tr("""Данные на момент запуска mihomo. Если сервер с тех пор сменился, текущий покажет
<code>agentmeister proxy</code>, а проверка выхода заново <code>agentmeister proxy test</code>.""",
              """Data from when mihomo started. If the server has changed since, <code>agentmeister proxy</code>
shows the current one, and <code>agentmeister proxy test</code> checks the exit again.""")
    page = f"""<!doctype html>
<html lang="{tr('ru', 'en')}"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title}</title>
<style>
:root {{ color-scheme: light dark; --bg: #fff; --fg: #1d1d1f; --dim: #6e6e73; --line: #e5e5ea; }}
@media (prefers-color-scheme: dark) {{ :root {{ --bg: #1c1c1e; --fg: #f5f5f7; --dim: #98989d; --line: #38383a; }} }}
body {{ background: var(--bg); color: var(--fg); font: 15px -apple-system, system-ui, sans-serif;
       max-width: 560px; margin: 40px auto; padding: 0 16px; }}
h1 {{ font-size: 20px; margin: 0 0 16px; }}
table {{ border-collapse: collapse; width: 100%; }}
th, td {{ text-align: left; padding: 8px 0; border-bottom: 1px solid var(--line); vertical-align: top; }}
th {{ font-weight: 400; color: var(--dim); width: 45%; }}
td {{ font-family: ui-monospace, Menlo, monospace; word-break: break-all; }}
p {{ color: var(--dim); font-size: 13px; line-height: 1.5; }}
</style></head><body>
<h1>{heading}</h1>
<table>{body}</table>
<p>{note}</p>
</body></html>
"""
    with open(path or PAGE, "w") as f:
        f.write(page)


def write_private(path, data):
    fd = os.open(path + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(data)
    os.replace(path + ".tmp", path)


UPSTREAM = "upstream:"  # в файле ссылки вместо подписки: свой HTTP или SOCKS5 прокси (proxy setup --upstream)
LINKS = "links:"  # в файле ссылки вместо подписки: сами ссылки vless://, hysteria2://… в base64, вставленные руками
FILE = "file://"  # подписка из локального файла (YAML Clash или mihomo, base64, ссылки), перечитывается при обновлении

# Профили клиентов на этом Mac, из которых proxy import берет подписку: папка, файл со списком профилей, папка профилей
CLIENTS = (("verge", "Clash Verge", "Library/Application Support/io.github.clash-verge-rev.clash-verge-rev",
            "profiles.yaml", "profiles"),
           ("party", "Mihomo Party", "Library/Application Support/mihomo-party", "profile.yaml", "profiles"),
           ("flclash", "FlClash", "Library/Application Support/com.follow.clash", None, "profiles"),
           ("clashx", "ClashX Meta", ".config/clash.meta", None, ""))
UPSTREAM_TYPES = {"socks5": "socks5", "socks5h": "socks5", "http": "http", "https": "http", "ssh": "ssh"}
# ключи для ssh:// без пароля и без ?key=, по порядку, как у ssh
SSH_KEYS = ("id_ed25519", "id_ecdsa", "id_rsa")


def upstream_url(raw):
    """Свой прокси для --upstream: socks5://, socks5h://, http:// или https:// с хостом и портом, или сервер ssh://
    пользователь@хост[:порт][?key=путь к ключу]. -> url или None."""
    try:
        u = urllib.parse.urlsplit(raw.strip())
        port = u.port
    except ValueError:
        return None
    scheme = u.scheme.lower()
    if scheme not in UPSTREAM_TYPES or not u.hostname or u.path not in ("", "/"):
        return None
    if scheme == "ssh":
        query = urllib.parse.parse_qs(u.query, keep_blank_values=True)
        if not u.username or set(query) - {"key"} or len(query.get("key", [])) > 1:
            return None
        return raw.strip()
    if not port or u.query:
        return None
    return raw.strip()


def ssh_key(url):
    """Ключ для ssh://: ?key=, иначе первый из ~/.ssh/id_*, если пароля в адресе нет. -> путь или None."""
    u = urllib.parse.urlsplit(url)
    key = urllib.parse.parse_qs(u.query).get("key", [None])[0]
    if key:
        return os.path.expanduser(key)
    if u.password:
        return None
    for name in SSH_KEYS:
        path = os.path.join(HOME, ".ssh", name)
        if os.path.isfile(path):
            return path
    return None


def ssh_safe_paths():
    """Папки ключей серверов ssh:// из подписок. mihomo читает файлы только из своей папки и из SAFE_PATHS: так
    чужая подписка не подставит путь к локальному файлу. Поэтому открываются только папки ключей, которые
    пользователь сам указал в --upstream ssh://, а не весь ~/.ssh."""
    dirs = []
    for sub in [None] + list(extra_subs()):
        try:
            with open(sub_files(sub)[0]) as f:
                url = f.read().strip()
        except OSError:
            continue
        if url.startswith(UPSTREAM + "ssh://"):
            key = ssh_key(url[len(UPSTREAM):])
            if key:
                folder = os.path.dirname(os.path.realpath(key))
                if folder not in dirs:
                    dirs.append(folder)
    return dirs


def mihomo_env():
    env = dict(os.environ)
    dirs = ssh_safe_paths()
    if dirs:
        env["SAFE_PATHS"] = ":".join(dirs)
    else:
        env.pop("SAFE_PATHS", None)
    return env


def ssh_ready(url):
    """Для ssh:// есть ключ или пароль, ключ на месте. Без ключа сервера в known_hosts только предупреждение."""
    if not url.lower().startswith("ssh://"):
        return True
    u = urllib.parse.urlsplit(url)
    key = ssh_key(url)
    if key and not os.path.isfile(key):
        print(f"{BAD} " + tr(f"нет ключа {tilde(key)}", f"no key {tilde(key)}"))
        return False
    if not key and not u.password:
        print(f"{BAD} " + tr("для ssh:// нужен ключ (~/.ssh/id_ed25519 или ?key=путь) или пароль в адресе",
                             "ssh:// needs a key (~/.ssh/id_ed25519 or ?key=path) or a password in the address"))
        return False
    if not ssh_host_keys(u.hostname, u.port or 22):
        print(f"{WARN} " + tr(f"ключа сервера {u.hostname} нет в ~/.ssh/known_hosts, mihomo примет любой. "
                              "Зайдите на него один раз обычным ssh, потом agentmeister proxy update",
                              f"{u.hostname}'s host key isn't in ~/.ssh/known_hosts, mihomo will accept any. "
                              "Log in once with plain ssh, then agentmeister proxy update"))
    return True


def ssh_host_keys(host, port):
    """Ключи сервера из ~/.ssh/known_hosts ("тип ключ"), чтобы mihomo не пустил подмененный сервер. [] если их нет."""
    name = host if port == 22 else f"[{host}]:{port}"
    try:
        out = subprocess.run(["ssh-keygen", "-F", name], capture_output=True, text=True, timeout=10).stdout
    except (OSError, subprocess.TimeoutExpired):
        return []
    keys = []
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 3 and not line.startswith("#") and re.match(r"^[\w@.-]+$", parts[1]) \
                and re.match(r"^[A-Za-z0-9+/=]+$", parts[2]):
            keys.append(f"{parts[1]} {parts[2]}")
    return keys


def route_interface(host):
    """Интерфейс, через который система ходит к host: lo0 для localhost, иначе по route get. None, если не узнать.
    Глобальный interface-name в конфиге привязывает mihomo к Wi-Fi, а свой прокси может быть на этом Mac
    или за корпоративным VPN, поэтому у его записи свой интерфейс."""
    try:
        ip = socket.getaddrinfo(host, None, socket.AF_INET, socket.SOCK_STREAM)[0][4][0]
    except (OSError, IndexError):
        return None
    if ip.startswith("127."):
        return "lo0"
    out = subprocess.run(["route", "-n", "get", ip], capture_output=True, text=True).stdout
    m = re.search(r"interface:\s*(\S+)", out)
    return m.group(1) if m else None


def upstream_yaml(url):
    """Подписка из одного сервера, своего прокси, в формате YAML mihomo."""
    u = urllib.parse.urlsplit(url)
    scheme = u.scheme.lower()
    port = u.port or (22 if scheme == "ssh" else None)
    lines = ["proxies:", "  - name: upstream", f"    type: {UPSTREAM_TYPES[scheme]}",
             f"    server: {yaml_str(u.hostname)}", f"    port: {port}"]
    if scheme == "ssh":
        key = ssh_key(url)
        if key:
            # путь, а не копия ключа: mihomo читает его из ~/.ssh, папку ключа ему открывает ssh_safe_paths
            lines.append(f"    private-key: {yaml_str(os.path.realpath(key))}")
        keys = ssh_host_keys(u.hostname, port)
        if keys:
            lines.append("    host-key: [" + ", ".join(yaml_str(k) for k in keys) + "]")
    if scheme == "https":
        lines.append("    tls: true")
    if u.username:
        lines.append(f"    username: {yaml_str(urllib.parse.unquote(u.username))}")
    if u.password:
        lines.append(f"    password: {yaml_str(urllib.parse.unquote(u.password))}")
    iface = route_interface(u.hostname)
    if iface:
        lines.append(f"    interface-name: {iface}")
    return "\n".join(lines) + "\n"


def profile_items(text):
    """Профили из profiles.yaml Clash Verge и profile.yaml Mihomo Party без библиотеки YAML: [{uid|id, name, url,
    file, type}]. Берутся только простые поля "ключ: значение" у элементов списка items."""
    items, item = [], None
    inside = False
    for line in text.splitlines():
        if re.match(r"^items:\s*$", line):
            inside = True
            continue
        if inside and re.match(r"^[A-Za-z_]", line):
            inside = False  # следующий ключ верхнего уровня; элементы списка бывают и без отступа, "- uid: …"
        if not inside:
            continue
        m = re.match(r"^\s*(-\s+)?([A-Za-z_]+):\s*(.*?)\s*$", line)
        if not m:
            continue
        if m.group(1):
            item = {}
            items.append(item)
        if item is not None and not m.group(3).startswith(("{", "[")):
            item[m.group(2)] = m.group(3).strip("'\"")
    return items


def local_profiles(home=None):
    """Подписки из клиентов на этом Mac: [{id, app, name, source}]. source это ссылка https://, если клиент ее
    хранит (подписка будет обновляться), иначе file:// на его файл профиля."""
    home = home or os.path.expanduser("~")
    out = []
    for key, app, folder, listing, profiles in CLIENTS:
        base = os.path.join(home, folder)
        if not os.path.isdir(base):
            continue
        found = []
        listed = set()
        if listing:
            try:
                with open(os.path.join(base, listing), encoding="utf-8", errors="replace") as f:
                    entries = profile_items(f.read())
            except OSError:
                entries = []
            for e in entries:
                ident = e.get("uid") or e.get("id") or ""
                path = os.path.join(base, profiles, e.get("file") or f"{ident}.yaml")
                url = e.get("url") or ""
                if re.match(r"^https?://\S+$", url):
                    found.append((e.get("name") or ident, url))
                elif os.path.isfile(path):
                    found.append((e.get("name") or ident, FILE + path))
                listed.add(os.path.realpath(path))
        folder_path = os.path.join(base, profiles)
        for name in sorted(os.listdir(folder_path)) if os.path.isdir(folder_path) else []:
            path = os.path.join(folder_path, name)
            if not name.endswith((".yaml", ".yml")) or os.path.realpath(path) in listed or not os.path.isfile(path):
                continue
            try:
                with open(path, "rb") as f:
                    ok = subscription_ok(f.read(2_000_000))
            except OSError:
                ok = False
            if ok:
                found.append((os.path.splitext(name)[0], FILE + path))
        for i, (name, source) in enumerate(found, 1):
            out.append({"id": f"{key}:{i}", "app": app, "name": name, "source": source})
    return out


def resolve_source(given):
    """Подписка из чего угодно, что можно вставить: https-ссылка, upstream:, client:<id> из proxy import, путь к
    файлу или file://, ссылки vless:// и т. п. -> строка для файла ссылки или (None, причина)."""
    given = given.strip()
    if given.startswith("client:"):
        match = next((p for p in local_profiles() if p["id"] == given[len("client:"):]), None)
        if not match:
            return None, tr(f"нет профиля {given[7:]}: список в agentmeister proxy import",
                            f"no profile {given[7:]}: see agentmeister proxy import")
        given = match["source"]
    if given.startswith("~") or given.startswith("/"):
        given = FILE + os.path.abspath(os.path.expanduser(given))
    if given.startswith(FILE):
        path = urllib.parse.unquote(given[len(FILE):])
        try:
            with open(path, "rb") as f:
                raw = f.read(16_000_000)
        except OSError as e:
            return None, tr(f"файл подписки не читается: {e}", f"can't read the subscription file: {e}")
        if not subscription_ok(raw):
            return None, tr("в файле нет серверов: нужен YAML Clash или mihomo с proxies:, base64 или ссылки vless://…",
                            "the file has no servers: it needs Clash or mihomo YAML with proxies:, base64 or vless://… links")
        return FILE + path, None
    links = proxy_links(given)
    if links:
        return LINKS + base64.b64encode("\n".join(links).encode()).decode(), None
    return given, None


def refresh_subscription(sub=None):
    """Скачать подписку мимо VPN (сами, а не mihomo). Не вышло: остаётся прошлая копия, если она есть."""
    url_file, sub_file = sub_files(sub)
    try:
        with open(url_file) as f:
            url = f.read().strip()
    except OSError:
        url = ""
    label = f"agentmeister proxy ({sub})" if sub not in (None, MAIN) else "agentmeister proxy"
    if url.startswith(UPSTREAM):
        # свой прокси: качать нечего, файл подписки собирается заново, вдруг сменилась сеть
        write_private(sub_file, upstream_yaml(url[len(UPSTREAM):]).encode())
        return True
    if url.startswith(LINKS):
        # ссылки, вставленные руками: подписка из них одних, в base64, как отдают панели
        write_private(sub_file, url[len(LINKS):].encode())
        return True
    if url.startswith(FILE):
        try:
            with open(urllib.parse.unquote(url[len(FILE):]), "rb") as f:
                raw = f.read(16_000_000)
        except OSError:
            raw = b""
        if subscription_ok(raw):
            write_private(sub_file, raw)
            return True
        why = tr("файл подписки не читается или в нем нет серверов", "the subscription file can't be read or has no servers")
    elif url:
        iface = physical_interface()
        # ссылку curl читает из stdin (-K -), а не из аргументов: их видит ps любого процесса на этом Mac
        cmd = ["curl", "-sf", "--max-time", "15", "-A", "mihomo"] + (["--interface", iface] if iface else []) + ["-K", "-"]
        quoted = url.replace("\\", "\\\\").replace('"', '\\"')
        r = subprocess.run(cmd, input=f'url = "{quoted}"\n'.encode(), capture_output=True)
        if r.returncode == 0 and subscription_ok(r.stdout):
            write_private(sub_file, r.stdout)
            return True
        if r.returncode == 0:
            why = tr("по ссылке пришел ответ без серверов (страница входа в Wi-Fi или ошибка?)",
                     "the link returned no servers (a Wi-Fi sign-in page or an error?)")
        else:
            why = tr("подписка не скачалась", "the subscription didn't download")
    else:
        why = tr("нет ссылки на подписку", "there is no subscription link")
    if not os.path.exists(sub_file):
        fix = "agentmeister proxy setup" if sub in (None, MAIN) else f"agentmeister proxy add {sub}"
        raise ProxyError(tr(f"{why}, а прошлой копии нет. Проверь ссылку: {fix}",
                            f"{why}, and there is no earlier copy. Check the link: {fix}"))
    print(tr(f"{label}: {why}, беру прошлую копию", f"{label}: {why}, using the earlier copy"), file=sys.stderr)
    return False


def refresh_all(need=None):
    """Скачать все подписки разом. Без копии нельзя только основной и подписки этой сессии: файл другой
    mihomo пропустит, и ее порт просто останется без серверов."""
    must = {MAIN, need}

    def one(name):
        try:
            refresh_subscription(name)
        except ProxyError as e:
            if name in must:
                raise
            print(f"agentmeister proxy ({name}): {e}", file=sys.stderr)

    with ThreadPoolExecutor(max_workers=max(1, len(sub_names()))) as pool:
        for future in [pool.submit(one, name) for name in sub_names()]:
            future.result()


_sandboxed = None


def in_session():
    """Мы в сессии через proxy, то есть в ее песочнице: сокет управления mihomo и его настройка закрыты.
    MNRH_PROXY мог и просочиться в обычный терминал, поэтому проверяем и саму песочницу."""
    global _sandboxed
    if not os.environ.get("MNRH_PROXY"):
        return False
    if _sandboxed is None:
        _sandboxed = not host_run.nested_sandbox_ok()
    return _sandboxed


def in_session_note():
    return tr("из сессии через proxy это не сделать: песочница закрывает управление mihomo. Выполни в обычном терминале",
              "you can't do this from a proxied session: the sandbox closes mihomo control. Run it in a regular terminal")


def wait_ready(p, deadline):
    """Порт открывается раньше, чем mihomo прочитает подписку: ждём первого настоящего ответа через proxy."""
    while time.time() < deadline:
        r = subprocess.run(["curl", "-q", "--noproxy", "", "-s", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "4",
                            "-x", f"http://127.0.0.1:{p}", probe_url()], capture_output=True, text=True)
        if r.stdout.strip() in ("204", "200"):
            return True
        time.sleep(0.5)
    return False


def promptsill_view(key, info):
    """Поля для promptsill (PROMPTSILL_PROXY_FILE): подпись, подробности и закрыта ли подписка. promptsill читает
    файл выхода при каждой отрисовке, так что подпись каскада меняется вместе с его подпиской."""
    loc = info.get("loc")
    country = loc.upper() if isinstance(loc, str) and re.match(r"^[A-Za-z]{2}$", loc) else None
    many = isinstance(info.get("subs"), int) and info["subs"] > 1
    name = (key if key is not None else info.get("sub")) if many else None
    detail = [v for v in (info.get("proto"), info.get("ip")) if isinstance(v, str) and re.match(r"^[\w.:-]{1,40}$", v)]
    return {"label": " ".join(v for v in (name, country) if v), "detail": " ".join(detail),
            "closed": bool(info.get("blocked"))}


def exit_info(sub, p, since, count):
    """Выход через порт подписки: IP и страна от Cloudflare, сервер и протокол от mihomo."""
    got = trace(proxy_env(p))
    node = node_info(sub) or {}
    info = dict({"ip": got[0], "loc": got[1]} if got else {}, node=node.get("node"), proto=node.get("proto"),
                sub=node.get("sub") or (sub if sub else None), subs=count, since=since)
    return dict(info, **promptsill_view(sub, info))


def orphan_mihomo(p):
    """Наш mihomo без pid-файла: слушает порт p и запущен с нашей папкой настроек. -> pid или None."""
    try:
        out = subprocess.run(["/usr/sbin/lsof", "-nP", f"-iTCP:{p}", "-sTCP:LISTEN", "-t"],
                             capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.TimeoutExpired):
        return None
    for line in out.split():
        if not line.isdigit():
            continue
        try:
            args = subprocess.run(["ps", "-o", "args=", "-p", line], capture_output=True, text=True, timeout=5).stdout.strip()
        except (OSError, subprocess.TimeoutExpired):
            continue
        if os.path.basename(args.split(" ")[0]) == "mihomo" and f" -d {CONF_DIR} " in f" {args} ":
            return int(line)
    return None


def adopt_orphan(p):
    """Порт p занят, а pid-файла нет: так бывало, когда сессии запускались и закрывались в одну секунду. Без
    файла сторож и proxy restart не видят работающий mihomo, а запустить второй не дает занятый порт, и все сессии
    оставались с баннером "mihomo не отвечает". Если порт держит наш mihomo, принимаем его обратно. -> взят ли он."""
    if in_session():
        return False
    pid = orphan_mihomo(p)
    if not pid:
        return False
    os.makedirs(STATE, exist_ok=True)
    with open(PIDFILE, "w") as f:
        f.write(str(pid))
    watch_log(f"mihomo {pid} работал без pid-файла, принят обратно")
    return True


def claim_orphan():
    """Наш mihomo на основном порту без pid-файла принять обратно, чтобы restart, setup и remove его видели и
    останавливали. Под locked(). -> взят ли он."""
    p = port()
    return not read_pid() and listening(p) and adopt_orphan(p)


def start(strict=True, sub=None, adopted=False):
    """mihomo на нашем порту: уже запущенный или новый. Вызывать под locked(). sub: подписка сессии (None — каскад
    по всем). strict: если выход не в стране из настройки подписки, выдать ProxyError (новую сессию не
    запускаем), а mihomo, который только что подняли для нее, остановить. Без strict mihomo остается работать,
    а start возвращает текст о не той стране: так перезапускают его при живых сессиях."""
    p = port()
    if read_pid() and listening(p):
        if sub is not None and not listening(sub_port(sub)):
            raise ProxyError(tr(f"mihomo запущен без порта подписки {sub}, перезапусти его: agentmeister proxy restart",
                                f"mihomo is running without the port for subscription {sub}, restart it: "
                                "agentmeister proxy restart"))
        if not in_session():
            check_owner(sub)
        # страну проверяем и у запущенного: подписка могла начать выходить не там после прошлого запуска
        problem = country_problem(sub)
        if problem and strict:
            raise ProxyError(tr(f"{problem}. Сессию через прокси не запускаю, проверь сервер: agentmeister proxy test",
                            f"{problem}. Not starting the proxied session, check the server: agentmeister proxy test"))
        return problem
    if in_session():
        # mihomo из песочницы не смог бы ни поправить свою настройку, ни выйти к серверу напрямую
        raise ProxyError(tr("mihomo не запущен. ", "mihomo isn't running. ") + f"{in_session_note()}: agentmeister proxy restart")
    text = Path(CONFIG).read_text()
    if "GATE" not in text or LAN_MARK not in text or DNS_MARK not in text:
        # конфиг до ворот и проверки страны, без правил локальной сети или без DNS сессий: собрать заново. mixed-port, страна, --only и подписки остаются, а
        # ручные правки уходят, поэтому прежний файл остается рядом
        write_private(CONFIG + ".bak", text.encode())
        rerender()
        print(tr(f"agentmeister proxy: настройка mihomo собрана заново, прежняя в {tilde(CONFIG)}.bak",
                 f"agentmeister proxy: rebuilt the mihomo config, the old one is in {tilde(CONFIG)}.bak"), file=sys.stderr)
    pin_config()
    refresh_all(sub)
    pin_hosts()
    ports = all_ports()
    for name, q in ports.items():
        if listening(q):
            where = tr(f"mixed-port в {tilde(CONFIG)}", f"mixed-port in {tilde(CONFIG)}") if name is None else \
                tr(f"port у {name} в {tilde(subs_meta())}", f"port of {name} in {tilde(subs_meta())}")
            # порт держит наш же mihomo, потерявший pid-файл. Принимаем его, чтобы остановить, и запускаем заново:
            # его exit-файлы могли устареть, а сервер отвалиться (так и было), и проверка выхода отказала бы сессии
            if name is None and not adopted and adopt_orphan(q):
                watch_log("mihomo без pid-файла перезапускается начисто")
                stop()
                return start(strict=strict, sub=sub, adopted=True)
            # без порта каскада и порта этой сессии запускать нечего, чужой порт mihomo просто пропустит
            if name is None or name == port_key(sub):
                raise ProxyError(tr(f"порт {q} занят другой программой. Поменяй {where}",
                                    f"port {q} is taken by another program. Change {where}"))
            print(tr(f"agentmeister proxy: порт {q} подписки {name} занят другой программой, она не заработает. "
                     f"Поменяй {where}",
                     f"agentmeister proxy: port {q} of subscription {name} is taken by another program, that "
                     f"subscription won't work. Change {where}"), file=sys.stderr)
    exe = mihomo_bin()
    if not exe:
        raise ProxyError(tr("нет mihomo: brew install mihomo", "mihomo is missing: brew install mihomo"))
    os.makedirs(STATE, exist_ok=True)
    with open(LOG, "a") as log:
        proc = subprocess.Popen([exe, "-d", CONF_DIR, "-f", CONFIG], stdin=subprocess.DEVNULL, stdout=log,
                                stderr=subprocess.STDOUT, start_new_session=True, env=mihomo_env())
    with open(PIDFILE, "w") as f:
        f.write(str(proc.pid))
    try:
        return came_up(proc, p, ports, sub, strict)
    except KeyboardInterrupt:
        # mihomo без проверенного выхода не оставляем: следующий запуск принял бы его за готовый
        if not holders():
            stop()
        raise


def came_up(proc, p, ports, sub, strict):
    """Дождаться только что запущенного mihomo и проверить выход каждого порта."""
    for _ in range(100):
        if listening(p) or proc.poll() is not None:
            break
        time.sleep(0.1)
    if not listening(p):
        raise ProxyError(tr(f"mihomo не поднялся на порту {p}, смотри {tilde(LOG)}",
                            f"mihomo didn't come up on port {p}, see {tilde(LOG)}"))
    try:
        check_owner(sub)
    except ProxyError:
        if not holders():
            stop()
        raise
    since = time.strftime("%Y-%m-%d %H:%M")

    chains = {n: v["via"] for n, v in extra_subs().items() if (v or {}).get("via")}

    def ready_and_exit(item):
        # каждый порт ждет свои 15 секунд: мертвая подписка не съедает время у остальных
        name, q = item
        if name in chains:
            # серверы цепочки mihomo проверяет при старте через группу промежуточной подписки, а она в этот момент
            # бывает еще без живого сервера: тогда цепочка до следующей проверки (5 минут) стоит на REJECT
            wait_ready(sub_port(chains[name]), time.time() + 15)
            recheck_provider(name)
        ok = wait_ready(q, time.time() + 15)
        return ok, exit_info(name, q, since, len(sub_names()))

    with ThreadPoolExecutor(max_workers=len(ports)) as pool:
        results = dict(zip(ports, pool.map(ready_and_exit, ports.items())))
    if not results.get(port_key(sub), (True, None))[0]:
        print(tr(f"agentmeister proxy: proxy пока не отвечает, запросы могут завершаться ошибкой (лог {tilde(LOG)})",
                 f"agentmeister proxy: the proxy isn't answering yet, requests may fail (log {tilde(LOG)})"),
              file=sys.stderr)
    for name, (_, info) in results.items():
        try:
            with open(exit_file(name), "w") as f:
                json.dump(info, f, ensure_ascii=False)
            write_page(info, ports[name], page_file(name))
        except OSError:
            pass
    problem = country_problem(sub)
    if problem and strict:
        if not holders():
            stop()  # mihomo подняли для этой сессии; сессии, которые его держат, без него остались бы без сети
        raise ProxyError(tr(f"{problem}. Сессию через прокси не запускаю, проверь сервер: agentmeister proxy test",
                            f"{problem}. Not starting the proxied session, check the server: agentmeister proxy test"))
    return problem


def stop():
    pid = read_pid()
    if pid:
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        for _ in range(30):
            if not alive(pid):
                break
            time.sleep(0.1)
        else:
            # не вышел за 3 секунды: без pid-файла он остался бы сиротой на порту, и новый mihomo не поднялся бы
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            for _ in range(20):
                if not alive(pid):
                    break
                time.sleep(0.1)
    extra = [os.path.join(STATE, n) for n in (os.listdir(STATE) if os.path.isdir(STATE) else [])
             if re.match(r"^exit-[a-z][a-z0-9-]*\.(json|html)$", n)]
    for path in [PIDFILE, EXIT, PAGE] + extra:
        try:
            os.remove(path)
        except OSError:
            pass
    return pid is not None


def watch_step(state, now, route, pinned, group):
    """Одно решение сторожа. state: dict с reject_since и restarted_at, меняется на месте. route: интерфейс
    маршрута по умолчанию или None без сети, pinned: interface-name в конфиге, group: кто сейчас в группе VPS.
    Возвращает список действий: repin, healthcheck, restart."""
    if route is None:
        state["reject_since"] = None  # сети нет: ждать нечего, сервер честно недоступен
        return []
    if physical_interface(route) != pinned:
        state["reject_since"] = None
        return ["repin", "healthcheck"]
    if group != "REJECT":
        state["reject_since"] = None
        return []
    if state.get("reject_since") is None:
        state["reject_since"] = now
        return ["healthcheck"]
    restarted = state.get("restarted_at")
    if now - state["reject_since"] >= RESTART_AFTER and (restarted is None or now - restarted >= RESTART_GAP):
        state["reject_since"], state["restarted_at"] = None, now
        return ["restart"]
    return []


def watch_log(text):
    mnrhlib.add_log(WATCH_LOG, text)


def restart_mihomo():
    """Перезапустить mihomo на месте: сессии через proxy остаются, их текущие запросы обрываются. Под locked().
    Страну выхода не требуем: если остановить mihomo, все сессии через proxy останутся без сети, а сервер
    часто недоступен как раз тогда, когда его перезапускают. Возвращает текст о не той стране или None."""
    stop()
    return start(strict=False)


IDLE_STOP = 300  # столько mihomo работает без единой сессии, потом сторож его останавливает
REVIVE_GAP = 30  # mihomo упал при живых сессиях: поднимать снова не чаще раза в 30 секунд


def abandoned(state, now):
    """Сессий нет уже IDLE_STOP, а mihomo работает: последнюю сессию убили, и остановить его было некому. Запас
    нужен командам, которые поднимают mihomo на время проверки и записи о себе не оставляют."""
    if holders():
        state.pop("idle_since", None)
        return False
    return now - state.setdefault("idle_since", now) >= IDLE_STOP


def revive(state, now):
    """mihomo не работает. False: сессий через proxy больше нет и сторожу пора выйти. Под locked()."""
    if not holders():
        return False
    if read_pid() and listening(port()):
        return True
    if now - state.get("revived_at", 0) < REVIVE_GAP:
        return True
    state["revived_at"] = now
    watch_log("mihomo не работает, а сессии через proxy идут: запускаю его снова")
    try:
        problem = start(strict=False)
    except (ProxyError, OSError) as e:
        watch_log(f"запуск: {e}")
    else:
        if problem:
            watch_log(f"{problem}, но mihomo оставлен: сессии через proxy без него остались бы без сети")
    return True


PIN_CHECK = 30  # так часто сторож проверяет, что закрепленный сервер отвечает


def pins_file():
    return os.path.join(CONF_DIR, "pins.json")


def read_pins():
    """Закрепленные серверы: подписка -> имя сервера в mihomo (agentmeister proxy pin)."""
    try:
        with open(pins_file()) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}
    return {k: v for k, v in data.items() if isinstance(k, str) and isinstance(v, str) and v} if isinstance(data, dict) else {}


def write_pins(pins):
    if pins:
        write_private(pins_file(), (json.dumps(pins, ensure_ascii=False, indent=2) + "\n").encode())
    else:
        Path(pins_file()).unlink(missing_ok=True)


def link_name(word):
    """Имя сервера из ссылки vless://...#имя, как его назовет mihomo."""
    try:
        return urllib.parse.unquote(urllib.parse.urlsplit(word).fragment).strip() or None
    except ValueError:
        return None


def server_names(sub):
    """Серверы подписки по порядку: [{name, alive, delay}]. При работающем mihomo из его ответа (с живостью и
    задержкой), иначе имена из скачанной подписки."""
    provider = "vps" if sub == MAIN else sub
    listed = mihomo_api(f"/providers/proxies/{urllib.parse.quote(provider, safe='')}").get("proxies") \
        if read_pid() else None
    if isinstance(listed, list) and listed:
        out = []
        for n in listed:
            if not isinstance(n, dict) or not isinstance(n.get("name"), str):
                continue
            history = n.get("history") if isinstance(n.get("history"), list) else []
            delay = history[-1].get("delay") if history and isinstance(history[-1], dict) else None
            out.append({"name": n["name"], "alive": n.get("alive") is not False,
                        "delay": delay if isinstance(delay, int) and delay > 0 else None})
        return out
    try:
        with open(sub_files(sub)[1], "rb") as f:
            text = subscription_text(f.read())
    except OSError:
        return []
    names = re.findall(r"^\s*-?\s*name:\s*['\"]?([^'\"\n]+?)['\"]?\s*$", text, re.M) if "proxies:" in text else \
        [n for n in (link_name(w) for w in text.split() if "://" in w) if n]
    return [{"name": n, "alive": None, "delay": None} for n in names]


class Guard:
    """Страна выхода во время работы. Сторож видит, что mihomo переключился на другой сервер, сразу закрывает
    ворота подписки (REJECT), проверяет страну нового сервера через порт PROBE и открывает ворота, только если
    она та. Если нет, ставит в ворота живой сервер нужной страны из той же подписки, а если такого нет, ворота
    остаются закрыты, и сессия получает отказ, как при упавших серверах. Между переключением в mihomo и тем,
    как сторож его увидит, проходит до WATCH_POLL секунд."""

    def __init__(self, api=None, probe=None, clock=time.time, log=None):
        self.api = api or mihomo_api
        self.probe_fn = probe or self.probe_exit
        self.clock = clock
        self.log = log or watch_log
        self.seen = {}      # подписка -> сервер, который выбрал fallback при прошлом взгляде
        self.now = {}       # подписка -> кого mihomo назвал в группе на этом шаге, сторожу для REJECT
        self.cache = {}     # сервер -> (страна или None, когда проверен)
        self.searched = {}  # подписка с закрытыми воротами -> когда искали сервер нужной страны
        self.unsure = {}    # подписка, закрытая из-за серверов с неизвестной страной -> через сколько искать снова
        self.pinned = {}    # ворота -> сервер, который сторож поставил в них по proxy pin
        self.pin_alive = {}  # ворота -> (отвечает ли закрепленный сервер, когда проверен)
        self.pid = None

    def reset(self, pid=None):
        """mihomo перезапущен или перечитал конфиг: ворота снова на выборе fallback, проверять заново."""
        self.seen.clear()
        self.searched.clear()
        self.unsure.clear()
        self.pinned.clear()
        self.pin_alive.clear()
        self.pid = pid
        for key in all_ports():
            info = read_exit(key)
            if info.get("node") and info.get("loc") and not info.get("blocked"):
                self.cache[info["node"]] = (info["loc"].upper(), self.clock())

    def probe_exit(self, node):
        """Страна выхода сервера: PROBE на этот сервер и запрос через порт PROBE."""
        self.api("/proxies/PROBE", "PUT", {"name": node})
        got = trace({"HTTPS_PROXY": f"http://127.0.0.1:{PROBE_PORT}"})
        return (got[1] or "").upper() or None if got else None

    def country(self, node):
        loc, at = self.cache.get(node, (None, 0))
        if node in self.cache and self.clock() - at < (GUARD_TTL if loc else GUARD_UNKNOWN):
            return loc
        loc = self.probe_fn(node)
        self.cache[node] = (loc, self.clock())
        return loc

    def nodes(self, key):
        """Живые серверы подписки (у каскада всех подписок очереди) по порядку: (имя, подписка)."""
        out = []
        for provider in sub_providers(key):
            listed = self.api(f"/providers/proxies/{provider}").get("proxies")
            for n in listed if isinstance(listed, list) else []:
                if isinstance(n, dict) and isinstance(n.get("name"), str) and n.get("alive") is not False:
                    out.append((n["name"], MAIN if provider == "vps" else provider))
        return out

    def want(self, key, node_sub):
        return sub_country(key) if key is not None else sub_country(node_sub or MAIN)

    def node_sub(self, key, node):
        return next((sub for name, sub in self.nodes(key) if name == node), None)

    def record(self, key, node, sub, loc, blocked=False):
        before = read_exit(key)
        info = dict(before, node=node, sub=sub, loc=loc, blocked=blocked, checked=time.strftime("%H:%M:%S"))
        if blocked:
            info.pop("ip", None)
        elif before.get("node") != node:
            # IP и протокол записаны при запуске mihomo для прежнего сервера, к новому они не относятся
            info.pop("ip", None)
            info.pop("proto", None)
        info.update(promptsill_view(key, info))
        try:
            with open(exit_file(key), "w") as f:
                json.dump(info, f, ensure_ascii=False)
        except OSError:
            pass

    def search(self, key, gate):
        """Найти живой сервер нужной страны и поставить его в ворота. Не нашелся: ворота закрыты. Если страну хоть
        одного сервера узнать не вышло, следующий поиск раньше: через 30 секунд, потом вдвое реже, до GUARD_RETRY."""
        unknown = False
        for node, sub in self.nodes(key):
            want = self.want(key, sub)
            loc = self.country(node) if want else None
            unknown = unknown or bool(want and not loc)
            if want and loc == want:
                self.searched[key] = self.clock()
                self.unsure.pop(key, None)
                self.api(f"/proxies/{gate}", "PUT", {"name": node})
                self.record(key, node, sub, want)
                self.log(f"{gate}: закреплен сервер {node} ({want})")
                return True
        # отсчет от конца поиска: проверка каждого сервера ждет ответа до 12 секунд
        self.searched[key] = self.clock()
        if unknown:
            self.unsure[key] = min(self.unsure[key] * 2, GUARD_RETRY) if key in self.unsure else GUARD_UNKNOWN
        else:
            self.unsure.pop(key, None)
        self.api(f"/proxies/{gate}", "PUT", {"name": "REJECT"})
        self.record(key, None, None, None, blocked=True)
        self.log(f"{gate}: живого сервера нужной страны нет, подписка закрыта")
        return False

    def pin_for(self, key):
        """Закрепленный сервер этих ворот: (сервер, подписка). У каскада первый закрепленный в его очереди."""
        pins = read_pins()
        for sub in ([key] if key is not None else cascade_subs()):
            if pins.get(sub):
                return pins[sub], sub
        return None

    def node_alive(self, gate, node):
        """Отвечает ли сервер: проверка задержки mihomo через него, не чаще раза в PIN_CHECK секунд."""
        alive, at = self.pin_alive.get(gate, (None, 0))
        if alive is None or self.clock() - at >= PIN_CHECK:
            got = self.api(f"/proxies/{urllib.parse.quote(node, safe='')}/delay?timeout=1800&url="
                           f"{urllib.parse.quote(probe_url(), safe='')}")
            alive = isinstance(got.get("delay"), int) and got["delay"] > 0
            self.pin_alive[gate] = (alive, self.clock())
        return alive

    def pin_step(self, key, gate, fallback, current):
        """proxy pin: держать в воротах выбранный сервер, пока он отвечает и выходит в нужной стране. True,
        если ворота держит закрепленный сервер и обычная проверка не нужна."""
        pin = self.pin_for(key)
        held = self.pinned.get(gate)
        if not pin:
            if held:
                self.pinned.pop(gate, None)
                # "!node": закрепленный выходил не в той стране. Ворота на нем быть не должны, но сбрасываем и тогда
                if current == held.lstrip("!"):
                    # закрепление сняли: ворота снова у fallback, а его сервер проверит обычный шаг
                    self.api(f"/proxies/{gate}", "PUT", {"name": "REJECT"})
                    self.seen.pop(key, None)
                    self.log(f"{gate}: сервер {held} больше не закреплен")
                    return None
            return False
        node, sub = pin
        if not self.node_alive(gate, node):
            if current == node:
                self.api(f"/proxies/{gate}", "PUT", {"name": "REJECT"})
                self.seen.pop(key, None)
                self.log(f"{gate}: закрепленный сервер {node} не отвечает, выход через запасные")
                return None
            return False
        want = self.want(key, sub)
        loc = self.country(node)
        if want and loc != want:
            if self.pinned.get(gate) != f"!{node}":
                self.log(f"{gate}: закрепленный сервер {node} выходит в {loc or 'неизвестно где'}, а нужен {want}")
                self.pinned[gate] = f"!{node}"
            if current == node:
                # закрепленный сменил страну, пока держал ворота: снимаем его, дальше как закрытые ворота. Иначе
                # обычный шаг видел бы живой сервер в воротах и оставил трафик идти через чужую страну
                self.api(f"/proxies/{gate}", "PUT", {"name": "REJECT"})
                self.seen.pop(key, None)
                return None
            return False
        if current != node:
            self.api(f"/proxies/{gate}", "PUT", {"name": node})
            self.record(key, node, sub, loc)
            self.log(f"{gate}: выход через закрепленный сервер {node} ({loc or '?'})")
        self.pinned[gate] = node
        return True

    def step(self, key):
        fallback, gate = sub_group(key), gate_group(key)
        chosen = self.now[key] = self.api(f"/proxies/{fallback}").get("now")
        current = self.api(f"/proxies/{gate}").get("now")
        if not current or not chosen:
            return  # mihomo не ответил или конфиг без ворот
        pinned = self.pin_step(key, gate, fallback, current)
        if pinned:
            return
        if pinned is None:
            current = "REJECT"  # закрепленный ушел из ворот: дальше как закрытые ворота
        changed = self.seen.get(key) != chosen
        self.seen[key] = chosen
        if chosen == "REJECT" and current in (fallback, "REJECT"):
            via = (extra_subs().get(key) or {}).get("via") if key is not None else None
            if via and self.clock() - self.searched.get(f"chain:{key}", 0) >= PIN_CHECK:
                # цепочку mihomo мог счесть мертвой, пока промежуточная подписка была без сервера
                self.searched[f"chain:{key}"] = self.clock()
                self.api(f"/providers/proxies/{urllib.parse.quote(key, safe='')}/healthcheck", "GET", None, 12)
            return  # живых серверов нет, трафик и так отклоняется
        if current == fallback:
            if not changed:
                return  # сервер тот же и уже проверен: список серверов каждые 2 секунды не запрашиваем
            sub = self.node_sub(key, chosen)
            want = self.want(key, sub)
            if not want:
                # страна не задана: закрывать нечего, но подпись в promptsill должна показать новый сервер
                self.record(key, chosen, sub, self.country(chosen))
                return
            if self.cache.get(chosen, (None, 0))[0] == want and self.clock() - self.cache[chosen][1] < GUARD_TTL:
                # страна уже проверена: закрывать не нужно, но файл выхода (и подпись promptsill) про новый сервер
                self.record(key, chosen, sub, want)
                return
            # новый сервер: закрыть, пока не проверен, чтобы трафик сессий не ушел через другую страну
            self.api(f"/proxies/{gate}", "PUT", {"name": "REJECT"})
            loc = self.country(chosen)
            if loc == want:
                self.api(f"/proxies/{gate}", "PUT", {"name": fallback})
                self.record(key, chosen, sub, loc)
                self.log(f"{gate}: сервер {chosen} выходит в {loc}, открыто")
                return
            self.log(f"{gate}: сервер {chosen} выходит в {loc or 'неизвестно где'}, а нужен {want}")
            self.search(key, gate)
            return
        # ворота держит сторож: закрыты или на закрепленном сервере. fallback сменил сервер: может, он подходит
        if changed and chosen != "REJECT":
            sub = self.node_sub(key, chosen)
            want = self.want(key, sub)
            if want and self.country(chosen) == want:
                self.api(f"/proxies/{gate}", "PUT", {"name": fallback})
                self.searched.pop(key, None)
                self.unsure.pop(key, None)
                self.record(key, chosen, sub, want)
                self.log(f"{gate}: fallback снова на {chosen} ({want}), открыто")
                return
        if self.clock() - self.searched.get(key, 0) < (self.unsure.get(key, GUARD_RETRY) if current == "REJECT" else 30):
            return
        if current == "REJECT":
            self.search(key, gate)
        elif not any(name == current for name, _ in self.nodes(key)):
            self.log(f"{gate}: закрепленный сервер {current} перестал отвечать")
            self.api(f"/proxies/{gate}", "PUT", {"name": "REJECT"})
            self.search(key, gate)
        else:
            self.searched[key] = self.clock()  # закрепленный жив, следующая проверка через 30 секунд


def watch():
    """Сторож, пока идут сессии через proxy. mihomo сам не узнает, что сеть вернулась через другой интерфейс,
    а мертвый сервер перепроверяет раз в пять минут, и все это время группа VPS отклоняет запросы."""
    # второй сторож при живом первом не нужен: они поднимали бы mihomo наперегонки
    try:
        with open(WATCH_PID) as f:
            other = int(f.read().strip())
    except (OSError, ValueError):
        other = 0
    if other and other != os.getpid() and alive(other) and is_watcher(other):
        return
    with open(WATCH_PID, "w") as f:
        f.write(str(os.getpid()))
    state = {}
    guard = Guard()
    pid = None
    watch_log("сторож запущен")
    try:
        while True:
            time.sleep(WATCH_POLL)
            pid = current_pid(pid)
            if not (pid and listening(port())):
                with locked():
                    if not revive(state, time.time()):
                        break  # mihomo остановлен после последней сессии
                continue
            if abandoned(state, time.time()):
                with locked():
                    if not holders():
                        watch_log("сессий через proxy нет, останавливаю mihomo")
                        stop()
                        break
                continue
            route = default_route()
            used = held_subs() or {None}
            if pid != guard.pid:
                guard.reset(pid)
            guard.now.clear()
            if route:
                for key in {port_key(sub) for sub in used}:
                    try:
                        guard.step(key)
                    except (ProxyError, OSError) as e:
                        watch_log(f"проверка страны: {e}")
            nows = {sub: guard.now.get(port_key(sub)) for sub in used} if route else {}
            dead = {sub for sub, now in nows.items() if now == "REJECT"}
            # подписка только что осталась без живых серверов: перепроверить ее серверы сразу, а не через 5 минут
            for sub in dead - state.get("dead", set()):
                for provider in sub_providers(sub):
                    mihomo_api(f"/providers/proxies/{provider}/healthcheck", timeout=10)
            state["dead"] = dead
            # mihomo перезапускаем, только когда лежат все подписки сессий: иначе перезапуск оборвал бы запросы
            # живых сессий из-за одной мертвой подписки
            group = "REJECT" if nows and len(dead) == len(nows) else \
                next((n for n in nows.values() if n and n != "REJECT"), None)
            for action in watch_step(state, time.time(), route, pinned_interface(), group):
                try:
                    if action == "repin":
                        with locked():
                            old = pinned_interface()
                            pin_config()
                            mihomo_api("/configs?force=true", "PUT", {"path": CONFIG}, timeout=10)
                        guard.reset(read_pid())  # перезагрузка сбросила ворота
                        watch_log(f"интерфейс {old} -> {pinned_interface()}, конфиг mihomo перезагружен")
                    elif action == "healthcheck":
                        for provider in dict.fromkeys(p for sub in used for p in sub_providers(sub)):
                            mihomo_api(f"/providers/proxies/{provider}/healthcheck", timeout=10)
                    elif action == "restart":
                        watch_log(f"сеть есть, а сервер недоступен {RESTART_AFTER} с, перезапускаю mihomo")
                        with locked():
                            problem = restart_mihomo()
                        if problem:
                            watch_log(f"{problem}, но mihomo оставлен: сессии через proxy без него остались бы "
                                      "без сети")
                except (ProxyError, OSError) as e:
                    watch_log(f"{action}: {e}")
    finally:
        watch_log("сторож остановлен")
        try:
            os.remove(WATCH_PID)
        except OSError:
            pass


def is_watcher(pid):
    """pid из watch.pid — правда наш сторож? После сбоя или перезагрузки номер мог достаться другому процессу.
    None: ps не запустился, проверить нечем."""
    try:
        line = subprocess.run(["ps", "-o", "command=", "-p", str(pid)], capture_output=True, text=True).stdout
    except OSError:
        return None
    args = line.split()
    # claude_proxy.py: сторож, запущенный до переименования файла, тоже наш
    return args[-1:] == ["watch"] and any(os.path.basename(a) in ("proxy.py", "claude_proxy.py") for a in args[:-1])


def watcher_alive():
    try:
        with open(WATCH_PID) as f:
            pid = int(f.read().strip())
    except (OSError, ValueError):
        return False
    return pid > 0 and alive(pid) and is_watcher(pid) is not False


def ensure_watch():
    """Запустить сторожа, если его еще нет. Под locked(), после start(). Из песочницы сторож до mihomo не
    достучится, его запускает только лаунчер сессии."""
    if in_session() or watcher_alive():
        return
    proc = subprocess.Popen([sys.executable, os.path.abspath(__file__), "watch"], stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True, cwd="/")
    # pid сторожа сразу, а не когда он сам запишет его после старта Python: сессии, которые запускаются в ту же
    # секунду, иначе заводили по своему сторожу, и они мешали друг другу поднимать mihomo
    with open(WATCH_PID, "w") as f:
        f.write(str(proc.pid))


def both_forms(path):
    out = []
    for form in (os.path.abspath(path), os.path.realpath(path)):
        if form not in out:
            out.append(form)
    return out


def guarded_paths():
    """Что закрыто для сессии, как есть и после раскрытия ссылок: сокет управления mihomo, папки настройки
    и состояния, замок и папки над ними."""
    secrets = [f for path in (SUB_URL, SUB_FILE, os.path.join(CONF_DIR, "vps.yaml")) for f in both_forms(path)]
    return {"SOCK": both_forms(SOCK), "CONF": both_forms(CONF_DIR), "STATE": both_forms(STATE),
            "TRAFFIC": both_forms(os.path.join(app_dir(STATE_HOME), "traffic")),
            "LOCK": both_forms(LOCK), "UP": host_run.parents(CONF_DIR, STATE, REMOTE_DIR, REMOTE_ANSWERS_DIR),
            "SECRET": secrets, "SUBS": both_forms(os.path.join(CONF_DIR, "subs")), "REMOTE": both_forms(REMOTE_DIR),
            "ANSWERS": both_forms(REMOTE_ANSWERS_DIR)}


def sandbox_profile_lines():
    """Сокет управления mihomo: подключиться, удалить или подменить нельзя. Настройку и подписку менять нельзя:
    mihomo прочитал бы их при следующем запуске вне песочницы. В папке состояния нельзя ничего менять (сессия
    стерла бы чужие записи или подделала pid mihomo), а замок нельзя и открыть. Жесткая ссылка на эти файлы
    писала бы в них же и открывала бы замок под другим именем, поэтому их тоже нельзя. Папки над настройкой
    и состоянием нельзя переименовать или заменить ссылкой."""
    paths = guarded_paths()

    def refs(kind, kind_filter):
        return " ".join(f'({kind_filter} (param "MIHOMO_{kind}{i}"))' for i in range(len(paths[kind])))

    # ссылки на подписки и скачанные подписки с ключами серверов сессии не нужны: читать их нельзя.
    # config.yaml и subs.json читать можно, по ним сессия узнает свой порт и имена подписок
    lines = [f"(deny network-outbound {refs('SOCK', 'literal')})",
             f"(deny file-write* file-link {refs('SOCK', 'literal')} {refs('CONF', 'subpath')} "
             f"{refs('STATE', 'subpath')})",
             f"(deny file-write* file-link {refs('TRAFFIC', 'subpath')})",
             f"(deny file-read* {refs('LOCK', 'literal')} {refs('SECRET', 'literal')} {refs('SUBS', 'subpath')})",
             # удаленный доступ: с токеном ретранслятора или ключом Mac сессия выдала бы себя за Mac, а дописав
             # телефон в список, подключилась бы к Mac сама
             f"(deny file-read* file-write* file-link {refs('REMOTE', 'subpath')})",
             # ответы телефона на запросы разрешения: хук их читает, но вписать «Разрешить» за телефон нельзя
             f"(deny file-write* file-link {refs('ANSWERS', 'subpath')})"]
    if paths["UP"]:
        lines.append(f"(deny file-write* {refs('UP', 'literal')})")
    return lines


def sandbox_params():
    return [a for kind, paths in guarded_paths().items() for i, path in enumerate(paths)
            for a in ("-D", f"MIHOMO_{kind}{i}={path}")]


def unix_socket_lines(dirs):
    """Строгий профиль закрывает всю сеть, unix-сокеты тоже. Сервер Ori Code держит свой сокет в папке маршрута:
    там сессии можно создать сокет, слушать его и подключаться к нему, и больше нигде."""
    lines = []
    for i, _ in enumerate(dirs):
        ref = f'(subpath (param "UNIX_DIR{i}"))'
        lines += [f"(allow network-bind (local unix-socket {ref}))",
                  f"(allow network-inbound (local unix-socket {ref}))",
                  f"(allow network-outbound (remote unix-socket {ref}))",
                  f"(allow network-outbound {ref})"]
    return lines


def unix_socket_params(dirs):
    return [a for i, d in enumerate(dirs) for a in ("-D", f"UNIX_DIR{i}={os.path.realpath(d)}")]


# Секреты, закрытые для вкладки Ori Code: у Ori свои инструменты read/edit/write, и guard их не видит. Список узкий:
# песочница запрещает чтение всей вкладке, сборкам и dev-серверам тоже, поэтому .env, keystore Android и ключи SSH
# здесь не закрыты (их читают Vite, debug-сборка и git по ssh). Связку ключей тоже не трогаем: ее файлы зашифрованы
# паролем, а читать их может сам Security.framework в процессе Ori.
ORI_SECRET_FILES = (".claude/.credentials.json", ".codex/auth.json")
ORI_SECRET_DIRS = (".aws", ".gnupg", ".config/gh")
ORI_SECRET_SUFFIXES = ("p8", "p12", "pfx", "mobileprovision")


def sbpl_regex(text):
    """Строка как литерал регулярного выражения профиля песочницы."""
    return "".join("\\" + c if c in ".^$*+?()[]{}|\\/\"" else c for c in text)


def ori_secret_lines():
    """Запрет чтения секретов во вкладке Ori Code: файлы и папки в домашней папке и ключи подписи по расширению."""
    home = os.path.realpath(HOME)
    files = " ".join(f'(literal "{os.path.join(home, f)}")' for f in ORI_SECRET_FILES)
    dirs = " ".join(f'(subpath "{os.path.join(home, d)}")' for d in ORI_SECRET_DIRS)
    suffixes = "|".join(ORI_SECRET_SUFFIXES)
    return [f"(deny file-read* {files} {dirs})",
            f'(deny file-read* (regex #"^{sbpl_regex(home)}/.*\\.({suffixes})$"))']


def ori_paths():
    """Ключ OpenRouter, который сохранил ori login, и сокеты серверов Ori Code. Ключ лежит в credentials.json и
    хранилище ~/.ori/auth, а ключ шифрования к нему рядом, в простом файле: кто читает папку, тот тратит кредиты.
    control.key подписывает токены управления Ori Code, http.token пускает к его серверу по HTTP. Через сокет
    сервер без пароля создает сессии и выполняет команды с правами того, кто его запустил."""
    home = os.environ.get("AGENTMEISTER_ORI_DIR") or os.path.join(HOME, ".ori")
    agent = os.path.join(home, "agent")
    files = [f for path in (os.path.join(home, "credentials.json"), os.path.join(agent, "credentials.toml"),
                            os.path.join(agent, "control.key"), os.path.join(agent, "run", "http.token"))
             for f in both_forms(path)]
    return {"FILE": files, "AUTH": both_forms(os.path.join(home, "auth")), "AGENT": both_forms(agent)}


def ori_guard(own):
    """(строки профиля, параметры): ключ и сокеты Ori закрыты для сессии. own: это вкладка самого Ori Code, ей ключ
    нужен, а сокеты строгий профиль и так открывает только в папке ее маршрута."""
    if own:
        return [], []
    paths = ori_paths()

    def refs(kind, kind_filter):
        return " ".join(f'({kind_filter} (param "ORI_{kind}{i}"))' for i in range(len(paths[kind])))

    lines = [f"(deny file-read* file-write* file-link {refs('FILE', 'literal')} {refs('AUTH', 'subpath')})",
             f"(deny network-outbound {refs('AGENT', 'subpath')})",
             "(deny network-outbound " + " ".join(f'(remote unix-socket (subpath (param "ORI_AGENT{i}")))'
                                                   for i in range(len(paths["AGENT"]))) + ")"]
    params = [a for kind, found in paths.items() for i, path in enumerate(found) for a in ("-D", f"ORI_{kind}{i}={path}")]
    return lines, params


def session_command(p, cmd, *, claude=False, strict=False, unix_dirs=()):
    if not 1 <= p <= 65535:
        raise ValueError(tr(f"Недопустимый порт proxy: {p}", f"Invalid proxy port: {p}"))
    ori_lines, ori_params = ori_guard(bool(unix_dirs))
    rules_lines, rules_params = shared_rules.sandbox()
    # запреты mihomo последними: в профиле побеждает последнее подходящее правило
    guard = "\n".join(rules_lines + ori_lines + sandbox_profile_lines()) + "\n"
    ori_params = rules_params + ori_params
    if claude:
        # Список команд host-run и его сокет сессия видит, но поменять не может. mihomo ей не подвластен.
        # Чужие порты mihomo закрыты: сессия идет только через свою подписку или свой каскад.
        # "*:" а не "localhost:": адрес ::ffff:127.0.0.1 тоже ведет на mihomo. Занять порты mihomo сессия тоже
        # не может, свой в том числе: пока mihomo перезапускается, на порту оказалась бы ее программа
        ports = "".join(f'(deny network-outbound (remote ip "*:{q}"))\n' for q in guarded_ports(p)) + \
            "".join(f'(deny network-bind (local ip "*:{q}"))\n' for q in guarded_ports(None))
        escapes = []
        if strict:
            profile = CLAUDE_STRICT_PROFILE + "\n".join(host_run.sandbox_profile_lines()) + "\n" + guard + \
                STRICT_LOCALHOST + ports + "".join(line + "\n" for line in strict_escape_lines())
            escapes = strict_escape_params()
        else:
            profile = CLAUDE_PROFILE + "\n".join(host_run.sandbox_profile_lines()) + "\n" + ports + guard
        return ["/usr/bin/sandbox-exec", *host_run.sandbox_params(), *sandbox_params(), *ori_params, *escapes,
                "-p", profile, "--", *cmd]
    # список команд host-run исполнитель выполняет вне песочницы с прямой сетью: менять его нельзя и здесь
    profile = SESSION_PROFILE.format(port=p) + "\n".join(host_run.sandbox_profile_lines()) + "\n" + \
        "".join(line + "\n" for line in unix_socket_lines(unix_dirs)) + \
        "".join(line + "\n" for line in (ori_secret_lines() if unix_dirs else []))
    params = host_run.sandbox_params() + sandbox_params() + unix_socket_params(unix_dirs) + ori_params
    agent = os.environ.get("SSH_AUTH_SOCK", "")
    if os.path.isabs(agent):
        path = os.path.realpath(agent)
        try:
            info = os.stat(path)
        except OSError:
            pass
        else:
            if info.st_uid == os.getuid() and stat.S_ISSOCK(info.st_mode):
                params += ["-D", f"SSH_AUTH_SOCK={path}"]
                profile += '(allow network-outbound (literal (param "SSH_AUTH_SOCK")))\n'
    # запреты mihomo последними: в профиле побеждает последнее подходящее правило
    return ["/usr/bin/sandbox-exec", *params, "-p", profile + guard, "--", *cmd]


STRICT_BIN = os.path.join(os.path.dirname(os.path.dirname(os.path.realpath(__file__))), "strict-bin")


def strict_setting():
    """proxy_strict=on (mnrhlib.read_switches): все Claude-сессии через proxy строгие, и из приложения, и после
    перезапуска."""
    return mnrhlib.read_switches().get("proxy_strict", "").strip() == "on"


def strict_path(path, strict):
    """PATH со strict-bin первым (ssh, scp и sftp через SOCKS mihomo) или без него."""
    parts = [d for d in (path or "").split(":") if d and d != STRICT_BIN]
    return ":".join(([STRICT_BIN] if strict else []) + parts)


def proxy_env(p, *, claude=False, sub=None, strict=False):
    url = f"http://127.0.0.1:{p}"
    env = dict(os.environ)
    # строгость видна вложенным командам и перезапуску. Без нее убираем, что осталось от строгой сессии выше
    if strict:
        env["MNRH_PROXY_STRICT"] = "1"
    else:
        env.pop("MNRH_PROXY_STRICT", None)
    env["PATH"] = strict_path(env.get("PATH"), strict)
    for name in ("HTTPS_PROXY", "HTTP_PROXY", "https_proxy", "http_proxy"):
        env[name] = url
    env["ALL_PROXY"] = env["all_proxy"] = f"socks5h://127.0.0.1:{p}"
    env["NO_PROXY"] = env["no_proxy"] = "localhost,127.0.0.1,::1" if claude else ""
    env["MNRH_PROXY"] = str(p)
    # DNS через ту же подписку: dig и nslookup строгой сессии спрашивают его, а не систему
    env["MNRH_PROXY_DNS"] = f"127.0.0.1:{dns_port(p)}"
    # счетчик прямой вкладки (agent_traffic.py) сюда не относится: proxy-сессия идет прямо на порт mihomo
    env.pop("AGENTMEISTER_METER_PORT", None)
    # подписка сессии: перезапуск и новые окна из нее пойдут через нее же
    if sub is None:
        env.pop("MNRH_PROXY_SUB", None)
    else:
        env["MNRH_PROXY_SUB"] = sub
    # promptsill (строка состояния) покажет "proxy KZ", а рядом "vless 203.0.113.7" или, если терминал
    # умеет ссылки, сделает метку ссылкой на страницу с подробностями. Все это проверено при старте mihomo.
    try:
        with open(exit_file(sub)) as f:
            info = json.load(f)
    except (OSError, ValueError):
        info = {}
    loc, ip, proto = info.get("loc"), info.get("ip"), info.get("proto")
    # подписку в строке состояния видно, только когда их несколько
    shown = info.get("sub") if isinstance(info.get("subs"), int) and info["subs"] > 1 else None
    for name in ("PROMPTSILL_PROXY_LABEL", "PROMPTSILL_PROXY_DETAIL", "PROMPTSILL_PROXY_URL"):
        env.pop(name, None)
    # сессия только через одну подписку видит ее имя рядом со страной: "proxy test GE". У каскада подписка
    # меняется на ходу, а переменная задается при запуске, поэтому там только страна
    strict = sub if sub is not None and shown else None
    country = loc.upper() if isinstance(loc, str) and re.match(r"^[A-Za-z]{2}$", loc) else None
    # часовой пояс страны выхода, а не Mac: иначе сессия из Казахстана показывает московское время. Задается при
    # запуске, как и подпись, поэтому смена страны каскадом посреди сессии его не меняет
    zone = session_timezone(country)
    mnrhlib.drop_proxy_tz(env)
    if zone:
        # MNRH_PROXY_TZ отмечает, что TZ поставил proxy: прямая сессия и host-run его снимут и вернут свой TZ
        if "TZ" in env:
            env["MNRH_PROXY_TZ_WAS"] = env["TZ"]
        env["TZ"] = env["MNRH_PROXY_TZ"] = zone
    # язык страны выхода: Claude Code и Node берут локаль из LC_ALL и LANG. Прежние значения запоминаются,
    # чтобы прямая сессия и host-run вернули язык Mac, а не остались без локали
    mnrhlib.drop_proxy_locale(env)
    locale = session_locale(country)
    if locale:
        for name in mnrhlib.LOCALE_VARS:
            if name in env:
                env[f"MNRH_PROXY_{name}_WAS"] = env[name]
            env[name] = locale
        env["MNRH_PROXY_LOCALE"] = locale
    label = " ".join(v for v in (strict, country) if v)
    if label:
        env["PROMPTSILL_PROXY_LABEL"] = label
    detail = [v for v in (None if strict else shown, proto, ip) if isinstance(v, str) and re.match(r"^[\w.:-]{1,40}$", v)]
    if detail:
        env["PROMPTSILL_PROXY_DETAIL"] = " ".join(detail)
    if os.path.exists(page_file(sub)):
        env["PROMPTSILL_PROXY_URL"] = "file://" + urllib.parse.quote(page_file(sub))
    # promptsill читает этот файл при каждой отрисовке: подпись следует за каскадом и показывает закрытую подписку
    env.pop("PROMPTSILL_PROXY_FILE", None)
    if os.path.exists(exit_file(sub)):
        env["PROMPTSILL_PROXY_FILE"] = os.path.abspath(exit_file(sub))
    return env


ZONEINFO = "/usr/share/zoneinfo"
# у стран с несколькими поясами первой в zone.tab стоит окраина (Калининград, Сент-Джонс, Лорд-Хау): берем столицу
# или самый населенный пояс
COUNTRY_ZONES = {"RU": "Europe/Moscow", "CA": "America/Toronto", "AU": "Australia/Sydney", "BR": "America/Sao_Paulo",
                 "UA": "Europe/Kyiv", "US": "America/New_York", "KZ": "Asia/Almaty", "ID": "Asia/Jakarta",
                 "MX": "America/Mexico_City", "AR": "America/Argentina/Buenos_Aires", "CN": "Asia/Shanghai"}


def valid_zone(name):
    return isinstance(name, str) and re.match(r"^[A-Za-z][\w+-]*(/[\w+-]+){0,2}$", name) is not None \
        and os.path.isfile(os.path.join(ZONEINFO, name))


def country_zone(country):
    """Часовой пояс страны: свой выбор для стран с несколькими поясами, иначе первый пояс страны в zone.tab."""
    if not isinstance(country, str) or not re.match(r"^[A-Za-z]{2}$", country):
        return None
    country = country.upper()
    if country in COUNTRY_ZONES:
        return COUNTRY_ZONES[country]
    try:
        with open(os.path.join(ZONEINFO, "zone.tab")) as f:
            for line in f:
                parts = line.rstrip("\n").split("\t")
                if len(parts) >= 3 and parts[0] == country and valid_zone(parts[2]):
                    return parts[2]
    except OSError:
        pass
    return None


def timezone_setting():
    """proxy_timezone в config: auto (по умолчанию) по стране выхода, off оставляет пояс Mac, или имя пояса."""
    value = mnrhlib.read_config().get("proxy_timezone", "").strip()
    return value if value == "off" or valid_zone(value) else "auto"


def drop_proxy_tz(env):
    """Убрать из окружения TZ, который поставил proxy, и вернуть свой TZ пользователя."""
    return mnrhlib.drop_proxy_tz(env)


def session_timezone(country):
    """TZ сессии через proxy или None, если менять его не нужно."""
    value = timezone_setting()
    if value == "off":
        return None
    return country_zone(country) if value == "auto" else value


LOCALES = "/usr/share/locale"
# язык страны выхода там, где в стране их несколько или код языка не совпадает с кодом страны. Если у macOS нет
# локали страны (Грузия, Сербия без латиницы и т. п.), сессия получает en_US: английский не выдает ничью страну
COUNTRY_LANGS = {"US": "en", "GB": "en", "IE": "en", "AU": "en", "NZ": "en", "CA": "en", "IN": "en", "SG": "en",
                 "ZA": "en", "PH": "en", "HK": "zh", "CH": "de", "BE": "nl", "AT": "de", "FI": "fi", "NO": "nb",
                 "ES": "es", "FR": "fr", "IT": "it", "PT": "pt", "BR": "pt", "MX": "es", "AR": "es", "CR": "es",
                 "SE": "sv", "DK": "da", "CZ": "cs", "EE": "et", "UA": "uk", "BY": "be", "KZ": "kk", "AM": "hy",
                 "RS": "sr", "JP": "ja", "KR": "ko", "CN": "zh", "TW": "zh", "IL": "he", "IR": "fa", "AE": "ar",
                 "EG": "ar", "SA": "ar", "QA": "ar", "JO": "ar", "MA": "ar", "GR": "el", "SI": "sl", "AD": "ca"}
FALLBACK_LOCALE = "en_US.UTF-8"


def valid_locale(name):
    return isinstance(name, str) and re.match(r"^[a-z]{2,3}_[A-Z]{2}\.UTF-8$", name) is not None \
        and os.path.isdir(os.path.join(LOCALES, name))


def country_locale(country):
    """Локаль страны выхода: язык из COUNTRY_LANGS или первая локаль macOS с этой страной, иначе en_US."""
    if not isinstance(country, str) or not re.match(r"^[A-Za-z]{2}$", country):
        return None
    country = country.upper()
    lang = COUNTRY_LANGS.get(country)
    if lang and valid_locale(f"{lang}_{country}.UTF-8"):
        return f"{lang}_{country}.UTF-8"
    try:
        names = sorted(os.listdir(LOCALES))
    except OSError:
        names = []
    for name in names:
        if name.endswith(f"_{country}.UTF-8") and valid_locale(name):
            return name
    return FALLBACK_LOCALE if valid_locale(FALLBACK_LOCALE) else None


def locale_setting():
    """proxy_locale в config: auto (по умолчанию) по стране выхода, off оставляет язык Mac, или имя локали."""
    value = mnrhlib.read_config().get("proxy_locale", "").strip()
    return value if value == "off" or valid_locale(value) else "auto"


def session_locale(country):
    """LANG и LC_ALL сессии через proxy или None, если менять их не нужно."""
    value = locale_setting()
    if value == "off":
        return None
    return country_locale(country) if value == "auto" else value


def traffic_routes():
    """Порт mihomo -> маршрут учета трафика: порт каскада "proxy", свой порт подписки "proxy:<имя>". Без
    дополнительных подписок у основной нет своего порта, -x main идет через порт каскада и считается как "proxy"."""
    routes = {port(): "proxy"}
    for name in sub_names():
        routes.setdefault(sub_port(name), "proxy:" + name)
    return routes


def start_traffic_poller(route):
    """Трафик сессии через proxy считает сам mihomo (mihomo_traffic.py), сессия идет прямо на его порт.
    Учет необязателен: если он не поднялся, сессия идет без него."""
    try:
        from mihomo_traffic import Poller
        poller = Poller(route, traffic_routes, SOCK)
        poller.start()
        return poller
    except Exception:
        return None


STRICT_CHECK = os.path.join(STATE, "strict-check.json")
STRICT_PROBE = os.path.join(os.path.dirname(os.path.realpath(__file__)), "strict_probe.py")


def strict_preflight(p, env):
    """Перед строгой сессией проверить ее песочницу изнутри: прямой TCP и UDP наружу и DNS системы закрыты, localhost
    открыт. Без сети, доли секунды. Результат остается в STRICT_CHECK для приложения. -> None или что не так."""
    started = time.time()
    try:
        r = subprocess.run(session_command(p, [sys.executable, STRICT_PROBE, "--quick"], claude=True, strict=True),
                           env=env, capture_output=True, text=True, timeout=20)
        failed = [line[2:].strip() for line in r.stdout.splitlines() if line.startswith(BAD)]
        ok = r.returncode == 0
        if not ok and not failed:
            failed = [(r.stderr.strip() or f"exit {r.returncode}")[:200]]
    except (OSError, subprocess.TimeoutExpired) as e:
        ok, failed = False, [str(e)[:200]]
    try:
        write_private(STRICT_CHECK, (json.dumps({"time": int(started), "ok": ok, "failed": failed,
                                                 "ms": int((time.time() - started) * 1000)},
                                                ensure_ascii=False) + "\n").encode())
    except OSError:
        pass
    return None if ok else "; ".join(failed)


def read_strict_check():
    try:
        with open(STRICT_CHECK) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict) or not isinstance(data.get("time"), int) or not isinstance(data.get("ok"), bool):
        return None
    return {"time": data["time"], "ok": data["ok"],
            "failed": [x for x in data.get("failed") or [] if isinstance(x, str)][:8]}


def note_tab(cmd, *, claude, sub, strict):
    """Запись о proxy-сессии этой вкладки для хука перезапуска: задание, которое сессия пишет из песочницы,
    не снимет с перезапуска proxy, строгость и не добавит флагов (restart_job.confine)."""
    try:
        tty = os.ttyname(0) if sys.stdin.isatty() else None
    except OSError:
        tty = None
    if tty:
        import restart_job
        restart_job.note_launch(tty, sub or True, strict, cmd, "claude" if claude else "other")


def session_strict(claude, sandbox, strict):
    """Строгая ли сессия: только Claude Code в песочнице. Флаг сессии (--strict, --no-strict) сильнее настройки."""
    return claude and sandbox and (strict_setting() if strict is None else strict)


def run(cmd, *, claude=False, sandbox=True, sub=None, strict=None, hold=False, unix_dirs=()):
    """sandbox=False (proxy run --no-sandbox): mihomo и переменные proxy без sandbox-exec. Для обновления
    агентов: brew upgrade распаковывает в своей песочнице macOS, а вложенную песочницу macOS не дает.
    sub (proxy run --via <имя>): только через эту подписку, без него каскад по всем.
    strict: True (--strict) и False (--no-strict) решают за сессию, None берет proxy strict из настроек. Вкладка
    приложения помнит свою строгость и передает ее явно: иначе включенный в настройках режим ее перекрыл бы.
    hold (proxy hold): держатель для окна браузера. Его запись помечена, и когда mihomo поднят и страна выхода
    проверена, в stdout выходит строка ready: по ней приложение открывает страницу."""
    if not cmd:
        print(tr("agentmeister proxy run [--via <подписка>] -- <команда>",
                 "agentmeister proxy run [--via <subscription>] -- <command>"), file=sys.stderr)
        return 2
    if not configured():
        print(tr(f"agentmeister proxy: прокси не настроен, сначала agentmeister proxy setup",
                 "agentmeister proxy: the proxy isn't set up, run agentmeister proxy setup first"), file=sys.stderr)
        return 2
    try:
        sub = resolve_sub(sub)
    except ProxyError as e:
        # подписку удалили или в имени опечатка. Каскадом ее не подменяем: он мог бы выйти из другой страны
        print(tr(f"agentmeister proxy: {e}. Сессию не запускаю: выбери подписку или просто -x (по очереди)",
                 f"agentmeister proxy: {e}. Not starting the session: pick a subscription or plain -x (in order)"),
              file=sys.stderr)
        return 2
    if in_session():
        return run_inside(cmd, claude=claude, sub=sub, strict=strict)
    try:
        # до песочницы: дальше сессия выключатели защиты не поменяет
        mnrhlib.migrate_switches()
    except OSError:
        pass
    # строгим бывает только Claude Code в песочнице: у Codex и proxy run свой строгий профиль и так
    strict = session_strict(claude, sandbox, strict)
    with locked():
        try:
            start(sub=sub)
        except ProxyError as e:
            print(f"agentmeister proxy: {e}", file=sys.stderr)
            return 1
        ensure_watch()
        if claude:
            host_run.ensure()
        os.makedirs(HOLDERS, exist_ok=True)
        mark = os.path.join(HOLDERS, str(os.getpid()))
        with open(mark, "w") as f:
            f.write((sub or "") + ("\n" + BROWSER_MARK if hold else ""))
        if sandbox and not hold:
            note_tab(cmd, claude=claude, sub=sub, strict=strict)
    readonly = shared_rules.notice() if sandbox and not hold else None
    if readonly:
        print(f"agentmeister proxy: {readonly}", file=sys.stderr)
    if hold:
        print("ready", flush=True)
    # Ctrl+C и Ctrl+\ достаются Claude Code, а не нам: мы только ждём и убираем за собой.
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    signal.signal(signal.SIGQUIT, signal.SIG_IGN)
    poller = None
    try:
        p = sub_port(sub)
        if claude and sys.stdin.isatty() and sys.stdout.isatty():
            from claude_proxy_restart import supervised_command
            cmd = supervised_command(cmd)
        env = proxy_env(p, claude=claude, sub=sub, strict=strict)
        if strict:
            # строгая сессия без строгой песочницы хуже обычной: человек думает, что сеть закрыта
            problem = strict_preflight(p, env)
            if problem:
                raise ProxyError(tr(f"строгая песочница не закрывает сеть ({problem}). Сессию не запускаю, "
                                    "подробности: agentmeister proxy test --strict",
                                    f"the strict sandbox doesn't close the network ({problem}). Not starting the session, "
                                    "details: agentmeister proxy test --strict"))
        metered = env.pop("AGENTMEISTER_METER_AGENT", None) == "1"
        child = subprocess.Popen(session_command(p, cmd, claude=claude, strict=strict, unix_dirs=unix_dirs)
                                 if sandbox else cmd, env=env)
        with open(mark, "w") as f:
            f.write(f"{sub or ''}\n{BROWSER_MARK if hold else ''}\n{child.pid}")
        if metered:
            poller = start_traffic_poller("proxy:" + sub if sub else "proxy")
    except (OSError, ValueError, ProxyError) as e:
        print(tr(f"agentmeister proxy: не запустил {cmd[0]}: {e}", f"agentmeister proxy: couldn't start {cmd[0]}: {e}"),
              file=sys.stderr)
        child = None

    def forward(sig, _frame):
        if child and child.poll() is None:
            child.send_signal(sig)

    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, forward)
    code = 127
    if child:
        while True:
            try:
                code = child.wait()
                break
            except InterruptedError:
                continue
    if poller is not None:
        poller.stop()
    with locked():
        try:
            os.remove(mark)
        except OSError:
            pass
        if not holders():
            stop()
    return code if code >= 0 else 128 - code


def run_inside(cmd, *, claude=False, sub=None, strict=None):
    """proxy run изнутри сессии через proxy. mihomo держит лаунчер этой сессии, поэтому ни замок, ни своя
    запись о сессии не нужны (папка состояния для сессии закрыта). Вложенную песочницу macOS не дает:
    команда остается в песочнице этой сессии. Без --via она идет через подписку этой сессии."""
    try:
        mine = resolve_sub(os.environ.get("MNRH_PROXY_SUB"))
    except ProxyError:
        mine = None
    if sub is not None and sub != mine:
        # порт другой подписки песочница сессии все равно закрывает
        print(tr(f"agentmeister proxy: эта сессия идет через {mine or 'подписки по очереди'}, другую подписку "
                 "изнутри не выбрать",
                 f"agentmeister proxy: this session goes through {mine or 'the subscriptions in order'}, you can't "
                 "pick another subscription from inside it"), file=sys.stderr)
        return 2
    sub = mine
    # песочница внешней сессии остается, вместе с ней и ее строгость
    outer = os.environ.get("MNRH_PROXY_STRICT") == "1"
    if strict and not outer:
        print(tr("agentmeister proxy: эта сессия не строгая, строгий режим изнутри не включить. Открой строгую вкладку "
                 "или запусти команду в обычном терминале",
                 "agentmeister proxy: this session isn't strict, and strict mode can't be turned on from inside it. Open a "
                 "strict tab or run the command in a regular terminal"), file=sys.stderr)
        return 2
    try:
        start(strict=False, sub=sub)  # в сессии только проверяет, что mihomo работает
        p = sub_port(sub)
    except ProxyError as e:
        print(f"agentmeister proxy: {e}", file=sys.stderr)
        return 1
    if not claude:
        print(tr("agentmeister proxy: команда идет в песочнице этой сессии, вложенную macOS не дает",
                 "agentmeister proxy: the command runs in this session's sandbox, macOS doesn't allow a nested one"),
              file=sys.stderr)
    if claude and sys.stdin.isatty() and sys.stdout.isatty():
        from claude_proxy_restart import supervised_command
        cmd = supervised_command(cmd)
    try:
        os.execvpe(cmd[0], cmd, proxy_env(p, claude=claude, sub=sub, strict=outer))
    except OSError as e:
        print(tr(f"agentmeister proxy: не запустил {cmd[0]}: {e}", f"agentmeister proxy: couldn't start {cmd[0]}: {e}"),
              file=sys.stderr)
        return 127


def trace(env=None):
    proxy = env.get("HTTPS_PROXY") if env else None
    cmd = ["curl", "-q", "-s", "--max-time", "12", "--noproxy", "" if proxy else "*"]
    if proxy:
        cmd += ["-x", proxy]
    cmd.append(check_url())
    out = subprocess.run(cmd, capture_output=True, text=True).stdout
    info = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
    return (info.get("ip"), info.get("loc")) if info.get("ip") else None


def check():
    """(напрямую, через proxy) для каскада, как check_all без дополнительных подписок."""
    return check_all()[0][1:]


def check_all(subs=(None,)):
    """Запустить mihomo, если надо, и сравнить выход напрямую и через proxy: [(подписка, напрямую, через нее)].
    В сессии mihomo уже держит ее лаунчер: замок не нужен, а запустить или остановить mihomo оттуда все равно
    нельзя."""
    if in_session():
        start(strict=False)  # только проверяет, что mihomo работает
        return [(sub,) + check_exit(sub) for sub in subs]
    with locked():
        start(strict=False)  # proxy test показывает и не ту страну, а не отказывает
        was_held = bool(holders())
    try:
        return [(sub,) + check_exit(sub) for sub in subs]
    finally:
        with locked():
            if not was_held and not holders():
                stop()


def check_exit(sub=None):
    direct, via = trace(), None
    for _ in range(3):  # подписку mihomo качает при старте, первая попытка может не успеть
        via = trace(proxy_env(sub_port(sub)))
        if via:
            break
        time.sleep(2)
    return direct, via


def main_only(text=None):
    """Выражение --only основной подписки: строка filter у провайдера vps в конфиге."""
    if text is None:
        try:
            with open(CONFIG) as f:
                text = f.read()
        except OSError:
            return ""
    block = re.search(r"(?m)^  vps:\n((?:    .*\n?)*)", text)
    m = re.search(r"(?m)^    filter:[ \t]*(.+?)[ \t]*$", block.group(1)) if block else None
    if not m:
        return ""
    try:
        value = json.loads(m.group(1))
    except ValueError:
        return m.group(1).strip("'\"")
    return value if isinstance(value, str) else ""


def chain_line(via, extras):
    """Цепочка (proxy chain): серверы подписки mihomo набирает через запасную группу подписки via. Через
    VPS-<via>, а не ворота: страна промежуточного сервера выходу не важна, выход у последнего звена."""
    if not isinstance(via, str) or not (via == MAIN or (via in extras and not (extras[via] or {}).get("via"))):
        return ""
    return f"\n    override:\n      dialer-proxy: {yaml_str('VPS-' + via)}"


def only_line(only):
    return f"\n    filter: {yaml_str(only)}" if only else ""


def render_config(p, country, only, data):
    """Конфиг mihomo целиком: основная подписка и дополнительные из data (содержимое subs.json)."""
    want = country.upper()
    extras = {n: v for n, v in data.items() if n not in RESERVED and SUB_NAME.match(n) and isinstance(v, dict)
              and good_port(v.get("port"))}
    strict = (data.get(MAIN) or {}).get("port") if extras else None
    groups = listeners = subrules = ""
    # DNS каскада идет по общим правилам, как и сам каскад
    dns = dns_listener("cascade", p)
    if extras and good_port(strict):
        groups = GROUP.format(name=MAIN, provider="vps", probe_url=probe_url()) + \
            "".join(GROUP.format(name=n, provider=n, probe_url=probe_url()) for n in extras)
        listeners = LISTENER.format(name=MAIN, port=strict) + \
            "".join(LISTENER.format(name=n, port=v["port"]) for n, v in extras.items())
        dns += dns_listener(MAIN, strict, MAIN) + "".join(dns_listener(n, v["port"], n) for n, v in extras.items())
        # порт подписки идет по своим правилам: частные сети напрямую, остальное в ворота этой подписки
        subrules = "sub-rules:\n" + "".join(f"  sub-{n}:\n" + "".join("  " + line + "\n" for line in
                                                                      lan_rules(f"GATE-{n}").splitlines())
                                            for n in [MAIN, *extras])
    return TEMPLATE.format(port=p, country=country.upper(), filter=only_line(only),
                           probe_url=probe_url(),
                           providers="".join(PROVIDER.format(name=n, filter=only_line(str(v.get("only") or "")),
                                                             override=chain_line(v.get("via"), extras),
                                                             probe_url=probe_url())
                                             for n, v in extras.items()),
                           chain=", ".join(["vps"] + [n for n, v in extras.items()
                                                      if not want or str(v.get("country") or "").upper() == want]),
                           every=", ".join(["vps"] + list(extras)), probe=PROBE_PORT,
                           groups=groups, listeners=listeners, dns=dns, subrules=subrules, rules=lan_rules("GATE"))


def save_subs(data):
    """Записать subs.json. Без дополнительных подписок файл не нужен: порт только основной тоже."""
    if not [n for n in data if n != MAIN]:
        Path(subs_meta()).unlink(missing_ok=True)
        return
    write_private(subs_meta(), (json.dumps(data, ensure_ascii=False, indent=2) + "\n").encode())


def place_main_port(data, main_port=None):
    """У основной подписки есть свой порт, пока есть дополнительные: -x main идет только через нее."""
    if [n for n in data if n != MAIN] and not good_port((data.get(MAIN) or {}).get("port")):
        taken = {main_port or port()} | {v.get("port") for v in data.values() if isinstance(v, dict)}
        data[MAIN] = {"port": free_port(taken)}
    return data


def rerender(data=None, country=None, only=None):
    """Пересобрать конфиг из основной подписки и subs.json. Правки руками, кроме mixed-port, пропадут, а
    interface-name, сокет управления и hosts start допишет сам. country и only меняют настройки основной."""
    data = place_main_port(read_subs() if data is None else data)
    text = render_config(port(), setting("country") if country is None else country,
                         main_only() if only is None else only, data)
    write_private(CONFIG, text.encode())
    return data


def write_config(url, p, country="", only=""):
    os.makedirs(CONF_DIR, mode=0o700, exist_ok=True)
    os.chmod(CONF_DIR, 0o700)
    data = read_subs()
    if MAIN in data and (data[MAIN] or {}).get("port") == p:
        data.pop(MAIN)  # основной порт занял порт только основной подписки: выберем ей новый
    data = place_main_port(data, p)
    save_subs(data)
    write_private(CONFIG, render_config(p, country, only, data).encode())
    write_private(SUB_URL, url.encode())
    for old in (SUB_FILE, os.path.join(CONF_DIR, "vps.yaml")):
        if os.path.exists(old):
            os.remove(old)


def free_port(taken=()):
    p = DEFAULT_PORT
    # порт DNS (p + PORT_WINDOW) тоже должен быть свободен, иначе mihomo не поднимет его слушателя
    while (p in taken or listening(p) or listening(dns_port(p)) or p == PROBE_PORT) and p < DEFAULT_PORT + PORT_WINDOW - 2:
        p += 1
    return p


def install_mihomo():
    brew = shutil.which("brew") or next((b for b in ("/opt/homebrew/bin/brew", "/usr/local/bin/brew")
                                         if os.access(b, os.X_OK)), None)
    if not brew:
        print(f"{BAD} " + tr("нет mihomo и нет Homebrew. Поставь mihomo: https://wiki.metacubex.one",
                             "mihomo and Homebrew are missing. Install mihomo: https://wiki.metacubex.one"))
        return False
    if sys.stdin.isatty():
        answer = input(tr("Нужен mihomo. Поставить через brew install mihomo? [Y/n] ",
                          "You need mihomo. Install it with brew install mihomo? [Y/n] ")).strip().lower()
        if answer not in ("", "y", "yes", "д", "да"):
            return False
    print("brew install mihomo …")
    subprocess.run([brew, "install", "mihomo"])
    return bool(mihomo_bin())


def sub_options(args):
    """Разобрать [ссылка] --country XX --only RE. -> (rest, country, only) или None, если ошибка уже напечатана."""
    opts, rest, it = {}, [], iter(args)
    for a in it:
        if a in ("--country", "--only", "--upstream"):
            opts[a[2:]] = next(it, "")
        else:
            rest.append(a)
    if "upstream" in opts:
        if opts["upstream"] == "-" and not sys.stdin.isatty():
            # адрес строкой из stdin: так передает приложение, логин и пароль в аргументах видно в ps
            opts["upstream"] = sys.stdin.readline().strip()
            if not opts["upstream"]:
                print(f"{BAD} " + tr("в stdin нет адреса прокси", "no proxy address on stdin"))
                return None
        elif opts["upstream"] in ("", "-"):
            # без адреса спрашиваем скрытым вводом: логин и пароль в аргументах видно в ps и в заголовке вкладки
            if not sys.stdin.isatty():
                print(f"{BAD} " + tr("--upstream без адреса работает только в терминале", "--upstream without an address works only in a terminal"))
                return None
            print(tr("Адрес прокси: socks5://, http:// или https:// с портом, логин и пароль можно в адресе, или сервер ssh://пользователь@хост. На экране его видно не будет.",
                     "Proxy address: socks5://, http:// or https:// with a port, a login and password can go in it, or an ssh://user@host server. It won't show on screen."))
            opts["upstream"] = secret(tr("Прокси: ", "Proxy: ")).strip()
        url = upstream_url(opts["upstream"])
        if not url:
            print(f"{BAD} " + tr("--upstream ждёт адрес прокси с портом: socks5://127.0.0.1:1080, http://proxy.corp:3128 или ssh://user@host",
                                 "--upstream expects a proxy address with a port: socks5://127.0.0.1:1080, http://proxy.corp:3128 or ssh://user@host"))
            return None
        if not ssh_ready(url):
            return None
        # свой прокси встает на место ссылки на подписку: для setup после флагов, для add после имени
        rest.append(UPSTREAM + url)
    country, only = opts.get("country", "").strip(), opts.get("only", "").strip()
    if country and not re.match(r"^[A-Za-z]{2}$", country):
        print(f"{BAD} " + tr("--country ждёт код страны из двух букв, например DE",
                             "--country expects a two-letter country code, for example DE"))
        return None
    if only:
        try:
            re.compile(only)
        except re.error as e:
            print(f"{BAD} " + tr(f"--only: неправильное регулярное выражение ({e})", f"--only: invalid regular expression ({e})"))
            return None
    return rest, country, only


def ask_url(given, usage):
    """Ссылка на подписку из аргумента или со скрытым вводом. None, если ее нет или она не подходит.
    "-" вместо ссылки: без терминала она читается строкой из stdin (так передает приложение, в аргументах ее
    видно в ps), в терминале спрашивается скрытым вводом."""
    url = given
    if url.startswith(UPSTREAM):
        return url
    if url == "-":
        # приложение передает одну ссылку строкой, а несколько вставленных ссылок vless:// идут строками подряд
        url = "" if sys.stdin.isatty() else sys.stdin.read().strip()
        if not url:
            if not sys.stdin.isatty():
                print(f"{BAD} " + tr("в stdin нет ссылки на подписку", "no subscription link on stdin"))
                return None
    if not url:
        if not sys.stdin.isatty():
            print(usage, file=sys.stderr)
            return None
        print(tr("Ссылка на подписку для Clash, mihomo или v2ray (из 3x-ui, Marzban, та же, что в Happ). На экране её видно не будет.",
                 "Subscription link for Clash, mihomo or v2ray (from 3x-ui or Marzban, the same one as in Happ). "
                 "It won't show on screen."))
        url = secret(tr("Подписка: ", "Subscription: ")).strip()
    resolved, problem = resolve_source(url) if url else (url, None)
    if problem:
        print(f"{BAD} {problem}")
        return None
    if resolved and resolved.startswith((LINKS, FILE, UPSTREAM)):
        return resolved
    url = resolved
    if url.startswith("happ://"):
        print(f"{BAD} " + tr("это зашифрованная ссылка Happ (happ://crypt…), её читает только сам Happ. "
                             "Нужна обычная https://… ссылка на подписку от того, кто её выдал",
                             "this is an encrypted Happ link (happ://crypt…), only Happ itself can read it. "
                             "You need a regular https://… subscription link from whoever gave it to you"))
        return None
    if not re.match(r"^https?://\S+$", url):
        print(f"{BAD} " + tr("это не подписка: нужна ссылка https://…, ссылки vless://, hysteria2://…, путь к файлу или "
                             "профиль клиента из agentmeister proxy import",
                             "this isn't a subscription: you need an https://… link, vless://, hysteria2://… links, a file "
                             "path or a client profile from agentmeister proxy import"))
        return None
    return url


def snapshot(paths):
    return {Path(path): Path(path).read_bytes() if Path(path).exists() else None for path in paths}


def restore(previous):
    for path, data in previous.items():
        if data is None:
            path.unlink(missing_ok=True)
        else:
            write_private(str(path), data)


def setup(args):
    if in_session():
        print(f"{WARN} {in_session_note()}: agentmeister proxy setup")
        return 1
    if not mihomo_bin() and not install_mihomo():
        print(f"{BAD} " + tr("без mihomo прокси не заработает: brew install mihomo",
                             "the proxy won't work without mihomo: brew install mihomo"))
        return 1
    parsed = sub_options(args)
    if parsed is None:
        return 2
    rest, country, only = parsed
    url = ask_url(rest[0] if rest else "", tr("agentmeister proxy setup <ссылка на подписку>",
                                              "agentmeister proxy setup <subscription link>"))
    if not url:
        return 2
    with locked():
        if session_holders():
            print(f"{WARN} " + tr(f"сейчас идут сессии через proxy ({len(session_holders())}). Закрой их и повтори setup.",
                                  f"proxied sessions are running now ({len(session_holders())}). Close them and run setup again."))
            return 1
        if configured():
            claim_orphan()
        stop()
        old = port() if configured() else None
        taken = {v.get("port") for n, v in read_subs().items() if n != MAIN and isinstance(v, dict)}
        p = old if old and not listening(old) else free_port(taken)
        previous = snapshot((CONFIG, SUB_URL, SUB_FILE, os.path.join(CONF_DIR, "vps.yaml"), subs_meta()))
        verified = False
        try:
            write_config(url, p, country, only)
            start()
            direct, via = check_exit()
            if not via:
                raise ProxyError(tr("Не удалось подключиться через новую подписку.",
                                    "Couldn't connect through the new subscription."))
            verified = True
        except (OSError, ProxyError) as error:
            print(f"{BAD} {error}")
            return 1
        finally:
            try:
                stop()
            finally:
                if not verified:
                    restore(previous)
    print(f"{OK} " + tr(f"настройка в {tilde(CONFIG)} (права 600), порт {p}", f"config in {tilde(CONFIG)} (mode 600), port {p}")
          + (tr(f", только серверы «{only}»", f', only servers "{only}"') if only else "")
          + (tr(f", выход должен быть в {country.upper()}", f", the exit must be in {country.upper()}") if country else ""))
    print(f"{OK} " + tr(f"напрямую {fmt(direct)}, через proxy {fmt(via)}", f"direct {fmt(direct)}, via proxy {fmt(via)}"))
    print(tr('Выбери "через proxy" в меню Agentmeister или запусти agentmeister <проект> -x.',
             'Choose "Via proxy" in the Agentmeister menu or run agentmeister <project> -x.'))
    return 0


def add_sub(args):
    """proxy add <имя> [ссылка] [--country XX] [--only RE]: еще одна подписка со своим портом. Та же команда
    с тем же именем меняет ссылку и настройки подписки."""
    if in_session():
        print(f"{WARN} {in_session_note()}: agentmeister proxy add")
        return 1
    if not configured():
        print(f"{WARN} " + tr("сначала основная подписка: agentmeister proxy setup",
                              "set up the main subscription first: agentmeister proxy setup"))
        return 1
    parsed = sub_options(args)
    if parsed is None:
        return 2
    rest, country, only = parsed
    name = rest[0] if rest else ""
    if not SUB_NAME.match(name) or name in RESERVED:
        print(f"{BAD} " + tr(f"имя подписки: латинские строчные буквы, цифры и дефис, до 20 знаков, с буквы. "
                             f"Нельзя {', '.join(sorted(RESERVED))}",
                             f"subscription name: lowercase Latin letters, digits and hyphens, up to 20 characters, "
                             f"starting with a letter. Not allowed: {', '.join(sorted(RESERVED))}"))
        return 2
    url = ask_url(rest[1] if len(rest) > 1 else "", tr("agentmeister proxy add <имя> <ссылка на подписку>",
                                                       "agentmeister proxy add <name> <subscription link>"))
    if not url:
        return 2
    url_file, sub_file = sub_files(name)
    with locked():
        held = held_subs()
        if name in held:
            print(f"{WARN} " + tr(f"через {name} идут сессии. Закрой их и повтори.",
                                  f"sessions are running through {name}. Close them and try again."))
            return 1
        if MAIN in held and not main_strict_port():
            # у основной пока нет своего порта: ее строгие сессии на порту каскада, а он начнет переходить на name
            print(f"{WARN} " + tr(f"идут сессии только через {MAIN} (-x {MAIN}). Закрой их и повтори: с новой подпиской "
                                  f"у {MAIN} появится свой порт, а их порт станет общим для очереди.",
                                  f"sessions are running through {MAIN} only (-x {MAIN}). Close them and try again: with "
                                  f"a new subscription {MAIN} gets its own port, and their port becomes shared by the order."))
            return 1
        data = read_subs()
        known = (data.get(name) or {}).get("port") if isinstance(data.get(name), dict) else None
        taken = {port()} | {v.get("port") for n, v in data.items() if n != name and isinstance(v, dict)}
        p = known if good_port(known) and known not in taken else free_port(taken)
        data[name] = {"port": p, "country": country.upper(), "only": only}
        running = bool(read_pid() and listening(port()))
        previous = snapshot((CONFIG, subs_meta(), url_file, sub_file))
        verified = False
        try:
            os.makedirs(os.path.dirname(url_file), mode=0o700, exist_ok=True)
            write_private(url_file, url.encode())
            Path(sub_file).unlink(missing_ok=True)
            save_subs(place_main_port(data))
            rerender()
            # сессии через другие подписки переживут перезапуск mihomo, как при proxy restart
            stop()
            start(strict=False)
            direct, via = check_exit(name)
            if not via:
                raise ProxyError(tr(f"не удалось подключиться через подписку {name}",
                                    f"couldn't connect through subscription {name}"))
            if country and (via[1] or "").upper() != country.upper():
                raise ProxyError(tr(f"через {name} выход {fmt(via)}, а нужен {country.upper()}",
                                    f"the exit via {name} is {fmt(via)}, but {country.upper()} is required"))
            verified = True
        except (OSError, ProxyError) as error:
            print(f"{BAD} {error}")
            return 1
        finally:
            if not verified:
                restore(previous)
            try:
                if running and not verified:
                    stop()
                    start(strict=False)
                elif not running and not holders():
                    stop()
            except (OSError, ProxyError) as error:
                print(f"{WARN} " + tr(f"mihomo после отката: {error}", f"mihomo after the rollback: {error}"))
            if running:
                ensure_watch()
    print(f"{OK} " + tr(f"подписка {name}: порт {p}, напрямую {fmt(direct)}, через нее {fmt(via)}",
                        f"subscription {name}: port {p}, direct {fmt(direct)}, through it {fmt(via)}")
          + (tr(f", только серверы «{only}»", f', only servers "{only}"') if only else ""))
    print(tr(f"agentmeister <проект> -x {name} пойдет только через {name}. "
             f"Просто -x идет по подпискам по очереди: {', '.join(cascade_subs())}.",
             f"agentmeister <project> -x {name} goes only through {name}. "
             f"Plain -x goes through the subscriptions in order: {', '.join(cascade_subs())}."))
    if name not in cascade_subs():
        print(paint(tr(f"  {name} не в очереди: у основной подписки выход должен быть в {setting('country')}, "
                       f"а у {name} {country.upper() or 'страна не задана'}. Иначе сессия посреди работы могла бы "
                       "сменить страну выхода",
                       f"  {name} isn't in the order: the main subscription must exit in {setting('country')}, "
                       f"and {name} has {country.upper() or 'no country set'}. Otherwise a session could change "
                       "its exit country midway"), "2"))
    return 0


def remove_sub(name):
    if in_session():
        print(f"{WARN} {in_session_note()}: agentmeister proxy remove {name}")
        return 1
    if name == MAIN:
        print(f"{WARN} " + tr("основную подписку меняет agentmeister proxy setup, а удаляет все agentmeister proxy remove",
                              "agentmeister proxy setup changes the main subscription, and agentmeister proxy remove "
                              "removes everything"))
        return 2
    if name not in extra_subs():
        print(f"{BAD} " + tr(f"нет подписки {name}, есть {', '.join(sub_names())}",
                             f"no subscription {name}, available: {', '.join(sub_names())}"))
        return 1
    users = [n for n, v in extra_subs().items() if (v or {}).get("via") == name]
    if users:
        print(f"{WARN} " + tr(f"через {name} идет цепочка {', '.join(users)}. Сначала agentmeister proxy chain {users[0]} -",
                              f"{', '.join(users)} chains through {name}. First agentmeister proxy chain {users[0]} -"))
        return 1
    with locked():
        data = read_subs()
        data.pop(name, None)
        last = not [n for n in data if n != MAIN]
        held = held_subs()
        if name in held or (last and MAIN in held):
            # без дополнительных подписок пропадет и порт только основной
            print(f"{WARN} " + tr(f"через {name if name in held else MAIN} идут сессии. Закрой их и повтори.",
                                  f"sessions are running through {name if name in held else MAIN}. Close them and try again."))
            return 1
        if last:
            data.pop(MAIN, None)
        save_subs(data)
        for path in sub_files(name):
            Path(path).unlink(missing_ok=True)
        rerender(data)
        if read_pid() and listening(port()):
            try:
                restart_mihomo()
                ensure_watch()
            except ProxyError as error:
                print(f"{WARN} mihomo: {error}")
    print(f"{OK} " + tr(f"подписка {name} удалена", f"subscription {name} removed"))
    return 0


def list_subs():
    if not configured():
        print(f"{WARN} " + tr("прокси не настроен: agentmeister proxy setup", "proxy isn't set up: agentmeister proxy setup"))
        return 1
    extras = extra_subs()
    if not extras:
        print(f"{OK} " + tr(f"одна подписка {MAIN}, порт {port()}", f"one subscription {MAIN}, port {port()}")
              + (tr(f", выход должен быть в {setting('country')}", f", the exit must be in {setting('country')}")
                 if setting("country") else ""))
        print(paint(tr("  Добавить еще: agentmeister proxy add <имя> <ссылка>",
                       "  Add another: agentmeister proxy add <name> <link>"), "2"))
        return 0
    rows = [("-x", tr(f"по очереди: {', '.join(cascade_subs())}", f"in order: {', '.join(cascade_subs())}"), port(), "")]
    rows += [(f"-x {n}", tr(f"только {n}", f"only {n}"), sub_port(n), sub_country(n)) for n in sub_names()]
    width = max(len(r[0]) for r in rows)
    text = max(len(r[1]) for r in rows)
    for flag, what, p, want in rows:
        print(f"  {flag.ljust(width)}  {what.ljust(text)}  " + tr(f"порт {p}", f"port {p}")
              + (tr(f", выход {want}", f", exit {want}") if want else ""))
    return 0


VERSION_RE = re.compile(r"\bv?(\d+\.\d+\.\d+)\b")


def parse_version(text):
    m = VERSION_RE.search(text or "")
    return m.group(1) if m else None


def newer(a, b):
    """Версия a новее b (обе вида 1.19.33)."""
    return bool(a and b) and tuple(map(int, a.split("."))) > tuple(map(int, b.split(".")))


def brew_bin():
    return shutil.which("brew") or next((b for b in ("/opt/homebrew/bin/brew", "/usr/local/bin/brew")
                                         if os.access(b, os.X_OK)), None)


def from_brew(exe):
    return "/Cellar/mihomo/" in os.path.realpath(exe or "")


def installed_version(exe=None):
    exe = exe or mihomo_bin()
    if not exe:
        return None
    try:
        out = subprocess.run([exe, "-v"], capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.TimeoutExpired):
        return None
    return parse_version(out)


def running_version():
    """Версия запущенного mihomo по его API или None, если он не отвечает."""
    return parse_version(str(mihomo_api("/version").get("version") or ""))


def brew_latest():
    """Свежая версия mihomo по данным Homebrew на этом Mac, без сети: brew update обновляет их сам."""
    brew = brew_bin()
    if not brew:
        return None
    try:
        out = subprocess.run([brew, "info", "--json=v2", "mihomo"], capture_output=True, text=True, timeout=10,
                             env=dict(os.environ, HOMEBREW_NO_AUTO_UPDATE="1")).stdout
        return parse_version(json.loads(out)["formulae"][0]["versions"]["stable"])
    except (OSError, subprocess.TimeoutExpired, ValueError, KeyError, IndexError):
        return None


def version_line():
    exe = mihomo_bin()
    have = installed_version(exe)
    if not have:
        return None
    line = f"mihomo {have}" + (tr(" из Homebrew", " from Homebrew") if from_brew(exe) else f", {tilde(exe)}")
    latest = brew_latest() if from_brew(exe) else None
    if newer(latest, have):
        line += tr(f", есть {latest}: agentmeister proxy update", f", {latest} is out: agentmeister proxy update")
    running = running_version()
    if running and running != have:
        line += tr(f". Запущен еще {running}, новая версия заработает после перезапуска mihomo",
                   f". {running} is still running, the new version starts after a mihomo restart")
    return line


def update():
    """Обновить mihomo через Homebrew и перезапустить запущенный, чтобы заработала новая версия."""
    exe = mihomo_bin()
    if not exe:
        return 0 if install_mihomo() else 1
    if not from_brew(exe):
        print(f"{WARN} " + tr(f"mihomo стоит не из Homebrew ({tilde(exe)}), обнови его тем же способом, каким ставил. "
                              "Релизы: https://github.com/MetaCubeX/mihomo/releases",
                              f"mihomo isn't from Homebrew ({tilde(exe)}), update it the same way you installed it. "
                              "Releases: https://github.com/MetaCubeX/mihomo/releases"))
        return 1
    before = installed_version(exe)
    print("brew upgrade mihomo …", flush=True)
    if subprocess.run([brew_bin(), "upgrade", "mihomo"]).returncode != 0:
        print(f"{BAD} " + tr("brew upgrade mihomo не сработал", "brew upgrade mihomo failed"))
        return 1
    after = installed_version()
    print(f"{OK} mihomo {before} → {after}" if newer(after, before) else
          f"{OK} " + tr(f"mihomo {after}, это последняя версия", f"mihomo {after} is the latest version"))
    if in_session():
        print(f"{WARN} " + tr("запущенный mihomo не перезапускаю: песочница сессии закрывает управление им. Если новая "
                              "версия нужна сейчас, выполни в обычном терминале agentmeister proxy restart",
                              "not restarting the running mihomo: the session sandbox closes control over it. If you "
                              "need the new version now, run agentmeister proxy restart in a regular terminal"))
        return 0
    running = running_version()
    if not running or running == after:
        return 0
    live = holders()
    if not live:
        with locked():
            stop()
        print(f"{OK} " + tr(f"старый mihomo {running} остановлен, новый запустится с первой сессией через proxy",
                            f"stopped the old mihomo {running}, the new one starts with the first proxied session"))
        return 0
    question = tr(f"Сейчас через proxy идут сессии ({len(live)}), они работают на mihomo {running}. Перезапустить его сейчас? "
                  "Запросы, которые идут в эту секунду, оборвутся, Claude Code их повторит [y/N] ",
                  f"Proxied sessions are running now ({len(live)}) on mihomo {running}. Restart it now? "
                  "Requests in flight right now will drop, and Claude Code will retry them [y/N] ")
    if sys.stdin.isatty() and input(question).strip().lower() in ("y", "yes", "д", "да"):
        try:
            with locked():
                problem = restart_mihomo()
                ensure_watch()
        except ProxyError as e:
            print(f"{BAD} {e}")
            return 1
        if problem:
            print(f"{WARN} " + tr(f"{problem}: сессии через proxy работают через этот выход, проверь сервер",
                                f"{problem}: proxied sessions use this exit, check the server"))
        print(f"{OK} " + tr(f"mihomo перезапущен, работает {running_version() or after}",
                            f"mihomo restarted, running {running_version() or after}"))
    else:
        print(f"{OK} " + tr(f"mihomo {running} работает, пока идут сессии через proxy. {after} заработает после последней",
                            f"mihomo {running} keeps running while proxied sessions are open. {after} starts after "
                            "the last one"))
    return 0


def country_cmd(args):
    """proxy country [XX|-]: страна выхода основной подписки без новой ссылки. От нее зависит, какие подписки идут
    в очередь просто -x, и ее проверяет запуск. "-" убирает страну."""
    if not args:
        if not configured():
            print(f"{WARN} " + tr("proxy не настроен: agentmeister proxy setup", "the proxy isn't set up: agentmeister proxy setup"))
            return 1
        print(setting("country").upper() or tr("страна основной подписки не задана", "the main subscription has no country"))
        return 0
    return edit_sub([MAIN, "--country", args[0]])


def edit_options(args):
    """<имя> [--country XX|-] [--only RE|-] [--link -|--upstream -]. -> (имя, страна, only, ссылка) или None.
    Не указанное остается как было (None), "-" очищает. Ссылку и адрес прокси приложение шлет через stdin."""
    name, opts, it = "", {}, iter(args)
    for a in it:
        if a in ("--country", "--only", "--link", "--upstream"):
            opts[a[2:]] = next(it, "")
        elif not name:
            name = a
        else:
            return None
    country = opts.get("country")
    if country is not None:
        country = "" if country == "-" else country.strip()
        if country and not re.match(r"^[A-Za-z]{2}$", country):
            print(f"{BAD} " + tr("--country ждёт код страны из двух букв, например GE, или -",
                                 "--country expects a two-letter country code such as GE, or -"))
            return None
        country = country.upper()
    only = opts.get("only")
    if only is not None:
        only = "" if only == "-" else only.strip()
        try:
            re.compile(only)
        except re.error as e:
            print(f"{BAD} " + tr(f"--only: неправильное регулярное выражение ({e})", f"--only: invalid regular expression ({e})"))
            return None
    url = None
    if "link" in opts:
        url = ask_url(opts["link"], tr("agentmeister proxy edit <имя> --link <ссылка>", "agentmeister proxy edit <name> --link <link>"))
        if not url:
            return None
    elif "upstream" in opts:
        raw = sys.stdin.readline().strip() if opts["upstream"] == "-" and not sys.stdin.isatty() else opts["upstream"]
        address = upstream_url(raw or "")
        if not address:
            print(f"{BAD} " + tr("--upstream ждёт адрес прокси с портом: socks5://127.0.0.1:1080, http://proxy.corp:3128 или ssh://user@host",
                                 "--upstream expects a proxy address with a port: socks5://127.0.0.1:1080, http://proxy.corp:3128 or ssh://user@host"))
            return None
        if not ssh_ready(address):
            return None
        url = UPSTREAM + address
    return name, country, only, url


def edit_sub(args):
    """proxy edit <имя> [--country XX|-] [--only RE|-] [--link -|--upstream -]: поменять страну, отбор серверов или
    ссылку подписки, не удаляя ее. Работающий mihomo перезапускается, при новой ссылке он поднимается и для
    проверки. Если выход не в заданной стране или через новую ссылку не подключиться, все возвращается назад."""
    if not configured():
        print(f"{WARN} " + tr("proxy не настроен: agentmeister proxy setup", "the proxy isn't set up: agentmeister proxy setup"))
        return 1
    if in_session():
        print(f"{WARN} {in_session_note()}: agentmeister proxy edit")
        return 1
    parsed = edit_options(args)
    if parsed is None:
        return 2
    name, country, only, url = parsed
    extras = extra_subs()
    if name != MAIN and name not in extras:
        print(f"{BAD} " + tr(f'нет подписки "{name}", есть {", ".join(sub_names())}',
                             f'no subscription "{name}", available: {", ".join(sub_names())}'))
        return 2
    if name == MAIN and url:
        print(f"{WARN} " + tr("ссылку основной подписки меняет agentmeister proxy setup (в Настройках \"Сменить подписку\")",
                              "the main subscription's link changes with agentmeister proxy setup (\"Change subscription\" in Settings)"))
        return 2
    if country is None and only is None and url is None:
        print(tr("Нечего менять: --country, --only или --link", "Nothing to change: --country, --only or --link"))
        return 2
    url_file, sub_file = sub_files(name)
    with locked():
        if url and name in held_subs():
            print(f"{WARN} " + tr(f"через {name} идут сессии. Закрой их и повтори.",
                                  f"sessions are running through {name}. Close them and try again."))
            return 1
        running = bool(read_pid() and listening(port()))
        previous = snapshot((CONFIG, subs_meta(), url_file, sub_file))
        if name == MAIN:
            want = setting("country").upper() if country is None else country
        else:
            want = extras[name]["country"] if country is None else country
        verified = False
        try:
            if name == MAIN:
                rerender(country=country, only=only)
            else:
                data = read_subs()
                entry = dict(data.get(name) or {})
                if country is not None:
                    entry["country"] = country
                if only is not None:
                    entry["only"] = only
                data[name] = entry
                if url:
                    os.makedirs(os.path.dirname(url_file), mode=0o700, exist_ok=True)
                    write_private(url_file, url.encode())
                    Path(sub_file).unlink(missing_ok=True)
                save_subs(place_main_port(data))
                rerender()
            if running or url:
                restart_mihomo()
                if url or want:
                    _, via = check_exit(name)
                    if not via:
                        raise ProxyError(tr(f"не удалось подключиться через {name}", f"couldn't connect through {name}"))
                    if want and (via[1] or "").upper() != want:
                        raise ProxyError(tr(f"через {name} выход {fmt(via)}, а нужен {want}",
                                            f"the exit via {name} is {fmt(via)}, but {want} is required"))
            verified = True
        except (OSError, ProxyError) as error:
            print(f"{BAD} {error}")
            return 1
        finally:
            if not verified:
                restore(previous)
            try:
                if running and not verified:
                    restart_mihomo()
                elif not running and url and not holders():
                    stop()
            except (OSError, ProxyError) as error:
                print(f"{WARN} " + tr(f"mihomo после отката: {error}", f"mihomo after the rollback: {error}"))
            if running:
                ensure_watch()
    now_only = main_only() if name == MAIN else (read_subs().get(name) or {}).get("only", "")
    parts = [tr(f"страна {want}", f"country {want}") if want else tr("страна не задана", "no country"),
             tr(f"серверы «{now_only}»", f'servers "{now_only}"') if now_only else tr("все серверы", "all servers")]
    if url:
        parts.append(tr("новая ссылка", "new link"))
    print(f"{OK} " + tr(f"подписка {name}: ", f"subscription {name}: ") + ", ".join(parts))
    print(tr(f"Просто -x идет по подпискам по очереди: {', '.join(cascade_subs())}.",
             f"Plain -x goes through the subscriptions in order: {', '.join(cascade_subs())}."))
    return 0


def restart_cmd():
    if in_session():
        print(f"{WARN} {in_session_note()}: agentmeister proxy restart")
        return 1
    with locked():
        claim_orphan()
    if not (read_pid() and listening(port())):
        print(paint("  " + tr("mihomo не запущен: он поднимется вместе с первой сессией через proxy",
                              "mihomo isn't running: it starts with the first proxied session"), "2"))
        return 0
    try:
        with locked():
            problem = restart_mihomo()
            ensure_watch()
    except ProxyError as e:
        print(f"{BAD} {e}")
        return 1
    if problem:
        print(f"{WARN} " + tr(f"{problem}: сессии через proxy работают через этот выход, проверь сервер",
                                f"{problem}: proxied sessions use this exit, check the server"))
    node, proto = active_node()
    print(f"{OK} " + tr("mihomo перезапущен", "mihomo restarted")
          + (tr(f", сервер {node}", f", server {node}") + (tr(f", протокол {proto}", f", protocol {proto}") if proto else "")
             if node else ""))
    return 0


def started_node():
    """Сервер из exit.json, который записан при запуске mihomo."""
    try:
        with open(EXIT) as f:
            info = json.load(f)
    except (OSError, ValueError):
        info = {}
    node, proto = info.get("node"), info.get("proto")
    if not isinstance(node, str) or not node:
        return tr("При запуске mihomo сервер не определился", "mihomo didn't report a server at start")
    return tr(f"При запуске mihomo был сервер {node}", f"At start mihomo used server {node}") + \
        (tr(f", протокол {proto}", f", protocol {proto}") if isinstance(proto, str) else "")


def fmt(t):
    return f"{t[0]} ({t[1]})" if t else tr("не открылось", "didn't open")


def status(test=False):
    if not configured():
        print(f"{WARN} " + tr("прокси не настроен: agentmeister proxy setup", "proxy isn't set up: agentmeister proxy setup"))
        return 1
    p, pid, live = port(), read_pid(), holders()
    want = setting("country")
    print(f"{OK} " + tr(f"настроен: {tilde(CONFIG)}, порт {p}", f"set up: {tilde(CONFIG)}, port {p}")
          + (tr(f", выход должен быть в {want}", f", the exit must be in {want}") if want else ""))
    extras = extra_subs()
    if extras:
        print(f"{OK} " + tr(f"подписки по очереди: {', '.join(cascade_subs())}. Только одна: ",
                            f"subscriptions in order: {', '.join(cascade_subs())}. Just one: ")
              + ", ".join(f"-x {n} ({tr('порт', 'port')} {sub_port(n)}"
                          + (f", {sub_country(n)}" if n != MAIN and sub_country(n) else "") + ")" for n in sub_names()))
    if not mihomo_bin():
        print(f"{BAD} " + tr("нет mihomo: brew install mihomo", "mihomo is missing: brew install mihomo"))
    else:
        line = version_line()
        if line:
            stale = "proxy update" in line or tr("Запущен еще", "still running") in line
            print(f"{WARN if stale else OK} {line}")
    if pid and listening(p):
        print(f"{OK} " + tr(f"mihomo работает (pid {pid}), сессий через proxy {len(live)}",
                            f"mihomo is running (pid {pid}), proxied sessions {len(live)}"))
        print(f"{OK} " + tr("сторож сети работает", "the network watcher is running") if watcher_alive() else
              f"{WARN} " + tr("сторожа сети нет, он запустится с новой сессией через proxy или agentmeister proxy restart",
                              "the network watcher isn't running, it starts with a new proxied session or agentmeister proxy restart"))
        node = node_info()
        if node:
            print(f"{OK} " + tr(f"сейчас сервер {node['node']}", f"current server {node['node']}")
                  + (tr(f" из {node['sub']}", f" from {node['sub']}") if extras and node["sub"] else "")
                  + (tr(f", протокол {node['proto']}", f", protocol {node['proto']}") if node["proto"] else ""))
            for name in sub_names() if extras else []:
                one = node_info(name)
                print(paint(f"  -x {name}: " + (tr(f"сервер {one['node']}", f"server {one['node']}")
                                                 + (f", {one['proto']}" if one["proto"] else "") if one else
                                                 tr("живых серверов нет", "no live servers")), "2"))
        elif in_session():
            print(paint("  " + started_node() + tr(". Текущий сервер из сессии не виден: песочница закрывает "
                                                   "сокет управления mihomo, смотри agentmeister proxy в обычном терминале",
                                                   ". The current server isn't visible from a session: the sandbox closes "
                                                   "the mihomo control socket, run agentmeister proxy in a regular terminal"), "2"))
    else:
        print(paint("  " + tr("mihomo не запущен: он поднимется вместе с первой сессией через proxy",
                              "mihomo isn't running: it starts with the first proxied session"), "2"))
    for key in [None] + [n for n in sub_names() if port_key(n) is not None]:
        if read_exit(key).get("blocked"):
            who = tr("очередь подписок", "the subscription order") if key is None else key
            print(f"{BAD} " + tr(f"сторож закрыл {who}: ни один живой сервер не выходит в {sub_country(key) or 'нужной стране'}",
                                 f"the watcher closed {who}: no live server exits in {sub_country(key) or 'the required country'}"))
    if os.environ.get("MNRH_PROXY"):
        mine = os.environ.get("MNRH_PROXY_SUB")
        print(f"{OK} " + (tr(f"эта сессия идёт только через {mine}", f"this session goes through {mine} only") if mine
                          else tr("эта сессия идёт через proxy", "this session goes through the proxy")))
    if test:
        try:
            results = check_all([None] + (sub_names() if extras else []))
        except ProxyError as e:
            print(f"{BAD} {e}")
            return 1
        for sub, direct, via in results:
            label = tr("через proxy", "via proxy") if sub is None else f"-x {sub}"
            print(f"{OK if via else BAD} " + tr(f"напрямую {fmt(direct)}, {label} {fmt(via)}",
                                                f"direct {fmt(direct)}, {label} {fmt(via)}"))
        return 0 if results and results[0][2] else 1
    return 0


def remove():
    if in_session():
        print(f"{WARN} {in_session_note()}: agentmeister proxy remove")
        return 1
    with locked():
        if session_holders():
            print(f"{WARN} " + tr("сейчас идут сессии через proxy. Закрой их и повтори.",
                                  "proxied sessions are running now. Close them and try again."))
            return 1
        if configured():
            claim_orphan()
        stop()
    if os.path.isdir(CONF_DIR):
        # выключатели защиты лежат в этой же папке, а guard работает и без proxy: копия в config сверяется с ними
        # (ее могла поменять сессия), и файл создается заново из нее
        switches = mnrhlib.read_switches()
        mnrhlib.write_switches(**{k: switches.get(k) for k in mnrhlib.SWITCH_KEYS})
        shutil.rmtree(CONF_DIR)
        if switches:
            mnrhlib.migrate_switches()
    print(f"{OK} " + tr(f"прокси удалён: {tilde(CONF_DIR)}", f"proxy removed: {tilde(CONF_DIR)}"))
    return 0


def remember(choice, target=None):
    """Маршрут новых сессий: direct, vps (по очереди), vps:<имя> или ask (спрашивать при каждом запуске).
    С target (claude, codex, agy, ori, terminal, browser) это свой маршрут только для него, а default его убирает:
    дальше он идет по общему. updates это маршрут, которым обновляются агенты."""
    if target is not None and target not in (*ROUTE_TARGETS, UPDATES) or target == UPDATES and choice == ASK:
        return 2
    if target is not None and choice == "default":
        pass
    elif choice not in ("vps", "direct", ASK) and not (choice.startswith("vps:") and choice[4:] in sub_names()):
        return 2
    try:
        os.makedirs(STATE, exist_ok=True)
        if target is None:
            with open(LAST, "w") as f:
                f.write(choice)
            return 0
        routes = target_routes()
        if choice == "default":
            routes.pop(target, None)
        else:
            routes[target] = choice
        tmp = ROUTES + ".tmp"
        with open(tmp, "w") as f:
            json.dump(routes, f, indent=1, sort_keys=True)
        os.replace(tmp, ROUTES)
    except OSError:
        return 1  # из сессии через proxy папка состояния закрыта, выбор просто не запомнится
    return 0


def target_routes():
    """Свои маршруты целей, только понятные: подписка, которой больше нет, значит общий маршрут."""
    try:
        with open(ROUTES) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}
    if not isinstance(data, dict):
        return {}
    names = None
    out = {}
    for target, choice in data.items():
        if target not in (*ROUTE_TARGETS, UPDATES) or not isinstance(choice, str):
            continue
        if choice.startswith("vps:"):
            names = sub_names() if names is None else names
            if choice[4:] not in names:
                continue
        elif choice not in ("vps", "direct", ASK) or target == UPDATES and choice == ASK:
            continue
        out[target] = choice
    return out


def update_prefix(proxied, via=None):
    """Чем запускать agent-update: через mihomo или напрямую (пустой список). Маршрут обновлений из настроек важнее
    маршрута сессии (proxied, via). Без песочницы: brew upgrade распаковывает в своей, а вложенную macOS не дает."""
    choice = target_routes().get(UPDATES) if configured() else None
    if choice:
        proxied, via = choice != "direct", choice[4:] if choice.startswith("vps:") else None
    return [LOCAL_CLI, "proxy", "run", "--no-sandbox", *(["--via", via] if via else []), "--"] if proxied else []


# Режим "спрашивать каждый раз": приложение и меню проекта спрашивают маршрут перед каждым запуском
ASK = "ask"


def last():
    try:
        with open(LAST) as f:
            return f.read().strip()
    except OSError:
        return "direct"


USAGE = """agentmeister proxy                 статус: настроен ли, запущен ли mihomo, сколько сессий через proxy
agentmeister proxy test            сравнить выход напрямую и через proxy (IP и страна)
agentmeister proxy setup [ссылка] [--country DE] [--only DE]
                                  настроить по ссылке на подписку (https://…, Clash, mihomo или v2ray).
                                  --country: если выход окажется в другой стране, сессия не запустится;
                                  --only: брать из подписки только серверы, чьё имя подходит под это выражение.
                                  Ссылка "-" читается из stdin, без ссылки ее спросит скрытый ввод
agentmeister proxy setup --upstream socks5://127.0.0.1:1080
                                  вместо подписки свой прокси: socks5://, http:// или https:// с портом,
                                  логин и пароль можно в адресе, или сервер ssh://user@host[:порт]
                                  (ключ ~/.ssh/id_* или ?key=путь), "-" читает адрес из stdin.
                                  Так же и proxy add <имя> --upstream …
agentmeister proxy country [GE|-]
                                  страна выхода основной подписки без новой ссылки: от нее зависит
                                  очередь подписок. "-" убирает страну, mihomo перезапустится
agentmeister proxy edit <имя> [--country XX|-] [--only RE|-] [--link -]
                                  поменять подписку, не удаляя ее. "-" у --country и --only очищает,
                                  --link - читает новую ссылку из stdin или скрытым вводом
agentmeister proxy add <имя> [ссылка] [--country NL] [--only RE]
                                  еще одна подписка. agentmeister <проект> -x <имя> идет только через нее,
                                  а просто -x по всем по очереди: следующая, когда в прошлой нет живых серверов
agentmeister proxy list            подписки, их порты и флаги -x
agentmeister proxy remove <имя>    удалить одну дополнительную подписку
agentmeister proxy update          обновить mihomo через Homebrew и перезапустить, если он запущен
agentmeister proxy restart         перезапустить mihomo, не закрывая сессии через proxy
agentmeister proxy remove          удалить настройку
agentmeister proxy check-url <адрес>|default  где проверять IP и страну выхода (формат /cdn-cgi/trace)
agentmeister proxy probe-url <адрес>|default  чем mihomo проверяет живость серверов (ответ 204 или 200)
agentmeister proxy import          подписки из Clash Verge, Mihomo Party, FlClash и ClashX Meta на этом Mac.
                                  Вместо ссылки setup и add принимают client:<id>, путь к файлу подписки
                                  или сами ссылки vless://, hysteria2://, trojan://…
agentmeister proxy test --strict   проверить строгий режим изнутри строгой песочницы: прямой выход, DNS,
                                  выход через proxy и ssh через SOCKS
agentmeister proxy servers [<имя>] серверы подписки, живы ли они и задержка
agentmeister proxy chain [<имя> <через>|-]
                                  цепочка: подписка <имя> выходит в сеть через серверы <через>, например
                                  резидентный прокси (proxy add res --upstream …) через VPS. "-" убирает
agentmeister proxy pin [<имя>] <сервер>|-
                                  держать выход (и IP) на одном сервере, пока он отвечает и выходит в
                                  нужной стране, "-" снимает. Каскад берет закрепленный сервер первой
                                  подписки в очереди. Без аргументов список закрепленных
agentmeister proxy strict [on|off]
                                  строгий режим для всех сессий Claude Code через proxy, как -x --strict:
                                  без прямой сети, кроме localhost, и без DNS системы. ssh, scp, sftp и git
                                  по ssh идут через mihomo, локальная сеть по IP доступна напрямую
agentmeister proxy shield [on|off] [--gui]
                                  щит Claude для всего Mac: фильтр PF пускает к адресам Claude только через
                                  туннель VPN, и для Claude Desktop, и для браузеров. Спросит пароль
                                  администратора, с --gui в окне macOS. Сессии через proxy не затрагивает
agentmeister proxy timezone [auto|off|<пояс>]
                                  часовой пояс сессий: auto по стране выхода (по умолчанию),
                                  off как у Mac, или свой, например Asia/Almaty
agentmeister proxy locale [auto|off|<локаль>]
                                  язык сессий (LANG, LC_ALL): auto по стране выхода (по умолчанию),
                                  off как у Mac, или свой, например en_US.UTF-8
agentmeister proxy run [--via <имя>] -- <cmd>
                                  запустить команду с доступом к сети только через mihomo
agentmeister proxy hold [--via <имя>]
                                  держать mihomo запущенным, пока открыт stdin (браузер приложения без сессий)

Claude Code с -x обращается к API Anthropic через mihomo. При обрыве proxy запросы завершаются
ошибкой. Обычный SSH и локальные сервисы доступны. Внешние HTTP и HTTPS на портах 80 и 443 требуют proxy.
С --strict прямой сети нет совсем: только localhost и mihomo, имена разрешает сервер proxy.
Для Codex с -x и proxy run сохраняется строгий режим с доступом к порту mihomo и сокету ssh-agent.
Нужен mihomo: brew install mihomo.
Он слушает 127.0.0.1:{port}, стартует с первой такой сессией и останавливается после последней.
К серверу mihomo ходит через Wi-Fi или Ethernet в обход TUN Happ и других VPN, поэтому Happ можно
включать и выключать во время сессии. Если живых серверов нет, соединения отклоняются, а не идут напрямую."""

USAGE_EN = """agentmeister proxy                 status: whether it's set up, whether mihomo runs, how many proxied sessions
agentmeister proxy test            compare the exit direct and via proxy (IP and country)
agentmeister proxy setup [link] [--country DE] [--only DE]
                                  set up from a subscription link (https://…, Clash, mihomo or v2ray).
                                  --country: if the exit lands in another country, the session won't start;
                                  --only: take only servers whose name matches this expression.
                                  The link "-" is read from stdin, without a link it's asked hidden
agentmeister proxy setup --upstream socks5://127.0.0.1:1080
                                  your own proxy instead of a subscription: socks5://, http:// or https://
                                  with a port, a login and password can go in the address, or an
                                  ssh://user@host[:port] server (key ~/.ssh/id_* or ?key=path), "-" reads
                                  the address from stdin. Same for proxy add <name> --upstream …
agentmeister proxy country [GE|-]
                                  the main subscription's exit country without a new link: the
                                  subscription order depends on it. "-" clears it, mihomo restarts
agentmeister proxy edit <name> [--country XX|-] [--only RE|-] [--link -]
                                  change a subscription without removing it. "-" for --country and
                                  --only clears it, --link - reads the new link from stdin or asks
agentmeister proxy add <name> [link] [--country NL] [--only RE]
                                  one more subscription. agentmeister <project> -x <name> goes only through it,
                                  and plain -x goes through all of them in order: the next one when the previous
                                  has no live servers
agentmeister proxy list            subscriptions, their ports and -x flags
agentmeister proxy remove <name>   remove one extra subscription
agentmeister proxy update          update mihomo with Homebrew and restart it if it's running
agentmeister proxy restart         restart mihomo without closing proxied sessions
agentmeister proxy remove          remove the setup
agentmeister proxy check-url <url>|default  where to check the exit IP and country (/cdn-cgi/trace format)
agentmeister proxy probe-url <url>|default  how mihomo checks that servers are alive (204 or 200 response)
agentmeister proxy import          subscriptions from Clash Verge, Mihomo Party, FlClash and ClashX Meta on
                                  this Mac. Instead of a link, setup and add take client:<id>, a path to a
                                  subscription file or the vless://, hysteria2://, trojan://… links themselves
agentmeister proxy test --strict   check strict mode from inside a strict sandbox: direct exit, DNS,
                                  the exit via proxy and ssh via SOCKS
agentmeister proxy servers [<name>] the subscription's servers, whether they're alive, and latency
agentmeister proxy chain [<name> <via>|-]
                                  a chain: subscription <name> goes out through the servers of <via>, e.g. a
                                  residential proxy (proxy add res --upstream …) through a VPS. "-" removes it
agentmeister proxy pin [<name>] <server>|-
                                  keep the exit (and IP) on one server while it answers and exits in the
                                  right country, "-" unpins. The cascade takes the pinned server of the
                                  first subscription in its queue. Without arguments, lists the pins
agentmeister proxy strict [on|off]
                                  strict mode for every proxied Claude Code session, like -x --strict: no
                                  direct network except localhost and no system DNS. ssh, scp, sftp and git
                                  over ssh go through mihomo, the local network by IP stays reachable directly
agentmeister proxy shield [on|off] [--gui]
                                  Claude shield for the whole Mac: a PF filter lets Claude addresses through
                                  only over a VPN tunnel, for Claude Desktop and browsers too. Asks for the
                                  administrator password, with --gui in a macOS window. Proxied sessions
                                  aren't affected
agentmeister proxy timezone [auto|off|<zone>]
                                  time zone of sessions: auto from the exit country (default),
                                  off keeps the Mac's, or your own, e.g. Asia/Almaty
agentmeister proxy locale [auto|off|<locale>]
                                  language of sessions (LANG, LC_ALL): auto from the exit country
                                  (default), off keeps the Mac's, or your own, e.g. en_US.UTF-8
agentmeister proxy run [--via <name>] -- <cmd>
                                  run a command with network access only through mihomo
agentmeister proxy hold [--via <name>]
                                  keep mihomo running while stdin stays open (the app's browser without sessions)

With -x, Claude Code reaches the Anthropic API through mihomo. If the proxy drops, requests fail.
Regular SSH and local services stay reachable. Outside HTTP and HTTPS on ports 80 and 443 need the proxy.
With --strict there's no direct network at all: only localhost and mihomo, the proxy server resolves names.
Codex with -x and proxy run keeps a strict mode with access to the mihomo port and the ssh-agent socket.
You need mihomo: brew install mihomo.
It listens on 127.0.0.1:{port}, starts with the first such session and stops after the last one.
mihomo reaches the server over Wi-Fi or Ethernet, bypassing the TUN of Happ and other VPNs, so you can
turn Happ on and off during a session. If there are no live servers, connections are refused, not sent direct."""


def recheck_provider(sub):
    """Проверить живость серверов подписки сейчас, не дожидаясь проверки mihomo раз в 5 минут."""
    provider = "vps" if sub == MAIN else sub
    mihomo_api(f"/providers/proxies/{urllib.parse.quote(provider, safe='')}/healthcheck", timeout=12)


def import_cmd():
    """agentmeister proxy import: подписки из Clash Verge, Mihomo Party, FlClash и ClashX Meta на этом Mac."""
    found = local_profiles()
    if not found:
        print(tr("Профилей Clash Verge, Mihomo Party, FlClash и ClashX Meta на этом Mac нет. Подписку можно дать "
                 "ссылкой https://, файлом (proxy add <имя> ~/путь.yaml) или ссылками vless://.",
                 "No Clash Verge, Mihomo Party, FlClash or ClashX Meta profiles on this Mac. A subscription can be a "
                 "https:// link, a file (proxy add <name> ~/path.yaml) or vless:// links."))
        return 0
    for p in found:
        kind = tr("ссылка, будет обновляться", "link, stays updated") if not p["source"].startswith(FILE) \
            else tr("файл", "file")
        print(f"  client:{p['id']:<12} {p['app']} · {p['name']} ({kind})")
    first = found[0]["id"]
    print(tr(f"Основная: agentmeister proxy setup client:{first}, еще одна: agentmeister proxy add <имя> client:{first}",
             f"Main: agentmeister proxy setup client:{first}, another one: agentmeister proxy add <name> client:{first}"))
    return 0


def chain_cmd(rest):
    """agentmeister proxy chain <подписка> <через>|-: подписка выходит в сеть через серверы другой подписки, например
    резидентный прокси через VPS. mihomo перезапускается, выход проверяется, при ошибке все возвращается назад."""
    extras = extra_subs()
    if not rest:
        chains = {n: v["via"] for n, v in extras.items() if (v or {}).get("via")}
        if not chains:
            print(tr("Цепочек нет: каждая подписка выходит в сеть сама.", "No chains: every subscription goes out on its own."))
        for n, via in chains.items():
            print(f"⛓ {n}: {tr('через', 'through')} {via}")
        return 0
    if in_session():
        print(f"{WARN} {in_session_note()}: agentmeister proxy chain")
        return 1
    name, via = rest
    if name not in extras:
        print(f"{BAD} " + tr(f"цепочку можно задать только дополнительной подписке, есть {', '.join(extras) or 'только main'}",
                             f"only an extra subscription can be chained, available: {', '.join(extras) or 'main only'}"),
              file=sys.stderr)
        return 2
    if via != "-":
        problem = None
        if via == name:
            problem = tr("подписка не может идти через саму себя", "a subscription can't go through itself")
        elif via != MAIN and via not in extras:
            problem = tr(f"нет подписки {via}", f"no subscription {via}")
        elif via != MAIN and (extras[via] or {}).get("via"):
            problem = tr(f"{via} сама идет через {extras[via]['via']}: цепочка бывает в одно звено",
                         f"{via} itself goes through {extras[via]['via']}: a chain has one link")
        elif any((v or {}).get("via") == name for v in extras.values()):
            problem = tr(f"через {name} уже идет другая подписка: цепочка бывает в одно звено",
                         f"another subscription already goes through {name}: a chain has one link")
        if problem:
            print(f"{BAD} {problem}", file=sys.stderr)
            return 2
    with locked():
        if name in held_subs():
            print(f"{WARN} " + tr(f"через {name} идут сессии. Закрой их и повтори.",
                                  f"sessions are running through {name}. Close them and try again."))
            return 1
        running = bool(read_pid() and listening(port()))
        previous = snapshot((CONFIG, subs_meta()))
        verified = False
        try:
            data = read_subs()
            entry = dict(data.get(name) or {})
            if via == "-":
                entry.pop("via", None)
            else:
                entry["via"] = via
            data[name] = entry
            save_subs(place_main_port(data))
            rerender()
            if via != "-" or running:
                restart_mihomo() if running else start(strict=False)
                _, got = check_exit(name)
                if not got:
                    raise ProxyError(tr(f"через {name} не подключиться", f"couldn't connect through {name}"))
                want = (entry.get("country") or "").upper()
                if want and (got[1] or "").upper() != want:
                    raise ProxyError(tr(f"через {name} выход {fmt(got)}, а нужен {want}",
                                        f"the exit via {name} is {fmt(got)}, but {want} is required"))
                print(f"{OK} " + tr(f"выход через {name}: {fmt(got)}", f"exit via {name}: {fmt(got)}"))
            verified = True
        except (OSError, ProxyError) as error:
            print(f"{BAD} {error}")
            return 1
        finally:
            if not verified:
                restore(previous)
            try:
                if running and not verified:
                    restart_mihomo()
                elif not running and not holders():
                    stop()
            except (OSError, ProxyError) as error:
                print(f"{WARN} " + tr(f"mihomo после отката: {error}", f"mihomo after the rollback: {error}"))
            if running:
                ensure_watch()
    print(f"{OK} " + (tr(f"{name} выходит в сеть сама", f"{name} goes out on its own") if via == "-" else
                      tr(f"{name} выходит в сеть через серверы {via}", f"{name} goes out through the servers of {via}")))
    return 0


def servers_cmd(sub):
    """agentmeister proxy servers [<подписка>]: серверы подписки, живость, задержка и закрепленный."""
    if sub not in sub_names():
        print(f"{BAD} " + tr(f"нет подписки {sub}: agentmeister proxy list", f"no subscription {sub}: agentmeister proxy list"),
              file=sys.stderr)
        return 2
    pinned = read_pins().get(sub)
    for n in server_names(sub):
        mark = "📌 " if n["name"] == pinned else "   "
        state = "" if n["alive"] is None else (f"  {n['delay']} ms" if n["delay"] else "") if n["alive"] else \
            tr("  не отвечает", "  not answering")
        print(f"{mark}{n['name']}{state}")
    return 0


def pin_cmd(rest):
    """agentmeister proxy pin [<подписка>] <сервер>|-: держать выход на одном сервере, пока он отвечает."""
    if not rest:
        pins = read_pins()
        if not pins:
            print(tr("Закрепленных серверов нет: выход выбирает fallback, IP может меняться.",
                     "No pinned servers: fallback picks the exit, the IP may change."))
        for sub, node in pins.items():
            print(f"📌 {sub}: {node}")
        return 0
    if in_session():
        print(f"{WARN} {in_session_note()}: agentmeister proxy pin")
        return 1
    sub, node = (rest[0], rest[1]) if len(rest) == 2 else (MAIN, rest[0])
    if sub not in sub_names():
        print(f"{BAD} " + tr(f"нет подписки {sub}: agentmeister proxy list", f"no subscription {sub}: agentmeister proxy list"),
              file=sys.stderr)
        return 2
    pins = read_pins()
    if node == "-":
        pins.pop(sub, None)
        write_pins(pins)
        print(f"{OK} " + tr(f"{sub}: сервер не закреплен, выход снова выбирает fallback",
                            f"{sub}: no pinned server, fallback picks the exit again"))
        return 0
    names = [n["name"] for n in server_names(sub)]
    if names and node not in names:
        print(f"{BAD} " + tr(f"в подписке {sub} нет сервера {node}: agentmeister proxy servers {sub}",
                             f"subscription {sub} has no server {node}: agentmeister proxy servers {sub}"), file=sys.stderr)
        return 2
    pins[sub] = node
    write_pins(pins)
    print(f"{OK} " + tr(f"{sub}: выход через {node}, пока он отвечает и выходит в нужной стране. Если перестанет, "
                        "сессии уйдут на запасные серверы и вернутся, когда он оживет",
                        f"{sub}: exit through {node} while it answers and exits in the right country. If it stops, "
                        "sessions move to the backup servers and come back when it's alive again"))
    if not (read_pid() and listening(port())):
        print(tr("mihomo сейчас не запущен: закрепление включится с первой сессией через proxy.",
                 "mihomo isn't running now: the pin applies with the first proxied session."))
    return 0


def strict_test():
    """agentmeister proxy test --strict: проверки изнутри настоящей строгой песочницы Claude Code."""
    if in_session():
        print(f"{WARN} " + tr("вложенную песочницу macOS не дает: запусти agentmeister proxy test --strict в обычном терминале "
                              "или кнопкой в Настройках", "macOS doesn't allow a nested sandbox: run agentmeister proxy test "
                              "--strict in a normal terminal or with the button in Settings"))
        return 1
    if not configured():
        print(f"{WARN} " + tr("proxy не настроен: agentmeister proxy setup", "the proxy isn't set up: agentmeister proxy setup"))
        return 1
    os.environ["AGENTMEISTER_CHECK_URL"] = check_url()
    return run([sys.executable, STRICT_PROBE], claude=True, strict=True)


def save_switches(**values):
    """Поменять выключатели защиты. Из сессии через proxy файл закрыт: сказать об этом и вернуть False."""
    try:
        mnrhlib.write_switches(**values)
        return True
    except mnrhlib.SwitchesClosed as e:
        print(f"{BAD} {e}", file=sys.stderr)
        return False


def strict_cmd(value):
    """agentmeister proxy strict [on|off]: строгий режим для всех Claude-сессий через proxy."""
    if value is not None:
        if value not in ("on", "off"):
            print(f"{BAD} " + tr("нужен on или off", "use on or off"), file=sys.stderr)
            return 2
        if not save_switches(proxy_strict="on" if value == "on" else None):
            return 1
    if strict_setting():
        print(f"{OK} " + tr("строгий режим: все сессии Claude Code через proxy без прямой сети и DNS",
                            "strict mode: every proxied Claude Code session has no direct network or DNS"))
    else:
        print(f"{OK} " + tr("строгий режим: только у сессий с --strict", "strict mode: only for sessions started with --strict"))
    if value is not None:
        print(tr("Уже открытые сессии остаются как были, новый режим действует в следующих.",
                 "Sessions already open stay as they are, new ones get this mode."))
    return 0


def timezone_cmd(value):
    """agentmeister proxy timezone [auto|off|<пояс>]: без аргумента показать, с аргументом сохранить."""
    changed = value is not None
    if changed:
        if value not in ("auto", "off") and not valid_zone(value):
            print(f"{BAD} " + tr(f"нет такого часового пояса: {value}. Нужен auto, off или пояс вроде Asia/Almaty",
                                 f"no such time zone: {value}. Use auto, off or a zone like Asia/Almaty"), file=sys.stderr)
            return 2
        mnrhlib.write_config(proxy_timezone=None if value == "auto" else value)
    value = timezone_setting()
    if value == "off":
        print(f"{OK} " + tr("часовой пояс сессий через proxy: как у Mac", "time zone of proxied sessions: same as the Mac"))
    elif value == "auto":
        zone = country_zone(read_exit().get("loc"))
        print(f"{OK} " + tr("часовой пояс сессий через proxy: по стране выхода", "time zone of proxied sessions: from the exit country")
              + (f" ({zone})" if zone else ""))
    else:
        print(f"{OK} " + tr(f"часовой пояс сессий через proxy: {value}", f"time zone of proxied sessions: {value}"))
    if changed:
        print(tr("Уже открытые сессии сохраняют прежний пояс, новый действует в следующих.",
                 "Sessions already open keep their time zone, new ones get this one."))
    return 0


def locale_cmd(value):
    """agentmeister proxy locale [auto|off|<локаль>]: без аргумента показать, с аргументом сохранить."""
    changed = value is not None
    if changed:
        if value not in ("auto", "off") and not valid_locale(value):
            print(f"{BAD} " + tr(f"нет такой локали: {value}. Нужен auto, off или локаль вроде en_US.UTF-8 (ls {LOCALES})",
                                 f"no such locale: {value}. Use auto, off or a locale like en_US.UTF-8 (ls {LOCALES})"),
                  file=sys.stderr)
            return 2
        mnrhlib.write_config(proxy_locale=None if value == "auto" else value)
    value = locale_setting()
    if value == "off":
        print(f"{OK} " + tr("язык сессий через proxy: как у Mac", "language of proxied sessions: same as the Mac"))
    elif value == "auto":
        name = country_locale(read_exit().get("loc"))
        print(f"{OK} " + tr("язык сессий через proxy: по стране выхода", "language of proxied sessions: from the exit country")
              + (f" ({name})" if name else ""))
    else:
        print(f"{OK} " + tr(f"язык сессий через proxy: {value}", f"language of proxied sessions: {value}"))
    if changed:
        print(tr("Уже открытые сессии сохраняют прежний язык, новый действует в следующих.",
                 "Sessions already open keep their language, new ones get this one."))
    return 0


def hold_cmd(rest):
    """agentmeister proxy hold [--via <подписка>]: поднять mihomo и держать его, пока открыт stdin. Так браузер
    приложения ходит через proxy и без единой сессии: приложение держит stdin этой команды, пока окно открыто,
    и закрывает его (или он закрывается сам, если приложение упало), тогда mihomo уходит вместе с последней сессией."""
    via = None
    while rest:
        flag = rest.pop(0)
        if flag == "--via" and rest:
            via = rest.pop(0)
        elif flag.startswith("--via="):
            via = flag.partition("=")[2]
        else:
            print(tr("agentmeister proxy hold [--via <подписка>]", "agentmeister proxy hold [--via <subscription>]"),
                  file=sys.stderr)
            return 2
    # cat ждет конца stdin: ничего не печатает и выходит, когда держатель его закрыл
    return run(["/bin/cat"], claude=False, sandbox=False, sub=via, hold=True)


def usage():
    return tr(USAGE, USAGE_EN).format(port=port())


def main(argv):
    cmd = argv[0] if argv else "status"
    rest = argv[1:]
    if cmd in ("-h", "--help", "help"):
        print(usage())
        return 0
    if cmd == "status":
        return status()
    if cmd == "test" and rest == ["--strict"]:
        return strict_test()
    if cmd == "test":
        return status(test=True)
    if cmd == "setup":
        return setup(rest)
    if cmd == "remove":
        return remove_sub(rest[0]) if rest else remove()
    if cmd == "add":
        return add_sub(rest)
    if cmd == "country":
        return country_cmd(rest)
    if cmd == "edit":
        return edit_sub(rest)
    if cmd == "list":
        return list_subs()
    if cmd == "names":
        # для cli.sh и меню: имена подписок, по одному в строке
        print("\n".join(sub_names()) if configured() else "")
        return 0
    if cmd == "update":
        return update()
    if cmd in ("check-url", "probe-url") and len(rest) == 1:
        key = {"check-url": "proxy_check_url", "probe-url": "proxy_probe_url"}[cmd]
        value = rest[0].strip()
        if value != "default" and not re.match(r"^https?://\S+$", value):
            print(f"{BAD} " + tr("нужен адрес https://… или default", "you need an https://… address or default"),
                  file=sys.stderr)
            return 2
        if not save_switches(**{key: None if value == "default" else value}):
            return 1
        print(tr(f"{OK} проверка выхода: {check_url()}\n{OK} проверка серверов: {probe_url()}",
                 f"{OK} exit check: {check_url()}\n{OK} server check: {probe_url()}")
              + (tr("\nНовый адрес проверки серверов mihomo возьмет после agentmeister proxy restart.",
                    "\nmihomo picks up the new server check address after agentmeister proxy restart.")
                 if cmd == "probe-url" else ""))
        return 0
    if cmd == "import" and not rest:
        return import_cmd()
    if cmd == "chain" and len(rest) in (0, 2):
        return chain_cmd(rest)
    if cmd == "servers" and len(rest) <= 1:
        return servers_cmd(rest[0] if rest else MAIN)
    if cmd == "pin" and len(rest) <= 2:
        return pin_cmd(rest)
    if cmd == "strict" and len(rest) <= 1:
        return strict_cmd(rest[0].strip() if rest else None)
    if cmd == "shield":
        import proxy_shield
        return proxy_shield.main(rest, sandboxed=in_session())
    if cmd == "timezone" and len(rest) <= 1:
        return timezone_cmd(rest[0].strip() if rest else None)
    if cmd == "locale" and len(rest) <= 1:
        return locale_cmd(rest[0].strip() if rest else None)
    if cmd == "restart":
        return restart_cmd()
    if cmd == "watch":
        watch()
        return 0
    if cmd == "hold":
        return hold_cmd(rest)
    if cmd == "run":
        claude, sandbox, via, strict, unix_dirs = False, True, None, None, []
        while rest[:1] and rest[0] in ("--claude", "--no-sandbox", "--via", "--strict", "--no-strict", "--unix-dir") \
                or rest[:1] and rest[0].startswith("--via="):
            flag = rest.pop(0)
            if flag == "--unix-dir":
                if rest:
                    unix_dirs.append(rest.pop(0))
            elif flag == "--claude":
                claude = True
            elif flag in ("--strict", "--no-strict"):
                strict = flag == "--strict"
            elif flag == "--no-sandbox":
                sandbox = False
            elif flag == "--via":
                via = rest.pop(0) if rest else ""
            else:
                via = flag.partition("=")[2]
        return run(rest[1:] if rest[:1] == ["--"] else rest, claude=claude, sandbox=sandbox, sub=via, strict=strict,
                   unix_dirs=unix_dirs)
    if cmd == "configured":
        return 0 if configured() and mihomo_bin() else 1
    if cmd == "remember":
        target = None
        if "--agent" in rest:
            i = rest.index("--agent")
            target = rest[i + 1] if i + 1 < len(rest) else ""
            rest = rest[:i] + rest[i + 2:]
        return remember(rest[0] if rest else "", target)
    if cmd == "last":
        print(last())
        return 0
    print(tr(f"agentmeister proxy: не знаю «{cmd}»", f'agentmeister proxy: unknown command "{cmd}"') + f"\n\n{usage()}",
          file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
