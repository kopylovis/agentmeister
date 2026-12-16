"""agentmeister proxy shield: адреса Claude доступны этому Mac только через туннель VPN.

Песочница proxy держит сессии agentmeister, а Claude Desktop, claude.ai в обычном браузере и claude из простого
терминала идут мимо нее. Щит закрывает им прямой путь фильтром PF: на адреса Anthropic пакеты выходят только через
интерфейс туннеля, на остальных получают отказ. Сессиям через proxy он не мешает: mihomo ходит к своему серверу.

PF управляет только root. Окно пароля один раз ставит короткий скрипт и задание launchd. Раз в минуту скрипт
загружает правила в свой якорь, держит PF включенным и проверяет блокировку. Список сетей постоянный, из
документации Anthropic, поэтому DNS скрипту не нужен. Файлы принадлежат root, содержимое уходит в команду установки
целиком: временного файла, который сессия могла бы подменить до ввода пароля, нет.

Проверка не трогает серверы Anthropic. В таблице есть адрес из сети для документации (RFC 5737), скрипт
подключается к нему мимо туннеля и смотрит, вырос ли счетчик блокировок в ядре.
"""
import base64
import json
import os
import plistlib
import shlex
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import BAD, OK, WARN, tr  # noqa: E402

LABEL = "com.agentmeister.shield"
SCRIPT = f"/Library/PrivilegedHelperTools/{LABEL}"
PLIST = f"/Library/LaunchDaemons/{LABEL}.plist"
STATE = f"/var/run/{LABEL}.json"
TOKEN = f"/var/run/{LABEL}.token"
# com.apple/* уже вызывается из главного набора правил macOS: /etc/pf.conf менять не нужно
ANCHOR = "com.apple/agentmeister.shield"
TABLE = "agentmeister_claude"
# Входящие адреса Claude API, Console и claude.ai: https://platform.claude.com/docs/en/api/ip-addresses
NETS = ("160.79.104.0/23", "153.61.224.0/22", "2607:6bc0::/48")
PROBE = "192.0.2.1"
TUNNELS = tuple(f"utun{i}" for i in range(32)) + tuple(f"{n}{i}" for n in ("ipsec", "ppp", "tun") for i in range(4))
INTERVAL = 60
STALE = 200  # скрипт молчит дольше трех запусков подряд


def rules():
    """no state: состояние PF не привязано к интерфейсу, и соединение, открытое через туннель, после его обрыва
    ушло бы через Wi-Fi. Без состояния проверяется каждый пакет."""
    return (f"table <{TABLE}> persist {{ {', '.join(NETS + (PROBE,))} }}\n"
            f"pass out quick on {{ {', '.join(TUNNELS)} }} to <{TABLE}> no state\n"
            f"block return out quick to <{TABLE}>\n")


def script(path="/usr/bin:/bin:/usr/sbin:/sbin", state=STATE, token=TOKEN):
    """Что launchd запускает от root. Аргументы меняют только тесты."""
    kill = "\n".join(f"  pfctl -k {'::/0' if ':' in net else '0.0.0.0/0'} -k {net} >/dev/null 2>&1" for net in NETS)
    return f"""#!/bin/sh
# agentmeister proxy shield: Claude addresses only through a VPN tunnel. Remove: agentmeister proxy shield off
PATH={path}
export PATH
umask 022

loaded() {{ pfctl -a {ANCHOR} -s rules 2>/dev/null | grep -q '^block return out quick'; }}
enabled() {{ pfctl -s info 2>/dev/null | grep -q 'Status: Enabled'; }}
# packets stopped by the block rule, counted by the kernel
packets() {{
  pfctl -a {ANCHOR} -vvs rules 2>/dev/null | awk '
    /^@/ {{ inside = /block/ }}
    inside {{ for (i = 1; i < NF; i++) if ($i == "Packets:") {{ print $(i + 1); exit }} }}'
}}

fresh=1
loaded && fresh=0
pfctl -a {ANCHOR} -f - >/dev/null 2>&1 <<'RULES'
{rules()}RULES
if [ "$fresh" = 1 ]; then
  # connections opened before the shield must not outlive it
{kill}
fi
if ! enabled || [ ! -s {token} ]; then
  # -E counts references: turning the shield off leaves PF on for whoever else needs it
  pfctl -E 2>&1 | awk '/Token/ {{ print $NF }}' > {token}
fi

probe=offline
for dev in $(ifconfig -l); do
  case $dev in en*) ;; *) continue ;; esac
  ipconfig getifaddr "$dev" >/dev/null 2>&1 || continue
  route -n get -ifscope "$dev" default >/dev/null 2>&1 || continue
  before=$(packets)
  nc -z -n -b "$dev" -G 1 -w 1 {PROBE} 443 >/dev/null 2>&1
  after=$(packets)
  probe=open
  [ -n "$before" ] && [ -n "$after" ] && [ "$after" -gt "$before" ] && probe=blocked
  break
done

loaded && l=true || l=false
enabled && e=true || e=false
printf '{{"time": %s, "loaded": %s, "enabled": %s, "probe": "%s"}}\\n' "$(date +%s)" $l $e $probe > {state}.new &&
  mv -f {state}.new {state}
[ $l = true ] && [ $e = true ]
"""


