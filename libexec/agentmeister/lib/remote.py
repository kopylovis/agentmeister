"""Удаленный доступ с телефона (remote/PROTOCOL.md): настройки на Mac и команда agentmeister remote.

Мост к ретранслятору живет в приложении. Здесь только хранилище, которое приложение читает, и команды для
терминала. Все лежит в REMOTE_DIR (~/.config/agentmeister/remote, права 700). Сессиям в песочнице proxy эта
папка закрыта и на чтение, и на запись (proxy.sandbox_profile_lines): иначе агент украл бы токен
ретранслятора или ключ Mac или дописал бы в список свой «телефон».

    relay.json   {"url", "page", "mailbox", "enabled", "key_for"}: key_for это адрес ретранслятора, для которого
                 сохранены admin-token или access-key. Другому ретранслятору они не уходят (RemoteBridge.login)
    admin-token  токен администратора ретранслятора или ключ администратора (ama_…)
    admin-sealed.json  ключ администратора, зашифрованный под Touch ID (RelayAdminKey в приложении): {"relay", …}
    admin-sealed-<sha256 адреса>.json  то же для ретранслятора, от которого этот Mac ушел к другому своему
    access-key   ключ пользователя (amr_…): к чужому ретранслятору, его выдает хозяин ретранслятора, или к своему, если
                 ключ администратора убран под Touch ID
    mailboxes.json  {"<адрес ретранслятора>": {"mailbox", "secret"}}: на каждом ретрансляторе свой ящик и свой секрет.
                 Хозяин одного ретранслятора не может занять ящик этого Mac на другом
    phones.json  {"phones": [{"id", "name", "device", "pub", "token_sha256", "added", "kind"}]}: открытые ключи
                 телефонов и хеши их токенов, сами токены только на телефонах
    mac-key      постоянный ключ Mac, его создает приложение (Secure Enclave или программный)
    journal.json  что делали с этого Mac устройства (RemoteJournal в приложении), без текста запросов
"""
import base64
import contextlib
import hashlib
import json
import os
import re
import secrets
import socket
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import REMOTE_DIR, tr, write_json  # noqa: E402

RELAY = os.path.join(REMOTE_DIR, "relay.json")
TOKEN = os.path.join(REMOTE_DIR, "admin-token")
PHONES = os.path.join(REMOTE_DIR, "phones.json")
MAC_KEY = os.path.join(REMOTE_DIR, "mac-key")
BOXES = os.path.join(REMOTE_DIR, "mailboxes.json")
# прежний секрет ящика, один на все ретрансляторы. Переезжает в BOXES
CLAIM = os.path.join(REMOTE_DIR, "mailbox-secret")
ACCESS = os.path.join(REMOTE_DIR, "access-key")
SEALED = os.path.join(REMOTE_DIR, "admin-sealed.json")
ACCESS_RE = re.compile(r"^am[ar]_[A-Za-z0-9_-]{43}$")
# общий ретранслятор Agentmeister и его страница установки
DEFAULT_RELAY, DEFAULT_PAGE = "https://relay.monoroh.com", "https://remote.monoroh.com"
URL_RE = re.compile(r"^https://[a-z0-9.-]+(:\d{1,5})?$")
TOKEN_RE = re.compile(r"^[\x21-\x7e]{32,4096}$")


class RemoteError(Exception):
    pass


def ensure_dir():
    os.makedirs(REMOTE_DIR, mode=0o700, exist_ok=True)
    os.chmod(REMOTE_DIR, 0o700)


def read_json(path, default):
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, type(default)) else default
    except (OSError, ValueError):
        return default


def relay():
    r = read_json(RELAY, {})
    return {"url": r.get("url") if isinstance(r.get("url"), str) else None,
            "page": r.get("page") if isinstance(r.get("page"), str) else None,
            "mailbox": r.get("mailbox") if isinstance(r.get("mailbox"), str) else None,
            "enabled": r.get("enabled") is True,
            "key_for": r.get("key_for") if isinstance(r.get("key_for"), str) else None}


