import base64
import contextlib
import fcntl
import http.server
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                "libexec", "agentmeister", "lib"))
import notify  # noqa: E402
import headsup  # noqa: E402,F401
import claude_proc  # noqa: E402
import mnrhlib  # noqa: E402
import claude_settings  # noqa: E402
import swiftagent  # noqa: E402

# Тесты не должны зависеть от терминала, в котором их запустили: во вкладке Agentmeister есть AGENTMEISTER_TAB,
# в iTerm2 ITERM_SESSION_ID, и хук принял бы их за свою вкладку. Нужные значения тесты ставят сами. Переменные
# убираются только на время этого модуля: остальные тесты discover видят окружение как есть.
_TERMINAL_ENV = mock.patch.dict(os.environ)
# хук еще снимает заметки Heads up в историю (headsup.py): тесты уведомлений не должны писать в настоящую
_HEADSUP = mock.patch("headsup.from_hook", return_value=0)


# настоящий config не читается: с подключенным ntfy или Tossling хуки в тестах слали бы настоящие уведомления
_CONFIG_DIR = tempfile.mkdtemp()
_CONFIG = mock.patch("mnrhlib.CONFIG", os.path.join(_CONFIG_DIR, "config"))
_STATUS = mock.patch("channels.STATUS", os.path.join(_CONFIG_DIR, "channels.json"))


# отправка в каналы идет отдельным процессом, а тесты смотрят на нее здесь же. Задание проходит через JSON, как в жизни
_START_DELIVERY = notify.start_delivery
_DELIVERY = mock.patch.object(notify, "start_delivery", lambda job: notify.deliver(json.loads(json.dumps(job))))


def setUpModule():
    _DELIVERY.start()
    _TERMINAL_ENV.start()
    _HEADSUP.start()
    _CONFIG.start()
    _STATUS.start()
    for name in ("AGENTMEISTER_TAB", "ITERM_SESSION_ID", "TERM_PROGRAM", "LC_TERMINAL"):
        os.environ.pop(name, None)


def tearDownModule():
    _STATUS.stop()
    _CONFIG.stop()
    shutil.rmtree(_CONFIG_DIR, True)
    _HEADSUP.stop()
    _TERMINAL_ENV.stop()
    _DELIVERY.stop()


def pin_lang(case, lang):
    """Язык уведомлений берется из config или macOS: тест задает его сам."""
    patcher = mock.patch("mnrhlib.lang", return_value=lang)
    patcher.start()
    case.addCleanup(patcher.stop)


class BannerText(unittest.TestCase):
    """Текст уведомления по-английски, если язык не ru, и прежний русский для ru."""

    def messages(self, lang):
        pin_lang(self, lang)
        st = {"prompt_at": time.time() - 125, "last": ""}
        with mock.patch.object(notify, "after", return_value=0):
            return [notify.message_for({"hook_event_name": "Stop"}, st),
                    notify.message_for({"hook_event_name": "Stop"}, {"prompt_at": time.time() - 5}),
                    notify.message_for({"hook_event_name": "PermissionRequest"}, st, codex=True),
                    notify.message_for({"hook_event_name": "Notification", "notification_type": "permission_prompt",
                                               "message": "Claude needs your permission to use Bash"}, st),
                    notify.message_for({"hook_event_name": "Notification",
                                               "notification_type": "agent_needs_input"}, st),
                    notify.message_for({"hook_event_name": "Notification", "notification_type": "idle_prompt"}, st)]

    def test_english(self):
        self.assertEqual(self.messages("en"), [
            ("Done in 2m 5s", "Turn finished"), ("Done in 5s", "Turn finished"),
            ("Permission needed", "Codex is waiting for permission"), ("Permission needed", "Bash"),
            ("Answer needed", "Claude has a question"), ("Waiting for you", "Claude is waiting for your reply")])

    def test_russian(self):
        self.assertEqual(self.messages("ru"), [
            ("Готово за 2 мин 5 с", "Ход закончен"), ("Готово за 5 с", "Ход закончен"),
            ("Нужно разрешение", "Codex ждет разрешения"), ("Нужно разрешение", "Bash"),
            ("Нужен ответ", "Claude задаёт вопрос"), ("Ждёт тебя", "Claude ждёт ответа")])


class PlainText(unittest.TestCase):
    """Из ответа агента уходит разметка, а имена файлов, код и знаки внутри слов остаются."""

    def test_names_and_signs_stay(self):
        for text in ("Поправил parse_config и telegram_approve.py, теперь a > b, см. issue #12", "2*3 и x**2, y**2",
                     "ls *.py и *.md, (**/*.kt), (**/*.md)", "def f(*args, **kwargs)", "__init__.py и __main__.py",
                     "_private, _other", "cat log | grep x", "#12 закрыт", ">= 5", "**/build/** и **/*.kt"):
            with self.subTest(text):
                self.assertEqual(notify.plain(text), text)

    def test_markup_goes(self):
        for text, want in (("## Итог\n\n**Готово**, _почти_ *все*.", "Итог Готово, почти все."),
                           ("> цитата\n>> глубже\n* пункт\n- другой", "цитата глубже пункт - другой"),
                           ("Файл `a_b*c*.py` и ``x`y``, **код `__init__`**", "Файл a_b*c*.py и x`y, код __init__"),
                           ("***важно*** и __очень важно__", "важно и очень важно"),
                           ("**.env**, **/compact** и **PR**ы", ".env, /compact и PRы"),
                           ("| Файл | Итог |\n|---|:--:|\n| a_b.py | ok |", "Файл Итог a_b.py ok"),
                           ("до\n```py\nx = 1\n```\nпосле\n```\nобрыв", "до после обрыв"), (None, "")):
            with self.subTest(text):
                self.assertEqual(notify.plain(text), want)

    def test_long_answer_is_cut(self):
        self.assertEqual(len(notify.plain("слово " * 5000)), 180)
        started = time.monotonic()
        notify.plain("*a " * 100000 + "_b " * 100000)
        self.assertLess(time.monotonic() - started, 1)


