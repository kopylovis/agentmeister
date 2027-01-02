"""agentmeister browser-check: принял ли браузер ключи, с которыми приложение открывает профиль через proxy.

Незнакомый ключ Chrome пропускает молча. Так Chrome 159 перестал понимать прежний ключ WebRTC, и сайты увидели IP мимо
proxy. Поэтому приложение не верит ключам на слово: оно зовет эту команду перед запуском профиля, а она открывает
невидимый браузер с пустым временным профилем и теми же ключами и читает chrome://prefs-internals, что он включил.
Полторы секунды на версию браузера, потом ответ берется из записи. Запись лежит в папке состояния proxy, закрытой для
сессий: иначе сессия могла бы объявить проверенным что угодно."""
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import proxy  # noqa: E402
from mnrhlib import BAD, OK, WARN, tr  # noqa: E402

POLICY = "disable_non_proxied_udp"
PROXY, WEBRTC, LANGUAGE = "--proxy-server", "--webrtc-ip-handling-policy", "--accept-lang"
TIMEOUT = 15  # столько ждет и человек, который открыл ссылку: потом приложение спросит, открывать ли без проверки
FORMAT = 1  # поменялась сама проверка: прежние записи не годятся


def record_file():
    return os.path.join(proxy.STATE, "browser-check.json")


def read_records():
    try:
        with open(record_file()) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}
    return {k: v for k, v in data.items() if isinstance(v, dict) and v.get("format") == FORMAT
            and v.get("status") in ("ok", "rejected", "unknown") and isinstance(v.get("args"), list)} \
        if isinstance(data, dict) else {}


def app_info(app):
    """(имя, версия, программа) браузера из Info.plist или None."""
    try:
        with open(os.path.join(app, "Contents", "Info.plist"), "rb") as f:
            info = plistlib.load(f)
        exe = os.path.join(app, "Contents", "MacOS", info["CFBundleExecutable"])
    except (OSError, ValueError, KeyError, plistlib.InvalidFileException):
        return None
    name = info.get("CFBundleName") or os.path.basename(app).removesuffix(".app")
    return str(name).removeprefix("Google "), str(info.get("CFBundleShortVersionString") or "?"), exe


def switches(args):
    """Ключи --имя=значение, которые проверка умеет сверить."""
    got = dict(a.split("=", 1) for a in args if a.startswith("--") and "=" in a)
    return {k: got[k] for k in (PROXY, WEBRTC, LANGUAGE) if k in got}


def flat(node, path=""):
    """Настройки из prefs-internals: имя через точку -> значение."""
    if not isinstance(node, dict):
        return
    if "metadata" in node and "value" in node:
        yield path, node["value"]
        return
    for key, value in node.items():
        yield from flat(value, f"{path}.{key}" if path else key)


def compare(want, prefs):
    """Чего браузер не принял: список из proxy, webrtc и language."""
    bad = []
    if PROXY in want:
        got = prefs.get("proxy")
        address = urllib.parse.urlsplit(want[PROXY]).netloc
        if not isinstance(got, dict) or got.get("mode") != "fixed_servers" or \
                str(got.get("server", "")).split("://")[-1] != address:
            bad.append("proxy")
    if WEBRTC in want and prefs.get("webrtc.ip_handling_policy") != want[WEBRTC]:
        bad.append("webrtc")
    if LANGUAGE in want and want[LANGUAGE] not in (prefs.get("intl.selected_languages"), prefs.get("intl.accept_languages")):
        bad.append("language")
    return bad