def key_matches(r):
    """Токен или ключ доступа выданы для текущего адреса ретранслятора. Без key_for (настройки до привязки) ключ
    считается своим для текущего адреса: set_relay привязывает его к старому адресу перед сменой."""
    return r["key_for"] is None or r["key_for"] == r["url"]


def save_relay(r):
    ensure_dir()
    write_json(RELAY, r, mode=0o600, newline=True, indent=1)


def origin(url):
    url = (url or "").strip().rstrip("/").lower()
    if not URL_RE.match(url):
        raise RemoteError(tr(f"Нужен адрес вида https://relay.example, а не «{url}»",
                             f"Expected an address like https://relay.example, not “{url}”"))
    return url


def set_relay(url, page=None):
    """Адрес ретранслятора и страницы телефона. Ящик на каждом адресе свой и создается один раз: телефоны помнят его id
    вместе с адресом, поэтому возврат на прежний ретранслятор возвращает и их."""
    r = relay()
    before = dict(r)
    url = origin(url)
    # ключ остается выданным тому ретранслятору, для которого его вставили: на новый адрес он не уйдет,
    # а при возврате на старый снова подойдет
    if (has_token() or has_access_key()) and r["key_for"] is None:
        r["key_for"] = r["url"] or url
    r["url"] = url
    if page:
        r["page"] = origin(page)
    if r["page"] == r["url"]:
        raise RemoteError(tr("Страница телефона должна быть на другом адресе, не на ретрансляторе (PROTOCOL.md, раздел 1)",
                             "The phone page must be on another address than the relay (PROTOCOL.md, section 1)"))
    use_box(r, before)
    return r


def mailbox_id(secret):
    """id ящика из его секрета: ретранслятор (relay.own_id) сам видит, что ящик наш, и чужой его не займет."""
    raw = hashlib.sha256(b"agentmeister-mailbox/1\0" + secret.encode()).digest()[:24]
    return base64.urlsafe_b64encode(raw).decode()


def use_box(r, before):
    """Записать настройки r с ящиком этого ретранслятора. before: настройки до правки, по ним узнается, чей прежний секрет.
    Сначала секреты, потом адрес: приложение читает файлы, когда они меняются, и не должно увидеть новый адрес со старым
    секретом."""
    boxes = {url: b for url, b in read_json(BOXES, {}).items()
             if isinstance(b, dict) and isinstance(b.get("mailbox"), str) and isinstance(b.get("secret"), str)}
    if not boxes:
        with contextlib.suppress(OSError):
            with open(CLAIM, encoding="utf-8") as f:
                old = f.read().strip()
            if old:
                boxes[before["url"] or r["url"]] = {"mailbox": before["mailbox"] or mailbox_id(old), "secret": old}
    if r["url"] not in boxes:
        secret = secrets.token_urlsafe(32)
        # ящик, который был у этого адреса до секретов, остается: телефоны знают его id
        mine = before["mailbox"] if before["url"] == r["url"] else None
        boxes[r["url"]] = {"mailbox": mine or mailbox_id(secret), "secret": secret}
    ensure_dir()
    write_json(BOXES, boxes, mode=0o600, newline=True, indent=1)
    r["mailbox"] = boxes[r["url"]]["mailbox"]
    save_relay(r)
    with contextlib.suppress(FileNotFoundError):
        os.remove(CLAIM)


def set_enabled(on):
    r = relay()
    if on and not (r["url"] and r["page"]):
        raise RemoteError(tr("Сначала адреса: agentmeister remote relay default (общий ретранслятор) или <url> --page <url>",
                             "Set the addresses first: agentmeister remote relay default (the shared relay) or <url> --page <url>"))
    r["enabled"] = bool(on)
    if on:
        use_box(r, r)
    else:
        save_relay(r)


def has_token():
    try:
        return os.path.getsize(TOKEN) > 0
    except OSError:
        return False


def has_access_key():
    return os.path.exists(ACCESS)