class QuestionNotPermission(unittest.TestCase):
    """AskUserQuestion и ExitPlanMode приходят как permission_prompt, но это вопрос и план, а не разрешение."""

    def note(self, tool, transcript=None):
        return notify.message_for({"hook_event_name": "Notification", "notification_type": "permission_prompt",
                                   "message": f"Claude needs your permission to use {tool}",
                                   "transcript_path": transcript}, {})

    def transcript(self, *questions):
        tmp = tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False)
        self.addCleanup(os.remove, tmp.name)
        ask = {"type": "tool_use", "id": "t1", "name": "AskUserQuestion",
               "input": {"questions": [{"question": q, "header": "h", "options": []} for q in questions]}}
        for row in ({"type": "user", "message": {"role": "user", "content": "hi"}},
                    {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "x"}, ask]}}):
            tmp.write(json.dumps(row) + "\n")
        tmp.close()
        return tmp.name

    def test_question_shows_its_text(self):
        pin_lang(self, "en")
        self.assertEqual(self.note("AskUserQuestion", self.transcript("Which library?")), ("Answer needed", "Which library?"))
        self.assertEqual(self.note("AskUserQuestion", self.transcript("A?", "B?", "C?")), ("Answer needed", "A? (+2 more)"))

    def note_full(self, tool, transcript):
        return notify.message_for({"hook_event_name": "Notification", "notification_type": "permission_prompt",
                                   "message": f"Claude needs your permission to use {tool}",
                                   "transcript_path": transcript}, {}, text=notify.full_text)

    def rich_transcript(self, tool, inp):
        tmp = tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False)
        self.addCleanup(os.remove, tmp.name)
        call = {"type": "tool_use", "id": "t1", "name": tool, "input": inp}
        tmp.write(json.dumps({"type": "assistant", "message": {"role": "assistant", "content": [call]}}) + "\n")
        tmp.close()
        return tmp.name

    def test_question_carries_its_options(self):
        pin_lang(self, "en")
        path = self.rich_transcript("AskUserQuestion", {"questions": [
            {"question": "Which library?", "header": "Lib", "options": [
                {"label": "Ktor", "description": "already in the project"}, {"label": "Retrofit"}]},
            {"question": "Which screens?", "header": "Screens", "multiSelect": True,
             "options": [{"label": "Home"}, {"label": "Settings"}]}]})
        # баннер и короткий пуш: первый вопрос и его варианты
        self.assertEqual(self.note("AskUserQuestion", path), ("Answer needed", "Which library? Ktor / Retrofit (+1 more)"))
        # лента Tossling и ntfy: все вопросы с вариантами и пояснениями
        self.assertEqual(self.note_full("AskUserQuestion", path)[1],
                         "**Which library?**\n1. Ktor — already in the project\n2. Retrofit\n\n"
                         "**Which screens?** _(pick any)_\n1. Home\n2. Settings")

    def test_plan_goes_to_the_feed_in_full(self):
        pin_lang(self, "en")
        path = self.rich_transcript("ExitPlanMode", {"plan": "## Plan\n1. Add the screen\n2. Wire it"})
        self.assertEqual(self.note_full("ExitPlanMode", path), ("Plan needs approval", "## Plan\n1. Add the screen\n2. Wire it"))
        self.assertEqual(self.note("ExitPlanMode", path), ("Plan needs approval", "Claude proposes a plan"))

    def bare(self, transcript, full=False):
        """Claude Code пишет просто "Claude needs your permission", без имени инструмента."""
        payload = {"hook_event_name": "Notification", "notification_type": "permission_prompt",
                   "message": "Claude needs your permission", "transcript_path": transcript}
        return notify.message_for(payload, {}, text=notify.full_text) if full else notify.message_for(payload, {})

    def test_bare_permission_shows_the_command(self):
        pin_lang(self, "en")
        path = self.rich_transcript("Bash", {"command": "rm -rf build_dir | tee log", "description": "Clean the build"})
        self.assertEqual(self.bare(path), ("Permission needed", "Bash: rm -rf build_dir | tee log — Clean the build"))
        self.assertEqual(self.bare(path, full=True),
                         ("Permission needed", "**Bash** — Clean the build\n```\nrm -rf build_dir | tee log\n```"))
        # и когда инструмент назван, подробности тоже идут
        self.assertEqual(self.note("Bash", path)[1], "Bash: rm -rf build_dir | tee log — Clean the build")

    def test_bare_permission_hides_secrets(self):
        pin_lang(self, "en")
        path = self.rich_transcript("Bash", {"command": "curl -H 'Authorization: Bearer abcdef123456' x"})
        self.assertNotIn("abcdef123456", self.bare(path)[1])
        self.assertTrue(self.bare(path)[1].endswith(" (shown in part)"))
        self.assertTrue(self.bare(path, full=True)[1].endswith("\n(shown in part)"))

    def test_bare_question_is_a_question(self):
        pin_lang(self, "en")
        self.assertEqual(self.bare(self.transcript("Which library?")), ("Answer needed", "Which library?"))

    def test_answered_call_is_not_pending(self):
        pin_lang(self, "en")
        path = self.rich_transcript("Bash", {"command": "ls"})
        with open(path, "a") as f:
            f.write(json.dumps({"type": "user", "message": {"role": "user", "content": [
                {"type": "tool_result", "tool_use_id": "t1", "content": "ok"}]}}) + "\n")
        self.assertEqual(self.bare(path), ("Permission needed", "Claude needs your permission"))

    def test_subagent_call_comes_from_its_transcript(self):
        # в главной переписке висит сам вызов Agent, а разрешение просит инструмент внутри субагента
        pin_lang(self, "en")
        path = self.rich_transcript("Agent", {"prompt": "do things"})
        self.assertEqual(self.bare(path), ("Permission needed", "Claude needs your permission"))
        folder = os.path.join(path[: -len(".jsonl")], "subagents")
        os.makedirs(folder)
        self.addCleanup(shutil.rmtree, path[: -len(".jsonl")])

        def agent(name, call, age):
            p = os.path.join(folder, f"agent-{name}.jsonl")
            with open(p, "w") as f:
                f.write(json.dumps({"type": "assistant", "message": {"role": "assistant", "content": [
                    {"type": "tool_use", "id": name, "name": call[0], "input": call[1]}]}}) + "\n")
            os.utime(p, (time.time() - age, time.time() - age))

        agent("old", ("Bash", {"command": "make old"}), 60)
        agent("new", ("Bash", {"command": "git push"}), 1)
        self.assertEqual(self.bare(path), ("Permission needed", "Bash: git push"))

    def free(self):
        """Главный агент запустил workflow и закончил ход."""
        path = self.rich_transcript("Workflow", {"script": "x"})
        with open(path, "a") as f:
            f.write(json.dumps({"type": "user", "message": {"role": "user", "content": [
                {"type": "tool_result", "tool_use_id": "t1", "content": "started"}]}}) + "\n")
        return path

    def workflow(self, transcript, run, name, agents):
        """Папка workflow рядом с перепиской. agents: {id: (метка, вызов или None, сколько секунд молчит)}."""
        root = transcript[: -len(".jsonl")]
        folder, scripts = os.path.join(root, "subagents", "workflows", run), os.path.join(root, "workflows", "scripts")
        if not os.path.isdir(root):
            self.addCleanup(shutil.rmtree, root)
        os.makedirs(folder)
        os.makedirs(scripts, exist_ok=True)
        open(os.path.join(scripts, f"{name}-{run}.js"), "w").close()
        for agent, (label, call, age) in agents.items():
            path = os.path.join(folder, f"agent-{agent}.jsonl")
            with open(path[: -len(".jsonl")] + ".meta.json", "w") as f:
                json.dump({"agentType": "workflow-subagent", "description": label, "workflowPhase": "Build"}, f)
            with open(path, "w") as f:
                part = {"type": "tool_use", "id": agent, "name": call[0], "input": call[1]} if call else {"type": "text", "text": "hi"}
                f.write(json.dumps({"type": "assistant", "message": {"role": "assistant", "content": [part]}}) + "\n")
            os.utime(path, (time.time() - age, time.time() - age))
        return folder

    def test_workflow_agent_is_named(self):
        # workflow идет в фоне: в главной переписке ожидающего вызова нет
        path = self.free()
        self.workflow(path, "wf_1a2b-3c", "api-review", {"a1": ("read:schema", None, 0)})
        self.workflow(path, "wf_4d5e-6f", "webhook-fixes", {
            "b1": ("build:retry", ("Bash", {"command": "git push"}), 2), "b2": ("build:docs", ("Bash", {"command": "make docs"}), 40)})
        pin_lang(self, "ru")
        self.assertEqual(self.bare(path), ("Нужно разрешение", "Агент build:retry из webhook-fixes просит разрешить Bash: git push"))
        pin_lang(self, "en")
        self.assertEqual(self.bare(path), ("Permission needed", "Agent build:retry from webhook-fixes asks to allow Bash: git push"))
        self.assertEqual(self.bare(path, full=True)[1],
                         "Agent `build:retry` from `webhook-fixes` asks to allow:\n\n**Bash**\n```\ngit push\n```")
        # хук назвал агента сам: догадываться по времени незачем
        payload = {"hook_event_name": "Notification", "notification_type": "permission_prompt",
                   "message": "Claude needs your permission to use Bash", "transcript_path": path, "agent_id": "b2"}
        self.assertEqual(notify.message_for(payload, {})[1], "Agent build:docs from webhook-fixes asks to allow Bash: make docs")

    def test_main_agent_asks_before_the_workflow(self):
        pin_lang(self, "en")
        path = self.rich_transcript("Bash", {"command": "make release"})
        folder = self.workflow(path, "wf_1a2b-3c", "api-review", {"a1": ("read:schema", ("Bash", {"command": "ls"}), 0)})
        self.assertEqual(self.bare(path)[1], "Bash: make release")
        # главный давно ждет свою команду, а агент workflow только что записал вызов: спрашивает он
        os.utime(path, (time.time() - 600, time.time() - 600))
        self.assertEqual(self.bare(path)[1], "Agent read:schema from api-review asks to allow Bash: ls")
        # молчат оба: у агента просто идет долгая команда
        os.utime(os.path.join(folder, "agent-a1.jsonl"), (time.time() - 300, time.time() - 300))
        self.assertEqual(self.bare(path)[1], "Bash: make release")

    def test_workflow_names_are_untrusted(self):
        pin_lang(self, "en")
        path = self.free()
        folder = self.workflow(path, "wf_1a2b-3c", "n" * 90, {"a1": ("x\n\x1b[31m" + "y" * 500, ("Bash", {"command": "git push"}), 0)})
        body = self.bare(path)[1]
        self.assertTrue(body.endswith(" asks to allow Bash: git push") and len(body) < 120 and "\x1b" not in body, body)
        # за ссылкой внутри папки сессии может лежать чужая переписка
        real = os.path.join(path[: -len(".jsonl")], "elsewhere")
        os.rename(folder, real)
        os.symlink(real, folder)
        self.assertEqual(self.bare(path), ("Permission needed", "Claude needs your permission"))

    def test_request_of_a_workflow_agent_is_still_open(self):
        path = self.free()
        folder = self.workflow(path, "wf_1a2b-3c", "api-review", {"a1": ("read:schema", ("Bash", {"command": "ls"}), 3600)})
        # запрос с телефона ждет ответа, пока у агента висит этот вызов: раньше его считали уже отвеченным
        self.assertTrue(notify.unanswered(path, "Bash", "a1"))
        # на вызов главного агента ответили на Mac. То, что в это время у агента workflow идет своя команда, его не касается
        self.assertFalse(notify.unanswered(path, "Bash"))
        self.assertFalse(notify.unanswered(path, "Edit", "a1"))
        with open(os.path.join(folder, "agent-a1.jsonl"), "a") as f:
            f.write(json.dumps({"type": "user", "message": {"role": "user", "content": [
                {"type": "tool_result", "tool_use_id": "a1", "content": "ok"}]}}) + "\n")
        self.assertFalse(notify.unanswered(path, "Bash", "a1"))

    def batch(self, *calls, answered=()):
        """Пачка вызовов одного сообщения, как ее пишет Claude Code: каждый вызов своей строкой с тем же id."""
        tmp = tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False)
        self.addCleanup(os.remove, tmp.name)

        def row(kind, message):
            tmp.write(json.dumps({"type": kind, "message": dict(message, role=kind)}) + "\n")

        # вызов из прошлого сообщения, оставшийся без ответа, к этому запросу не относится
        row("assistant", {"id": "old", "content": [{"type": "tool_use", "id": "t-old", "name": "Bash", "input": {"command": "make old"}}]})
        for i, (name, inp) in enumerate(calls):
            row("assistant", {"id": "new", "content": [{"type": "tool_use", "id": f"t{i}", "name": name, "input": inp}]})
        for i in answered:
            row("user", {"content": [{"type": "tool_result", "tool_use_id": f"t{i}", "content": "ok"}]})
        tmp.close()
        return tmp.name

    def test_batch_names_the_call_that_is_asked_about(self):
        pin_lang(self, "en")
        rm, status, read = ("Bash", {"command": "rm -rf ~/work"}), ("Bash", {"command": "git status"}), ("Read", {"file_path": "/x"})
        path = self.batch(rm, status, read)
        self.assertEqual(self.note("Bash", path)[1], "Bash: rm -rf ~/work (+1 more)")
        self.assertEqual(self.bare(path)[1], "Bash: rm -rf ~/work (+2 more)")
        self.assertEqual(self.bare(path, full=True)[1], "**Bash**\n```\nrm -rf ~/work\n```\n\n(+2 more)")
        # на первый вызов уже ответили: очередь дошла до второго, а названный инструмент важнее порядка
        self.assertEqual(self.bare(self.batch(rm, status, read, answered=(0,)))[1], "Bash: git status (+1 more)")
        self.assertEqual(self.note("Read", path)[1], "Read: /x")
        # ответили на все: старый вызов без ответа не показываем
        self.assertEqual(self.bare(self.batch(rm, answered=(0,)))[1], "Claude needs your permission")
        long = self.batch(("Bash", {"command": "echo " + "x" * 400}), status)
        self.assertTrue(self.note("Bash", long)[1].endswith("… (+1 more)"))
        self.assertEqual(len(self.note("Bash", long)[1]), 180)

    def test_question_without_transcript(self):
        pin_lang(self, "ru")
        self.assertEqual(self.note("AskUserQuestion"), ("Нужен ответ", "Claude задаёт вопрос"))
        self.assertEqual(self.note("AskUserQuestion", "/nonexistent.jsonl"), ("Нужен ответ", "Claude задаёт вопрос"))

    def test_plan(self):
        pin_lang(self, "en")
        self.assertEqual(self.note("ExitPlanMode"), ("Plan needs approval", "Claude proposes a plan"))

    def test_real_permission_unchanged(self):
        pin_lang(self, "en")
        self.assertEqual(self.note("Bash"), ("Permission needed", "Bash"))


class TosslingPush(unittest.TestCase):
    def test_completion_uses_project_title_full_text_and_icon(self):
        pin_lang(self, "en")
        sid = "a812d4fa-e535-463a-8369-f1433fa25652"
        payload = {"session_id": sid, "hook_event_name": "Stop", "cwd": "/work/agentmeister",
                   "last_assistant_message": "Finished the build"}
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(notify, "STATE", tmp), \
                mock.patch.object(notify, "enabled", return_value=True), \
                mock.patch.object(notify, "after", return_value=20), \
                mock.patch.object(notify.time, "time", return_value=1741), \
                mock.patch.object(notify, "app_tab", return_value=sid), \
                mock.patch.object(notify, "watching", return_value=True), \
                mock.patch.object(notify.channels.telegram, "configured", return_value=False), \
                mock.patch.object(notify.ntfy_alert, "phone_mode", return_value="always"), \
                mock.patch.object(notify.ntfy_alert, "endpoint", return_value=("https://example.com", "test")), \
                mock.patch.object(notify.ntfy_alert, "publisher_token", side_effect=["project-token", ""]), \
                mock.patch("ntfy_alert.open_post") as send:
            for codex, agent in ((False, "Claude Code"), (True, "Codex")):
                with self.subTest(agent=agent), mock.patch.object(sys, "stdin", io.StringIO(json.dumps(payload))):
                    notify.save_state(sid, {"prompt_at": 1000})
                    send.reset_mock()
                    self.assertEqual(notify.hook(codex=codex), 0)
                    send.assert_called_once()
                    expected_token = "test" if codex else "project-token"
                    self.assertEqual(send.call_args.args[0].get_header("Authorization"), f"Bearer {expected_token}")
                    self.assertEqual(json.loads(send.call_args.args[0].data), {
                        "topic": "agentmeister", "title": "agentmeister", "message": "Finished the build", "markdown": True,
                        "priority": 3, "icon": notify.ntfy_alert.AGENTMEISTER_ICON,
                    })


class AwayThreshold(unittest.TestCase):
    """Порог "не за Mac" общий для каналов: notify_away, без него прежний telegram_away, без обоих 120 с."""

    def setUp(self):
        fd, self.conf = tempfile.mkstemp()
        os.close(fd)
        self.addCleanup(os.remove, self.conf)
        patcher = mock.patch("mnrhlib.CONFIG", self.conf)
        patcher.start()
        self.addCleanup(patcher.stop)

    def write(self, text):
        with open(self.conf, "w") as f:
            f.write(text)

    def test_default(self):
        self.assertEqual(notify.presence.away_after(), 120)

    def test_old_telegram_value_is_read(self):
        self.write("telegram_away=300\n")
        self.assertEqual(notify.presence.away_after(), 300)

    def test_new_value_wins_and_replaces_old(self):
        self.write("telegram_away=300\nnotify_away=60\n")
        self.assertEqual(notify.presence.away_after(), 60)
        notify.presence.set_away_after("45")
        with open(self.conf) as f:
            self.assertEqual(f.read(), "notify_away=45\n")

    def test_telegram_command_sets_shared_value(self):
        with contextlib.redirect_stdout(io.StringIO()), mock.patch.object(notify.telegram, "configured", return_value=False):
            self.assertEqual(notify.telegram.main(["away", "600"]), 0)
        self.assertEqual(notify.presence.away_after(), 600)