class Pipe:
    """Отладочный канал браузера (--remote-debugging-pipe): JSON через дескрипторы 3 и 4, без открытого порта."""

    def __init__(self, exe, args):
        theirs, self.out = os.pipe()
        self.inp, ours = os.pipe()
        try:
            # номера 3 и 4 заняты кем угодно, поэтому расставляет их sh, а не сам Python
            self.proc = subprocess.Popen(["/bin/sh", "-c", f'exec 3<&{theirs} 4>&{ours}; exec "$@"', "sh", exe, *args],
                                         pass_fds=(theirs, ours), stdin=subprocess.DEVNULL,
                                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        except OSError:
            os.close(self.out)
            os.close(self.inp)
            raise
        finally:
            os.close(theirs)
            os.close(ours)
        self.buf, self.last = b"", 0
        self.timer = threading.Timer(TIMEOUT, self.proc.kill)
        self.timer.start()

    def call(self, method, session=None, **params):
        self.last += 1
        message = {"id": self.last, "method": method, "params": params}
        if session:
            message["sessionId"] = session
        os.write(self.out, json.dumps(message).encode() + b"\0")
        while True:
            while b"\0" not in self.buf:
                chunk = os.read(self.inp, 65536)
                if not chunk:
                    raise EOFError("the browser closed the debugging pipe")
                self.buf += chunk
            line, self.buf = self.buf.split(b"\0", 1)
            reply = json.loads(line)
            if reply.get("id") == self.last:
                if "result" not in reply:
                    raise ValueError(str(reply.get("error"))[:200])
                return reply["result"]

    def close(self):
        self.timer.cancel()
        try:
            if self.proc.poll() is None:
                # После ответа на проверку даём Chrome самому закрыть помощников и временный профиль.
                # Не ждём ответа по каналу: при выходе он может закрыться первым.
                try:
                    os.set_blocking(self.out, False)
                    message = {"id": self.last + 1, "method": "Browser.close"}
                    os.write(self.out, json.dumps(message).encode() + b"\0")
                except OSError:
                    self.proc.terminate()
            try:
                self.proc.wait(3)
            except subprocess.TimeoutExpired:
                self.proc.terminate()
                try:
                    self.proc.wait(2)
                except subprocess.TimeoutExpired:
                    self.proc.kill()
                    self.proc.wait()
        finally:
            os.close(self.out)
            os.close(self.inp)


def read_prefs(exe, args, folder):
    """Настройки, которые включил браузер, запущенный с args и профилем folder."""
    extra = ["--headless=new", "--remote-debugging-pipe", "--user-data-dir=" + folder, "--no-first-run",
             "--no-default-browser-check", "--disable-gpu", "--use-mock-keychain",
             # проверке сеть не нужна, а если proxy не принят, браузер пошел бы в нее напрямую
             "--disable-background-networking", "--disable-component-update", "--disable-sync"]
    if proxy.in_session():
        extra.append("--no-sandbox")  # вложенную песочницу macOS не дает, так идут тесты из сессии
    pipe = Pipe(exe, extra + args)
    try:
        target = pipe.call("Target.createTarget", url="chrome://prefs-internals")["targetId"]
        session = pipe.call("Target.attachToTarget", targetId=target, flatten=True)["sessionId"]
        while True:  # предел держит таймер канала
            text = pipe.call("Runtime.evaluate", session, expression="document.documentElement.innerText",
                             returnByValue=True)["result"].get("value") or ""
            try:
                return dict(flat(json.loads(text)))
            except ValueError:
                time.sleep(0.1)
    finally:
        pipe.close()


def probe(app, args):
    """Запустить браузер и сверить: запись для read_records."""
    info = app_info(app)
    want = switches(args)
    out = {"format": FORMAT, "status": "unknown", "rejected": [], "args": [f"{k}={v}" for k, v in want.items()],
           "name": info[0] if info else os.path.basename(app), "version": info[1] if info else "?",
           "time": int(time.time())}
    if not info:
        return dict(out, reason="no Info.plist")
    folder = tempfile.mkdtemp(prefix="agentmeister-browser-")
    try:
        prefs = read_prefs(info[2], out["args"], folder)
        # такой страницы нет или она другая: это не отказ от ключей
        if "webrtc.ip_handling_policy" not in prefs:
            return dict(out, reason="no settings on chrome://prefs-internals")
        out["rejected"] = compare(want, prefs)
        out["status"] = "rejected" if out["rejected"] else "ok"
        return out
    except (OSError, EOFError, ValueError, KeyError) as e:
        return dict(out, reason=str(e)[:200])
    finally:
        shutil.rmtree(folder, ignore_errors=True)


def current(record, info, args):
    """Запись годится: та же версия браузера и те же ключи. Значения (порт, язык) на то, понимает ли он ключ, не влияют.
    Сорванная проверка не ответ: в следующий раз браузер спрашивают снова."""
    return bool(record and info and record["status"] != "unknown" and record.get("version") == info[1]
                and {a.split("=", 1)[0] for a in record["args"]} == set(switches(args)))


def save(app, record):
    records = {k: v for k, v in read_records().items() if os.path.isdir(k)}
    records[app] = record
    os.makedirs(proxy.STATE, mode=0o700, exist_ok=True)
    proxy.write_private(record_file(), (json.dumps(records, ensure_ascii=False) + "\n").encode())


def check(app, args, force=False):
    app = os.path.realpath(app)
    record = read_records().get(app)
    if not force and current(record, app_info(app), args):
        return record
    record = probe(app, args)
    try:
        save(app, record)
    except OSError:
        pass
    return record


def lock_webrtc(folder):
    """Запрет WebRTC мимо proxy и в самом профиле: Chrome слушает его без ключа, так что новое имя ключа его уже не
    откроет. Профиль в это время не должен работать: при выходе браузер записал бы настройки поверх."""
    names = ["Default"]
    try:
        names += [n for n in os.listdir(folder) if re.fullmatch(r"Profile \d+", n)]
    except OSError:
        pass
    for name in names:
        path = os.path.join(folder, name, "Preferences")
        try:
            with open(path, encoding="utf-8") as f:
                data = json.load(f)
        except FileNotFoundError:
            data = {}
        except (OSError, ValueError):
            continue  # чужой или битый файл не трогаем: ключ запуска остается
        if not isinstance(data, dict) or not isinstance(data.setdefault("webrtc", {}), dict) or \
                data["webrtc"].get("ip_handling_policy") == POLICY:
            continue
        data["webrtc"]["ip_handling_policy"] = POLICY
        try:
            os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
            proxy.write_private(path, json.dumps(data, ensure_ascii=False, separators=(",", ":")).encode())
        except (OSError, UnicodeError):
            pass


def words(keys):
    names = {"proxy": "proxy", "webrtc": "WebRTC", "language": tr("язык", "language")}
    return ", ".join(names[k] for k in keys if k in names)


def describe(record):
    """(уровень как в doctor, текст) записи."""
    who = f"{record.get('name')} {record.get('version')}"
    if record["status"] == "ok":
        keys = [{PROXY: "proxy", WEBRTC: "webrtc", LANGUAGE: "language"}.get(a.split("=", 1)[0]) for a in record["args"]]
        return "ok", tr(f"профиль браузера: {who} принял {words(keys)}", f"browser profile: {who} accepted {words(keys)}")
    if record["status"] == "rejected":
        bad = words(record.get("rejected") or [])
        return "bad", tr(f"профиль браузера: {who} не принял {bad}, сайты могут увидеть настоящие данные этого Mac. "
                         "Открывай страницы в окне Agentmeister",
                         f"browser profile: {who} didn't accept {bad}, sites may see this Mac's real data. "
                         "Open pages in the Agentmeister window")
    return "warn", tr(f"профиль браузера: проверить ключи {who} не вышло", f"browser profile: couldn't check the switches of {who}")


def rows():
    """Записи про установленные браузеры: [(путь, запись, версия сейчас)]."""
    out = []
    for app, record in sorted(read_records().items()):
        info = app_info(app)
        if info:
            out.append((app, record, info[1]))
    return out


def state():
    """Для раздела "Браузер" в настройках приложения."""
    return [{"app": app, "name": r.get("name"), "version": r.get("version"), "installed": now, "status": r["status"],
             "accepted": [k for k, flag in (("proxy", PROXY), ("webrtc", WEBRTC), ("language", LANGUAGE))
                          if any(a.startswith(flag + "=") for a in r["args"]) and k not in (r.get("rejected") or [])],
             "rejected": r.get("rejected") or [], "time": r.get("time")} for app, r, now in rows()]


USAGE = tr("""agentmeister browser-check [--json] [--force] [--profile <папка>] [--app <браузер> -- <ключи>]

Проверяет, принял ли браузер ключи, с которыми открывается профиль через proxy: proxy, WebRTC и язык. Для этого он
на секунду запускается невидимо с пустым профилем. Без --app проверяются заново браузеры, которые приложение уже
открывало. --force не берет ответ из записи.""",
           """agentmeister browser-check [--json] [--force] [--profile <folder>] [--app <browser> -- <switches>]

Checks that the browser accepted the switches the proxied profile opens with: proxy, WebRTC and language. For that
it starts invisibly for a second with an empty profile. Without --app it checks again the browsers the app has
already opened. --force ignores the saved answer.""")


def main(argv):
    end = [*argv, "--"].index("--")
    options, args = list(argv[:end]), argv[end + 1:]
    app, profile, as_json, force = None, None, False, False
    while options:
        option = options.pop(0)
        if option in ("-h", "--help"):
            print(USAGE)
            return 0
        if option == "--json":
            as_json = True
        elif option == "--force":
            force = True
        elif option in ("--app", "--profile") and options:
            value = options.pop(0)
            app, profile = (value, profile) if option == "--app" else (app, value)
        else:
            print(USAGE, file=sys.stderr)
            return 2
    if proxy.in_session():
        print(f"{WARN} {proxy.in_session_note()}: agentmeister browser-check", file=sys.stderr)
        return 1
    if app:
        if profile:
            lock_webrtc(profile)
        found = [check(app, args, force)]
    else:
        found = [check(path, record["args"], True) for path, record, _ in rows()]
        if not found and not as_json:
            print(tr("Приложение еще не открывало профиль браузера через proxy, проверять нечего.",
                     "The app hasn't opened a browser profile through the proxy yet, nothing to check."))
    if as_json:
        print(json.dumps(found[0] if app else found, ensure_ascii=False))
        return 0
    marks = {"ok": OK, "warn": WARN, "bad": BAD}
    for record in found:
        level, text = describe(record)
        print(f"{marks[level]} {text}" + (f" ({record['reason']})" if record.get("reason") else ""))
    return 0 if all(r["status"] == "ok" for r in found) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
