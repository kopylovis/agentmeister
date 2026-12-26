"""Звуки уведомлений: какие есть, какой у какого события и файл в ~/Library/Sounds, откуда его берет баннер macOS.

Звук называется <группа>:<имя>. own это свои звуки из share/agentmeister/notify, mac системные, iphone звуки iPhone,
которые macOS держит в закрытой папке ToneLibrary, file добавленные пользователем. Файлы Apple в репозиторий не кладем:
они берутся с диска этого Mac, а если Apple папку уберет, группы iphone просто не станет.
config открыт сессиям на запись, поэтому имя из него годится, только если такой звук есть в списке.
"""
import contextlib
import filecmp
import os
import re
import shutil
import subprocess
import tempfile
import time
import wave

from mnrhlib import CACHE, HOME, UUID_RE, read_config, write_config

EVENTS = {"done": "notify_sound", "ask": "notify_sound_ask", "subtask": "notify_sound_subtask"}
SHARE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "share", "agentmeister", "notify")
OWN = ("Prompt", "Question", "Subtask", "Wood", "Glow", "Drop", "Flute", "Pixel", "Knock", "Harp", "Bell")
SYSTEM = os.path.join("/System", "Library", "Sounds")
TONES = "/System/Library/PrivateFrameworks/ToneLibrary.framework/Versions/A/Resources/AlertTones"
USER_PREFIX = "Agentmeister-File-"
USER_NAME = re.compile(r"[\w][\w .()+-]{0,59}")
USER_SECONDS = 5
# уведомление macOS длиннее 30 секунд не играет, а ставит вместо него стандартный звук
TONE_SECONDS = 29
MAX_FILE = 20 << 20
RATE = 44100


class SoundError(Exception):
    """kind: missing, big, format или name."""

    def __init__(self, kind):
        super().__init__(kind)
        self.kind = kind


def folder():
    return os.path.join(HOME, "Library", "Sounds")


def _names(directory, *suffixes):
    try:
        return sorted(n for n in os.listdir(directory) if n.endswith(suffixes) and not n.startswith("."))
    except OSError:
        return []


def sources():
    """Все звуки по порядку: {id: файл-источник}."""
    found = {f"own:{n}": os.path.join(SHARE, f"Agentmeister-{n}.wav") for n in OWN}
    phone = {}
    for sub in ("Modern", "EncoreInfinitum", "", "Classic"):
        directory = os.path.join(TONES, sub) if sub else TONES
        # в самой папке AlertTones лежат звуки реакций в Messages, из них нужен только звук сообщения
        for n in _names(directory, ".m4r", ".caf") if sub else ["ReceivedMessage.caf"]:
            path = os.path.join(directory, n)
            name = os.path.splitext(n)[0].removesuffix("-EncoreInfinitum")
            if os.path.isfile(path):
                phone.setdefault(f"iphone:{name}", path)
    if "iphone:Tri-Tone" in phone:
        found["iphone:Tri-Tone"] = phone.pop("iphone:Tri-Tone")
    found.update(phone)
    found.update({f"mac:{n[:-5]}": os.path.join(SYSTEM, n) for n in _names(SYSTEM, ".aiff")})
    for n in _names(folder(), ".wav"):
        name = n[len(USER_PREFIX):-4]
        if n.startswith(USER_PREFIX) and USER_NAME.fullmatch(name):
            found[f"file:{name}"] = os.path.join(folder(), n)
    return found


def find(name, known=None):
    """id звука по id или одному имени, как его пишут в терминале. Glass есть и в macOS, и в iPhone: без группы это
    звук macOS, так его называли до появления групп."""
    known = sources() if known is None else known
    if name in known:
        return name
    return next((i for g in ("own", "mac", "iphone", "file") for i in known
                 if i.startswith(g + ":") and i.partition(":")[2].lower() == name.lower()), None)


def default(event, known=None):
    if event == "done":
        known = sources() if known is None else known
        return "iphone:Chord" if "iphone:Chord" in known else "own:Prompt"
    return "own:Question" if event == "ask" else "own:Subtask"


def chosen(event, known=None):
    """id звука события или None, если он выключен."""
    config = read_config()
    value = config.get(EVENTS[event])
    if value == "off":
        return None
    if event == "ask" and value is None and config.get("notify_sound") == "off":
        # до отдельных звуков off выключал звук всех баннеров, и вопросов тоже
        return None
    known = sources() if known is None else known
    if not value or value == "on":
        return default(event, known)
    # звук был, но пропал: удалили файл или Apple убрала папку
    return find(value, known) or ("own:Prompt" if event == "done" else default(event, known))


def choose(event, value):
    """value: id звука, None значит по умолчанию, off без звука."""
    values = {EVENTS[event]: value}
    if event == "done" and value == "off" and EVENTS["ask"] not in read_config():
        # выключают только этот звук: у вопроса остается свой
        values[EVENTS["ask"]] = chosen("ask") or "off"
    write_config(**values)