class PhoneTargets(unittest.TestCase):
    """Какие каналы получат сообщение: режим, "не за Mac" и запросы, на которые канал отвечает сам."""

    class Fake(notify.channels.Channel):
        def __init__(self, name, mode, approvals=False):
            self.name, self._mode, self.handles_approvals = name, mode, approvals

        def configured(self):
            return self._mode != "off"

        def mode(self):
            return self._mode

    def names(self, chans, away, pending=False):
        presence_away = mock.Mock(return_value=away)
        with mock.patch.object(notify.channels, "ALL", chans), mock.patch.object(notify.presence, "away", presence_away):
            out = [ch.name for ch in notify.channels.targets(lambda: pending)]
        return out, presence_away.call_count

    def test_modes(self):
        chans = (self.Fake("tg", "away", approvals=True), self.Fake("ts", "always"), self.Fake("off", "off"))
        self.assertEqual(self.names(chans, away=True), (["tg", "ts"], 1))
        self.assertEqual(self.names(chans, away=False), (["ts"], 1))

    def test_presence_checked_only_when_needed(self):
        self.assertEqual(self.names((self.Fake("ts", "always"),), away=False), (["ts"], 0))

    def test_pending_approval_skips_only_the_answering_channel(self):
        chans = (self.Fake("tg", "always", approvals=True), self.Fake("ts", "always"))
        self.assertEqual(self.names(chans, away=True, pending=True), (["ts"], 0))

    def test_tossling_yields_to_the_agentmeister_phone_app(self):
        import remote_approve
        ts = self.Fake("tossling", "always")
        ts.yields_to_phone_app = True
        chans = (ts, self.Fake("tg", "always"))
        with tempfile.TemporaryDirectory() as tmp:
            state = os.path.join(tmp, "state.json")
            with mock.patch.object(remote_approve, "STATE", state):
                for push, want in ((1, ["tg"]), (0, ["tossling", "tg"])):
                    with self.subTest(push=push):
                        with open(state, "w") as f:
                            json.dump({"on": True, "phones": 1, "push": push, "at": time.time()}, f)
                        self.assertEqual(self.names(chans, away=True)[0], want)
                        # о проверках CI приложение на телефоне не сообщает: Tossling не уступает
                        with mock.patch.object(notify.channels, "ALL", chans):
                            self.assertEqual([ch.name for ch in notify.channels.targets(app_tells=False)], ["tossling", "tg"])
                # приложение на Mac не запущено: state.json устарел, и Tossling снова получает уведомления
                with open(state, "w") as f:
                    json.dump({"on": True, "phones": 1, "push": 1, "at": time.time() - 3600}, f)
                self.assertEqual(self.names(chans, away=True)[0], ["tossling", "tg"])

    def test_real_tossling_channel_yields(self):
        self.assertTrue(notify.channels.Tossling.yields_to_phone_app)
        self.assertFalse(notify.channels.Telegram.yields_to_phone_app)

    def test_send_error_is_logged_and_other_channels_still_get_it(self):
        bad, good = self.Fake("bad", "always"), self.Fake("good", "always")
        bad.send = mock.Mock(side_effect=notify.channels.SendError("HTTP 500"))
        good.send = mock.Mock()
        pin_lang(self, "en")
        sid = "b812d4fa-e535-463a-8369-f1433fa25652"
        payload = {"session_id": sid, "hook_event_name": "Notification", "notification_type": "agent_needs_input",
                   "cwd": "/work/agentmeister"}
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(notify, "STATE", tmp), \
                mock.patch.object(notify, "enabled", return_value=True), \
                mock.patch.object(notify, "app_tab", return_value=sid), \
                mock.patch.object(notify, "watching", return_value=True), \
                mock.patch.object(notify, "log_error") as log, \
                mock.patch.object(notify.channels, "ALL", (bad, good)), \
                mock.patch.object(sys, "stdin", io.StringIO(json.dumps(payload))):
            notify.save_state(sid, {"prompt_at": 1000})
            self.assertEqual(notify.hook(), 0)
        log.assert_called_once_with("bad: HTTP 500")
        self.assertEqual(notify.channels.last_errors()["bad"]["text"], "HTTP 500")
        self.assertNotIn("good", notify.channels.last_errors())
        notify.channels.record("bad")
        self.assertEqual(notify.channels.last_errors(), {})
        msg = good.send.call_args.args[0]
        self.assertEqual((msg.agent, msg.project, msg.urgent), ("Claude Code", "agentmeister", True))


class Delivery(unittest.TestCase):
    """Отправка в каналы отдельным процессом: хук не ждет сеть, а зависший канал не мешает остальным."""

    def test_a_silent_channel_does_not_hold_the_others(self):
        slow, fast = PhoneTargets.Fake("slow", "always"), PhoneTargets.Fake("fast", "always")
        got = threading.Event()
        # slow дождется, пока fast получит свое: по очереди такого не случилось бы
        slow.send = lambda msg: (_ for _ in ()).throw(notify.channels.SendError("timed out" if got.wait(5) else "no fast"))
        fast.send = lambda msg: got.set()
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(notify, "STATE", tmp):
            self.assertTrue(notify.send_to([slow, fast], None))
            with open(os.path.join(tmp, "errors.log")) as f:
                self.assertIn("slow: timed out", f.read())
        self.addCleanup(notify.channels.record, "slow")
        self.assertEqual(notify.channels.last_errors()["slow"]["text"], "timed out")

    def test_the_hook_leaves_the_job_to_a_detached_process(self):
        """Настоящий процесс: канал молчит дольше, чем живет хук, а вебхук все равно доходит."""
        root = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, root, True)
        out = os.path.join(root, "sent")
        # подставной канал пишет в файл вместо сети, sitecustomize подменяет список каналов в процессе отправки
        with open(os.path.join(root, "sitecustomize.py"), "w") as f:
            f.write(f"""import sys, time
sys.path.insert(0, {os.path.dirname(notify.__file__)!r})
import channels
class Fake(channels.Channel):
    name = "fake"
    def mode(self): return "always"
    def send(self, msg):
        time.sleep(1)
        open({out!r}, "w").write(msg.head + " " + msg.body)
channels.ALL = (Fake(),)
""")
        env = {"HOME": root, "XDG_CONFIG_HOME": root, "PYTHONPATH": root}
        job = {"payload": {"session_id": "c812d4fa-e535-463a-8369-f1433fa25652"}, "prompt_at": None,
               "msg": notify.channels.Message("Codex", "Готово", "app", "", "Текст", False)._asdict()}
        with mock.patch.dict(os.environ, env):
            started = time.monotonic()
            _START_DELIVERY(job)
            self.assertLess(time.monotonic() - started, 0.9)
        deadline = time.monotonic() + 20
        while not (os.path.exists(out) and os.path.getsize(out)) and time.monotonic() < deadline:
            time.sleep(0.05)
        with open(out) as f:
            self.assertEqual(f.read(), "Готово Текст")

    SID = "c812d4fa-e535-463a-8369-f1433fa25652"

    def leave(self, event, away, status="waiting", seconds=0, between=None, agent="claude", **state):
        """Прогнать хук и процесс отправки: away это ответы проверки "не за Mac" по порядку, последний повторяется.
        Возвращает, сколько сообщений ушло на телефон и сколько баннеров показано."""
        import telegram_approve
        pin_lang(self, "ru")
        phone = PhoneTargets.Fake("tg", "away", approvals=True)
        phone.send = mock.Mock()
        answers, clock = list(away), [time.time()]

        def nap(step):
            clock[0] += step
            if between:
                between(notify)

        payload = {"session_id": self.SID, "cwd": "/w/app", **event}
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(notify, "STATE", tmp), \
                mock.patch.object(notify, "enabled", return_value=True), \
                mock.patch.object(notify, "app_tab", return_value=self.SID), \
                mock.patch.object(notify, "signal_tab_done"), \
                mock.patch.object(notify, "codex_terminal", return_value="/dev/ttys001"), \
                mock.patch.object(notify, "watching", return_value=False), \
                mock.patch.object(notify, "ensure_app", return_value=True), \
                mock.patch.object(notify, "session_title", return_value=""), \
                mock.patch.object(notify, "post", return_value="ok") as post, \
                mock.patch.object(notify.channels, "ALL", (phone,)), \
                mock.patch.object(notify.presence, "away", side_effect=lambda: answers.pop(0) if len(answers) > 1 else answers[0]), \
                mock.patch.object(notify.presence, "away_after", return_value=120), \
                mock.patch.object(telegram_approve, "session_status", lambda sid: status), \
                mock.patch.object(telegram_approve, "DIR", tmp), \
                mock.patch.object(notify.time, "sleep", nap), mock.patch.object(notify.time, "time", lambda: clock[0]), \
                mock.patch.object(sys, "stdin", io.StringIO(json.dumps(payload))):
            notify.save_state(self.SID, {"prompt_at": clock[0] - 90, **state})
            self.assertEqual(notify.hook(codex=agent == "codex"), 0)
            self.state = notify.load_state(self.SID)
        return phone.send.call_count, post.call_count

    ASK = {"hook_event_name": "Notification", "notification_type": "permission_prompt", "message": "Claude needs your permission to use Bash"}
    DONE = {"hook_event_name": "Stop", "last_assistant_message": "Готово"}
    IDLE = {"hook_event_name": "Notification", "notification_type": "idle_prompt"}

    def test_a_request_reaches_the_phone_once_you_leave(self):
        self.assertEqual(self.leave(self.ASK, [False, False, False, True]), (1, 1))
        # полчаса за Mac: сообщение так и не понадобилось, а процесс вышел
        self.assertEqual(self.leave(self.ASK, [False]), (0, 1))
        # на запрос ответили на Mac, сессию закрыли
        for status in ("busy", "idle", None):
            self.assertEqual(self.leave(self.ASK, [False, True], status=status), (0, 1))
        # начался новый запрос или пришло другое уведомление
        self.assertEqual(self.leave(self.ASK, [False, True], between=lambda n: n.save_state(self.SID, {"prompt_at": 1})), (0, 1))
        self.assertEqual(self.leave(self.ASK, [False, True], between=lambda n: n.mark(self.SID, n.load_state(self.SID)["prompt_at"], phone="x")), (0, 1))

    def test_a_finished_turn_only_if_you_left_right_away(self):
        self.assertEqual(self.leave(self.DONE, [False] * 12 + [True], status="idle"), (1, 1))
        # ушел через несколько минут: ответ уже видел на Mac
        self.assertEqual(self.leave(self.DONE, [False] * 25 + [True], status="idle"), (0, 1))
        self.assertEqual(self.leave(self.DONE, [False, True], status=None), (0, 1))

    def test_the_buttons_hook_that_also_waits_keeps_telegram(self):
        import telegram_approve

        def pending(n):
            with open(os.path.join(telegram_approve.DIR, "a.pending"), "w") as f:
                json.dump({"sid": self.SID, "message_id": None, "at": time.time(), "later": True}, f)
        self.assertEqual(self.leave(self.ASK, [False, True], between=pending), (0, 1))

    def test_codex_request_waits_while_the_session_file_stands_still(self):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl") as f:
            ask = {"hook_event_name": "PermissionRequest", "tool_name": "Bash", "transcript_path": f.name}
            self.assertEqual(self.leave(ask, [False] * 4 + [True], agent="codex"), (1, 1))

            def grow(n):
                f.write("x")
                f.flush()
            self.assertEqual(self.leave(ask, [False] * 4 + [True], agent="codex", between=grow), (0, 1))

    def test_waiting_for_you_goes_where_nothing_was_said(self):
        self.assertEqual(self.leave(self.IDLE, [True], status="idle"), (1, 1))
        self.assertEqual(self.leave(self.IDLE, [True], status="idle", notified=True), (1, 0))
        self.assertEqual(self.leave(self.IDLE, [True], status="idle", phone="x"), (0, 1))
        self.assertEqual(self.leave(self.IDLE, [True], status="idle", phone="x", notified=True), (0, 0))
        # короткий ход: о нем не пишем, а запрос, который ждал отправки, снят
        with mock.patch.object(notify, "after", return_value=600):
            self.assertEqual(self.leave(self.DONE, [True], status="idle", phone="x"), (0, 0))
        self.assertNotIn("phone", self.state)

    def test_a_process_that_does_not_start_sends_from_the_hook(self):
        with mock.patch.object(notify.subprocess, "Popen", side_effect=OSError("fork")), \
                mock.patch.object(notify, "log_error"), mock.patch.object(notify, "deliver") as deliver:
            _START_DELIVERY({"payload": {}})
        deliver.assert_called_once()


def empty_config(case):
    """Пустой временный config до и после теста: настройки каналов из одного теста не доходят до хуков в других."""
    path = mnrhlib.CONFIG

    def clear():
        with open(path, "w"):
            pass
    clear()
    case.addCleanup(clear)