def set_token(text):
    """Токен или ключ администратора (ama_) либо ключ пользователя (amr_). Хранится что-то одно, чтобы токен
    своего ретранслятора не ушел чужому. Возвращает "admin" или "user"."""
    token = (text or "").strip()
    key = token.startswith("amr_")
    if token.startswith(("amr_", "ama_")) and not ACCESS_RE.match(token):
        raise RemoteError(tr("Ключ скопирован не целиком: нужно 47 символов, начиная с amr_ или ama_",
                             "The key is incomplete: it takes 47 characters starting with amr_ or ama_"))
    if not TOKEN_RE.match(token):
        raise RemoteError(tr("Токен: от 32 видимых символов без пробелов", "Token: 32 or more visible characters, no spaces"))
    ensure_dir()
    path, other = (ACCESS, TOKEN) if key else (TOKEN, ACCESS)
    tmp = f"{path}.{os.getpid()}.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(token + "\n")
    os.replace(tmp, path)
    with contextlib.suppress(FileNotFoundError):
        os.remove(other)
    r = relay()
    r["key_for"] = r["url"]
    save_relay(r)
    return "user" if key else "admin"


def sealed_for(url):
    """Есть ли зашифрованный ключ администратора этого ретранслятора: в главном файле или в своем (RelayAdminKey.sideName)."""
    side = f"{SEALED.removesuffix('.json')}-{hashlib.sha256((url or '').encode()).hexdigest()[:16]}.json"
    return bool(url) and any(read_json(path, {}).get("relay") == url for path in (SEALED, side))


def is_sealed(r):
    """Ключ администратора этого ретранслятора убран под Touch ID."""
    return not has_token() and sealed_for(r["url"])


def login_key():
    """Отдельный ключ для входа этого Mac вместо ключа администратора: пределов нет, но и управлять ключами он не может.
    Ключ администратора приложение перед этим убирает под Touch ID, без этого его здесь стереть нельзя."""
    r = relay()
    if not has_token() or not sealed_for(r["url"]):
        raise RemoteError(tr("Сначала убери ключ администратора под Touch ID: Настройки › Удаленный доступ › Ретранслятор",
                             "Put the admin key under Touch ID first: Settings › Remote access › Relay"))
    if admin(op="keys").get("open") is False:
        raise RemoteError(tr("Ретранслятор запущен без --open и пускает только с ключом администратора",
                             "The relay runs without --open and lets Macs in only with an admin key"))
    got = admin(op="add", name="Mac " + socket.gethostname().removesuffix(".local"), role="user", own=True, macs=0, phones=0, rate=0)
    set_token(got["key"])
    return got["id"]


# ключ администратора, который приложение открыло Touch ID и передало через stdin (keys --admin-stdin)
given = None


def admin(**msg):
    """Запрос администратора к своему ретранслятору. Токен только в заголовке: ни в адресе, ни в аргументах."""
    import urllib.error
    import urllib.request
    r = relay()
    url = r["url"]
    try:
        with open(TOKEN, encoding="utf-8") as f:
            token = f.read().strip() if key_matches(r) else ""
    except FileNotFoundError:
        token = (given or "") if is_sealed(r) else ""
    if not token and is_sealed(r):
        raise RemoteError(tr("Ключ администратора убран под Touch ID, ключи видны в Настройки › Удаленный доступ › Ключи к ретранслятору",
                             "The admin key is under Touch ID, see the keys in Settings › Remote access › Relay keys"))
    if not url or not token:
        raise RemoteError(tr("Ключи выдает хозяин ретранслятора: нужны его адрес и токен администратора",
                             "Keys are issued by the relay's owner: set its address and admin token first"))
    req = urllib.request.Request(url + "/v1/admin", data=json.dumps(msg).encode(), method="POST",
                                 headers={"Authorization": "Bearer " + token, "Content-Type": "application/json",
                                          "User-Agent": "agentmeister"})
    try:
        with _no_redirects().open(req, timeout=15) as r:
            got = json.loads(r.read(1 << 20))
    except urllib.error.HTTPError as e:
        raise RemoteError({401: tr("Ретранслятор не принял токен администратора", "The relay rejected the admin token"),
                           400: tr("Ретранслятор не принял имя или пределы ключа", "The relay rejected the key's name or limits"),
                           404: tr("Не нашлось: нет такого ключа или ретранслятор запущен без --keys-file",
                                   "Not found: no such key, or the relay runs without --keys-file"),
                           429: tr("На ретрансляторе слишком много ключей", "Too many keys on the relay")}
                          .get(e.code, tr(f"Ретранслятор ответил {e.code}", f"The relay answered {e.code}")))
    except (OSError, ValueError) as e:
        raise RemoteError(tr(f"Ретранслятор недоступен: {e}", f"The relay is unreachable: {e}"))
    if not isinstance(got, dict):
        raise RemoteError(tr("Непонятный ответ ретранслятора", "Unexpected answer from the relay"))
    return got


