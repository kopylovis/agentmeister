"""Обновить Claude Code, Codex, Antigravity CLI (agy) или ori (Ori Code) тем способом, каким агент установлен.

Из Homebrew агент обновляет brew upgrade (claude update и codex update там ничего не ставят, а только
советуют brew). Из официального установщика, npm и других способов агент обновляет себя сам.
Способ определяется по настоящему пути бинарника, как в app-state.

agentmeister agent-update claude|codex|agy|ori   обновить и сказать, с какой версии на какую
agentmeister agent-update --print claude  только показать команду
agentmeister agent-update --check claude  JSON с текущей и последней версией, ничего не ставит
agentmeister agent-update --channel claude [stable|latest]  канал обновлений Claude Code: показать или сменить

Маршрут обновлений из настроек (agentmeister proxy remember vps:kz --agent updates) действует и здесь.
"""
import hashlib
import json
import os
import shutil
import subprocess
import sys
import time
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import CACHE_HOME, LOCAL_CLI, app_dir, tr  # noqa: E402

# Ход обновления для приложения: agent-update/<агент>.json. Приложение раз в секунду читает его и размер файла,
# который скачивает Homebrew, и показывает прогресс. Вывод команды оно получает только в конце.
STATUS_DIR = os.path.join(app_dir(CACHE_HOME), "app", "agent-update")

AGENTS = ("claude", "codex", "agy", "ori")
# ori без спроса не шлет телеметрию и не проверяет обновления сам: это делает agentmeister
ORI_ENV = {"ORI_TELEMETRY": "0", "ORI_NO_UPDATE_CHECK": "1"}
# откуда брать последнюю версию у установки не из Homebrew
NPM = {"claude": "@anthropic-ai/claude-code", "codex": "@openai/codex"}
BREW_PATHS = ("/opt/homebrew/bin/brew", "/usr/local/bin/brew")


# Обертки, которые сами ищут агента дальше по PATH: по метке в тексте скрипта. Обертки pnpm, nix и старый
# ~/.claude/local/claude это и есть установленный агент, их не пропускаем.
SHIM_MARKS = (b"promptsill",)


def is_shim(path):
    """Известная обертка-скрипт перед настоящим агентом, например codex от promptsill в ~/.local/bin."""
    real = os.path.realpath(path)
    try:
        with open(real, "rb") as f:
            head = f.read(65536)
    except OSError:
        return False
    return head[:2] == b"#!" and any(mark in head for mark in SHIM_MARKS)


def binary_path(agent):
    """Бинарник агента из PATH, обертки пропускаются, если дальше по PATH есть сам агент. Claude Code можно
    подменить через MNRH_CLAUDE_BIN, как во всем agentmeister."""
    name = os.environ.get("MNRH_CLAUDE_BIN", "claude") if agent == "claude" else agent
    if os.sep in name:
        return name if os.access(name, os.X_OK) else None
    found, seen = [], set()
    for directory in os.get_exec_path():
        candidate = os.path.join(directory or ".", name)
        real = os.path.realpath(candidate)
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK) and real not in seen:
            seen.add(real)
            found.append(candidate)
    return next((c for c in found if not is_shim(c)), found[0] if found else None)


# пакеты Homebrew самих агентов; mise или volta из Homebrew, через которые агент поставлен, агентом не считаются
BREW_TOKENS = {"claude": ("claude-code",), "codex": ("codex",), "agy": ("antigravity-cli",), "ori": ("ori",)}


def brew_package(real, agent=None):
    """(имя, cask ли) пакета Homebrew по настоящему пути бинарника, иначе None. С agent только пакет этого агента."""
    parts = real.split(os.sep)
    for marker, cask in (("Caskroom", True), ("Cellar", False)):
        if marker in parts:
            index = parts.index(marker)
            if index + 1 < len(parts) and parts[index + 1]:
                name = parts[index + 1]
                if agent and not any(name == t or name.startswith(t + "@") for t in BREW_TOKENS.get(agent, ())):
                    return None
                return name, cask
    return None


