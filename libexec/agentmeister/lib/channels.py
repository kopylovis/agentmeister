"""Каналы уведомлений на телефон. Хук notify проходит по ALL и шлет в каждый канал, который подключен и хочет
это сообщение сейчас: режим always или away, когда ты не за Mac (presence.py). Новый канал добавляется классом
с name, label, configured(), mode() и send(msg) и строкой в ALL."""
import json
import os
import time
from typing import NamedTuple

import apprise_channel
import bark_channel
import gotify_channel
import ntfy_alert
import ntfy_channel
import presence
import pushover_channel
import telegram
import webhook_channel
from mnrhlib import CACHE, locked, write_json

MODES = ("off", "away", "always")
# последняя ошибка отправки по каналам: окно настроек показывает ее в строке канала, удачная отправка стирает
STATUS = os.path.join(CACHE, "notify", "channels.json")


class Message(NamedTuple):
    agent: str      # Claude Code или Codex
    head: str       # "Нужно разрешение", "Готово за 2 мин"
    project: str    # имя папки проекта, пусто, если хук не знает cwd
    title: str      # название сессии
    body: str       # коротко, как в баннере на Mac
    urgent: bool    # вопрос или запрос, а не "готово"
    full: str = ""  # полный текст в Markdown для ленты Tossling и ntfy, пусто, если хук его не собирал


class SendError(Exception):
    pass


class Channel:
    name = ""
    label = ""
    # канал сам отвечает на запросы разрешений (кнопки в Telegram): обычное уведомление о таком запросе не нужно
    handles_approvals = False
    # канал молчит, пока приложение Agentmeister на телефоне получает свои push (remote_approve.phone_push)
    yields_to_phone_app = False

    def configured(self):
        raise NotImplementedError

    def mode(self):
        raise NotImplementedError

    def on(self):
        """Включен ли канал. Быстрая проверка для хука, без запуска чужих программ."""
        return self.mode() != "off"

    def send(self, msg):
        raise NotImplementedError


class Telegram(Channel):
    name = "telegram"
    label = "Telegram"
    handles_approvals = True

    def configured(self):
        return telegram.configured()

    def mode(self):
        return telegram.mode() if self.configured() else "off"

    def send(self, msg):
        title, text = push_text(msg)
        try:
            telegram.send(title, "", text)
        except telegram.TelegramError as e:
            raise SendError(str(e)) from None


def push_text(msg, body="full", long=False):
    """Заголовок и текст пуша: "Проект: Сессия" и сообщение. У вопроса и запроса разрешения сообщение начинается
    с того, что случилось ("Нужно разрешение. Bash"), у "Готово" это последний ответ агента без времени хода.
    long берет полный текст (msg.full) вместо короткого. В режиме title на сервер уходит только проект и что
    случилось: без названия сессии, текста вопроса и команды."""
    if body == "title":
        return msg.project or msg.agent, msg.head
    title = ": ".join(part for part in (msg.project, msg.title) if part) or msg.agent
    text = (msg.full if long else "") or msg.body
    if msg.urgent and text:
        return title, f"{msg.head}. {text}"
    return title, text or msg.head


class Tossling(Channel):
    """Пресет ntfy: сервер Tossling, канал agentmeister, сервер и токен у tossling на этом Mac или вручную."""
    name = "tossling"
    label = "Tossling"
    yields_to_phone_app = True

    def configured(self):
        return ntfy_alert.configured()

    def mode(self):
        # сначала config: configured() запускает программу tossling, а у выключенного канала незачем ее ждать
        value = ntfy_alert.phone_mode()
        return value if value != "off" and self.configured() else "off"

    def on(self):
        return ntfy_alert.phone_mode() != "off"

    def send(self, msg):
        mode = ntfy_alert.body_mode()
        title, text = push_text(msg, mode, long=True)
        try:
            ntfy_alert.publish(ntfy_alert.AGENTMEISTER_TOPIC, text, title=title, priority=4 if msg.urgent else 3,
                               markdown=bool(msg.full) and mode != "title")
        except ntfy_alert.AlertError as e:
            raise SendError(str(e)) from None