def key_options(args):
    """(остальные аргументы, пределы ключа) из --admin, --macs N, --phones N и --speed МБ/с."""
    import argparse
    ap = argparse.ArgumentParser(prog="agentmeister remote keys", add_help=False, allow_abbrev=False, usage=USAGE)
    ap.add_argument("--admin", action="store_true")
    ap.add_argument("--macs", type=int)
    ap.add_argument("--phones", type=int)
    ap.add_argument("--speed", type=float)
    ap.add_argument("--name")
    # все после -- это имя, с чего бы оно ни начиналось
    cut = args.index("--") if "--" in args else len(args)
    a, rest = ap.parse_known_args(args[:cut])
    out = {}
    if a.admin:
        out["role"] = "admin"
    for field, value in (("macs", a.macs), ("phones", a.phones), ("rate", a.speed)):
        if value is None:
            continue
        if not 0 <= value <= 1000:
            raise RemoteError(tr("Пределы: от 0 до 1000, 0 значит без предела", "Limits go from 0 to 1000, 0 means no limit"))
        out[field] = round(value * 1_000_000) if field == "rate" else value
    if a.admin and len(out) > 1:
        raise RemoteError(tr("У ключа администратора пределов нет", "An admin key has no limits"))
    if a.name is not None:
        out["name"] = a.name
    if any(r.startswith("--") for r in rest):
        raise RemoteError(USAGE)
    return rest + args[cut + 1:], out


def key_limits_text(k):
    if k.get("role") == "admin":
        return tr("администратор, без пределов", "admin, no limits")

    def part(n, few, none):
        return few if n else none
    rate = k["rate"] / 1_000_000
    return ", ".join([part(k["macs"], f"Mac: {k['macs']}", tr("Mac без предела", "any number of Macs")),
                      part(k["phones"], tr(f"телефонов: {k['phones']}", f"phones: {k['phones']}"), tr("телефоны без предела", "any number of phones")),
                      part(k["rate"], tr(f"{rate:g} МБ/с", f"{rate:g} MB/s"), tr("скорость без предела", "any speed"))])


def relay_status(s):
    """Строки о самом ретрансляторе. Старый ретранслятор о себе не рассказывает."""
    if not s:
        return []
    up = s["uptime"]
    days, hours, minutes = up // 86400, up // 3600, up // 60
    since = tr(f"{days} дн", f"{days} d") if days else tr(f"{hours} ч", f"{hours} h") if hours else tr(f"{minutes} мин", f"{minutes} min")
    out = [tr(f"Ретранслятор {s['version'] or '?'} ({s['build']}), работает {since}. Подключено Mac: {s['macs']}, телефонов: {s['phones']}",
              f"Relay {s['version'] or '?'} ({s['build']}), up {since}. Macs connected: {s['macs']}, phones: {s['phones']}")]
    names = (("push", "Push"), ("mail", tr("Письма", "Emails")), ("notify", tr("Уведомления о заявках", "Request notifications")))
    for kind, name in names:
        d = s.get(kind)
        if d:
            why = tr(f", последняя ошибка {d['error']} в ", f", last error {d['error']} at ") + \
                time.strftime("%H:%M", time.localtime(d["at"])) if d["failed"] else ""
            out.append(tr(f"{name} за сутки: {d['sent']}, не ушло: {d['failed']}{why}",
                          f"{name} in 24 hours: {d['sent']}, failed: {d['failed']}{why}"))
    return out