def installed_via(agent, path):
    """homebrew, installer (официальный установщик Claude Code, agy или ori в ~/.local), npm или other."""
    real = os.path.realpath(path)
    if brew_package(real, agent):
        return "homebrew"
    if "node_modules" in real.split(os.sep):
        return "npm"
    if agent in ("claude", "agy", "ori") and "/.local/" in real:
        return "installer"
    return "other"


def nested_sandbox_ok():
    """Можно ли поставить песочницу macOS: внутри sandbox-exec нельзя, и brew upgrade там падает."""
    try:
        return subprocess.run(["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)", "/usr/bin/true"],
                              capture_output=True, timeout=10).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return True


def brew():
    return shutil.which("brew") or next((p for p in BREW_PATHS if os.access(p, os.X_OK)), "brew")


def update_argv(agent, path=None):
    """Команда обновления. Без бинарника None."""
    path = path or binary_path(agent)
    if not path:
        return None
    package = brew_package(os.path.realpath(path), agent)
    if package:
        name, cask = package
        return [brew(), "upgrade"] + (["--cask"] if cask else []) + [name]
    return [path, "update"]


def write_status(agent, **fields):
    """Записать ход обновления; ошибка записи обновлению не мешает."""
    try:
        os.makedirs(STATUS_DIR, exist_ok=True)
        path = os.path.join(STATUS_DIR, agent + ".json")
        tmp = f"{path}.{os.getpid()}.tmp"
        with open(tmp, "w") as f:
            json.dump(dict(fields, agent=agent, pid=os.getpid()), f)
        os.replace(tmp, path)
    except OSError:
        pass


def cask_download(name):
    """(путь, размер) файла, который Homebrew скачает для cask: downloads/<sha256 адреса>--<имя файла> в его кеше.
    Размер по HEAD через тот же proxy. Чего не узнали, то None: прогресс тогда без процента."""
    try:
        out = subprocess.run([brew(), "info", "--json=v2", "--cask", name], capture_output=True, text=True, timeout=30).stdout
        url = json.loads(out)["casks"][0]["url"]
        cache = subprocess.run([brew(), "--cache"], capture_output=True, text=True, timeout=30).stdout.strip()
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, IndexError, TypeError):
        return None, None
    if not isinstance(url, str) or not url.startswith("http"):
        return None, None
    cache = cache or os.path.expanduser("~/Library/Caches/Homebrew")
    filename = os.path.basename(urllib.parse.urlparse(url).path) or "download"
    path = os.path.join(cache, "downloads", hashlib.sha256(url.encode()).hexdigest() + "--" + filename)
    size = None
    try:
        request = urllib.request.Request(url, method="HEAD", headers={"User-Agent": "agentmeister"})
        with urllib.request.urlopen(request, timeout=10) as response:
            length = response.headers.get("Content-Length")
            size = int(length) if length and length.isdigit() and int(length) > 0 else None
    except Exception:  # noqa: BLE001 — без размера прогресс просто без процента
        pass
    return path, size


def version(path, agent=None):
    """Версия бинарника. ori на --version отвечает JSON, а только номер печатает ori version --semver."""
    argv, env = [path, "--version"], None
    if agent == "ori" or (agent is None and os.path.basename(path) == "ori"):
        argv, env = [path, "version", "--semver"], dict(os.environ, **ORI_ENV)
    try:
        out = subprocess.run(argv, capture_output=True, text=True, timeout=20, env=env).stdout.split()
    except (OSError, subprocess.SubprocessError):
        return None
    return next((w for w in out if w[:1].isdigit()), None)