class NtfyChannel(unittest.TestCase):
    """Канал ntfy: случайный канал, авторизация, только заголовок на ntfy.sh, CLI."""

    def setUp(self):
        empty_config(self)
        self.keys = {}
        for name, fn in (("find", lambda account, service="agentmeister.notify": self.keys.get((service, account), "")),
                         ("save", lambda account, value, label, service="agentmeister.notify": self.keys.update({(service, account): value}) or True),
                         ("delete", lambda account, service="agentmeister.notify": self.keys.pop((service, account), None))):
            patcher = mock.patch.object(notify.keychain, name, fn)
            patcher.start()
            self.addCleanup(patcher.stop)

    def cli(self, *args, stdin=""):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), mock.patch.object(sys, "stdin", io.StringIO(stdin)):
            code = notify.ntfy_channel.main(list(args))
        return code, out.getvalue()

    def sent(self, title="t", text="m", priority=3):
        with mock.patch("ntfy_alert.open_post") as urlopen:
            notify.ntfy_channel.send(title, text, priority)
        req = urlopen.call_args.args[0]
        return req.full_url, req.get_header("Authorization"), json.loads(req.data)

    def test_setup_makes_random_topic_and_turns_on(self):
        pin_lang(self, "en")
        code, out = self.cli("setup")
        self.assertEqual(code, 0)
        topic = notify.ntfy_channel.topic()
        self.assertRegex(topic, r"^agentmeister-[A-Za-z0-9]{20}$")
        self.assertEqual((notify.ntfy_channel.mode(), notify.ntfy_channel.body_mode()), ("away", "title"))
        self.assertIn("https://ntfy.sh/" + topic, out)
        self.assertIn("anyone who knows the topic name", out)
        self.cli("topic", "new")
        self.assertNotEqual(notify.ntfy_channel.topic(), topic)

    def test_public_server_without_token(self):
        self.cli("setup", "--topic", "agentmeister-abc")
        url, auth, data = self.sent("Claude Code: Done", "proj", 3)
        self.assertEqual((url, auth), ("https://ntfy.sh", None))
        self.assertEqual(data, {"topic": "agentmeister-abc", "message": "proj", "title": "Claude Code: Done",
                                "priority": 3, "icon": notify.ntfy_alert.AGENTMEISTER_ICON})

    def test_own_server_with_token_or_login(self):
        self.assertEqual(self.cli("setup", "--server", "https://ntfy.example.com/", "--topic", "ag")[0], 0)
        self.assertEqual(notify.ntfy_channel.body_mode(), "full")
        self.assertEqual(self.cli("token", stdin="tk_abc\n")[0], 0)
        self.assertEqual(self.keys, {("agentmeister.notify", "ntfy"): "tk_abc"})
        self.assertEqual(self.sent()[:2], ("https://ntfy.example.com", "Bearer tk_abc"))
        self.cli("token", stdin="me:pw")
        self.assertEqual(self.sent()[1], "Basic bWU6cHc=")
        self.cli("forget")
        self.assertEqual((self.keys, notify.ntfy_channel.configured(), notify.ntfy_channel.mode()), ({}, False, "off"))

    def test_bad_input(self):
        self.assertEqual(self.cli("setup", "--server", "ntfy.example.com")[0], 2)
        self.assertEqual(self.cli("setup", "--topic", "bad topic")[0], 2)
        self.assertFalse(notify.ntfy_channel.configured())
        self.assertEqual(self.cli("away")[0], 1)

    def test_hook_sends_only_title_and_project_to_ntfy_sh(self):
        pin_lang(self, "en")
        self.cli("setup", "--topic", "agentmeister-abc")
        self.cli("always")
        sid = "c812d4fa-e535-463a-8369-f1433fa25652"
        payload = {"session_id": sid, "hook_event_name": "Notification", "notification_type": "permission_prompt",
                   "message": "Claude needs your permission to use Bash", "cwd": "/work/secret-project"}
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(notify, "STATE", tmp), \
                mock.patch.object(notify, "enabled", return_value=True), \
                mock.patch.object(notify, "app_tab", return_value=sid), \
                mock.patch.object(notify, "watching", return_value=True), \
                mock.patch.object(notify, "session_title", return_value="Rotate the prod keys"), \
                mock.patch.object(notify.telegram, "configured", return_value=False), \
                mock.patch.object(notify.ntfy_alert, "endpoint", return_value=None), \
                mock.patch.object(sys, "stdin", io.StringIO(json.dumps(payload))), \
                mock.patch("ntfy_alert.open_post") as urlopen:
            notify.save_state(sid, {"prompt_at": 1000})
            self.assertEqual(notify.hook(), 0)
        data = json.loads(urlopen.call_args.args[0].data)
        self.assertEqual((data["title"], data["message"], data["priority"]),
                         ("secret-project", "Permission needed", 4))
        self.assertNotIn("markdown", data)

    def test_hook_sends_full_answer_in_markdown(self):
        """Баннер на Mac короткий, а в ленту ntfy и Tossling уходит весь ответ с Markdown, без времени хода."""
        pin_lang(self, "en")
        self.cli("setup", "--server", "https://ntfy.example.com", "--topic", "ag")
        self.cli("always")
        sid = "c812d4fa-e535-463a-8369-f1433fa25652"
        answer = "Merged the PR.\n\n" + "\n".join(f"- step {i} done and checked" for i in range(20))
        payload = {"session_id": sid, "hook_event_name": "Stop", "last_assistant_message": answer, "cwd": "/work/app"}
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(notify, "STATE", tmp), \
                mock.patch.object(notify, "enabled", return_value=True), \
                mock.patch.object(notify, "after", return_value=0), \
                mock.patch.object(notify, "app_tab", return_value=sid), \
                mock.patch.object(notify, "watching", return_value=False), \
                mock.patch.object(notify, "ensure_app", return_value=True), \
                mock.patch.object(notify, "post", return_value="ok") as post, \
                mock.patch.object(notify, "session_title", return_value="Fix picker"), \
                mock.patch.object(notify.telegram, "configured", return_value=False), \
                mock.patch.object(notify.ntfy_alert, "endpoint", return_value=None), \
                mock.patch.object(sys, "stdin", io.StringIO(json.dumps(payload))), \
                mock.patch("ntfy_alert.open_post") as urlopen:
            notify.save_state(sid, {"prompt_at": time.time() - 90})
            self.assertEqual(notify.hook(), 0)
        banner = post.call_args.args[2]
        self.assertTrue(banner.endswith("…") and len(banner) == 180 and "\n" not in banner)
        data = json.loads(urlopen.call_args.args[0].data)
        self.assertEqual((data["title"], data["message"], data["markdown"]), ("app: Fix picker", answer, True))


class BarkChannel(unittest.TestCase):
    """Bark: ключ из адреса приложения, только заголовок на api.day.app, шифрование AES-256-CBC как в приложении."""

    def setUp(self):
        empty_config(self)
        self.keys = {}
        for name, fn in (("find", lambda account, service="agentmeister.notify": self.keys.get((service, account), "")),
                         ("save", lambda account, value, label, service="agentmeister.notify": self.keys.update({(service, account): value}) or True),
                         ("delete", lambda account, service="agentmeister.notify": self.keys.pop((service, account), None))):
            patcher = mock.patch.object(notify.keychain, name, fn)
            patcher.start()
            self.addCleanup(patcher.stop)

    def cli(self, *args, stdin=""):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), mock.patch.object(sys, "stdin", io.StringIO(stdin)):
            code = notify.bark_channel.main(list(args))
        return code, out.getvalue()

    def sent(self, urgent=False):
        with mock.patch("ntfy_alert.open_post") as urlopen:
            notify.bark_channel.send("Claude Code: Answer needed", "Which branch?", urgent)
        req = urlopen.call_args.args[0]
        return req.full_url, json.loads(req.data)

    def decrypt(self, data):
        key = self.keys[("agentmeister.notify", "bark-key")]
        r = subprocess.run(["/usr/bin/openssl", "enc", "-d", "-aes-256-cbc", "-K", key.encode().hex(),
                            "-iv", data["iv"].encode().hex()], input=base64.b64decode(data["ciphertext"]),
                           capture_output=True, check=True)
        return json.loads(r.stdout)

    def test_parse_key(self):
        self.assertEqual(notify.bark_channel.parse_key("https://api.day.app/AbC123xyz/Hello"), ("https://api.day.app", "AbC123xyz"))
        self.assertEqual(notify.bark_channel.parse_key(" AbC123xyz "), (None, "AbC123xyz"))
        self.assertEqual(notify.bark_channel.parse_key("https://bark.example.com:8080/k1/"), ("https://bark.example.com:8080", "k1"))

    def test_setup_from_app_url_on_stdin(self):
        pin_lang(self, "en")
        code, out = self.cli("setup", stdin="https://api.day.app/AbC123xyz/\n")
        self.assertEqual(code, 0)
        self.assertEqual(self.keys, {("agentmeister.notify", "bark"): "AbC123xyz"})
        self.assertEqual((notify.bark_channel.mode(), notify.bark_channel.body_mode()), ("away", "title"))
        self.assertIn("bark encrypt on", out)
        url, data = self.sent(urgent=True)
        self.assertEqual(url, "https://api.day.app/push")
        self.assertEqual(data, {"device_key": "AbC123xyz", "level": "timeSensitive", "title": "Claude Code: Answer needed",
                                "body": "Which branch?", "group": "Agentmeister", "icon": notify.ntfy_alert.AGENTMEISTER_ICON})

    def test_bad_key(self):
        self.assertEqual(self.cli("setup", "not a key!")[0], 2)
        self.assertFalse(notify.bark_channel.configured())

    def test_encryption_hides_everything_but_the_key(self):
        pin_lang(self, "en")
        self.cli("setup", "AbC123xyz")
        code, out = self.cli("encrypt", "on")
        self.assertEqual(code, 0)
        key = self.keys[("agentmeister.notify", "bark-key")]
        self.assertRegex(key, r"^[A-Za-z0-9]{32}$")
        self.assertIn("Key " + key, out)
        self.assertEqual(notify.bark_channel.body_mode(), "full")
        # ключ не уходит в аргументы другой программы: шифрует CommonCrypto в этом процессе
        with mock.patch.object(notify.subprocess, "run", side_effect=AssertionError("subprocess")):
            _, first = self.sent()
            _, second = self.sent()
        self.assertEqual(set(first), {"device_key", "level", "ciphertext", "iv"})
        self.assertNotEqual(first["iv"], second["iv"])
        self.assertEqual(self.decrypt(first), {"title": "Claude Code: Answer needed", "body": "Which branch?",
                                               "group": "Agentmeister", "icon": notify.ntfy_alert.AGENTMEISTER_ICON})
        self.cli("encrypt", "off")
        self.assertNotIn(("agentmeister.notify", "bark-key"), self.keys)
        self.assertIn("title", self.sent()[1])

    def test_unknown_device_key(self):
        err = notify.bark_channel.urllib.error.HTTPError(
            "https://api.day.app/push", 400, "x", {},
            io.BytesIO(b'{"code":400,"message":"failed to get device token: failed to get [x] device token"}'))
        self.cli("setup", "AbC123xyz")
        with mock.patch("ntfy_alert.open_post", side_effect=err), \
                self.assertRaisesRegex(notify.bark_channel.BarkError, "ключ устройства"):
            notify.bark_channel.send("t", "b")

    def test_forget_and_own_server(self):
        self.cli("setup", "https://bark.example.com/k1")
        self.assertEqual((notify.bark_channel.server(), notify.bark_channel.body_mode()), ("https://bark.example.com", "full"))
        self.cli("server", "auto")
        self.assertEqual(notify.bark_channel.server(), "https://api.day.app")
        self.cli("encrypt", "on")
        self.cli("forget")
        self.assertEqual((self.keys, notify.bark_channel.mode()), ({}, "off"))


class GotifyChannel(unittest.TestCase):
    """Gotify: свой сервер, токен приложения в заголовке, приоритеты для Android-клиента."""

    def setUp(self):
        empty_config(self)
        self.keys = {}
        for name, fn in (("find", lambda account, service="agentmeister.notify": self.keys.get((service, account), "")),
                         ("save", lambda account, value, label, service="agentmeister.notify": self.keys.update({(service, account): value}) or True),
                         ("delete", lambda account, service="agentmeister.notify": self.keys.pop((service, account), None))):
            patcher = mock.patch.object(notify.keychain, name, fn)
            patcher.start()
            self.addCleanup(patcher.stop)

    def cli(self, *args, stdin=""):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), mock.patch.object(sys, "stdin", io.StringIO(stdin)):
            code = notify.gotify_channel.main(list(args))
        return code, out.getvalue()

    def sent(self, urgent):
        with mock.patch("ntfy_alert.open_post") as urlopen:
            notify.gotify_channel.send("Codex: Done", "app", urgent)
        req = urlopen.call_args.args[0]
        return req.full_url, req.get_header("X-gotify-key"), json.loads(req.data)

    def test_setup_and_priorities(self):
        self.assertEqual(self.cli("setup", "https://gotify.example.com/", stdin="AbCdEf123\n")[0], 0)
        self.assertEqual(self.keys, {("agentmeister.notify", "gotify"): "AbCdEf123"})
        self.assertEqual((notify.gotify_channel.mode(), notify.gotify_channel.body_mode()), ("away", "full"))
        self.assertEqual(self.sent(True), ("https://gotify.example.com/message", "AbCdEf123",
                                           {"title": "Codex: Done", "message": "app", "priority": 8}))
        self.assertEqual(self.sent(False)[2]["priority"], 4)
        self.assertEqual(self.cli("priority", "10", "0")[0], 0)
        self.assertEqual((self.sent(True)[2]["priority"], self.sent(False)[2]["priority"]), (10, 0))
        self.assertEqual(self.cli("priority", "11", "4")[0], 2)

    def test_bad_input(self):
        self.assertEqual(self.cli("setup", "gotify.example.com", stdin="x")[0], 2)
        self.assertEqual(self.cli("setup", "https://gotify.example.com", stdin="")[0], 1)
        self.assertFalse(notify.gotify_channel.configured())
        self.assertEqual(self.cli("away")[0], 1)

    def test_client_token_is_explained(self):
        self.cli("setup", "https://gotify.example.com", stdin="client-token")
        err = notify.gotify_channel.urllib.error.HTTPError("https://gotify.example.com/message", 401, "x", {}, io.BytesIO(b"{}"))
        with mock.patch("ntfy_alert.open_post", side_effect=err), \
                self.assertRaisesRegex(notify.gotify_channel.GotifyError, "токен приложения"):
            notify.gotify_channel.send("t", "m")

    def test_forget(self):
        self.cli("setup", "https://gotify.example.com", stdin="t")
        self.cli("forget")
        self.assertEqual((self.keys, notify.gotify_channel.server(), notify.gotify_channel.mode()), ({}, "", "off"))


