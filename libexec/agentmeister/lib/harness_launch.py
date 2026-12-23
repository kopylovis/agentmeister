import argparse
import os
import sys
from pathlib import Path

from mnrhlib import drop_proxy_locale, drop_proxy_tz, find_project, tr


def launch_args(argv, *, harness, description, epilog=None):
    before, after = argv, []
    if "--" in argv:
        sep = argv.index("--")
        before, after = argv[:sep], argv[sep + 1:]
    before = via_args(before)
    parser = argparse.ArgumentParser(prog=f"agentmeister --harness {harness}", description=description, epilog=epilog)
    parser.add_argument("project", nargs="?")
    parser.add_argument("-k", "--caffeinate", dest="mode", action="store_const", const="caffeinate")
    parser.add_argument("-n", "--normal", dest="mode", action="store_const", const="normal")
    parser.add_argument("-x", "--proxy", dest="net", action="store_const", const="vps")
    parser.add_argument("-d", "--direct", dest="net", action="store_const", const="direct")
    parser.add_argument("--via", help=tr("только через эту подписку proxy", "only through this proxy subscription"))
    parser.add_argument("--new", action="store_true")
    args = parser.parse_args(before)
    if args.via:
        args.net = f"vps:{args.via}"
    return args, after


def via_args(argv):
    """-x home и --proxy=home в --via=home: argparse не умеет флаг с необязательным значением перед проектом.
    -x берет имя, только если такая подписка есть, иначе следующее слово остается проектом."""
    import proxy

    names = proxy.sub_names() if proxy.configured() else []
    out, i = [], 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("-x", "--proxy") and i + 1 < len(argv) and argv[i + 1] in names:
            out.append(f"--via={argv[i + 1]}")
            i += 2
            continue
        if arg.startswith(("-x=", "--proxy=", "--via=")):
            if not arg.partition("=")[2]:
                # пустое имя иначе молча дало бы запуск без proxy
                raise ValueError(tr(f"После {arg} нужно имя подписки, список: agentmeister proxy list",
                                    f"{arg} needs a subscription name, see agentmeister proxy list"))
            arg = "--via=" + arg.partition("=")[2]
        out.append(arg)
        i += 1
    return out


def project_directory(project):
    folder = Path(project).expanduser()
    if folder.is_dir() and ("/" in project or project == "."):
        return str(folder.resolve())
    cwd, error = find_project(project)
    if error:
        raise ValueError(error)
    return cwd


def direct_env(env=None):
    """Окружение прямой сессии: без адресов и пометок proxy, со своим часовым поясом и языком."""
    env = dict(os.environ if env is None else env)
    for name in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
                 "http_proxy", "https_proxy", "all_proxy", "no_proxy", "MNRH_PROXY", "MNRH_PROXY_SUB", "MNRH_PROXY_DNS",
                 "PROMPTSILL_PROXY_LABEL", "PROMPTSILL_PROXY_DETAIL", "PROMPTSILL_PROXY_URL", "PROMPTSILL_PROXY_FILE",
                 "AGENTMEISTER_METER_PORT"):
        env.pop(name, None)
    drop_proxy_tz(env)
    env.pop("MNRH_PROXY_STRICT", None)
    drop_proxy_locale(env)
    return env


def exec_session(cmd, cwd, mode, net, *, sandbox=True, unix_dirs=()):
    """sandbox=False: через proxy без sandbox-exec agentmeister, только переменные proxy. Для агента со своей
    песочницей (agy): вложенную песочницу macOS не дает, и его команды падали бы с кодом 71.
    unix_dirs: папки, где строгий профиль разрешает свои unix-сокеты (сервер Ori Code маршрута)."""
    proxied = bool(net) and net.split(":")[0] == "vps"
    via = net[4:] if proxied and net.startswith("vps:") else None
    if mode == "caffeinate":
        import claude_lid
        claude_lid.keep()
        cmd = ["caffeinate", "-is"] + cmd
    if proxied:
        cmd = [sys.executable, str(Path(__file__).with_name("proxy.py")), "run"] + \
            (["--no-sandbox"] if not sandbox else []) + (["--via", via] if via else []) + \
            [a for d in unix_dirs for a in ("--unix-dir", d)] + ["--"] + cmd
    if cwd:
        os.chdir(cwd)
    env = direct_env() if net == "direct" else dict(os.environ)
    if net == "direct" and env.get("AGENTMEISTER_METER_AGENT") == "1":
        cmd = [sys.executable, str(Path(__file__).with_name("agent_traffic.py")), "direct", *cmd]
    os.execvpe(cmd[0], cmd, env)