def update(agent):
    """Обновить агента, вывод команды идет как есть, в конце строка с итогом. Код выхода команды."""
    path = binary_path(agent)
    argv = update_argv(agent, path)
    if not argv:
        print(tr(f"{agent} не найден в PATH", f"{agent} isn't in PATH"), file=sys.stderr)
        return 127
    if os.path.basename(argv[0]) == "brew" and not nested_sandbox_ok():
        # внутри песочницы proxy-сессии brew не распакует архив: его песочница не встанет внутрь нашей
        command = "brew " + " ".join(argv[1:])
        print(tr(f"{agent}: brew upgrade не работает внутри песочницы proxy-сессии. Обнови снаружи: ⌘R во вкладке "
                 f"Agentmeister или {command} в обычном терминале",
                 f"{agent}: brew upgrade can't run inside a proxied session's sandbox. Update from outside: ⌘R in an "
                 f"Agentmeister tab or {command} in a regular terminal"), file=sys.stderr)
        return 1
    before = version(path, agent)
    started = time.time()
    command = " ".join([os.path.basename(argv[0])] + argv[1:])
    download = total = None
    if os.path.basename(argv[0]) == "brew" and "--cask" in argv:
        write_status(agent, phase="preparing", started=started, command=command)
        download, total = cask_download(argv[-1])
    write_status(agent, phase="running", started=started, command=command, download=download, total=total)
    print("$ " + " ".join(argv), flush=True)
    try:
        code = subprocess.run(argv, env=dict(os.environ, ORI_TELEMETRY="0") if agent == "ori" else None).returncode
    except OSError as e:
        print(tr(f"не запустил {argv[0]}: {e}", f"couldn't start {argv[0]}: {e}"), file=sys.stderr)
        write_status(agent, phase="failed", started=started, command=command, code=127)
        return 127
    after = version(binary_path(agent) or path, agent)
    if code != 0:
        line = tr(f"{agent}: обновление не прошло (код {code}), осталась {before or '?'}",
                  f"{agent}: update failed (exit {code}), still {before or '?'}")
    elif before and after and before != after:
        line = tr(f"{agent}: обновлен с {before} до {after}", f"{agent}: updated from {before} to {after}")
    else:
        line = tr(f"{agent}: последняя версия {after or before or '?'}", f"{agent}: up to date, {after or before or '?'}")
    print(line)
    write_status(agent, phase="done" if code == 0 else "failed", started=started, command=command, code=code, line=line)
    return code


def parse_version(text):
    """(числа версии, 1 у выпуска или 0 у предварительной), None без версии. "1.2.3-rc1" дает ((1, 2, 3), 0):
    предварительная версия младше выпуска с теми же числами. "2.1.325 (Claude Code)" дает ((2, 1, 325), 1)."""
    word = str(text or "").strip().split(",")[0].split()[0] if str(text or "").strip() else ""
    numbers, release = [], 1
    for piece in word.split("."):
        digits = ""
        for c in piece:
            if not c.isdigit():
                break
            digits += c
        if not digits:
            break
        numbers.append(int(digits))
        if digits != piece:  # -rc1, b4, -alpha: дальше уже не номер выпуска
            release = 0
            break
    return (tuple(numbers), release) if numbers else None


def fetch_json(url):
    # urllib берет HTTPS_PROXY из окружения, под agentmeister proxy run запрос идет через mihomo
    request = urllib.request.Request(url, headers={"Accept": "application/json", "User-Agent": "agentmeister"})
    with urllib.request.urlopen(request, timeout=15) as response:
        return json.loads(response.read(2_000_000))


def latest_version(agent, path):
    """Последняя версия там, откуда агент ставится: API Homebrew для cask и формул, иначе npm."""
    package = brew_package(os.path.realpath(path), agent)
    if package:
        name, cask = package
        if cask:
            return str(fetch_json(f"https://formulae.brew.sh/api/cask/{name}.json")["version"]).split(",")[0]
        return str(fetch_json(f"https://formulae.brew.sh/api/formula/{name}.json")["versions"]["stable"])
    if agent == "ori":
        return ori_latest(path)
    if agent == "agy":
        # у agy нет пакета npm: его установщик и cask Homebrew выходят одними версиями
        return str(fetch_json("https://formulae.brew.sh/api/cask/antigravity-cli.json")["version"]).split(",")[0]
    return str(fetch_json(f"https://registry.npmjs.org/{NPM[agent]}/{npm_channel(agent)}")["version"])


def ori_latest(path):
    """Последняя версия ori на его канале: ori update --check спрашивает сервер выпусков OpenRouter сам."""
    out = subprocess.run([path, "update", "--check", "--json"], capture_output=True, text=True, timeout=30,
                         env=dict(os.environ, **{"ORI_TELEMETRY": "0"})).stdout
    release = json.loads(out)["data"]["release"]
    # номер сборки после + не версия: 0.18.5+eeae653
    return str(release["latestVersion"]).split("+")[0]