class KeychainCase(unittest.TestCase):
    """Пустой config и подменная Связка ключей для тестов каналов."""

    def setUp(self):
        empty_config(self)
        self.keys = {}
        for name, fn in (("find", lambda account, service="agentmeister.notify": self.keys.get((service, account), "")),
                         ("save", lambda account, value, label, service="agentmeister.notify": self.keys.update({(service, account): value}) or True),
                         ("delete", lambda account, service="agentmeister.notify": self.keys.pop((service, account), None))):
            patcher = mock.patch.object(notify.keychain, name, fn)
            patcher.start()
            self.addCleanup(patcher.stop)

    def run_cli(self, module, *args, stdin=""):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), mock.patch.object(sys, "stdin", io.StringIO(stdin)):
            code = module.main(list(args))
        return code, out.getvalue()


class WebhookChannel(KeychainCase):
    def test_setup_send_and_title_only(self):
        w = notify.webhook_channel
        self.assertEqual(self.run_cli(w, "setup", stdin="https://hooks.example.com/x?token=s3cret\n")[0], 0)
        self.assertEqual(self.keys, {("agentmeister.notify", "webhook"): "https://hooks.example.com/x?token=s3cret"})
        self.assertEqual((w.mode(), w.body_mode(), w.host()), ("away", "full", "hooks.example.com"))
        self.assertNotIn("s3cret", w.describe())
        self.run_cli(w, "auth", stdin="Bearer abc")
        msg = notify.channels.Message("Codex", "Answer needed", "app", "Session", "Which branch?", True)
        with mock.patch("ntfy_alert.open_post") as urlopen:
            notify.channels.Webhook().send(msg)
        req = urlopen.call_args.args[0]
        self.assertEqual((req.full_url, req.get_header("Authorization")), ("https://hooks.example.com/x?token=s3cret", "Bearer abc"))
        data = json.loads(req.data)
        self.assertEqual((data["title"], data["message"], data["project"], data["urgent"]),
                         ("Codex: Answer needed", "Session\n\nWhich branch?", "app", True))
        self.assertEqual(data["text"], "Codex: Answer needed\nSession\n\nWhich branch?")
        self.run_cli(w, "body", "title")
        with mock.patch("ntfy_alert.open_post") as urlopen:
            notify.channels.Webhook().send(msg)
        data = json.loads(urlopen.call_args.args[0].data)
        self.assertEqual((data["message"], data["session"]), ("app", ""))
        self.run_cli(w, "forget")
        self.assertEqual((self.keys, w.mode()), ({}, "off"))

    def test_bad_url(self):
        self.assertEqual(self.run_cli(notify.webhook_channel, "setup", stdin="hooks.example.com")[0], 2)
        self.assertEqual(self.keys, {})


class Redirects(KeychainCase):
    """Сервер отвечает переадресацией: сообщение не дошло, и об этом надо сказать, а токен новому адресу не отдавать."""

    def setUp(self):
        super().setUp()
        pin_lang(self, "ru")
        self.seen, case = [], self

        class Moves(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                self.rfile.read(int(self.headers.get("Content-Length") or 0))
                case.seen.append("POST " + self.path)
                self.send_response(case.code)
                self.send_header("Location", case.location)
                self.end_headers()

            def do_GET(self):
                case.seen.append("GET " + self.path)
                self.send_response(200)
                self.end_headers()

            def log_message(self, *args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Moves)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True).start()
        self.url = f"http://127.0.0.1:{server.server_port}"
        self.code, self.location = 301, "/"
        # запрос к локальному серверу не должен уйти через прокси из окружения
        env = mock.patch.dict(os.environ, {"no_proxy": "127.0.0.1", "NO_PROXY": "127.0.0.1"})
        env.start()
        self.addCleanup(env.stop)

    def test_a_redirect_is_an_error_with_the_new_address(self):
        a, g, b = notify.ntfy_alert, notify.gotify_channel, notify.bark_channel
        notify.write_config(notify_gotify_server=self.url, notify_bark_server=self.url)
        self.keys.update({("agentmeister.notify", "gotify"): "APP", ("agentmeister.notify", "bark"): "KEY"})
        for send, error, path in ((lambda: a.post(self.url, "tk_x", {"topic": "t"}), a.AlertError, "/"),
                                  (lambda: g.send("t", "m"), g.GotifyError, "/message"),
                                  (lambda: b.send("t", "m"), b.BarkError, "/push")):
            for code in (301, 302, 303, 307, 308):
                with self.subTest(path=path, code=code):
                    self.seen.clear()
                    self.code, self.location = code, "https://me:pw@new.example.com" + path
                    with self.assertRaisesRegex(error, f"HTTP {code}, сервер переадресует на https://new.example.com, "):
                        send()
                    self.assertEqual(self.seen, ["POST " + path])

    def test_webhook_answers_with_a_result_page(self):
        w = notify.webhook_channel
        self.keys[("agentmeister.notify", "webhook")] = self.url + "/hook/s3cret"
        # Google Apps Script принял запрос и показывает страницу с итогом
        for self.code in (302, 303):
            self.location = "https://result.example.com/echo?key=1"
            self.assertEqual(w.send({}), self.code)
        self.assertEqual(self.seen, ["POST /hook/s3cret"] * 2)
        for self.code, self.location in ((301, "https://new.example.com/hook/s3cret"), (307, "https://new.example.com/x"),
                                         (302, "https://127.0.0.1/hook/s3cret"), (302, "https://www.example.com/hook/s3cret/"),
                                         (303, "https://127.0.0.1/")):
            with self.subTest(self.code), self.assertRaises(w.WebhookError) as ctx:
                w.send({})
            self.assertIn("запрос не дошел", str(ctx.exception))
            self.assertNotIn("s3cret", str(ctx.exception))
        self.assertFalse([line for line in self.seen if line.startswith("GET")])


class PushoverChannel(KeychainCase):
    def test_setup_and_send(self):
        p = notify.pushover_channel
        self.assertEqual(self.run_cli(p, "setup", stdin="uUSER\naTOKEN\n")[0], 0)
        self.assertEqual(self.keys, {("agentmeister.notify", "pushover-user"): "uUSER", ("agentmeister.notify", "pushover"): "aTOKEN"})
        self.assertEqual((p.mode(), p.body_mode()), ("away", "title"))
        with mock.patch("urllib.request.urlopen") as urlopen:
            p.send("Claude Code: Permission needed", "app", urgent=True)
        req = urlopen.call_args.args[0]
        self.assertEqual(req.full_url, "https://api.pushover.net/1/messages.json")
        self.assertEqual(dict(notify.pushover_channel.urllib.parse.parse_qsl(req.data.decode())),
                         {"token": "aTOKEN", "user": "uUSER", "title": "Claude Code: Permission needed", "message": "app", "priority": "1"})

    def test_errors_and_missing_half(self):
        p = notify.pushover_channel
        self.assertEqual(self.run_cli(p, "setup", stdin="only-one")[0], 2)
        self.run_cli(p, "setup", stdin="u t")
        err = p.urllib.error.HTTPError(p.API, 400, "x", {}, io.BytesIO(b'{"status":0,"errors":["application token is invalid"]}'))
        with mock.patch("urllib.request.urlopen", side_effect=err), \
                self.assertRaisesRegex(p.PushoverError, "application token is invalid"):
            p.send("t", "m")


