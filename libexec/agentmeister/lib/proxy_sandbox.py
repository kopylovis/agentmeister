"""Профиль sandbox-exec для сессии через proxy.

Песочница ограничивает сеть и защищает файлы, через которые agentmeister выпускает команды из нее: список и сокет
host-run и папки над ними, настройку и подписку mihomo и его сокет управления (через него mihomo загрузил бы любой
конфиг), папку состояния proxy (записи о сессиях, замок, pid mihomo, журналы) и папки над ними, общие правила и
скиллы (shared_rules.py). Замок сессия не может даже открыть: flock берется и на файле, открытом только для чтения.
Задание перезапуска сессия пишет сама, поэтому оно только данные (restart_job.py). Границей для кода песочница не
служит: сессия может писать ~/.zshrc, хуки git, настройки Claude и другие файлы, которые потом выполнятся вне нее.

Где лежат файлы mihomo и какие порты заняты, знает proxy.py и передает сюда. Сам он отсюда не импортируется: он
запускается как __main__, и import загрузил бы его второй раз."""
import os
import stat

import host_run
import shared_rules
from mnrhlib import HOME, tr
from shared_rules import sbpl_regex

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


def both_forms(path):
    out = []
    for form in (os.path.abspath(path), os.path.realpath(path)):
        if form not in out:
            out.append(form)
    return out


def sandbox_profile_lines(paths):
    """Сокет управления mihomo: подключиться, удалить или подменить нельзя. Настройку и подписку менять нельзя:
    mihomo прочитал бы их при следующем запуске вне песочницы. В папке состояния нельзя ничего менять (сессия
    стерла бы чужие записи или подделала pid mihomo), а замок нельзя и открыть. Жесткая ссылка на эти файлы
    писала бы в них же и открывала бы замок под другим именем, поэтому их тоже нельзя. Папки над настройкой
    и состоянием нельзя переименовать или заменить ссылкой. paths: proxy.guarded_paths()."""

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
    if paths["NEW"]:
        lines += [f"(deny file-write* file-link {refs('NEW', 'subpath')})", *shared_rules.any_case_lines(paths["NEW"])]
    return lines


def sandbox_params(paths):
    return [a for kind, found in paths.items() for i, path in enumerate(found)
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
    сервер без пароля создает сессии и выполняет команды с правами того, кто его запустил. ROUTES это папка серверов
    маршрутов: приложение спрашивает каждый сокет в ней, и чужая сессия не должна положить туда свой. UP это папки над
    ними: переименованная папка увела бы ключ и сокеты из-под запретов. Папок, которых еще нет, в списке нет: их
    создает сам ori при первом запуске."""
    home = os.environ.get("AGENTMEISTER_ORI_DIR") or os.path.join(HOME, ".ori")
    agent = os.path.join(home, "agent")
    files = [f for path in (os.path.join(home, "credentials.json"), os.path.join(agent, "credentials.toml"),
                            os.path.join(agent, "control.key"), os.path.join(agent, "run", "http.token"))
             for f in both_forms(path)]
    return {"FILE": files, "AUTH": both_forms(os.path.join(home, "auth")), "AGENT": both_forms(agent),
            "ROUTES": both_forms(os.path.join(agent, "am")),
            "UP": [p for p in host_run.parents(os.path.join(agent, "am")) if os.path.isdir(p)]}


def ori_guard(own):
    """(строки профиля, параметры): ключ и сокеты Ori закрыты для сессии. own: это вкладка самого Ori Code, ей ключ
    нужен, а сокеты строгий профиль и так открывает только в папке ее маршрута."""
    if own:
        return [], []
    paths = ori_paths()

    def refs(kind, kind_filter):
        return " ".join(f'({kind_filter} (param "ORI_{kind}{i}"))' for i in range(len(paths[kind])))

    lines = [f"(deny file-read* file-write* file-link {refs('FILE', 'literal')} {refs('AUTH', 'subpath')})",
             f"(deny file-write* file-link {refs('ROUTES', 'subpath')})",
             f"(deny network-outbound {refs('AGENT', 'subpath')})",
             "(deny network-outbound " + " ".join(f'(remote unix-socket (subpath (param "ORI_AGENT{i}")))'
                                                   for i in range(len(paths["AGENT"]))) + ")"]
    if paths["UP"]:
        lines.append(f"(deny file-write* {refs('UP', 'literal')})")
    params = [a for kind, found in paths.items() for i, path in enumerate(found) for a in ("-D", f"ORI_{kind}{i}={path}")]
    return lines, params


def own_folder(path):
    """(строки профиля, параметры): папка этого запуска внутри закрытой папки состояния. Писать в нее может только его
    сессия, этим она и подписывает свои просьбы (restart_job.sign). Саму папку не заменить, жесткие ссылки закрыты."""
    if not path:
        return [], []
    forms = both_forms(path)

    def refs(kind_filter):
        return " ".join(f'({kind_filter} (param "OWN{i}"))' for i in range(len(forms)))
    return [f"(allow file-write* {refs('subpath')})", f"(deny file-write* {refs('literal')})"], \
        [a for i, form in enumerate(forms) for a in ("-D", f"OWN{i}={form}")]


def session_command(p, cmd, paths, guarded_ports, *, claude=False, strict=False, unix_dirs=(), own=None):
    """Команда cmd в песочнице с портом p. paths и guarded_ports дает proxy.py: закрытые файлы mihomo и функция,
    которая для порта сессии возвращает закрытые ей порты. own: папка этого запуска (own_folder)."""
    if not 1 <= p <= 65535:
        raise ValueError(tr(f"Недопустимый порт proxy: {p}", f"Invalid proxy port: {p}"))
    ori_lines, ori_params = ori_guard(bool(unix_dirs))
    rules_lines, rules_params = shared_rules.sandbox()
    own_lines, own_params = own_folder(own)
    # запреты mihomo последними: в профиле побеждает последнее подходящее правило. После них только папка этого запуска
    guard = "\n".join(rules_lines + ori_lines + sandbox_profile_lines(paths) + own_lines) + "\n"
    ori_params = rules_params + ori_params + own_params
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
        return ["/usr/bin/sandbox-exec", *host_run.sandbox_params(), *sandbox_params(paths), *ori_params, *escapes,
                "-p", profile, "--", *cmd]
    # список команд host-run исполнитель выполняет вне песочницы с прямой сетью: менять его нельзя и здесь
    profile = SESSION_PROFILE.format(port=p) + "\n".join(host_run.sandbox_profile_lines()) + "\n" + \
        "".join(line + "\n" for line in unix_socket_lines(unix_dirs)) + \
        "".join(line + "\n" for line in (ori_secret_lines() if unix_dirs else []))
    params = host_run.sandbox_params() + sandbox_params(paths) + unix_socket_params(unix_dirs) + ori_params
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