def npm_channel(agent):
    """Метка npm, которую ставит само обновление: у Claude Code autoUpdatesChannel stable или latest."""
    if agent != "claude":
        return "latest"
    try:
        with open(os.path.join(os.path.expanduser("~"), ".claude", "settings.json")) as f:
            channel = json.load(f).get("autoUpdatesChannel")
    except (OSError, ValueError, AttributeError):
        return "latest"
    return "stable" if channel == "stable" else "latest"


# Каналы обновлений Claude Code: stable выходит примерно на неделю позже и без выпусков, в которых нашли серьезные
# ошибки, latest сразу. У Homebrew канал задает сам пакет, claude-code или claude-code@latest, и они конфликтуют:
# сменить канал можно только заменой пакета. У установщика и npm это autoUpdatesChannel в ~/.claude/settings.json.
CHANNELS = ("stable", "latest")
CLAUDE_CASKS = {"stable": "claude-code", "latest": "claude-code@latest"}


def channel(agent, path=None):
    """Канал обновлений: stable или latest у Claude Code, None у других агентов и без бинарника."""
    if agent != "claude":
        return None
    path = path or binary_path(agent)
    if not path:
        return None
    package = brew_package(os.path.realpath(path), agent)
    if package:
        return "latest" if package[0] == CLAUDE_CASKS["latest"] else "stable"
    return npm_channel(agent)


def remember_channel(value):
    """autoUpdatesChannel в ~/.claude/settings.json. У Homebrew Claude Code его не читает, но запись держит
    канал и для установки не из Homebrew, если человек на нее перейдет."""
    import claude_settings

    def change(data):
        if data.get("autoUpdatesChannel") == value:
            return False
        data["autoUpdatesChannel"] = value
        return True

    claude_settings.update(change)


def run_step(argv):
    print("$ " + " ".join(argv), flush=True)
    try:
        return subprocess.run(argv).returncode
    except OSError as e:
        print(tr(f"не запустил {argv[0]}: {e}", f"couldn't start {argv[0]}: {e}"), file=sys.stderr)
        return 127


def switch_channel(agent, value):
    """Перевести Claude Code на канал stable или latest. Установку не из Homebrew обновляет claude update по
    новому каналу. У Homebrew пакет заменяется: сначала скачивается новый, потом снимается старый и ставится
    новый, а если новый не встал, возвращается старый. Настройки, вход, MCP и история остаются (без --zap)."""
    path = binary_path(agent)
    if not path:
        print(tr(f"{agent} не найден в PATH", f"{agent} isn't in PATH"), file=sys.stderr)
        return 127
    try:
        remember_channel(value)
    except (OSError, ValueError) as e:
        print(tr(f"claude: не записал канал в settings.json: {e}", f"claude: couldn't save the channel in settings.json: {e}"),
              file=sys.stderr)
        return 1
    package = brew_package(os.path.realpath(path), agent)
    if not package:
        print(tr(f"claude: канал {value} записан в ~/.claude/settings.json (autoUpdatesChannel)",
                 f"claude: channel {value} saved in ~/.claude/settings.json (autoUpdatesChannel)"), flush=True)
        return update(agent)
    name, cask = package
    target = CLAUDE_CASKS[value]
    if name == target:
        print(tr(f"claude: уже на канале {value} ({name})", f"claude: already on the {value} channel ({name})"))
        return 0
    if not cask:
        print(tr(f"claude стоит из формулы Homebrew {name}, канал меняется только у cask claude-code",
                 f"claude is from the Homebrew formula {name}, only the claude-code cask has channels"), file=sys.stderr)
        return 1
    command = f"brew uninstall --cask {name} && brew install --cask {target}"
    if not nested_sandbox_ok():
        print(tr(f"claude: Homebrew не работает внутри песочницы proxy-сессии. Смени канал в Настройки › Агенты "
                 f"или в обычном терминале: {command}",
                 f"claude: Homebrew can't run inside a proxied session's sandbox. Change the channel in Settings › "
                 f"Agents or in a regular terminal: {command}"), file=sys.stderr)
        return 1
    before = version(path, agent)
    started = time.time()
    write_status(agent, phase="preparing", started=started, command=command)
    download, total = cask_download(target)
    write_status(agent, phase="running", started=started, command=command, download=download, total=total)
    b = brew()
    # сначала скачать: без старого пакета claude нет только на время установки, а не на время загрузки
    code = run_step([b, "fetch", "--cask", target])
    if code == 0:
        code = run_step([b, "uninstall", "--cask", name])
        if code == 0:
            code = run_step([b, "install", "--cask", target])
            if code != 0:
                run_step([b, "install", "--cask", name])
    if code != 0:
        now = binary_path(agent)
        if now and brew_package(os.path.realpath(now), agent):
            line = tr(f"claude: канал не сменился (код {code}), остался {name} {before or '?'}",
                      f"claude: the channel didn't change (exit {code}), still {name} {before or '?'}")
        else:
            # старый пакет снят, а обратно не встал
            line = tr(f"claude: канал не сменился (код {code}), и Claude Code из Homebrew сейчас не установлен. "
                      f"Поставь его: brew install --cask {target}",
                      f"claude: the channel didn't change (exit {code}), and Claude Code from Homebrew isn't installed now. "
                      f"Install it: brew install --cask {target}")
        print(line)
        write_status(agent, phase="failed", started=started, command=command, code=code, line=line)
        return code
    after = version(binary_path(agent) or path, agent)
    line = tr(f"claude: канал {value}, {target} {after or '?'} вместо {name} {before or '?'}",
              f"claude: {value} channel, {target} {after or '?'} instead of {name} {before or '?'}")
    print(line)
    write_status(agent, phase="done", started=started, command=command, code=0, line=line)
    return 0


