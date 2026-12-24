import contextlib
import datetime
import io
import json
import os
import re
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                "libexec", "agentmeister", "lib"))
import claude_live  # noqa: E402
import claude_settings  # noqa: E402
import mnrhlib  # noqa: E402
import notify  # noqa: E402
import session_signals  # noqa: E402

SID = "5f0c7a52-3b1e-4c4e-9b5a-2d9f1c0e7a11"
# 2026-03-04 12:00 UTC, среда
NOW = datetime.datetime(2026, 3, 4, 12, 0, tzinfo=datetime.timezone.utc).timestamp()


def utc(*parts):
    return datetime.datetime(*parts, tzinfo=datetime.timezone.utc).timestamp()


class Zone(unittest.TestCase):
    """Часы теста не зависят от пояса Mac."""

    def setUp(self):
        patcher = mock.patch.dict(os.environ, {"TZ": "UTC"})
        patcher.start()
        time.tzset()
        self.addCleanup(time.tzset)
        self.addCleanup(patcher.stop)
        for name in ("MNRH_PROXY_TZ", "MNRH_PROXY_TZ_WAS"):
            os.environ.pop(name, None)


class Folder(Zone):
    lang = "en"

    def setUp(self):
        super().setUp()
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = os.path.join(tmp.name, "signals")
        for target, name, value in ((session_signals, "FOLDER", self.folder), (notify, "STATE", os.path.join(tmp.name, "notify"))):
            patcher = mock.patch.object(target, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        patcher = mock.patch.object(mnrhlib, "lang", return_value=self.lang)
        patcher.start()
        self.addCleanup(patcher.stop)

    def note(self, event, now=NOW, **fields):
        session_signals.note({"session_id": SID, "hook_event_name": event, **fields}, now)

    def row(self, **fields):
        with mock.patch.object(session_signals.time, "time", return_value=NOW + 5):
            return session_signals.failed({"sessionId": SID, "status": "idle", **fields})


class ResetTime(Zone):
    def test_texts_of_claude_code(self):
        for text, expected in (
                ("You've hit your 5-hour limit · resets 3:45pm", utc(2026, 3, 4, 15, 45)),
                ("You've hit your 5-hour limit · resets 12:50pm (Asia/Tbilisi)", utc(2026, 3, 5, 8, 50)),
                ("You've hit your weekly limit · resets 8pm (Asia/Tbilisi)", utc(2026, 3, 4, 16)),
                ("You've hit your weekly limit · resets Mon 12:00am", utc(2026, 3, 9)),
                ("You've hit your limit · resets Wed 11am", utc(2026, 3, 11, 11)),
                ("You've hit your monthly limit · resets Apr 1", utc(2026, 4, 1)),
                ("You've hit your weekly limit · resets Mar 7 at 9:30am (UTC)", utc(2026, 3, 7, 9, 30)),
                ("limit reached · resets 15:45", utc(2026, 3, 4, 15, 45))):
            with self.subTest(text=text):
                self.assertEqual(session_signals.reset_time(text, NOW), expected)

    def test_a_year_ends_between_now_and_the_reset(self):
        self.assertEqual(session_signals.reset_time("resets Jan 2, 3am", utc(2026, 12, 30)), utc(2027, 1, 2, 3))

    def test_what_cannot_be_read_gives_no_time(self):
        for text in ("", None, "resets soon", "resets in 3 hours", "resets 25:00", "resets 13pm", "resets 5", "resets Feb 30",
                     "resets 3pm (No/Such)", "resets 3pm (../../etc/passwd)", "resets Dec 1"):
            with self.subTest(text=text):
                self.assertIsNone(session_signals.reset_time(text, NOW))


class CleanText(unittest.TestCase):
    def test_links_markup_and_control_signs_are_gone(self):
        self.assertEqual(session_signals.clean("API Error: 500\x1b[31m see [status](https://evil.example/x) at\nhttps://a.b/c now"),
                         "API Error: 500 see status at now")
        self.assertEqual(session_signals.clean("Visit claude.ai/settings or www.x.org. `rm -rf`\u202e"), "Visit or rm -rf")
        self.assertEqual(len(session_signals.clean("a" * 5000)), session_signals.TEXT)
        for odd in (None, 5, ["x"], {}):
            self.assertEqual(session_signals.clean(odd), "")


class Failures(Folder):
    def test_reasons_in_plain_words(self):
        limit = "You've hit your 5-hour limit · resets 3:45pm"
        for error, text, kind, words in (
                ("rate_limit", limit, "limit", "limit until 15:45"),
                ("rate_limit", "You've hit your weekly limit", "limit", "usage limit reached"),
                ("rate_limit", "API Error: Rate limit reached", "server", "server asks to wait"),
                ("server_error", "API Error: Connection lost", "server", "server error"),
                ("authentication_failed", "Please run /login", "login", "sign-in needed"),
                ("max_output_tokens", "", "other", "reply too long"),
                ("brand_new_error", "", "other", "unknown error"), (None, None, "other", "unknown error"), ([], {}, "other", "unknown error")):
            with self.subTest(error=error, text=text):
                self.note("StopFailure", error=error, last_assistant_message=text)
                found = self.row()
                self.assertEqual((found["kind"], session_signals.reason(found, NOW)), (kind, words))

    def test_every_code_has_words_in_both_languages(self):
        for code, names in session_signals.CODES.items():
            self.assertEqual(len(names), 2, code)
            self.assertFalse(re.search("[а-яА-Я]", names[1]), code)
            self.assertNotIn("ё", names[0])

    def test_work_that_goes_on_takes_the_failure_back(self):
        for event, fields in (("UserPromptSubmit", {}), ("Stop", {}), ("Notification", {"notification_type": "quota_auto_resume_fired"})):
            with self.subTest(event=event):
                self.note("StopFailure", error="server_error")
                self.assertIsNotNone(self.row())
                self.note("Notification", notification_type="idle_prompt")
                self.assertIsNotNone(self.row())
                self.note(event, **fields)
                self.assertIsNone(self.row())
                self.assertEqual(os.listdir(self.folder), [])

    def test_a_subagent_error_is_not_the_end_of_the_turn(self):
        self.note("StopFailure", error="server_error", agent_id="a1")
        self.assertIsNone(self.row())

    def test_the_limit_wait_that_ended(self):
        for kind, words in (("quota_auto_resume_stale", "limit reset, ready to continue"),
                            ("quota_auto_resume_disabled", "stopped waiting for the limit")):
            self.note("Notification", notification_type=kind)
            self.assertEqual(session_signals.reason(self.row(), NOW), words)

    def test_a_passed_reset_says_the_limit_is_back(self):
        self.note("StopFailure", error="rate_limit", last_assistant_message="You've hit your 5-hour limit · resets 3:45pm")
        self.assertEqual(session_signals.reason(self.row(), NOW + 4 * 3600), "limit reset, ready to continue")

    def test_newer_work_or_a_new_process_hides_it(self):
        self.note("StopFailure", error="server_error")
        ms = NOW * 1000
        self.assertIsNone(self.row(status="busy", statusUpdatedAt=ms + 3000))
        self.assertIsNone(self.row(status="waiting"))
        self.assertIsNone(self.row(startedAt=ms + 3000))
        # ждет сброса лимита сам: работает он с прежнего запроса
        self.assertIsNotNone(self.row(status="busy", statusUpdatedAt=ms - 3000, startedAt=ms - 9000))

    def test_a_record_written_by_a_session_is_only_text(self):
        os.makedirs(self.folder)
        with open(session_signals.path(SID), "w") as f:
            json.dump({"failed": {"at": NOW, "kind": "limit", "code": "rm", "text": "\x1b[2J https://x.example", "resets": "now", "wait": 5}}, f)
        self.assertEqual(self.row(), {"at": NOW, "kind": "other", "code": "unknown", "text": ""})
        for data in ("[]", "{", '{"failed": 5}', '{"failed": {"at": "x"}}', '{"failed": {"at": %d}}' % (NOW + 9999), "[" * 60000, "x" * 70000):
            with open(session_signals.path(SID), "w") as f:
                f.write(data)
            self.assertIsNone(self.row(), data[:40])

    def test_only_a_plain_file_of_this_session_is_read(self):
        os.makedirs(self.folder)
        secret = os.path.join(self.folder, "secret")
        with open(secret, "w") as f:
            json.dump({"failed": {"at": NOW}}, f)
        os.symlink(secret, session_signals.path(SID))
        self.assertEqual(session_signals.read(SID), {})
        os.remove(session_signals.path(SID))
        os.mkfifo(session_signals.path(SID))
        self.assertEqual(session_signals.read(SID), {})
        self.assertEqual(session_signals.read("../notify/errors"), {})
        self.assertEqual(session_signals.read(None), {})

    def test_old_records_are_removed(self):
        self.note("StopFailure", error="server_error")
        other = "5f0c7a52-3b1e-4c4e-9b5a-2d9f1c0e7a1"
        for name in (other + "3.json", other + "4.json.77.tmp", "notes.txt"):
            with open(os.path.join(self.folder, name), "w") as f:
                f.write("{}")
            os.utime(f.name, (NOW - 8 * 86400, NOW - 8 * 86400))
        os.utime(session_signals.path(SID), (NOW, NOW))
        self.note("UserPromptSubmit", session_id=other + "2")
        self.assertEqual(sorted(os.listdir(self.folder)), [SID + ".json", "notes.txt"])

    def test_a_folder_swapped_for_a_link_is_left_alone(self):
        # подменить папку может сессия из песочницы, а хук соседней идет вне ее
        real = self.folder + "-real"
        os.makedirs(real)
        old = os.path.join(real, "5f0c7a52-3b1e-4c4e-9b5a-2d9f1c0e7a13.json")
        with open(old, "w") as f:
            f.write("{}")
        os.utime(old, (NOW - 8 * 86400, NOW - 8 * 86400))
        with open(os.path.join(real, SID + ".json"), "w") as f:
            f.write("{}")
        os.symlink(real, self.folder)
        for event in ("UserPromptSubmit", "StopFailure", "Stop"):
            self.note(event)
        session_signals.prune(NOW)
        session_signals.forget(SID)
        self.assertEqual(sorted(os.listdir(real)), [SID + ".json", os.path.basename(old)])
        with open(os.path.join(real, SID + ".json")) as f:
            self.assertEqual(f.read(), "{}")

    def test_ps_shows_the_state_and_the_reason(self):
        self.note("StopFailure", now=time.time() - 5, error="authentication_failed")
        session = {"sessionId": SID, "status": "idle", "cwd": "/w/app", "name": "fix", "statusUpdatedAt": time.time() * 1000}
        plain = re.sub(r"\x1b\[[0-9;]*m", "", claude_live.row(session))
        self.assertTrue(plain.startswith("error "), plain)
        self.assertTrue(plain.endswith("sign-in needed"), plain)
        with mock.patch.object(claude_live, "OPEN", self.folder):
            claude_live.forget(SID)
        self.assertTrue(claude_live.row(session).find("sign-in") < 0)


class Clock(Folder):
    def test_today_this_week_and_later(self):
        self.assertEqual(session_signals.clock(utc(2026, 3, 4, 15, 45), NOW), "15:45")
        self.assertEqual(session_signals.clock(utc(2026, 3, 9), NOW), "Mon 00:00")
        self.assertEqual(session_signals.clock(utc(2026, 4, 1), NOW), "Apr 1 00:00")

    def test_a_proxied_session_names_the_time_of_this_mac(self):
        with mock.patch.dict(os.environ, {"TZ": "America/New_York", "MNRH_PROXY_TZ": "America/New_York", "MNRH_PROXY_TZ_WAS": "Europe/Moscow"}):
            time.tzset()
            self.assertEqual(session_signals.clock(utc(2026, 3, 4, 15, 45), NOW), "18:45")
            # а "resets 3pm" без пояса это часы сессии
            self.assertEqual(session_signals.reset_time("resets 3pm", NOW), utc(2026, 3, 4, 20))
        time.tzset()


class Cron(Zone):
    """Расписания сессии: когда она проснется."""

    def test_the_next_runs(self):
        for text, expected in (("30 14 * * *", [utc(2026, 3, 4, 14, 30), utc(2026, 3, 5, 14, 30)]),
                               ("*/20 * * * *", [utc(2026, 3, 4, 12, 20), utc(2026, 3, 4, 12, 40)]),
                               ("0 9-18/3 * * 1-5", [utc(2026, 3, 4, 15), utc(2026, 3, 4, 18)]),
                               ("0 9 * * 7", [utc(2026, 3, 8, 9), utc(2026, 3, 15, 9)]),
                               # заданы и число, и день недели: подходит любой из них
                               ("0 9 6 3 0", [utc(2026, 3, 6, 9), utc(2026, 3, 8, 9)]),
                               ("5,10 12 4 3 *", [utc(2026, 3, 4, 12, 5), utc(2026, 3, 4, 12, 10)])):
            with self.subTest(text=text):
                self.assertEqual(session_signals.fires(text, NOW, 2), expected)

    def test_times_are_of_the_session_zone(self):
        with mock.patch.dict(os.environ, {"TZ": "Asia/Tbilisi"}):
            time.tzset()
            self.assertEqual(session_signals.fires("30 18 * * *", NOW, 1), [utc(2026, 3, 4, 14, 30)])

    def test_a_schedule_we_cannot_read_has_no_time(self):
        for text in ("", "* * * *", "61 * * * *", "0 9 * * MON", "*/0 * * * *", "0 9 L * *", "0 9 30 2 *", "5-1 * * * *", None, 5, "* " * 200):
            with self.subTest(text=text):
                self.assertEqual(session_signals.fires(text, NOW), [])


class Waits(Folder):
    """Чего ждет сессия после хода: background_tasks и session_crons события Stop."""

    BUILD = {"id": "b1", "type": "shell", "status": "running", "description": "Build the app", "command": "make"}
    CHECK = {"id": "c1", "schedule": "30 14 4 3 *", "recurring": False, "prompt": "check the build"}

    def stop(self, tasks=(), crons=(), **more):
        self.note("Stop", background_tasks=list(tasks), session_crons=list(crons), **more)
        return session_signals.read(SID).get("waits")

    def words(self, tasks=(), crons=()):
        return session_signals.waiting_for(session_signals.waits({"hook_event_name": "Stop", "background_tasks": list(tasks), "session_crons": list(crons)}, NOW), NOW)

    def test_the_record_keeps_names_and_times(self):
        self.assertEqual(self.stop([self.BUILD], [self.CHECK]), {
            "at": NOW, "tasks": [{"type": "shell", "name": "Build the app"}],
            "crons": [{"name": "check the build", "times": [utc(2026, 3, 4, 14, 30)], "recurring": False}]})

    def test_nothing_left_or_nothing_said_leaves_no_record(self):
        self.stop([self.BUILD])
        self.assertIsNone(self.stop())
        self.assertFalse(os.path.exists(os.path.join(self.folder, SID + ".json")))
        self.stop([self.BUILD])
        self.note("Stop")
        self.assertEqual(session_signals.read(SID), {})

    def test_odd_entries_are_skipped(self):
        odd = [None, 5, {"type": ["x"]}, {"type": "shell", "status": "completed"}, {"type": "dream", "tool": "slow [x](http://e.x)\n"}]
        crons = [None, {}, {"schedule": 5}, {"schedule": "0 9 L * *"}, {"schedule": "0 13 * * *", "prompt": "<<autonomous-loop-dynamic>>"}]
        found = self.stop(odd, crons)
        self.assertEqual(found["tasks"], [{"type": "task", "name": ""}, {"type": "task", "name": "slow x"}])
        self.assertEqual([(c["name"], c["times"][0], c["recurring"]) for c in found["crons"]], [("", utc(2026, 3, 4, 13), True)])
        self.assertIsNone(session_signals.waits({"hook_event_name": "Stop", "background_tasks": "x", "session_crons": 5}, NOW))

    def test_a_late_wakeup_is_not_a_year_away(self):
        # второй срок прошел полтора часа назад, пока шел длинный ход: сессия проснется сразу
        for schedule, at in (("58 11 4 3 *", utc(2026, 3, 4, 11, 58)), ("30 10 4 3 *", NOW), ("0 9 1 6 *", utc(2026, 6, 1, 9))):
            with self.subTest(schedule=schedule):
                self.assertEqual(self.stop((), [{"schedule": schedule, "recurring": False}])["crons"][0]["times"], [at])

    def test_schedules_outlive_a_prompt_and_a_cut_off_turn(self):
        kept = self.stop([self.BUILD], [self.CHECK])
        self.note("UserPromptSubmit", prompt="hi")
        self.assertEqual(session_signals.read(SID), {"waits": kept})
        self.note("StopFailure", error="server_error")
        self.assertEqual((self.row()["code"], session_signals.read(SID)["waits"]), ("server_error", kept))
        self.note("UserPromptSubmit", prompt="hi")
        self.assertEqual(session_signals.read(SID), {"waits": kept})

    def test_words(self):
        loop = {"schedule": "0 * * * *", "prompt": "check"}
        self.assertEqual(self.words([self.BUILD]), "waits for 1 command")
        self.assertEqual(self.words([self.BUILD, self.BUILD, {"type": "subagent"}, {"type": "teammate"}, {"type": "monitor"}]),
                         "waits for 2 commands, 2 agents and 1 monitor")
        self.assertEqual(self.words([self.BUILD], [self.CHECK]), "waits for 1 command, wakes up at 14:30")
        self.assertEqual(self.words((), [self.CHECK, loop]), "wakes up about 13:00")
        self.assertEqual(self.words(), "")

    def test_ps_names_it_only_while_the_session_is_free(self):
        self.stop([self.BUILD], [self.CHECK])
        now = {"sessionId": SID, "status": "idle", "startedAt": (NOW - 60) * 1000, "statusUpdatedAt": NOW * 1000, "cwd": "/w/ledger"}
        with mock.patch.object(session_signals.time, "time", return_value=NOW + 5), mock.patch.object(claude_live, "title", return_value="Webhooks"):
            self.assertIn("waits for 1 command, wakes up at 14:30", claude_live.row(now))
            self.assertIn("waits for 1 command", claude_live.row({**now, "status": "shell"}))
            for other in ({"status": "busy"}, {"status": "waiting"}, {"startedAt": (NOW + 1) * 1000}):
                self.assertNotIn("waits", claude_live.row({**now, **other}))

    def test_a_record_made_by_someone_else_breaks_nothing(self):
        os.makedirs(self.folder)
        now = {"sessionId": SID, "status": "idle"}
        for waits in (5, [], {"at": "x"}, {"at": NOW, "tasks": 5, "crons": [5, {"times": 5}, {"times": ["x", None, 1e13]}]},
                      {"at": NOW, "tasks": [{"type": []}, {"type": "rm"}]}):
            with self.subTest(waits=waits), open(os.path.join(self.folder, SID + ".json"), "w") as f:
                json.dump({"waits": waits}, f)
                f.flush()
                with mock.patch.object(session_signals.time, "time", return_value=NOW + 5):
                    found = session_signals.pending(now)
                    self.assertEqual(session_signals.waiting_for(found, NOW) if found else "", "")


class Hook(Folder):
    """agentmeister notify-hook: уведомление об обрыве, звонок на вкладке и отметка для приложения."""

    def send(self, payload, on=True, after=20, watching=False, now=NOW):
        data = {"session_id": SID, "cwd": "/w/ledger", **payload}
        with contextlib.ExitStack() as stack:
            for fn, value in (("enabled", on), ("after", after), ("app_tab", SID), ("ensure_app", True), ("watching", watching),
                              ("cm_path", ""), ("session_title", "Webhooks")):
                stack.enter_context(mock.patch.object(notify, fn, return_value=value))
            stack.enter_context(mock.patch("headsup.from_hook"))
            stack.enter_context(mock.patch.object(notify.time, "time", return_value=now))
            stack.enter_context(mock.patch.object(notify.channels, "any_on", return_value=True))
            post = stack.enter_context(mock.patch.object(notify, "post", return_value="ok"))
            jobs = stack.enter_context(mock.patch.object(notify, "start_delivery"))
            bell = stack.enter_context(mock.patch.object(notify, "signal_tab_done"))
            self.launched = stack.enter_context(mock.patch.object(notify, "launch"))
            stack.enter_context(mock.patch.object(notify.AGENT, "bin", sys.executable))
            stack.enter_context(mock.patch.object(sys, "stdin", io.StringIO(json.dumps(data))))
            self.assertEqual(notify.hook(), 0)
        return (post.call_args.args[0], post.call_args.args[2]) if post.called else None, \
            jobs.call_args.args[0] if jobs.called else None, bell.called

    def test_a_cut_off_turn_is_told_however_short(self):
        self.send({"hook_event_name": "UserPromptSubmit"})
        shown, job, bell = self.send({"hook_event_name": "StopFailure", "error": "server_error",
                                      "last_assistant_message": "API Error: Connection lost, see https://x.example/y"})
        self.assertEqual(shown, ("ledger: Turn cut off, server error", "API Error: Connection lost, see"))
        self.assertTrue(bell)
        self.assertTrue(job["msg"]["urgent"] and notify.is_ask(job["payload"]))
        # минутой позже Claude Code пишет, что ждет: об этом ходе уже сказано
        self.assertEqual(self.send({"hook_event_name": "Notification", "notification_type": "idle_prompt"})[:2], (None, None))

    def test_the_reminder_names_the_failure_you_were_looking_at(self):
        idle = {"hook_event_name": "Notification", "notification_type": "idle_prompt"}
        self.assertIsNone(self.send({"hook_event_name": "StopFailure", "error": "server_error"}, watching=True)[0])
        self.assertEqual(self.send(idle)[0], ("ledger: Turn cut off, server error", "Claude stopped and is waiting for you"))
        self.send({"hook_event_name": "UserPromptSubmit"})
        self.assertEqual(self.send(idle)[0][0], "ledger: Waiting for you")

    def test_a_limit_names_the_time_of_the_reset(self):
        shown, _, _ = self.send({"hook_event_name": "StopFailure", "error": "rate_limit",
                                 "last_assistant_message": "You've hit your 5-hour limit · resets 7:45pm (Asia/Tbilisi)"})
        self.assertEqual(shown, ("ledger: Turn cut off, limit until 15:45", "After the reset Claude Code usually continues by itself if the Mac is awake"))
        # дальше суток Claude Code сброса не ждет
        shown, _, _ = self.send({"hook_event_name": "StopFailure", "error": "rate_limit",
                                 "last_assistant_message": "You've hit your weekly limit · resets Mon 12:00am"})
        self.assertEqual(shown, ("ledger: Turn cut off, limit until Mon 00:00", "The conversation is intact. Retry after the reset"))

    def test_the_end_of_the_limit_wait(self):
        for kind, head, urgent in (("quota_auto_resume_fired", "Claude is back to work", False), ("quota_auto_resume_stale", "Waiting for you", True),
                                   ("quota_auto_resume_disabled", "Waiting for you", True)):
            with self.subTest(kind=kind):
                shown, job, bell = self.send({"hook_event_name": "Notification", "notification_type": kind, "message": "x"})
                self.assertEqual(shown[0], "ledger: " + head)
                self.assertEqual((job["msg"]["urgent"], bell), (urgent, False))

    def test_a_subagent_error_and_other_agents_stay_quiet(self):
        self.assertEqual(self.send({"hook_event_name": "StopFailure", "error": "server_error", "agent_id": "a1"}), (None, None, False))
        with mock.patch.object(sys, "stdin", io.StringIO(json.dumps({"session_id": SID, "hook_event_name": "StopFailure"}))), \
                mock.patch.object(notify, "signal_tab_done") as bell, mock.patch.object(notify, "enabled", return_value=True):
            self.assertEqual(notify.hook(codex=True), 0)
            bell.assert_not_called()

    def prompt(self, text, at):
        return self.send({"hook_event_name": "UserPromptSubmit", "prompt": text}, now=NOW + at)

    def stop(self, at, tasks=(), crons=(), **more):
        shown, job, bell = self.send({"hook_event_name": "Stop", "last_assistant_message": "Text", "background_tasks": list(tasks),
                                      "session_crons": list(crons), **more}, now=NOW + at)
        self.assertTrue(bell)
        return shown and shown[0].partition(": ")[2]

    def test_done_comes_when_nothing_is_left(self):
        two = [Waits.BUILD, {**Waits.BUILD, "id": "b2"}]
        self.prompt("build it", 0)
        self.assertEqual(self.stop(60, two), "Turn finished, waits for 2 commands")
        # агент проснулся сам: об ожидании на эту просьбу уже сказано, а просьба прежняя
        self.prompt("<task-notification>\n<task-id>b1</task-id>", 300)
        self.assertIsNone(self.stop(330, two[1:]))
        self.prompt("<task-notification>\n<task-id>b2</task-id>", 595)
        self.assertEqual(self.stop(600), "Done in 10m 0s")

    def test_waiting_is_told_once_when_a_command_wakes_the_session_without_a_prompt(self):
        # о закончившейся команде Claude Code говорит агенту сам, UserPromptSubmit при этом не бывает
        three = [{**Waits.BUILD, "id": n} for n in ("b1", "b2", "b3")]
        self.prompt("build it", 0)
        self.assertEqual(self.stop(60, three), "Turn finished, waits for 3 commands")
        self.assertIsNone(self.stop(330, three[1:]))
        self.assertIsNone(self.stop(400, three[2:]))
        self.assertEqual(self.stop(600), "Done in 10m 0s")
        # следующая просьба начинает счет заново
        self.prompt("again", 700)
        self.launched.assert_called_once()
        self.assertEqual(self.stop(760, three), "Turn finished, waits for 3 commands")

    def test_an_answered_request_does_not_reach_the_phone_later(self):
        ask = {"hook_event_name": "Notification", "notification_type": "agent_needs_input", "message": "Which one?"}
        self.prompt("build it", 0)
        self.stop(60, [Waits.BUILD])
        told = notify.load_state(SID)["phone"]
        self.prompt("<task-notification>", 100)
        self.assertEqual(notify.load_state(SID)["phone"], told)
        # сессия спросила, ей ответили, и она снова ждет: сообщение о вопросе ушло бы позже, когда ты отойдешь от Mac
        self.send(ask, now=NOW + 110)
        self.assertNotEqual(notify.load_state(SID)["phone"], told)
        self.stop(120, [Waits.BUILD])
        self.assertIsNone(notify.load_state(SID).get("phone"))
        for wake in ("<task-notification>", "again"):
            self.send({"hook_event_name": "StopFailure", "error": "server_error"}, now=NOW + 130)
            self.assertTrue(notify.load_state(SID)["phone"])
            self.prompt(wake, 140)
            self.assertIsNone(notify.load_state(SID).get("phone"))
        # баннер об обрыве убирает только запрос человека
        self.launched.assert_called_once_with(["remove", "--id", SID])

    def test_short_turns_stay_quiet_while_the_session_waits(self):
        self.prompt("build it", 0)
        self.assertIsNone(self.stop(5, [Waits.BUILD]))
        self.prompt("<task-notification>", 100)
        self.assertIsNone(self.stop(110, [Waits.BUILD]))
        self.assertIsNone(self.send({"hook_event_name": "Notification", "notification_type": "idle_prompt"}, now=NOW + 170)[0])
        # этот ход уже длинный
        self.prompt("<task-notification>", 200)
        self.assertEqual(self.stop(230, [Waits.BUILD]), "Turn finished, waits for 1 command")

    def test_a_schedule_wakes_the_session_and_a_person_starts_over(self):
        loop = {"id": "c", "schedule": "*/5 * * * *", "recurring": True, "prompt": "check the deploy"}
        self.prompt("watch the deploy", 0)
        self.assertEqual(self.stop(30, crons=[loop]), "Turn finished, wakes up about 12:05")
        for at in (300, 600):
            self.prompt("check the deploy", at)
            self.assertIsNone(self.stop(at + 40, crons=[loop]))
        self.prompt("and now?", 700)
        self.assertEqual(self.stop(730, crons=[loop]), "Turn finished, wakes up about 12:15")

    def test_an_older_claude_code_is_told_as_before(self):
        self.prompt("build it", 0)
        shown, _, _ = self.send({"hook_event_name": "Stop", "last_assistant_message": "Text"}, now=NOW + 60)
        self.assertEqual(shown[0], "ledger: Done in 1m 0s")
        self.prompt("<task-notification>", 100)
        self.assertIsNone(self.send({"hook_event_name": "Stop"}, now=NOW + 110)[0])

    def test_a_free_session_that_waits_says_so_a_minute_later(self):
        self.prompt("build it", 0)
        self.stop(5, [Waits.BUILD])
        shown, _, _ = self.send({"hook_event_name": "Notification", "notification_type": "idle_prompt"}, now=NOW + 65)
        self.assertEqual(shown, ("ledger: Turn finished, waits for 1 command", "Text"))

    def test_another_mac_says_the_same(self):
        with mock.patch.object(notify, "after", return_value=20):
            event = {"kind": "done", "text": "Text", "took": 60, "waits": "waits for 1 command\n"}
            self.assertEqual(notify.remote_message(event), ("Turn finished, waits for 1 command", "Text"))
            self.assertIsNone(notify.remote_message({**event, "took": 5}))
            self.assertEqual(notify.remote_message({**event, "waits": 5}), ("Done in 1m 0s", "Text"))

    def test_the_app_learns_it_with_notifications_off(self):
        shown, _, bell = self.send({"hook_event_name": "StopFailure", "error": "server_error"}, on=False)
        self.assertEqual((shown, bell, self.row()["code"]), (None, True, "server_error"))

    def test_a_push_waits_for_you_to_leave_until_a_new_prompt(self):
        job = {"id": "j", "agent": "claude", "payload": {"session_id": SID, "hook_event_name": "StopFailure"}}
        for phone, status, expected in (("j", "idle", True), ("j", "busy", True), ("j", None, False), (None, "idle", False)):
            notify.save_state(SID, {"phone": phone})
            with mock.patch("telegram_approve.session_status", return_value=status):
                self.assertEqual(notify.still_waiting(job), expected, (phone, status))


class Russian(Folder):
    lang = "ru"

    def test_texts(self):
        self.note("StopFailure", error="rate_limit", last_assistant_message="You've hit your weekly limit · resets Mon 12:00am")
        self.assertEqual(session_signals.message(self.row(), NOW), ("Ход оборвался, лимит до пн 00:00", "Переписка на месте. Повтори запрос после сброса"))
        self.note("StopFailure", error="server_error")
        self.assertEqual(session_signals.message(self.row(), NOW), ("Ход оборвался, ошибка сервера", "Claude остановился и ждет тебя"))

    def test_words_for_what_is_awaited(self):
        def words(kinds, crons=()):
            return session_signals.waiting_for({"tasks": [{"type": k, "name": ""} for k in kinds], "crons": list(crons)}, NOW)

        for kinds, expected in ((["shell"], "ждет 1 команду"), (["shell"] * 2, "ждет 2 команды"), (["shell"] * 11, "ждет 11 команд"),
                                (["subagent"] * 21, "ждет 21 агента"), (["teammate"] * 5 + ["task"], "ждет 5 агентов и 1 задачу")):
            self.assertEqual(words(kinds), expected)
        at = utc(2026, 3, 4, 14, 30)
        self.assertEqual(words(["monitor"], [{"times": [at], "recurring": False}]), "ждет 1 наблюдение, проснется в 14:30")
        self.assertEqual(words([], [{"times": [at + 86400], "recurring": True}]), "проснется около чт 14:30")


class Install(unittest.TestCase):
    def test_setup_and_the_update_of_hooks_know_the_event(self):
        rows = claude_settings.rows("notify-hook")
        self.assertIn("StopFailure", [r[0] for r in rows])


if __name__ == "__main__":
    unittest.main()