def keys_cli(args):
    global given
    if args[:1] == ["--admin-stdin"]:
        given, args = sys.stdin.readline().strip(), args[1:]
        # второй строкой адрес, для которого ключ открыли: ретранслятор могли сменить, а чужому ключ не уходит
        opened_for = sys.stdin.readline().strip()
        if opened_for and opened_for != relay()["url"]:
            given = None
    if not args or args == ["--json"]:
        got = admin(op="keys")
        if args:
            print(json.dumps(got, ensure_ascii=False))
            return
        for line in relay_status(got.get("status")):
            print(line)
        if not got["keys"]:
            print(tr("ключей нет", "no keys"))
        for k in got["keys"]:
            seen = time.strftime("%Y-%m-%d", time.localtime(k["seen"])) if k["seen"] else tr("не подключался", "never connected")
            print(f"{k['id']}  {k['name']}  {key_limits_text(k)}  {seen}" + (tr("  на связи", "  online") if k["online"] else ""))
        for r in got.get("requests", []):
            when = time.strftime("%Y-%m-%d", time.localtime(r["at"]))
            print(tr("заявка ", "request ") + f"{r['id']}  {r['email']}  {when}" + (f"\n    {r['about']}" if r["about"] else ""))
        if not got.get("required"):
            print(tr("Ретранслятор пока пускает и без ключа (нет --require-key)", "The relay still lets Macs in without a key (no --require-key)"))
    elif args[0] == "add" and len(args) > 1:
        # сам ключ последней строкой и только сейчас: на ретрансляторе остается его хеш
        words, opts = key_options(args[1:])
        if not words or "name" in opts:
            raise RemoteError(USAGE)
        print(admin(op="add", name=" ".join(words), **opts)["key"])
    elif args[0] == "set" and len(args) > 2:
        words, opts = key_options(args[1:])
        if len(words) != 1 or not opts or "role" in opts:
            raise RemoteError(USAGE)
        admin(op="set", id=words[0], **opts)
        print(tr("✓ ключ изменен", "✓ key changed"))
    elif args[0] == "approve" and len(args) > 1:
        quiet = "--no-mail" in args
        words, opts = key_options([a for a in args[1:] if a != "--no-mail"])
        if len(words) != 1:
            raise RemoteError(USAGE)
        args[1] = words[0]
        got = admin(op="keys")
        email = next((r["email"] for r in got.get("requests", []) if r["id"] == args[1]), None)
        if not email:
            raise RemoteError(tr(f"Заявки {args[1]} нет", f"No request {args[1]}"))
        mail = {"mail": True} if got.get("mail") and not quiet and opts.get("role") != "admin" else {}
        issued = admin(op="add", request=args[1], **{"name": email, **opts, **mail})
        # строка про письмо перед ключом: ключ всегда последний, по ✓ приложение узнает, что письмо ушло
        if mail:
            print(tr(f"✓ письмо на {email} передано почтовому серверу. Сохрани ключ, пока человек не подтвердит, что оно дошло",
                     f"✓ the email to {email} was handed to the mail server. Keep the key until they confirm it arrived") if issued.get("mailed")
                  else tr(f"✗ письмо на {email} не ушло, отправь ключ сам", f"✗ the email to {email} didn't go out, send the key yourself"))
        print(issued["key"])
    elif args[0] == "dismiss" and len(args) == 2:
        admin(op="dismiss", id=args[1])
        print(tr("✓ заявка удалена", "✓ request removed"))
    elif args[0] == "revoke" and len(args) == 2:
        admin(op="revoke", id=args[1])
        print(tr("✓ ключ отозван", "✓ key revoked"))
    else:
        raise RemoteError(USAGE)


def _no_redirects():
    import urllib.request

    class Same(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, *a):
            return None     # urllib повторил бы токен по новому адресу
    return urllib.request.build_opener(Same)