class AppriseChannel(unittest.TestCase):
    def setUp(self):
        empty_config(self)
        self.home = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.home, True)
        self.exe = os.path.join(self.home, "apprise")
        a = notify.apprise_channel
        for name, value in (("CONFIGS", (os.path.join(self.home, "apprise.yml"),)), ("SEARCH", (self.home,))):
            patcher = mock.patch.object(a, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        patcher = mock.patch.object(a.shutil, "which", return_value=None)
        patcher.start()
        self.addCleanup(patcher.stop)

    def install(self, config=True):
        with open(self.exe, "w") as f:
            f.write("#!/bin/sh\n")
        os.chmod(self.exe, 0o755)
        if config:
            with open(os.path.join(self.home, "apprise.yml"), "w") as f:
                f.write("urls:\n  - json://localhost\n")

    def test_needs_binary_and_config(self):
        a = notify.apprise_channel
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(a.main(["away"]), 1)
        self.install(config=False)
        self.assertFalse(a.configured())
        self.install()
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(a.main(["away"]), 0)
        self.assertEqual((a.mode(), a.body_mode()), ("away", "title"))

    def test_body_goes_through_stdin(self):
        a = notify.apprise_channel
        self.install()
        with contextlib.redirect_stdout(io.StringIO()):
            a.main(["tag", "phone"])
        with mock.patch.object(a.subprocess, "run", return_value=mock.Mock(returncode=0, stdout="", stderr="")) as run:
            a.send("Codex: Done", "secret command text", urgent=False)
        args, kwargs = run.call_args
        self.assertEqual(args[0], [self.exe, "-t", "Codex: Done", "-n", "info", "-g", "phone"])
        self.assertEqual(kwargs["input"], "secret command text")
        with mock.patch.object(a.subprocess, "run", return_value=mock.Mock(returncode=1, stdout="", stderr="x\nno services\n")), \
                self.assertRaisesRegex(a.AppriseError, "no services"):
            a.send("t", "m")


class TosslingPreset(unittest.TestCase):
    """Tossling как пресет ntfy: настройки tossling CLI или адрес вручную с токеном из Связки ключей."""

    def setUp(self):
        self.conf = mnrhlib.CONFIG
        empty_config(self)
        self.keys = {}
        patcher = mock.patch.object(notify.keychain, "find",
                                    lambda account, service="agentmeister.notify": self.keys.get((service, account), ""))
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_old_phone_mode_is_read_and_replaced(self):
        with open(self.conf, "w") as f:
            f.write("notify_phone=always\n")
        self.assertEqual(notify.ntfy_alert.phone_mode(), "always")
        notify.ntfy_alert.set_mode("away")
        with open(self.conf) as f:
            self.assertEqual(f.read(), "notify_tossling=away\n")

    def test_endpoint_from_cli_then_manual(self):
        cli = {"server": "https://t.example.com/", "token": "tk_room"}
        with mock.patch.object(notify.ntfy_alert, "tossling_config", return_value=cli):
            self.assertEqual(notify.ntfy_alert.endpoint(), ("https://t.example.com", "tk_room"))
            self.assertEqual(notify.ntfy_alert.source(), "cli")
            # другой сервер вручную: токен комнаты от него не годится, нужен токен публикации
            notify.write_config(notify_tossling_server="https://other.example.com")
            self.assertIsNone(notify.ntfy_alert.endpoint())
            self.keys[("agentmeister.notify", "tossling")] = "tk_pub"
            self.assertEqual(notify.ntfy_alert.endpoint(), ("https://other.example.com", "tk_pub"))
            self.assertEqual(notify.ntfy_alert.source(), "manual")

    def test_tossling_is_not_started_while_the_channel_is_off(self):
        with tempfile.TemporaryDirectory() as tmp:
            program, log = os.path.join(tmp, "tossling"), os.path.join(tmp, "log")
            with open(program, "w") as f:
                f.write(f"#!/bin/sh\necho \"$@\" >> {log}\necho '{{\"server\": \"https://t.example.com\", \"token\": \"tk\"}}'\n")
            os.chmod(program, 0o755)
            with mock.patch.object(notify.ntfy_alert, "tossling_path", return_value=program):
                notify.ntfy_alert.set_mode("off")
                self.assertEqual(notify.channels.Tossling().mode(), "off")
                self.assertFalse(os.path.exists(log))
                notify.ntfy_alert.set_mode("always")
                self.assertEqual(notify.channels.Tossling().mode(), "always")
                self.assertTrue(os.path.exists(log))

    def test_token_saved_before_129_is_still_read(self):
        self.keys[("agentmeister.tossling", "https://t.example.com")] = "tk_old"
        with mock.patch.object(notify.ntfy_alert, "tossling_config", return_value={}):
            notify.write_config(notify_tossling_server="https://t.example.com")
            self.assertEqual(notify.ntfy_alert.endpoint(), ("https://t.example.com", "tk_old"))

    def test_title_only_body(self):
        msg = notify.channels.Message("Codex", "Answer needed", "app", "Session", "Which branch?", True)
        self.assertEqual(notify.channels.push_text(msg, "title"), ("app", "Answer needed"))
        self.assertEqual(notify.channels.push_text(msg, "full"), ("app: Session", "Answer needed. Which branch?"))
        done = notify.channels.Message("Claude Code", "Done in 2 min", "app", "Fix picker", "Merged the PR.", False,
                                       full="Merged the PR.\n\n- tests pass")
        self.assertEqual(notify.channels.push_text(done), ("app: Fix picker", "Merged the PR."))
        self.assertEqual(notify.channels.push_text(done, long=True), ("app: Fix picker", "Merged the PR.\n\n- tests pass"))
        self.assertEqual(notify.channels.push_text(done, "title", long=True), ("app", "Done in 2 min"))
        bare = notify.channels.Message("Codex", "Permission needed", "", "", "Bash", True)
        self.assertEqual(notify.channels.push_text(bare, long=True), ("Codex", "Permission needed. Bash"))

    def test_full_text_fits_ntfy_limit(self):
        self.assertEqual(notify.full_text("  # Title\n\ntext  "), "# Title\n\ntext")
        long = "Ответ\n```\n" + "строка кода\n" * 400
        out = notify.full_text(long)
        self.assertLessEqual(len(out.encode()), notify.FULL_BYTES)
        self.assertTrue(out.endswith("…\n```"))
        self.assertEqual(out.count("```"), 2)


class HelpText(unittest.TestCase):
    """agentmeister notify -h по-английски, если язык не ru, и прежний русский для ru."""

    def usage(self, lang):
        pin_lang(self, lang)
        out = io.StringIO()
        with mock.patch.object(notify, "after", return_value=30), contextlib.redirect_stdout(out):
            notify.usage()
        return out.getvalue()

    def test_english(self):
        text = self.usage("en")
        self.assertIn("agentmeister notify on | off     turn on or off\n", text)
        self.assertIn("(now 30s, default 20)", text)
        self.assertIn("Installed by agentmeister setup:", text)
        self.assertNotRegex(text, "[а-яё]")

    def test_russian(self):
        text = self.usage("ru")
        self.assertIn("agentmeister notify on | off     включить или выключить\n", text)
        self.assertIn("(сейчас 30 с, по умолчанию 20)", text)
        self.assertIn("Ставит agentmeister setup:", text)


class Setting(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.user = self.file("user.json")
        self.legacy = self.file("legacy.json")
        self.managed = self.file("managed.json")

    def file(self, name, data=None):
        path = os.path.join(self.dir, name)
        if data is not None:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                json.dump(data, f)
        return path

    def get(self, cwd=None):
        return claude_settings.setting("inputNeededNotifEnabled", cwd, self.user, self.legacy, self.managed)

    def test_missing_everywhere(self):
        self.assertIsNone(self.get())

    def test_order(self):
        self.file("legacy.json", {"inputNeededNotifEnabled": True})
        self.assertIs(self.get(), True)
        self.file("user.json", {"inputNeededNotifEnabled": False})
        self.assertIs(self.get(), False)
        proj = os.path.join(self.dir, "proj")
        self.file("proj/.claude/settings.local.json", {"inputNeededNotifEnabled": True})
        self.assertIs(self.get(proj), True)
        self.file("managed.json", {"inputNeededNotifEnabled": False})
        self.assertIs(self.get(proj), False)

    def test_broken_file_skipped(self):
        with open(self.user, "w") as f:
            f.write("{nope")
        self.file("legacy.json", {"inputNeededNotifEnabled": True})
        self.assertIs(self.get(), True)


class NativePush(unittest.TestCase):
    def native(self, env, enabled, **payload):
        p = {"hook_event_name": "Notification", "notification_type": "permission_prompt", "cwd": "/p"}
        p.update(payload)
        with mock.patch.dict(os.environ, env, clear=False), \
                mock.patch.object(claude_settings, "setting", lambda key, cwd=None: enabled):
            if "CLAUDE_CODE_BRIDGE_SESSION_ID" not in env:
                os.environ.pop("CLAUDE_CODE_BRIDGE_SESSION_ID", None)
            return notify.native_push(p)

    def test_remote_control_with_push_on(self):
        rc = {"CLAUDE_CODE_BRIDGE_SESSION_ID": "session_abc"}
        self.assertTrue(self.native(rc, True))
        self.assertTrue(self.native(rc, True, notification_type="elicitation_dialog"))

    def test_our_push_stays(self):
        rc = {"CLAUDE_CODE_BRIDGE_SESSION_ID": "session_abc"}
        self.assertFalse(self.native({}, True))
        self.assertFalse(self.native(rc, False))
        self.assertFalse(self.native(rc, None))
        # «Готово» и долгое ожидание Claude присылает, только если сам решит: их не отключаем
        self.assertFalse(self.native(rc, True, notification_type="idle_prompt"))
        self.assertFalse(self.native(rc, True, hook_event_name="Stop"))


class ClaudeNotify(unittest.TestCase):
    def test_prompt_installed_in_user_sounds_and_repaired_after_change(self):
        with tempfile.TemporaryDirectory() as home, mock.patch.object(notify, "HOME", home):
            target = os.path.join(home, "Library", "Sounds", "Agentmeister-Prompt.wav")
            source = os.path.join(os.path.dirname(notify.AGENT.src), "Agentmeister-Prompt.wav")
            with open(source, "rb") as f:
                expected = f.read()
            for _ in range(2):
                notify.install_sound()
                with open(target, "rb") as f:
                    self.assertEqual(f.read(), expected)
                with open(target, "wb") as f:
                    f.write(b"old sound")

    def test_helper_receives_post_arguments_and_confirms_delivery(self):
        def accept(args, **kwargs):
            self.assertEqual(args[:4], [notify.AGENT.bin, "post", "--title", "tab name"])
            self.assertFalse(kwargs.get("shell"))
            with open(args[args.index("--result") + 1], "w") as receipt:
                receipt.write("ok")

        with mock.patch.object(notify.subprocess, "Popen", side_effect=accept), \
                mock.patch.object(notify, "sound", return_value=True):
            self.assertEqual(notify.post("tab name", "", "ready", "test"), "ok")

    def test_interactive_question_without_tty(self):
        sid = "a812d4fa-e535-463a-8369-f1433fa25652"
        data = {"session_id": sid, "hook_event_name": "Notification", "notification_type": "agent_needs_input"}
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(claude_proc, "CLAUDE", tmp), \
                mock.patch.object(notify, "STATE", tmp), mock.patch.object(notify, "enabled", return_value=True), \
                mock.patch.object(notify, "own_terminal", return_value=None), \
                mock.patch.object(notify, "iterm_session", return_value=""), \
                mock.patch.object(notify, "ensure_app", return_value=True), \
                mock.patch.object(notify.channels.telegram, "configured", return_value=False), \
                mock.patch.object(notify.ntfy_alert, "configured", return_value=False), \
                mock.patch.object(notify, "post", side_effect=["open failed", "ok"]) as post:
            os.mkdir(os.path.join(tmp, "sessions"))
            for session, kind in [(sid, "headless"), ("another", "interactive"), (sid, "interactive"), (sid, "interactive")]:
                with open(claude_proc.session_file(123), "w") as f:
                    json.dump({"sessionId": session, "kind": kind, "entrypoint": "cli"}, f)
                with mock.patch.object(sys, "stdin", io.StringIO(json.dumps(data))):
                    self.assertEqual(notify.hook(), 0)
                if session != sid or kind != "interactive":
                    post.assert_not_called()
                self.assertEqual(bool(notify.load_state(sid).get("notified")), post.call_count == 2)
            self.assertEqual(post.call_count, 2)
            self.assertIsNone(post.call_args.args[-1])


class OtherMac(unittest.TestCase):
    """agentmeister notify remote: the app hears an event from another Mac and asks for a banner."""
    EVENT = {"mac": "Mac mini", "macId": "0a1b2c3d", "tab": "5F0C7A52-3B1E-4C4E-9B5A-2D9F1C0E7A11", "kind": "done", "title": "Webhooks",
             "project": "ledger", "agent": "codex", "text": "All **green**", "took": 95}

    def send(self, event, on=True, built=True, result="ok"):
        with contextlib.ExitStack() as stack:
            for fn, value in (("enabled", on), ("after", 20), ("ensure_app", built), ("cm_path", "/usr/local/bin/agentmeister")):
                stack.enter_context(mock.patch.object(notify, fn, return_value=value))
            stack.enter_context(mock.patch.object(notify, "tr", side_effect=lambda ru, en: en))
            stack.enter_context(mock.patch.object(notify, "log_error"))
            post = stack.enter_context(mock.patch.object(notify, "post", return_value=result))
            fallback = stack.enter_context(mock.patch.object(notify, "fallback_post", return_value=result))
            stack.enter_context(mock.patch.object(sys, "argv", ["notify.py", "notify", "remote"]))
            stack.enter_context(mock.patch.object(sys, "stdin", io.StringIO(event if isinstance(event, str) else json.dumps(event))))
            return notify.main(), post, fallback

    def test_banner_names_the_mac_and_leads_to_its_tab(self):
        code, post, _ = self.send(self.EVENT)
        self.assertEqual(code, 0)
        title, subtitle, body, sid, click = post.call_args.args
        self.assertEqual((title, subtitle, body), ("Mac mini · ledger: Done in 1m 35s", "Webhooks", "All green"))
        self.assertEqual(sid, "mac-0a1b2c3d-5f0c7a52-3b1e-4c4e-9b5a-2d9f1c0e7a11")
        self.assertEqual(click, "/usr/local/bin/agentmeister focus mac 0a1b2c3d 5f0c7a52-3b1e-4c4e-9b5a-2d9f1c0e7a11")

    def test_heads_follow_the_event(self):
        for change, head, body in (
                ({"kind": "approval", "ask": "permission", "text": "Bash: rm -rf *_old"}, "Permission needed", "Bash: rm -rf *_old"),
                ({"kind": "approval", "ask": "question", "text": ""}, "Answer needed", "Codex has a question"),
                ({"kind": "approval", "ask": "plan", "text": ""}, "Plan needs approval", "Codex proposes a plan"),
                ({"kind": "waiting", "text": ""}, "Waiting for you", "Codex is waiting for your reply"),
                ({"took": None}, "Done", "All green")):
            with self.subTest(head=head):
                _, post, _ = self.send({**self.EVENT, **change})
                self.assertEqual(post.call_args.args[0], "Mac mini · ledger: " + head)
                self.assertEqual(post.call_args.args[2], body)

    def test_stays_quiet_when_off_short_or_malformed(self):
        for event, on, code in ((self.EVENT, False, 0), ({**self.EVENT, "took": 5}, True, 0), ({**self.EVENT, "kind": "other"}, True, 0),
                                ("{", True, 2), ({**self.EVENT, "macId": "x; rm -rf /"}, True, 2), ([], True, 2)):
            with self.subTest(event=event, on=on):
                got, post, fallback = self.send(event, on=on)
                self.assertEqual(got, code)
                post.assert_not_called()
                fallback.assert_not_called()

    def test_odd_tab_never_reaches_the_command(self):
        _, post, _ = self.send({**self.EVENT, "tab": "$(id)"})
        self.assertEqual(post.call_args.args[4], "/usr/local/bin/agentmeister focus mac 0a1b2c3d")

    def test_falls_back_while_the_helper_builds_and_reports_a_failure(self):
        code, post, fallback = self.send(self.EVENT, built=False, result="denied")
        self.assertEqual(code, 1)
        post.assert_not_called()
        fallback.assert_called_once()

    def test_click_opens_the_link(self):
        tab = self.EVENT["tab"].lower()
        for args, url in ((("0a1b2c3d", tab), f"agentmeister://mac?id=0a1b2c3d&tab={tab}"), (("0a1b2c3d", "x&y"), "agentmeister://mac?id=0a1b2c3d"),
                          (("../etc", tab), None)):
            with mock.patch.object(notify.subprocess, "run", return_value=mock.Mock(returncode=0)) as run:
                self.assertEqual(notify.focus("mac", *args), 0 if url else 1)
                self.assertEqual([c.args[0] for c in run.call_args_list], [["open", url]] if url else [])


class AppTab(unittest.TestCase):
    TAB = "5f0c7a52-3b1e-4c4e-9b5a-2d9f1c0e7a11"

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        for name, value in (("APP_DIR", self.tmp.name), ("APP_FRONT", os.path.join(self.tmp.name, "front.json")),
                            ("APP_FOCUS", os.path.join(self.tmp.name, "focus.json"))):
            patcher = mock.patch.object(notify, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def front(self, tab, active):
        with open(notify.APP_FRONT, "w") as f:
            json.dump({"tab": tab, "active": active}, f)

    def test_completion_signals_the_claude_tab_whatever_the_banner(self):
        # the banner can be off, failed or skipped for a short turn: the tab still learns that Claude finished
        for event, result, watching, codex, enabled, expected in (
                ("Stop", "ok", False, False, True, True), ("idle_prompt", "ok", False, False, True, False),
                ("Stop", "failed", False, False, True, True), ("Stop", "ok", True, False, True, True),
                ("Stop", "ok", False, False, False, True),
                ("permission_prompt", "ok", False, False, True, False), ("Stop", "ok", False, True, True, False)):
            with self.subTest(event=event, result=result, watching=watching, codex=codex, enabled=enabled), \
                    contextlib.ExitStack() as stack:
                data = {"session_id": self.TAB, "hook_event_name": "Stop" if event == "Stop" else "Notification",
                        "notification_type": event, "cwd": "/tmp"}
                for fn, value in (("app_tab", self.TAB), ("enabled", enabled), ("after", 0), ("ensure_app", True),
                                  ("watching", watching), ("cm_path", ""), ("session_title", ""), ("post", result)):
                    stack.enter_context(mock.patch.object(notify, fn, return_value=value))
                stack.enter_context(mock.patch.object(notify, "STATE", self.tmp.name))
                stack.enter_context(mock.patch.object(notify.channels, "targets", return_value=[]))
                stack.enter_context(mock.patch.object(sys, "stdin", io.StringIO(json.dumps(data))))
                run = stack.enter_context(mock.patch.object(notify.subprocess, "run"))
                notify.save_state(self.TAB, {"prompt_at": time.time() - 90})
                self.assertEqual(notify.hook(codex=codex), 0)
                signals = [call.args[0] for call in run.call_args_list if call.args[0][0] == "/usr/bin/notifyutil"]
                self.assertEqual(signals, [["/usr/bin/notifyutil", "-p", "com.agentmeister.tab.complete." + self.TAB]] if expected else [])

    def test_tab_id_comes_from_env_and_must_be_a_uuid(self):
        with mock.patch.dict(os.environ, {notify.APP_TAB_ENV: self.TAB.upper()}):
            self.assertEqual(notify.app_tab(), self.TAB)
        with mock.patch.dict(os.environ, {notify.APP_TAB_ENV: "../etc"}):
            self.assertEqual(notify.app_tab(), "")

    def test_watching_only_when_this_tab_is_front_in_an_active_window(self):
        tty = "app:" + self.TAB
        self.assertFalse(notify.watching(notify.APP_BUNDLE, tty))
        self.front(self.TAB, True)
        self.assertTrue(notify.watching(notify.APP_BUNDLE, tty))
        self.front(self.TAB, False)
        self.assertFalse(notify.watching(notify.APP_BUNDLE, tty))
        self.front("00000000-0000-0000-0000-000000000000", True)
        self.assertFalse(notify.watching(notify.APP_BUNDLE, tty))

    SID = "a812d4fa-e535-463a-8369-f1433fa25652"

    def test_click_leaves_a_focus_request_and_opens_the_url(self):
        with mock.patch.object(notify.subprocess, "run", return_value=mock.Mock(returncode=0)) as run:
            self.assertEqual(notify.focus("app:" + self.TAB, notify.APP_BUNDLE), 0)
        with open(notify.APP_FOCUS) as f:
            request = json.load(f)
        self.assertEqual(request["tab"], self.TAB)
        self.assertNotIn("session", request)
        self.assertEqual(run.call_args.args[0], ["open", f"agentmeister://focus?tab={self.TAB}"])

    def test_click_carries_the_session_id(self):
        with mock.patch.object(notify.subprocess, "run", return_value=mock.Mock(returncode=0)) as run:
            notify.focus("app:" + self.TAB, notify.APP_BUNDLE, self.SID)
        with open(notify.APP_FOCUS) as f:
            self.assertEqual(json.load(f)["session"], self.SID)
        self.assertEqual(run.call_args_list[0].args[0],
                         ["open", f"agentmeister://focus?tab={self.TAB}&session={self.SID}"])
        self.assertEqual(run.call_count, 1)
        # кривой id сессии не попадает ни в ссылку, ни в запрос
        with mock.patch.object(notify.subprocess, "run", return_value=mock.Mock(returncode=0)) as run:
            notify.focus("app:" + self.TAB, notify.APP_BUNDLE, "x&tab=evil")
        self.assertEqual(run.call_args.args[0], ["open", f"agentmeister://focus?tab={self.TAB}"])

    def test_click_opens_the_app_by_bundle_when_the_url_fails(self):
        with mock.patch.object(notify.subprocess, "run",
                               side_effect=[mock.Mock(returncode=1), mock.Mock(returncode=0)]) as run:
            self.assertEqual(notify.focus("app:" + self.TAB, notify.APP_BUNDLE, self.SID), 0)
        self.assertEqual(run.call_args_list[1].args[0], ["open", "-b", notify.APP_BUNDLE])
        self.assertTrue(os.path.exists(notify.APP_FOCUS))

    def test_bad_tab_in_click_is_ignored(self):
        with mock.patch.object(notify.subprocess, "run") as run:
            self.assertEqual(notify.focus("app:nope", notify.APP_BUNDLE), 1)
        run.assert_not_called()
        self.assertFalse(os.path.exists(notify.APP_FOCUS))


class NotifyBuild(unittest.TestCase):
    """Сборка приложения: замок, фон из хука, уборка .build-*. swiftc и настоящий ~/Library не трогаются."""

    def setUp(self):
        pin_lang(self, "ru")  # тесты сверяют русский текст уведомления
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.agent = swiftagent.SwiftAgent("notify", "agentmeister Notify", "com.agentmeister.notify",
                                           app_dir=self.dir)
        patcher = mock.patch.object(notify, "AGENT", self.agent)
        patcher.start()
        self.addCleanup(patcher.stop)

    def hold_lock(self):
        fd = os.open(os.path.join(self.dir, ".notify.build.lock"), os.O_RDWR | os.O_CREAT)
        self.addCleanup(os.close, fd)
        fcntl.flock(fd, fcntl.LOCK_EX)

    def test_build_skips_when_another_process_holds_lock(self):
        self.hold_lock()
        self.assertTrue(self.agent.building())
        with mock.patch.object(swiftagent.subprocess, "run") as run:
            self.assertIsNone(self.agent.build(wait=False))
        run.assert_not_called()

    def test_build_lock_free_after_use(self):
        self.assertFalse(self.agent.building())
        with self.agent.build_lock(wait=False) as got:
            self.assertTrue(got)
        self.assertFalse(self.agent.building())

    def test_stale_build_dirs_removed_on_next_build(self):
        old, fresh = os.path.join(self.dir, ".build-old"), os.path.join(self.dir, ".build-fresh")
        for d in (old, fresh):
            os.makedirs(os.path.join(d, "x"))
        past = time.time() - 2 * swiftagent.STALE_BUILD
        os.utime(old, (past, past))
        with mock.patch.object(swiftagent.shutil, "which", return_value=None), \
                self.assertRaises(SystemExit):
            self.agent.build()
        self.assertFalse(os.path.exists(old))
        self.assertTrue(os.path.exists(fresh))

    def test_hook_starts_background_build_and_does_not_wait(self):
        with mock.patch.object(self.agent, "build") as build, \
                mock.patch.object(notify.shutil, "which", return_value="/usr/bin/swiftc"), \
                mock.patch.object(notify, "STATE", self.dir), \
                mock.patch.object(notify.subprocess, "Popen") as popen:
            self.assertFalse(notify.ensure_app(background=True))
        build.assert_not_called()
        args, kwargs = popen.call_args
        self.assertEqual(args[0][-1], "build-app")
        self.assertTrue(kwargs["start_new_session"])

    def test_hook_does_not_start_second_build(self):
        self.hold_lock()
        with mock.patch.object(notify, "STATE", self.dir), \
                mock.patch.object(notify.subprocess, "Popen") as popen:
            self.assertFalse(notify.ensure_app(background=True))
        popen.assert_not_called()
        with open(os.path.join(self.dir, "errors.log")) as f:
            self.assertIn("уже собирается", f.read())

    def test_hook_falls_back_to_osascript_while_building(self):
        sid = "a812d4fa-e535-463a-8369-f1433fa25652"
        data = {"session_id": sid, "hook_event_name": "Notification", "notification_type": "agent_needs_input",
                "message": "Какой вариант?", "cwd": "/work/project"}
        calls = []

        def run(args, **kwargs):
            calls.append(args)
            return mock.Mock(returncode=0, stdout="", stderr="")

        with mock.patch.object(notify, "STATE", self.dir), \
                mock.patch.object(notify, "enabled", return_value=True), \
                mock.patch.object(notify, "own_terminal", return_value="/dev/ttys001"), \
                mock.patch.object(notify, "watching", return_value=False), \
                mock.patch.object(notify, "session_title", return_value=""), \
                mock.patch.object(notify, "ensure_app", return_value=False) as ensure, \
                mock.patch.object(notify, "post") as post, \
                mock.patch.object(notify.channels.telegram, "configured", return_value=False), \
                mock.patch.object(notify.ntfy_alert, "configured", return_value=False), \
                mock.patch.object(notify.subprocess, "run", side_effect=run), \
                mock.patch.object(sys, "stdin", io.StringIO(json.dumps(data))):
            self.assertEqual(notify.hook(), 0)
            self.assertTrue(notify.load_state(sid).get("notified"))
        ensure.assert_called_once_with(background=True)
        post.assert_not_called()
        self.assertEqual(calls[0][:2], ["osascript", "-e"])
        self.assertEqual(calls[0][3:6], ["project: Нужен ответ", "", "Какой вариант?"])


class StateFolder(unittest.TestCase):
    """Папку записей может подменить сессия из песочницы, а хук сессии напрямую идет вне ее."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.state, self.other = os.path.join(tmp.name, "notify"), os.path.join(tmp.name, "other")
        os.makedirs(self.other)
        state = mock.patch.object(notify, "STATE", self.state)
        state.start()
        self.addCleanup(state.stop)

    def old(self, folder, name):
        path = os.path.join(folder, name)
        with open(path, "w") as f:
            f.write("{}")
        os.utime(path, (time.time() - 8 * 86400,) * 2)
        return path

    def test_only_old_records_go(self):
        notify.save_state("fresh", {"prompt_at": 1})
        for name in ("a.json", "errors.log", "b.json.12.tmp", "notes.txt"):
            self.old(self.state, name)
        notify.prune_states()
        self.assertEqual(sorted(os.listdir(self.state)), ["fresh.json", "notes.txt"])

    def test_a_folder_swapped_for_a_link_is_left_alone(self):
        self.old(self.other, "a.json")
        os.symlink(self.other, self.state)
        notify.prune_states()
        notify.save_state("s", {"prompt_at": 1})
        notify.log_error("x")
        self.assertEqual(os.listdir(self.other), ["a.json"])

    def test_the_log_is_not_written_through_a_link(self):
        target = self.old(self.other, "zshrc")
        os.makedirs(self.state)
        os.symlink(target, os.path.join(self.state, "errors.log"))
        notify.log_error("x")
        with open(target) as f:
            self.assertEqual(f.read(), "{}")


class ItermSession(unittest.TestCase):
    """Сессия iTerm2 в песочнице proxy: ps не работает, tty пустой, клик ведет в сессию по ее id."""
    GUID = "1C7B5E0A-9F3D-4D7E-8A21-3E5F6B7C8D90"

    def env(self, **extra):
        env = {k: v for k, v in os.environ.items() if k not in ("TERM_PROGRAM", "LC_TERMINAL", "ITERM_SESSION_ID")}
        return mock.patch.dict(os.environ, dict(env, **extra), clear=True)

    def test_session_id_comes_from_env_and_must_be_a_guid(self):
        with self.env(ITERM_SESSION_ID="w0t3p0:" + self.GUID, TERM_PROGRAM="iTerm.app"):
            self.assertEqual(notify.iterm_session(), "iterm:" + self.GUID)
        with self.env(ITERM_SESSION_ID="w0t3p0:" + self.GUID, LC_TERMINAL="iTerm2"):
            self.assertEqual(notify.iterm_session(), "iterm:" + self.GUID)
        with self.env(ITERM_SESSION_ID="w0t3p0:../etc", TERM_PROGRAM="iTerm.app"):
            self.assertEqual(notify.iterm_session(), "")
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(notify.iterm_session(), "")

    def test_session_id_is_ignored_outside_iterm(self):
        # ITERM_SESSION_ID унаследован программой, которую запустили из iTerm2 в другом терминале
        with self.env(ITERM_SESSION_ID="w0t3p0:" + self.GUID, TERM_PROGRAM="Apple_Terminal"):
            self.assertEqual(notify.iterm_session(), "")
        with self.env(ITERM_SESSION_ID="w0t3p0:" + self.GUID):
            self.assertEqual(notify.iterm_session(), "")

    def hook_patches(self, tmp, interactive):
        return [mock.patch.object(notify, "STATE", tmp),
                mock.patch.object(notify, "app_tab", return_value=""),
                mock.patch.object(notify, "enabled", return_value=True),
                mock.patch.object(notify, "own_terminal", return_value=None),
                mock.patch.object(claude_proc, "interactive_session", return_value=interactive),
                mock.patch.object(notify, "session_title", return_value=""),
                mock.patch.object(notify, "ensure_app", return_value=True),
                mock.patch.object(notify, "cm_path", return_value="/bin/agentmeister"),
                mock.patch.object(notify.telegram, "configured", return_value=False),
                mock.patch.object(notify.ntfy_alert, "configured", return_value=False)]

    def test_headless_run_in_an_iterm_tab_does_not_notify(self):
        # claude -p из вкладки iTerm2 в песочнице: tty нет, ITERM_SESSION_ID есть, но сессия не интерактивная
        data = {"session_id": "a812d4fa-e535-463a-8369-f1433fa25652", "hook_event_name": "Notification",
                "notification_type": "agent_needs_input", "message": "Какой вариант?", "cwd": "/work/project"}
        with tempfile.TemporaryDirectory() as tmp, contextlib.ExitStack() as stack, \
                self.env(ITERM_SESSION_ID="w0t3p0:" + self.GUID, TERM_PROGRAM="iTerm.app"):
            for p in self.hook_patches(tmp, interactive=False):
                stack.enter_context(p)
            post = stack.enter_context(mock.patch.object(notify, "post", return_value="ok"))
            stack.enter_context(mock.patch.object(sys, "stdin", io.StringIO(json.dumps(data))))
            self.assertEqual(notify.hook(), 0)
        post.assert_not_called()

    def test_codex_exec_in_an_iterm_tab_does_not_notify(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.ExitStack() as stack, \
                self.env(ITERM_SESSION_ID="w0t3p0:" + self.GUID, TERM_PROGRAM="iTerm.app"):
            for p in self.hook_patches(tmp, interactive=True):
                stack.enter_context(p)
            stack.enter_context(mock.patch.object(notify, "codex_terminal", return_value=None))
            post = stack.enter_context(mock.patch.object(notify, "post", return_value="ok"))
            path = os.path.join(tmp, "rollout.jsonl")
            with open(path, "w") as f:
                json.dump({"type": "session_meta", "payload": {"originator": "codex_exec", "source": "exec"}}, f)
            data = {"session_id": "a812d4fa-e535-463a-8369-f1433fa25652", "cwd": "/project",
                    "transcript_path": path, "hook_event_name": "PermissionRequest", "tool_name": "Bash"}
            stack.enter_context(mock.patch.object(sys, "stdin", io.StringIO(json.dumps(data))))
            self.assertEqual(notify.hook(codex=True), 0)
        post.assert_not_called()

    def test_hook_without_tty_clicks_into_the_iterm_session(self):
        sid = "a812d4fa-e535-463a-8369-f1433fa25652"
        data = {"session_id": sid, "hook_event_name": "Notification", "notification_type": "agent_needs_input",
                "message": "Какой вариант?", "cwd": "/work/project"}
        env = {"ITERM_SESSION_ID": "w0t3p0:" + self.GUID, "__CFBundleIdentifier": "com.googlecode.iterm2",
               "TERM_PROGRAM": "iTerm.app"}
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(notify, "STATE", tmp), \
                self.env(**env), \
                mock.patch.object(notify, "app_tab", return_value=""), \
                mock.patch.object(notify, "enabled", return_value=True), \
                mock.patch.object(notify, "own_terminal", return_value=None), \
                mock.patch.object(claude_proc, "interactive_session", return_value=True), \
                mock.patch.object(notify, "watching", return_value=False) as watching, \
                mock.patch.object(notify, "session_title", return_value=""), \
                mock.patch.object(notify, "ensure_app", return_value=True), \
                mock.patch.object(notify, "cm_path", return_value="/bin/agentmeister"), \
                mock.patch.object(notify.channels.telegram, "configured", return_value=False), \
                mock.patch.object(notify.ntfy_alert, "configured", return_value=False), \
                mock.patch.object(notify, "post", return_value="ok") as post, \
                mock.patch.object(sys, "stdin", io.StringIO(json.dumps(data))):
            self.assertEqual(notify.hook(), 0)
        watching.assert_called_once_with("com.googlecode.iterm2", "iterm:" + self.GUID)
        self.assertEqual(post.call_args.args[-1], f"/bin/agentmeister focus iterm:{self.GUID} com.googlecode.iterm2")

    def test_focus_selects_the_session_by_id_and_falls_back_to_the_app(self):
        with mock.patch.object(notify, "osascript", return_value="ok") as osa, \
                mock.patch.object(notify.subprocess, "run") as run:
            self.assertEqual(notify.focus("iterm:" + self.GUID, "com.googlecode.iterm2"), 0)
        self.assertEqual(osa.call_args.args[1:], (self.GUID,))
        self.assertIn("id of s is", osa.call_args.args[0])
        run.assert_not_called()
        with mock.patch.object(notify, "osascript", return_value="notfound"), \
                mock.patch.object(notify.subprocess, "run") as run:
            notify.focus("iterm:" + self.GUID, "com.googlecode.iterm2")
        self.assertEqual(run.call_args.args[0], ["open", "-b", "com.googlecode.iterm2"])
        with mock.patch.object(notify, "osascript") as osa, mock.patch.object(notify.subprocess, "run"):
            notify.focus("iterm:nope\" & do shell script", "com.googlecode.iterm2")
        osa.assert_not_called()

    def test_osascript_that_cannot_start_counts_as_not_watching(self):
        # в песочнице exec osascript может быть запрещен: тогда показываем уведомление, а не падаем
        with mock.patch.object(notify.subprocess, "run", side_effect=PermissionError("denied")):
            self.assertEqual(notify.osascript(notify.SELECTED_ITERM_ID), "")
        with mock.patch.object(notify, "front_bundle", return_value="com.googlecode.iterm2"), \
                mock.patch.object(notify.subprocess, "run", side_effect=PermissionError("denied")):
            self.assertFalse(notify.watching("com.googlecode.iterm2", "iterm:" + self.GUID))

    def test_watching_compares_the_current_session_id(self):
        with mock.patch.object(notify, "front_bundle", return_value="com.googlecode.iterm2"), \
                mock.patch.object(notify, "osascript", return_value=self.GUID.lower()):
            self.assertTrue(notify.watching("com.googlecode.iterm2", "iterm:" + self.GUID))
        with mock.patch.object(notify, "front_bundle", return_value="com.googlecode.iterm2"), \
                mock.patch.object(notify, "osascript", return_value="0F0F0F0F-0000-0000-0000-000000000000"):
            self.assertFalse(notify.watching("com.googlecode.iterm2", "iterm:" + self.GUID))


class CodexNotify(unittest.TestCase):
    def setUp(self):
        pin_lang(self, "ru")  # тесты сверяют русский текст уведомления

    def test_codex_cli_can_notify_when_daemon_has_no_terminal(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(notify, "STATE", tmp), \
                mock.patch.object(notify, "enabled", return_value=True), \
                mock.patch.object(notify, "after", return_value=0), \
                mock.patch.object(notify, "codex_terminal", return_value=None), \
                mock.patch.object(notify, "iterm_session", return_value=""), \
                mock.patch.object(notify, "ensure_app", return_value=True), \
                mock.patch.object(notify.telegram, "configured", return_value=True), \
                mock.patch.object(notify.telegram, "mode", return_value="always"), \
                mock.patch.object(notify.telegram, "send") as send, \
                mock.patch.object(notify.ntfy_alert, "configured", return_value=False), \
                mock.patch.object(notify, "post", return_value="ok") as post:
            path = os.path.join(tmp, "rollout.jsonl")
            with open(path, "w") as f:
                json.dump({"type": "session_meta", "payload": {"originator": "codex-tui"}}, f)
            payload = {"session_id": "a812d4fa-e535-463a-8369-f1433fa25652", "cwd": "/project",
                       "transcript_path": path}
            for event, extra in (("UserPromptSubmit", {}), ("PermissionRequest", {"tool_name": "Bash"}),
                                 ("Stop", {"last_assistant_message": "Проверки прошли."})):
                data = dict(payload, hook_event_name=event, **extra)
                with mock.patch.object(notify.sys, "stdin", io.StringIO(json.dumps(data))):
                    self.assertEqual(notify.hook(codex=True), 0)
            approval, done = [call.args for call in post.call_args_list]
            self.assertEqual(approval[:3], ("project: Нужно разрешение", "", "Bash"))
            self.assertIn("Готово", done[0])
            self.assertEqual(done[2], "Проверки прошли.")
            self.assertIsNone(done[-1])
            telegram_approval, telegram_done = [call.args for call in send.call_args_list]
            self.assertEqual(telegram_approval, ("project", "", "Нужно разрешение. Bash"))
            self.assertEqual(telegram_done, ("project", "", done[2]))



class OriNotify(unittest.TestCase):
    """События Ori Code приходят от наблюдателя ori_harness, а не через stdin: id сессии вида ses_…"""

    def setUp(self):
        pin_lang(self, "ru")

    def test_ori_question_and_done_reach_the_mac_and_the_phone(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(notify, "STATE", tmp), \
                mock.patch.object(notify, "enabled", return_value=True), \
                mock.patch.object(notify, "after", return_value=0), \
                mock.patch.object(notify, "app_tab", return_value="0b7c9d3e-1f2a-4b5c-8d6e-7f8091a2b3c4"), \
                mock.patch.object(notify, "watching", return_value=False), \
                mock.patch.object(notify, "signal_tab_done") as bell, \
                mock.patch.object(notify, "launch") as launch, \
                mock.patch.object(notify, "ensure_app", return_value=True), \
                mock.patch.object(notify.telegram, "configured", return_value=True), \
                mock.patch.object(notify.telegram, "mode", return_value="always"), \
                mock.patch.object(notify.telegram, "send") as send, \
                mock.patch.object(notify.ntfy_alert, "configured", return_value=False), \
                mock.patch.object(notify, "post", return_value="ok") as post:
            base = {"session_id": "ses_am0123456789abcdef0123", "cwd": "/w/app", "title": "migrate db"}
            for event, extra in (("UserPromptSubmit", {}),
                                 ("Notification", {"notification_type": "agent_needs_input",
                                                   "message": "Proceed with migration? (Yes / No)"}),
                                 ("UserPromptSubmit", {}),
                                 ("Stop", {"last_assistant_message": "Migrated 3 tables."})):
                self.assertEqual(notify.hook(ori=True, payload=dict(base, hook_event_name=event, **extra)), 0)
            ask, done = [call.args for call in post.call_args_list]
            self.assertEqual(ask[:3], ("app: Нужен ответ", "migrate db", "Proceed with migration? (Yes / No)"))
            self.assertIn("Готово", done[0])
            self.assertEqual(done[2], "Migrated 3 tables.")
            self.assertEqual(len(send.call_args_list), 2)
            bell.assert_called_once()
            # ответ на вопрос снял уведомление о нем, если notifier есть на этом Mac
            self.assertTrue(all(c.args[0][:1] == ["remove"] for c in launch.call_args_list))
            # чужой id не уведомляет
            self.assertEqual(notify.hook(ori=True, payload=dict(base, session_id="../x", hook_event_name="Stop")), 0)
            self.assertEqual(len(post.call_args_list), 2)


if __name__ == "__main__":
    unittest.main()


class SoundChoice(unittest.TestCase):
    def test_names_files_and_fallbacks(self):
        import tempfile
        home = tempfile.mkdtemp()
        with mock.patch.object(notify, "HOME", home):
            for value, name, file in (("on", "Prompt", "Agentmeister-Prompt.wav"), ("off", None, None),
                                      ("Glass", "Glass", "Agentmeister-Glass.aiff"), ("Nope", "Prompt", "Agentmeister-Prompt.wav")):
                with mock.patch.object(notify, "read_config", return_value={"notify_sound": value}):
                    self.assertEqual(notify.sound_name(), name, value)
                    self.assertEqual(notify.sound_file(), file, value)
            self.assertTrue(os.path.isfile(os.path.join(home, "Library", "Sounds", "Agentmeister-Glass.aiff")))
        self.assertEqual(notify.sound_choices()[0], "Prompt")
        self.assertIn("Glass", notify.sound_choices())


class TelegramSetupFromTheApp(unittest.TestCase):
    """notify telegram setup --stdin: токен из stdin, бот плагина без --force дает код 3, с --force подключается."""

    TOKEN = "123456789:" + "A" * 35

    def run_setup(self, force, chat):
        t = notify.telegram
        calls = []

        def call(method, tok=None, **kw):
            calls.append(method)
            return {"username": "demo_bot"} if method == "getMe" else None

        with contextlib.redirect_stdout(io.StringIO()) as out, \
                mock.patch("sys.stdin", io.StringIO(self.TOKEN + "\n")), \
                mock.patch.object(t, "call", side_effect=call), \
                mock.patch.object(t, "shares_plugin_bot", return_value=True), \
                mock.patch.object(t, "plugin_env", return_value="/x/.env"), \
                mock.patch.object(t, "save_token") as save, \
                mock.patch.object(t, "write_config") as config, \
                mock.patch.object(t, "configured", return_value=True), \
                mock.patch.object(t, "wait_for_start", return_value=chat), \
                mock.patch.object(t, "subprocess"):  # open ссылки, а tr() пусть читает язык как обычно
            code = t.main(["setup", "--stdin"] + (["--force"] if force else []))
        self.config = config
        return code, save, out.getvalue()

    def test_shared_bot_needs_force(self):
        code, save, _ = self.run_setup(False, None)
        self.assertEqual(code, notify.telegram.SHARED_BOT)
        save.assert_not_called()

    def test_without_start_the_previous_bot_stays(self):
        code, save, out = self.run_setup(True, None)
        self.assertEqual(code, 1)
        save.assert_not_called()
        self.config.assert_not_called()
        self.assertIn("https://t.me/demo_bot?start=", out)

    def test_force_connects_with_the_stdin_token(self):
        code, save, out = self.run_setup(True, {"id": 42, "type": "private", "first_name": "Me"})
        self.assertEqual(code, 0)
        save.assert_called_once_with(self.TOKEN)
        self.assertIn("https://t.me/demo_bot?start=", out)