def plist():
    return plistlib.dumps({"Label": LABEL, "ProgramArguments": [SCRIPT], "RunAtLoad": True,
                           "StartInterval": INTERVAL}).decode()


def unload_lines():
    """Снять задание и дождаться, пока launchd его отпустит: иначе bootstrap сразу после bootout не проходит, а
    идущий скрипт вернул бы правила после их удаления."""
    return [f"launchctl bootout system/{LABEL} 2>/dev/null",
            f"i=0; while launchctl print system/{LABEL} >/dev/null 2>&1 && [ $i -lt 50 ]; do sleep 0.2; i=$((i+1)); done"]


def remove_lines():
    return unload_lines() + [
        f"rm -f {PLIST} {SCRIPT}",
        f"pfctl -a {ANCHOR} -F all >/dev/null 2>&1",
        f"if [ -s {TOKEN} ]; then pfctl -X \"$(cat {TOKEN})\" >/dev/null 2>&1; fi",
        f"rm -f {TOKEN} {STATE} {STATE}.new",
        f"if pfctl -a {ANCHOR} -s rules 2>/dev/null | grep -q '^block'; then echo 'PF rules are still loaded' >&2; exit 1; fi"]


def root_script(on):
    """Команды для root одним текстом для /bin/sh."""
    head = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "umask 022"]
    if not on:
        return "\n".join(head + remove_lines()) + "\n"

    def put(text, path, mode):
        data = base64.b64encode(text.encode()).decode()
        return (f"rm -f {path} && echo {data} | base64 -D > {path} && chown root:wheel {path} && "
                f"chmod {mode} {path} || exit 1")

    return "\n".join(head + unload_lines() + [
        "undo() {"] + ["  " + line for line in remove_lines()] + ["}",
        f"mkdir -p {os.path.dirname(SCRIPT)}",
        put(script(), SCRIPT, "755"),
        put(plist(), PLIST, "644"),
        # первый запуск здесь, а не в launchd: если PF не принял правила, ничего не остается
        f"if ! {SCRIPT}; then undo; echo 'PF did not accept the rules' >&2; exit 1; fi",
        f"launchctl enable system/{LABEL}",
        f"if ! launchctl bootstrap system {PLIST}; then undo; echo 'launchd did not start the job' >&2; exit 1; fi"]) + "\n"


def applescript(text):
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


def root_command(on, gui):
    """sudo в терминале или, с gui, окно пароля macOS: у команд приложения терминала нет."""
    text = root_script(on)
    if not gui:
        return ["sudo", "/bin/sh", "-c", text]
    prompt = tr("Agentmeister ставит фильтр, который пускает к адресам Claude только через VPN.",
                "Agentmeister is installing a filter that lets Claude addresses through only over a VPN.") if on else \
        tr("Agentmeister убирает фильтр адресов Claude.", "Agentmeister is removing the filter for Claude addresses.")
    return ["/usr/bin/osascript", "-e",
            f"do shell script {applescript('/bin/sh -c ' + shlex.quote(text))} with prompt {applescript(prompt)} "
            "with administrator privileges without altering line endings"]


def read(path):
    try:
        with open(path) as f:
            return f.read()
    except (OSError, UnicodeDecodeError):
        return None