def check(agent):
    """Есть ли новая версия. JSON в stdout, ошибка сети или источника в поле error."""
    path = binary_path(agent)
    out = {"agent": agent, "installed": bool(path), "current": None, "latest": None, "update": False, "error": None}
    if path:
        out["current"] = version(path, agent)
        out["via"] = installed_via(agent, path)
        out["channel"] = channel(agent, path)
        try:
            out["latest"] = latest_version(agent, path)
            latest, current = parse_version(out["latest"]), parse_version(out["current"])
            # без своей версии сравнивать не с чем: обновление не предлагаем
            out["update"] = bool(latest and current and latest > current)
        except Exception as e:  # noqa: BLE001 — сеть, HTTP и разбор ответа: приложение ждет JSON в любом случае
            out["error"] = str(e) or e.__class__.__name__
    print(json.dumps(out))
    return 0


def reroute(argv):
    """Запустить себя через маршрут обновлений из настроек. Под proxy run маршрут уже выбран."""
    if os.environ.get("MNRH_PROXY"):
        return
    import proxy
    prefix = proxy.update_prefix(False)
    if prefix:
        os.execv(prefix[0], [*prefix, LOCAL_CLI, "agent-update", *argv])


def main(argv):
    if "--channel" in argv:
        rest = [a for a in argv if a != "--channel"]
        if not rest or rest[0] != "claude" or len(rest) > 2 or (len(rest) == 2 and rest[1] not in CHANNELS):
            print("agentmeister agent-update --channel claude [stable|latest]", file=sys.stderr)
            return 2
        if len(rest) == 1:
            print(channel("claude") or tr("claude не найден в PATH", "claude isn't in PATH"))
            return 0
        reroute(argv)
        return switch_channel("claude", rest[1])
    show = "--print" in argv
    if "--check" in argv:
        rest = [a for a in argv if a != "--check"]
        if len(rest) != 1 or rest[0] not in AGENTS:
            print("agentmeister agent-update --check claude|codex|agy|ori", file=sys.stderr)
            return 2
        reroute(argv)
        return check(rest[0])
    args = [a for a in argv if a != "--print"]
    if len(args) != 1 or args[0] not in AGENTS:
        print("agentmeister agent-update [--print] claude|codex|agy|ori", file=sys.stderr)
        return 2
    if show:
        command = update_argv(args[0])
        if not command:
            return 127
        print(" ".join(command))
        return 0
    reroute(argv)
    return update(args[0])


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