def phones():
    out = []
    for p in read_json(PHONES, {}).get("phones", []):
        if isinstance(p, dict) and isinstance(p.get("id"), str):
            out.append(p)
    return out


def forget(phone_id):
    """Убрать телефон: ключ и хеш токена. Приложение заметит изменение файла, отзовет токен на ретрансляторе и
    оборвет его канал."""
    left = [p for p in phones() if p["id"] != phone_id]
    if len(left) == len(phones()):
        raise RemoteError(tr(f"Телефона {phone_id} нет", f"No phone {phone_id}"))
    ensure_dir()
    write_json(PHONES, {"phones": left}, mode=0o600, newline=True, indent=1)


def rename(phone_id, name):
    """Имя телефона или другого Mac в списке. Пустое возвращает то, как устройство назвало себя само."""
    name = "".join(c for c in name if c.isprintable()).strip()[:40].strip()
    all_ = phones()
    p = next((p for p in all_ if p["id"] == phone_id), None)
    if p is None:
        raise RemoteError(tr(f"Устройства {phone_id} нет", f"No device {phone_id}"))
    if name:
        p["name"] = name
    else:
        p.pop("name", None)
    write_json(PHONES, {"phones": all_}, mode=0o600, newline=True, indent=1)
    return name or p.get("device") or phone_id


# что устройству разрешено, как RemoteAccess в приложении
ACCESS_LEVELS = ("all", "answer", "alerts")


def access_of(p):
    """Уровень, которого эта версия не знает, записала новее: до обновления только уведомления."""
    level = p.get("access")
    return "all" if level is None else level if level in ACCESS_LEVELS else "alerts"


def set_access(phone_id, level):
    if level not in ACCESS_LEVELS:
        raise RemoteError(USAGE)
    all_ = phones()
    p = next((p for p in all_ if p["id"] == phone_id), None)
    if p is None:
        raise RemoteError(tr(f"Устройства {phone_id} нет", f"No device {phone_id}"))
    if level == "all":
        p.pop("access", None)
    else:
        p["access"] = level
    write_json(PHONES, {"phones": all_}, mode=0o600, newline=True, indent=1)


FCM = os.path.join(REMOTE_DIR, "fcm.json")
FCM_FIELDS = ("project_id", "client_email", "private_key", "token_uri")


def set_push(path):
    """Ключ сервисного аккаунта Firebase для push без содержимого. Копия в папке remote с правами 600:
    сессиям в песочнице proxy она закрыта. Без ключа push выключен."""
    try:
        with open(os.path.expanduser(path)) as f:
            data = json.load(f)
    except (OSError, ValueError) as e:
        raise RemoteError(tr(f"Не читается {path}: {e}", f"Can't read {path}: {e}"))
    if not isinstance(data, dict) or data.get("type") != "service_account" or \
            not all(isinstance(data.get(k), str) and data[k] for k in FCM_FIELDS) or \
            "PRIVATE KEY" not in data["private_key"] or not data["token_uri"].startswith("https://"):
        raise RemoteError(tr("Это не ключ сервисного аккаунта Firebase (Настройки проекта › Сервисные аккаунты › Создать ключ)",
                             "Not a Firebase service account key (Project settings › Service accounts › Generate key)"))
    ensure_dir()
    write_json(FCM, {k: data[k] for k in FCM_FIELDS}, mode=0o600, newline=True, indent=1)
    return data["project_id"]


def push_project():
    k = read_json(FCM, {})
    return k.get("project_id") if isinstance(k.get("project_id"), str) else None


def push_off():
    with contextlib.suppress(FileNotFoundError):
        os.remove(FCM)


def mac_key_kind():
    k = read_json(MAC_KEY, {})
    return k.get("kind") if k.get("kind") in ("enclave", "software") else None


