"""Найдет ли agentmeister новое окно терминала.

Приложение дописывает ~/.local/bin в PATH только себе и своим вкладкам, и его команды видят agentmeister там, где обычный
терминал отвечает command not found. Поэтому PATH спрашиваем у самой оболочки входа, без того, что унаследовали сами.
"""
import contextlib
import os
import pwd
import re
import shutil
import signal
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import BAD, HOME, OK, WARN, tilde, tr, write_text  # noqa: E402

NAME = "agentmeister"
MARK = "__AGENTMEISTER_PATH__"


def shell():
    try:
        return pwd.getpwuid(os.getuid()).pw_shell or "/bin/zsh"
    except KeyError:
        return "/bin/zsh"


def read(timeout=5):
    """PATH нового окна терминала. None, если оболочка не zsh и не bash или не ответила."""
    program = shell()
    if os.path.basename(program) not in ("zsh", "bash"):
        return None
    env = {k: os.environ[k] for k in ("HOME", "USER", "LOGNAME", "TMPDIR", "LANG") if k in os.environ}
    env.update(PATH="/usr/bin:/bin:/usr/sbin:/sbin", SHELL=program, TERM="xterm-256color")
    # вывод в файл, а не в канал: программа, которую .zshrc оставил работать, держала бы канал открытым и после выхода
    # оболочки, и проверка ждала бы ее
    with tempfile.TemporaryFile() as out:
        try:
            # своя сессия: интерактивная оболочка не заберет терминал, из которого запустили проверку
            task = subprocess.Popen([program, "-l", "-i", "-c", f'printf %s "{MARK}${{PATH}}{MARK}"'], env=env,
                                    stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.DEVNULL, start_new_session=True)
        except OSError:
            return None
        try:
            task.wait(timeout)
        except subprocess.TimeoutExpired:
            # вместе с тем, чего она ждет. Успела выйти сама: снимать уже нечего
            with contextlib.suppress(OSError):
                os.killpg(task.pid, signal.SIGKILL)
            task.wait()
            return None
        out.seek(0)
        text = out.read().decode(errors="replace")
    found = text.split(MARK)
    return found[1] if len(found) == 3 else None


def lacks(folder):
    """True, если папки нет в PATH нового окна терминала. Не узнали (например, fish): смотрим унаследованный PATH."""
    path = read()
    if path is None:
        path = os.environ.get("PATH", "")
    return os.path.realpath(folder) not in {os.path.realpath(p) for p in path.split(":") if p}


def line(folder):
    """Строка для файла настроек оболочки. ~ в кавычках zsh не раскрывает, поэтому $HOME."""
    home = folder == HOME or folder.startswith(HOME + "/")
    rest = re.sub(r'([\\"$`])', r"\\\1", folder[len(HOME):] if home else folder)
    return f'export PATH="{"$HOME" if home else ""}{rest}:$PATH"'


def rc_file():
    """Файл, куда дописать строку: его читает каждое новое окно терминала."""
    if os.path.basename(shell()) != "bash":
        return os.path.join(os.environ.get("ZDOTDIR") or HOME, ".zshrc")
    # bash при входе берет первый из них, новый .bash_profile закрыл бы собой прежний .profile
    files = [os.path.join(HOME, name) for name in (".bash_profile", ".bash_login", ".profile")]
    return next((f for f in files if os.path.exists(f)), files[0])


def folder():
    """Папка с командой agentmeister. None, если она есть только внутри приложения: такую папку в PATH не кладут."""
    hit = shutil.which(NAME)
    return None if not hit or ".app/Contents/" in hit else os.path.dirname(hit)


def problem(path=None):
    """(что не так, есть ли что дописать) или None: новое окно терминала находит agentmeister или этого не узнать."""
    path = path or read()
    if path is None or shutil.which(NAME, path=path):
        return None
    where = folder()
    if not where:
        return tr("команда agentmeister не найдется в новом окне терминала: она есть только внутри приложения. Перенеси "
                  "Agentmeister в Программы и открой его оттуда, оно поставит ссылку в ~/.local/bin",
                  "a new terminal window won't find agentmeister: the command is only inside the app. Move Agentmeister to "
                  "Applications and open it from there, it links the command in ~/.local/bin"), False
    return tr(f"команда agentmeister не найдется в новом окне терминала: папки {tilde(where)} нет в PATH. Добавь в "
              f"{tilde(rc_file())} строку {line(where)}",
              f"a new terminal window won't find agentmeister: {tilde(where)} isn't in PATH. Add this line to "
              f"{tilde(rc_file())}: {line(where)}"), True


def add(yes=False):
    """agentmeister setup --path: показать строку и дописать ее, если человек согласен (--yes: уже согласился)."""
    path = read()
    if path is None:
        print(f"{WARN} " + tr(f"не узнал PATH у {shell()}. Папка с командой: {tilde(folder() or '?')}",
                              f"couldn't read PATH from {shell()}. The command's folder: {tilde(folder() or '?')}"))
        return 1
    found = problem(path)
    if not found:
        print(f"{OK} " + tr("новое окно терминала находит agentmeister", "a new terminal window finds agentmeister"))
        return 0
    text, fixable = found
    print(f"{WARN} {text}")
    if not fixable:
        return 1
    if not yes:
        if not (sys.stdin.isatty() and sys.stdout.isatty()):
            return 1
        from setup_steps import ask
        if ask(tr(f"Дописать эту строку в {tilde(rc_file())}?", f"Add this line to {tilde(rc_file())}?"),
               [("yes", tr("Да", "Yes"), "yд"), ("no", tr("Нет", "No"), "nн")], default=1) != "yes":
            return 1
    file, text = rc_file(), line(folder())
    try:
        try:
            with open(file, encoding="utf-8", errors="surrogateescape", newline="") as f:
                old = f.read()
        except FileNotFoundError:
            old = ""
        write_text(file, old + ("\n" if old and not old.endswith("\n") else "") + text + "\n")
    except OSError as e:
        # из сессии через proxy файлы оболочки закрыты, у чужого файла нет прав
        print(f"{BAD} " + tr(f"не дописал в {tilde(file)}: {e.strerror}. Добавь строку сам",
                             f"couldn't write to {tilde(file)}: {e.strerror}. Add the line yourself"), file=sys.stderr)
        return 1
    print(f"{OK} {tilde(file)}: {text}")
    if problem():
        print(f"{BAD} " + tr(f"строка есть, но новое окно терминала по-прежнему не находит agentmeister. Проверь, не "
                             f"меняет ли {tilde(file)} PATH после нее или раньше не заканчивается",
                             f"the line is there, but a new terminal window still doesn't find agentmeister. Check that "
                             f"{tilde(file)} doesn't reset PATH after it or stop before it"), file=sys.stderr)
        return 1
    print(tr("Открой новое окно терминала, в старых PATH прежний.", "Open a new terminal window, old ones keep the old PATH."))
    return 0