def migrate(question, subtask):
    """Один раз перенести переключатели приложения (звук вопроса и подзадачи) в config, чтобы звучало, как раньше."""
    config, values = read_config(), {}
    done = config.get("notify_sound")
    if EVENTS["ask"] not in config:
        if not question:
            # своего звука у вопроса не было, оставался звук баннера
            values[EVENTS["ask"]] = done if done and done != "on" else "own:Prompt"
        elif done == "off":
            values[EVENTS["ask"]] = "own:Question"
    if EVENTS["subtask"] not in config and not subtask:
        values[EVENTS["subtask"]] = "off"
    if values:
        write_config(**values)


def installed(sound, known=None):
    """Имя файла в ~/Library/Sounds: оттуда звук берут и приложение уведомлений, и osascript. Чего там нет, кладет."""
    known = sources() if known is None else known
    group, _, name = sound.partition(":")
    source = known[sound]
    if group == "file":
        return os.path.basename(source)
    if group == "iphone":
        target = f"Agentmeister-iPhone-{name}.wav"
        if not os.path.isfile(os.path.join(folder(), target)):
            _convert(source, os.path.join(folder(), target), TONE_SECONDS)
        return target
    target = f"Agentmeister-{name}{os.path.splitext(source)[1]}"
    path = os.path.join(folder(), target)
    if not os.path.isfile(path) or not filecmp.cmp(source, path, shallow=group == "mac"):
        with _staged(path) as staged:
            shutil.copyfile(source, staged)
    return target


@contextlib.contextmanager
def _staged(target):
    """Временный файл рядом с target, который займет его место целиком. Ссылку на месте target заменяет, а не идет по ней."""
    os.makedirs(os.path.dirname(target), exist_ok=True)
    with tempfile.TemporaryDirectory(dir=os.path.dirname(target), prefix=".agentmeister-") as tmp:
        staged = os.path.join(tmp, "sound" + os.path.splitext(target)[1])
        yield staged
        os.replace(staged, target)


def _convert(source, target, seconds):
    """Перевести в wav (m4r и ogg баннер не играет) и обрезать до seconds с плавным концом."""
    with _staged(target) as staged:
        raw = staged + ".raw.wav"
        try:
            r = subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", f"LEI16@{RATE}", "-c", "1", source, raw],
                               stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
        except (OSError, subprocess.TimeoutExpired):
            raise SoundError("format") from None
        if r.returncode != 0:
            raise SoundError("format")
        try:
            with wave.open(raw, "rb") as f:
                total = f.getnframes()
                data = bytearray(f.readframes(int(seconds * RATE)))
        except (OSError, EOFError, wave.Error):
            raise SoundError("format") from None
        if not data:
            raise SoundError("format")
        if total > seconds * RATE:
            samples = memoryview(data).cast("h")
            fade = min(len(samples), RATE // 4)
            for i in range(fade):
                samples[-1 - i] = samples[-1 - i] * i // fade
            samples.release()
        with wave.open(staged, "wb") as f:
            f.setnchannels(1)
            f.setsampwidth(2)
            f.setframerate(RATE)
            f.writeframes(data)


def add(path):
    """Добавить свой файл, вернуть id. Исходник потом не нужен."""
    path = os.path.abspath(os.path.expanduser(path))
    try:
        size = os.stat(path).st_size
    except OSError:
        raise SoundError("missing") from None
    if not os.path.isfile(path):
        raise SoundError("missing")
    if size > MAX_FILE:
        raise SoundError("big")
    name = re.sub(r"[^\w .()+-]", " ", os.path.splitext(os.path.basename(path))[0])
    name = re.sub(r"\s+", " ", name).strip(" .-+()")[:60].strip()
    if not USER_NAME.fullmatch(name):
        raise SoundError("name")
    _convert(path, os.path.join(folder(), f"{USER_PREFIX}{name}.wav"), USER_SECONDS)
    return f"file:{name}"


def remove(sound):
    """Удалить добавленный файл. События, у которых он стоял, возвращаются к звуку по умолчанию."""
    known = sources()
    sound = sound if sound in known else f"file:{sound}"
    if sound not in known or not sound.startswith("file:"):
        return False
    os.unlink(known[sound])
    config = read_config()
    gone = {key: None for key in EVENTS.values() if config.get(key) == sound}
    if gone:
        write_config(**gone)
    return True


# Вопрос во вкладке приложения озвучивают двое: приложение и баннер. Кто сыграл первым, оставляет отметку, второй молчит.
STAMPS = os.path.join(CACHE, "app", "asked")
STAMP_SECONDS = 15


def stamp(tab):
    if not UUID_RE.match(tab or ""):
        return
    with contextlib.suppress(OSError):
        os.makedirs(STAMPS, exist_ok=True)
        path = os.path.join(STAMPS, tab.lower() + ".banner")
        with contextlib.suppress(FileNotFoundError):
            os.unlink(path)
        os.close(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600))


def app_played(tab):
    """Приложение только что озвучило вопрос этой вкладки."""
    if not UUID_RE.match(tab or ""):
        return False
    try:
        at = os.lstat(os.path.join(STAMPS, tab.lower() + ".app")).st_mtime
    except OSError:
        return False
    return 0 <= time.time() - at < STAMP_SECONDS