class Ntfy(Channel):
    name = "ntfy"
    label = "ntfy"

    def configured(self):
        return ntfy_channel.configured()

    def mode(self):
        return ntfy_channel.mode()

    def send(self, msg):
        mode = ntfy_channel.body_mode()
        title, text = push_text(msg, mode, long=True)
        try:
            ntfy_channel.send(title, text, priority=4 if msg.urgent else 3, markdown=bool(msg.full) and mode != "title")
        except ntfy_alert.AlertError as e:
            raise SendError(str(e)) from None


class Bark(Channel):
    name = "bark"
    label = "Bark"

    def configured(self):
        return bark_channel.configured()

    def mode(self):
        return bark_channel.mode()

    def send(self, msg):
        title, text = push_text(msg, bark_channel.body_mode())
        try:
            bark_channel.send(title, text, urgent=msg.urgent)
        except bark_channel.BarkError as e:
            raise SendError(str(e)) from None


class Gotify(Channel):
    name = "gotify"
    label = "Gotify"

    def configured(self):
        return gotify_channel.configured()

    def mode(self):
        return gotify_channel.mode()

    def send(self, msg):
        title, text = push_text(msg, gotify_channel.body_mode())
        try:
            gotify_channel.send(title, text, urgent=msg.urgent)
        except gotify_channel.GotifyError as e:
            raise SendError(str(e)) from None


class Webhook(Channel):
    name = "webhook"
    label = "Webhook"

    def configured(self):
        return webhook_channel.configured()

    def mode(self):
        return webhook_channel.mode()

    def send(self, msg):
        data = webhook_channel.payload(msg.agent, msg.head, msg.project, msg.title, msg.body, msg.urgent,
                                       webhook_channel.body_mode())
        try:
            webhook_channel.send(data)
        except webhook_channel.WebhookError as e:
            raise SendError(str(e)) from None


class Pushover(Channel):
    name = "pushover"
    label = "Pushover"

    def configured(self):
        return pushover_channel.configured()

    def mode(self):
        return pushover_channel.mode()

    def send(self, msg):
        title, text = push_text(msg, pushover_channel.body_mode())
        try:
            pushover_channel.send(title, text, urgent=msg.urgent)
        except pushover_channel.PushoverError as e:
            raise SendError(str(e)) from None


class Apprise(Channel):
    name = "apprise"
    label = "Apprise"

    def configured(self):
        return apprise_channel.configured()

    def mode(self):
        return apprise_channel.mode()

    def send(self, msg):
        title, text = push_text(msg, apprise_channel.body_mode())
        try:
            apprise_channel.send(title, text, urgent=msg.urgent)
        except apprise_channel.AppriseError as e:
            raise SendError(str(e)) from None


ALL = (Telegram(), Tossling(), Ntfy(), Bark(), Gotify(), Webhook(), Pushover(), Apprise())


def by_name(name):
    return next((ch for ch in ALL if ch.name == name), None)


def any_on():
    return any(ch.on() for ch in ALL)


def targets(approval_pending=lambda: False, later=None, app_tells=True):
    """Каналы, в которые это сообщение надо отправить сейчас. Проверка "не за Mac" дергает ioreg, поэтому
    делается один раз и только если какому-то каналу она нужна. approval_pending зовется лишь для каналов,
    которые сами отвечают на запросы разрешений. В список later попадают каналы, которые молчат только потому, что ты
    сейчас за Mac. app_tells=False: приложение на телефоне о таком событии не сообщает, и уступать ему незачем."""
    out, away, app = [], None, None
    for ch in ALL:
        mode = ch.mode()
        if mode == "off":
            continue
        if ch.yields_to_phone_app and app_tells:
            if app is None:
                import remote_approve
                app = remote_approve.phone_push()
            if app:
                continue
        if mode == "away":
            if away is None:
                away = presence.away()
            if not away:
                if later is not None:
                    later.append(ch)
                continue
        if ch.handles_approvals and approval_pending():
            continue
        out.append(ch)
    return out


def last_errors():
    try:
        with open(STATUS) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def record(name, error=None):
    """Запомнить итог отправки в канал: текст ошибки или None после удачной. Под замком: сессии шлют одновременно."""
    if error is None and name not in last_errors():
        return
    try:
        with locked(STATUS):
            data = last_errors()
            data.pop(name, None)
            if error is not None:
                data[name] = {"at": int(time.time()), "text": str(error)[:300]}
            write_json(STATUS, data)
    except OSError:
        pass