def state():
    """Для окна настроек: без секретов, только есть ли они."""
    r = relay()
    return {"relay": r["url"], "page": r["page"], "enabled": r["enabled"], "mailbox": bool(r["mailbox"]),
            "token": has_token() and key_matches(r), "adminSealed": is_sealed(r), "accessKey": has_access_key() and key_matches(r), "key": mac_key_kind(), "shared": r["url"] == DEFAULT_RELAY, "push": push_project(),
            "phones": [{"id": p["id"], "name": p.get("name") or "", "device": p.get("device") or "",
                        "added": p.get("added") or 0,
                        # другой Mac: назвал себя сам или прислал ключ уведомлений, у телефона его не бывает
                        "mac": p.get("kind") == "mac" or bool(p.get("alertPub")),
                        # версия приложения с его слов; {} значит, что вошло и не назвало ее, то есть старое
                        "app": p["app"] if isinstance(p.get("app"), dict) else None,
                        "access": access_of(p), "seen": p.get("seen") or 0,
                        # push: none, plain (без текста) или text (телефон прислал ключ push)
                        "push": "text" if p.get("pushKey") and p.get("fcm") else "plain" if p.get("fcm") else "none"}
                       for p in phones()]}


def show():
    s = state()
    yes, no = tr("есть", "set"), tr("нет", "not set")
    print(tr("Удаленный доступ: ", "Remote access: ") + (tr("включен", "on") if s["enabled"] else tr("выключен", "off")))
    print(tr("  ретранслятор  ", "  relay         ") + (s["relay"] or "—"))
    print(tr("  страница      ", "  phone page    ") + (s["page"] or "—"))
    print(tr("  токен         ", "  token         ") + (yes if s["token"] else no))
    print(tr("  ключ доступа  ", "  access key    ") + (yes if s["accessKey"] else no))
    print(tr("  ключ Mac      ", "  Mac key       ") + (s["key"] or no))
    print(tr("  push          ", "  push          ") + (s["push"] or no))
    if not s["phones"]:
        print(tr("  телефонов нет", "  no phones"))
    for p in s["phones"]:
        when = time.strftime("%Y-%m-%d", time.localtime(p["added"])) if p["added"] else ""
        push = {"text": tr("push с текстом", "push with text"), "plain": tr("push без текста", "push without text")}.get(p["push"], "")
        app = (p["app"] or {}).get("version") or ""
        may = {"answer": tr("смотреть и отвечать", "view and answer"), "alerts": tr("только уведомления", "notifications only")}.get(p["access"], "")
        print("  ".join(["", p["id"], p["name"] or p["device"], when, push, app, may]).rstrip())


USAGE = tr("""agentmeister remote                       состояние
agentmeister remote relay default         общий ретранслятор Agentmeister (relay.monoroh.com)
agentmeister remote relay <url> --page <url>  свой ретранслятор и адрес ссылки в QR
agentmeister remote token                 из stdin: ключ к ретранслятору или токен администратора своего
agentmeister remote keys                  ключи к своему ретранслятору
agentmeister remote keys add <имя> [--admin | --macs N --phones N --speed МБ/с]
                                          выдать ключ, он показывается один раз; 0 значит без предела
agentmeister remote keys set <id> [--name имя --macs N --phones N --speed МБ/с]  поменять имя или пределы
agentmeister remote keys revoke <id>      отозвать ключ, Mac с ним отключатся сразу
agentmeister remote keys approve <id> [--no-mail]  выдать ключ по заявке с сайта и отправить его письмом, если ретранслятор умеет
agentmeister remote keys dismiss <id>     удалить заявку
agentmeister remote on|off                включить или выключить
agentmeister remote rename <id> <имя>     назвать телефон или другой Mac, "" вернет его собственное имя
agentmeister remote access <id> all|answer|alerts  что устройству разрешено: все, смотреть и отвечать, только уведомления
agentmeister remote forget <id>           отозвать телефон или другой Mac
agentmeister remote push <файл>|off       ключ сервисного аккаунта Firebase для push без содержимого
agentmeister remote state                 JSON для приложения""", """agentmeister remote                       status
agentmeister remote relay default         the shared Agentmeister relay (relay.monoroh.com)
agentmeister remote relay <url> --page <url>  your own relay and the QR link address
agentmeister remote token                 from stdin: a relay key, or the admin token of your own relay
agentmeister remote keys                  keys to your own relay
agentmeister remote keys add <name> [--admin | --macs N --phones N --speed MB/s]
                                          issue a key, shown once; 0 means no limit
agentmeister remote keys set <id> [--name name --macs N --phones N --speed MB/s]  change the name or limits
agentmeister remote keys revoke <id>      revoke a key, its Macs disconnect at once
agentmeister remote keys approve <id> [--no-mail]  issue a key for a request from the site and email it if the relay can
agentmeister remote keys dismiss <id>     remove a request
agentmeister remote on|off                turn on or off
agentmeister remote rename <id> <name>    name a phone or another Mac, "" brings its own name back
agentmeister remote access <id> all|answer|alerts  what a device may do: everything, view and answer, notifications only
agentmeister remote forget <id>           revoke a phone or another Mac
agentmeister remote push <file>|off       Firebase service account key for content-free push
agentmeister remote state                 JSON for the app""")