def status(now=None):
    """{"on", "ok", "problem", "time"}. problem: outdated (скрипт от другой версии), stale (скрипт молчит), off (правил нет
    или PF выключен), open (пакет мимо туннеля не остановлен). offline не проблема: проверять не через что."""
    installed = read(SCRIPT)
    if installed is None and not os.path.exists(PLIST):
        return {"on": False, "ok": False, "problem": None, "time": None}
    try:
        data = json.loads(read(STATE) or "")
        at = int(data["time"])
    except (ValueError, KeyError, TypeError):
        data, at = {}, None
    now = time.time() if now is None else now
    if at is None or now - at > STALE:
        problem = "stale"
    elif data.get("loaded") is not True or data.get("enabled") is not True:
        problem = "off"
    elif data.get("probe") not in ("blocked", "offline"):
        problem = "open"
    elif installed != script() or read(PLIST) != plist():
        problem = "outdated"
    else:
        problem = None
    return {"on": True, "ok": problem is None, "problem": problem, "time": at}


def describe(info):
    """Строка для терминала и doctor."""
    if not info["on"]:
        return tr("щит Claude выключен: программы вне сессий через proxy могут выйти к Claude напрямую",
                  "Claude shield is off: programs outside proxied sessions can reach Claude directly")
    return {
        None: tr("щит Claude работает: адреса Claude открыты только через туннель VPN",
                 "Claude shield works: Claude addresses are open only through a VPN tunnel"),
        "stale": tr("щит Claude давно не отвечал. Проверь, не выключен ли он в Системных настройках, Объекты входа, "
                    "и включи заново: agentmeister proxy shield on",
                    "Claude shield hasn't answered for a while. Check that it isn't turned off in System Settings, Login "
                    "Items, and turn it on again: agentmeister proxy shield on"),
        "off": tr("щит Claude установлен, но PF его правил не держит: agentmeister proxy shield on",
                  "Claude shield is installed, but PF doesn't hold its rules: agentmeister proxy shield on"),
        "open": tr("щит Claude не остановил проверочное подключение мимо VPN: agentmeister proxy shield on",
                   "Claude shield didn't stop the test connection around the VPN: agentmeister proxy shield on"),
        "outdated": tr("щит Claude от другой версии Agentmeister, обнови: agentmeister proxy shield on",
                       "Claude shield is from another Agentmeister version, update it: agentmeister proxy shield on"),
    }[info["problem"]]


def switch(on, gui=False):
    if not on and not status()["on"]:
        print(f"{OK} " + describe(status()))
        return 0
    if not gui:
        print(tr("sudo спросит пароль: правила PF меняет только root", "sudo will ask for your password: only root changes PF rules"))
    r = subprocess.run(root_command(on, gui), stdout=subprocess.PIPE if gui else None,
                       stderr=subprocess.PIPE if gui else None, text=True)
    if r.returncode:
        error = (r.stderr or "").strip()
        # osascript: -128, когда в окне пароля нажали "Отменить"
        print(f"{BAD} " + (tr("отменено, ничего не изменилось", "canceled, nothing changed") if "-128" in error else
                           tr("не получилось", "it didn't work") + (f": {error}" if error else "")), file=sys.stderr)
        return 1
    info = status()
    if on:
        print(f"{OK if info['ok'] else WARN} " + describe(info))
        print(tr("Claude Desktop, claude.ai в браузере и сессии напрямую теперь работают только с включенным VPN в режиме "
                 "TUN. Сессии через proxy идут как раньше.",
                 "Claude Desktop, claude.ai in a browser and direct sessions now work only with a VPN on in TUN mode. "
                 "Proxied sessions work as before."))
        return 0 if info["ok"] else 1
    print(f"{OK} " + describe(info))
    return 0


def main(args, sandboxed=False):
    """agentmeister proxy shield [on|off] [--gui], --json отдает состояние приложению"""
    if args == ["--json"]:
        print(json.dumps(status()))
        return 0
    gui = "--gui" in args
    args = [a for a in args if a != "--gui"]
    if args not in ([], ["on"], ["off"]):
        print(f"{BAD} " + tr("нужен on или off", "use on or off"), file=sys.stderr)
        return 2
    if not args:
        info = status()
        print(f"{OK if info['ok'] or not info['on'] else WARN} " + describe(info))
        return 0 if info["ok"] or not info["on"] else 1
    if sandboxed:
        print(f"{WARN} " + tr("из сессии через proxy это не сделать, выполни в обычном терминале или в Настройках: ",
                              "you can't do this from a proxied session, run it in a regular terminal or use Settings: ")
              + f"agentmeister proxy shield {args[0]}", file=sys.stderr)
        return 1
    return switch(args[0] == "on", gui)