def ensure_approve_hook():
    """Запросы разрешения на телефон идут через хук PermissionRequest, тот же, что у Telegram."""
    import telegram_approve
    telegram_approve.install_hook()


def main(argv):
    cmd, args = (argv[0], argv[1:]) if argv else ("status", [])
    try:
        if cmd in ("status", "show"):
            show()
        elif cmd == "state":
            print(json.dumps(state(), ensure_ascii=False))
        elif cmd == "relay" and args:
            page = args[args.index("--page") + 1] if "--page" in args and args.index("--page") + 1 < len(args) else None
            r = set_relay(DEFAULT_RELAY, DEFAULT_PAGE) if args[0] == "default" else set_relay(args[0], page)
            print(tr("✓ ретранслятор ", "✓ relay ") + r["url"] + (tr(", страница ", ", page ") + r["page"] if r["page"] else ""))
        elif cmd == "token":
            if sys.stdin.isatty():
                raise RemoteError(tr("Токен читается из stdin, чтобы не оставаться в истории: … | agentmeister remote token",
                                     "The token is read from stdin so it stays out of history: … | agentmeister remote token"))
            print(tr("✓ ключ доступа сохранен", "✓ access key saved") if set_token(sys.stdin.read()) == "user"
                  else tr("✓ токен сохранен", "✓ token saved"))
        elif cmd == "keys":
            keys_cli(args)
        elif cmd == "login-key" and not args:   # зовет приложение (RelayAdminKey), печатает id нового ключа
            print(login_key())
        elif cmd in ("on", "off"):
            set_enabled(cmd == "on")
            print(tr("✓ включен", "✓ on") if cmd == "on" else tr("✓ выключен", "✓ off"))
            if cmd == "on":
                ensure_approve_hook()
        elif cmd == "forget" and len(args) == 1:
            forget(args[0])
            print(tr("✓ устройство отозвано", "✓ device revoked"))
        elif cmd == "access" and len(args) == 2:
            set_access(*args)
            print(tr("✓ доступ изменен", "✓ access changed"))
        elif cmd == "rename" and len(args) >= 2:
            print(tr("✓ теперь это ", "✓ now it's ") + rename(args[0], " ".join(args[1:])))
        elif cmd == "push" and len(args) == 1:
            if args[0] == "off":
                push_off()
                print(tr("✓ push выключен", "✓ push off"))
            else:
                print(tr("✓ push через проект ", "✓ push via project ") + set_push(args[0]))
        elif cmd in ("-h", "--help", "help"):
            print(USAGE)
        else:
            print(USAGE, file=sys.stderr)
            return 2
    except RemoteError as e:
        print(str(e), file=sys.stderr)
        return 1
    except PermissionError:
        print(tr("Нет доступа к настройкам удаленного доступа: из сессии в песочнице proxy они закрыты, нужен обычный терминал",
                 "No access to remote settings: they are closed to proxied sessions, use a regular terminal"), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
