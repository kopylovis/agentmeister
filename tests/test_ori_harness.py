from contextlib import redirect_stdout
import http.server
import io
import json
import os
from pathlib import Path
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec/agentmeister/lib"))
import harness_launch
import host_run
import ori_harness
import proxy
import proxy_sandbox


def routes(tmp):
    """Папки ori_harness во временной папке вместо ~/.ori."""
    agent = os.path.join(tmp, "agent")
    return patch.multiple(ori_harness, AGENT_DIR=agent, ROUTES_DIR=os.path.join(agent, "am"),
                          MCP_FILE=os.path.join(agent, "mcp.json"))


class RouteFolders(unittest.TestCase):
    def test_each_route_has_its_own_folder(self):
        self.assertEqual(ori_harness.route_slug("direct"), "direct")
        self.assertEqual(ori_harness.route_slug(None), "direct")
        self.assertEqual(ori_harness.route_slug("vps"), "proxy")
        self.assertEqual(ori_harness.route_slug("vps:kz"), "proxy-kz")
        # имя подписки с пробелами, слешами или кириллицей превращается в хеш: путь сокета короткий и без сюрпризов
        odd = ori_harness.route_slug("vps:Дом / main")
        self.assertRegex(odd, r"^proxy-[0-9a-f]{12}$")
        self.assertNotEqual(odd, ori_harness.route_slug("vps:Дом / backup"))

    def test_own_flags_are_taken_out_and_model_goes_first(self):
        prompt, session, first, rest = ori_harness.split_flags(
            ["--theme", "ayu", "--model", "openai/gpt-6", "--prompt", "fix the bug", "--session=ses_am1",
             "--reasoning-effort", "high"])
        self.assertEqual((prompt, session), ("fix the bug", "ses_am1"))
        self.assertEqual(first, ["--model", "openai/gpt-6", "--reasoning-effort", "high"])
        self.assertEqual(rest, ["--theme", "ayu"])


class Launch(unittest.TestCase):
    def test_tab_runs_the_session_step_inside_the_route(self):
        with tempfile.TemporaryDirectory() as tmp, routes(tmp), \
                patch.object(ori_harness, "executable", return_value="/opt/ori"), \
                patch.object(ori_harness, "exec_session") as run:
            ori_harness.launch([tmp, "-n", "--via=kz", "--new", "--",
                                "--model", "x/y", "--session", "ses_amtab", "--prompt", "hello", "--theme", "ayu"])
        step, cwd, mode, net = run.call_args.args
        folder = os.path.join(tmp, "agent", "am", "proxy-kz")
        self.assertEqual((cwd, mode, net), (os.path.realpath(tmp), "normal", "vps:kz"))
        self.assertEqual(run.call_args.kwargs, {"unix_dirs": [folder]})
        self.assertEqual(step[1], os.path.abspath(ori_harness.__file__))
        self.assertEqual(step[2:], ["session", "--ori", "/opt/ori", "--dir", folder, "--cwd", os.path.realpath(tmp),
                                    "--session", "ses_amtab", "--prompt=hello", "--", "--model", "x/y",
                                    "--theme", "ayu"])

    def test_without_a_session_id_a_new_one_is_made(self):
        with tempfile.TemporaryDirectory() as tmp, routes(tmp), \
                patch.object(ori_harness, "executable", return_value="/opt/ori"), \
                patch.object(ori_harness, "exec_session") as run:
            ori_harness.launch([tmp, "-d"])
        step = run.call_args.args[0]
        self.assertRegex(step[step.index("--session") + 1], r"^ses_am[0-9a-f]{20}$")
        self.assertEqual(run.call_args.args[3], "direct")

    def test_missing_ori_is_reported(self):
        with patch.object(ori_harness, "executable", return_value=None), \
                patch("sys.stderr") as err:
            self.assertEqual(ori_harness.main([".", "-d"]), 1)
        self.assertIn("ori install", "".join(c.args[0] for c in err.write.call_args_list))

    def test_proxy_run_gets_the_socket_folder(self):
        calls = []
        with patch.object(harness_launch.os, "execvpe", lambda *a: calls.append(a)), \
                patch.object(harness_launch.os, "chdir"):
            harness_launch.exec_session(["ori"], "/tmp", None, "vps:kz", unix_dirs=["/r/am/proxy-kz"])
        cmd = calls[0][1]
        self.assertEqual(cmd[2:], ["run", "--via", "kz", "--unix-dir", "/r/am/proxy-kz", "--", "ori"])

    def test_session_step_starts_the_tui_on_the_route_server(self):
        with tempfile.TemporaryDirectory() as tmp, routes(tmp), \
                patch.object(ori_harness, "adopt") as adopt, patch.object(ori_harness, "ensure_server") as server, \
                patch.object(ori_harness, "send_prompt") as prompt, \
                patch.object(ori_harness, "start_watcher") as watcher, \
                patch.object(ori_harness.os, "execvpe") as run:
            folder = os.path.join(tmp, "agent", "am", "direct")
            ori_harness.session_step(["--ori", "/opt/ori", "--dir", folder, "--cwd", tmp, "--session", "ses_am1",
                                      "--prompt=hi", "--", "--model", "x/y", "--theme", "ayu"])
            self.assertEqual(os.stat(folder).st_mode & 0o777, 0o700)
        route = server.call_args.args[1]
        self.assertEqual(route.sock, os.path.join(folder, "ori.sock"))
        self.assertEqual(adopt.call_args.args[2], "ses_am1")
        self.assertEqual(prompt.call_args.args[2:], ("ses_am1", tmp, "hi", ["--model", "x/y"]))
        self.assertEqual(watcher.call_args.args[1:], ("ses_am1", tmp))
        cmd, env = run.call_args.args[1], run.call_args.args[2]
        self.assertEqual(cmd, ["/opt/ori", "code", "--model", "x/y", "--session", "ses_am1",
                               "--socket", route.sock, "--theme", "ayu"])
        self.assertEqual((env["ORI_TELEMETRY"], env["ORI_NO_ENVIRONMENT_DAEMON"]), ("0", "true"))
        self.assertEqual(env["ORI_NOTIFY_COMMAND"], "/usr/bin/true")

    def test_tui_keeps_the_users_own_notify_command(self):
        with patch.dict(os.environ, {"ORI_NOTIFY_COMMAND": "say done"}):
            self.assertEqual(ori_harness.tui_env()["ORI_NOTIFY_COMMAND"], "say done")
        with patch.dict(os.environ, {}, clear=False):
            os.environ.pop("ORI_NOTIFY_COMMAND", None)
            self.assertNotIn("ORI_NOTIFY_COMMAND", ori_harness.ori_env())


class Adopt(unittest.TestCase):
    """Сессию с другого маршрута вкладка забирает себе: копия в свое хранилище и удаление из прежнего."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.patch = routes(self.tmp)
        self.patch.start()
        self.here = ori_harness.Route.of("direct")
        self.there = ori_harness.Route.of("vps:kz")
        for route in (self.here, self.there):
            os.makedirs(route.dir)
            Path(route.db).touch()
        self.calls = []

    def tearDown(self):
        self.patch.stop()

    def fake(self, stores, *, alive=(), status=None):
        def listed(ori, where):
            return stores.get(where[1], set())

        def ori_code(ori, *args, check=True):
            self.calls.append(args)
            return ""
        return patch.multiple(ori_harness, listed=listed, ori_code=ori_code,
                              alive=lambda sock: sock in alive, session_status=lambda sock, sid: status)

    def test_session_from_another_route_moves_here(self):
        with self.fake({self.there.store: {"ses_am1"}}):
            self.assertTrue(ori_harness.adopt("ori", self.here, "ses_am1"))
        self.assertEqual(self.calls, [("copy-sessions", "--from", self.there.store, "--to", self.here.store, "ses_am1"),
                                      ("debug", "delete-session", "--store", self.there.store, "ses_am1")])

    def test_running_server_deletes_through_its_socket(self):
        with self.fake({self.there.sock: {"ses_am1"}}, alive={self.there.sock}, status="idle"):
            ori_harness.adopt("ori", self.here, "ses_am1")
        self.assertEqual(self.calls[-1], ("debug", "delete-session", "--socket", self.there.sock, "ses_am1"))

    def test_running_session_is_not_taken(self):
        with self.fake({self.there.sock: {"ses_am1"}}, alive={self.there.sock}, status="in_progress"), \
                self.assertRaisesRegex(ValueError, "другой вкладке|another tab"):
            ori_harness.adopt("ori", self.here, "ses_am1")
        self.assertEqual(self.calls, [])

    def test_session_already_here_stays(self):
        with self.fake({self.here.store: {"ses_am1"}, self.there.store: {"ses_am1"}}):
            self.assertFalse(ori_harness.adopt("ori", self.here, "ses_am1"))
        self.assertEqual(self.calls, [])

    def test_sessions_of_ori_in_a_plain_terminal_are_left_alone(self):
        terminal = os.path.join(ori_harness.AGENT_DIR, "state.db")
        Path(terminal).touch()
        seen = []
        with self.fake({"sqlite:" + terminal: {"ses_terminal"}}), \
                patch.object(ori_harness, "listed", side_effect=lambda ori, where: seen.append(where) or set()):
            self.assertFalse(ori_harness.adopt("ori", self.here, "ses_terminal"))
        self.assertEqual(self.calls, [])
        self.assertNotIn(["--store", "sqlite:" + terminal], seen)

    def test_unknown_session_starts_new(self):
        with self.fake({}):
            self.assertFalse(ori_harness.adopt("ori", self.here, "ses_new"))
        self.assertEqual(self.calls, [])


class Server(unittest.TestCase):
    """Статус сессии и живость сервера по его unix-сокету, как у настоящего ori."""

    def test_alive_and_session_status(self):
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = {"/v1/server/discover": {"server_info": {}},
                        "/v1/agents/sessions/ses_am1": {"id": "ses_am1", "status": "requires_action"}}.get(self.path)
                self.send_response(200 if body else 404)
                self.end_headers()
                self.wfile.write(json.dumps(body or {"error": {}}).encode())

            def log_message(self, *args):
                pass

        class Server(socketserver.UnixStreamServer):
            def get_request(self):
                request, _ = super().get_request()
                return request, ("local", 0)

        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            sock = os.path.join(tmp, "ori.sock")
            self.assertFalse(ori_harness.alive(sock))
            server = Server(sock, Handler)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                self.assertTrue(ori_harness.alive(sock))
                self.assertEqual(ori_harness.session_status(sock, "ses_am1"), "requires_action")
                self.assertIsNone(ori_harness.session_status(sock, "ses_other"))
            finally:
                server.shutdown()
                server.server_close()


class FakeOri:
    """Сервер Ori на unix-сокете для тестов: сессия, ее элементы и снимок потока событий."""

    def __init__(self, routes):
        self.routes = routes

    def __enter__(self):
        routes = self.routes

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                path, _, query = self.path.partition("?")
                body = routes.get(path)
                # как настоящий сервер: limit больше 100 он отклоняет
                limit = next((int(v) for k, _, v in (p.partition("=") for p in query.split("&")) if k == "limit"), 0)
                if limit > 100:
                    body = {"error": {"code": "invalid_params", "message": "limit must be between 1 and 100"}}
                    self.send_response(400)
                    self.end_headers()
                    self.wfile.write(json.dumps(body).encode())
                    return
                self.send_response(200 if body is not None else 404)
                self.end_headers()
                if isinstance(body, str):
                    self.wfile.write(body.encode())
                else:
                    self.wfile.write(json.dumps(body if body is not None else {"error": {}}).encode())

            def log_message(self, *args):
                pass

        class Server(socketserver.UnixStreamServer):
            def get_request(self):
                request, _ = super().get_request()
                return request, ("local", 0)

        self.tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.sock = os.path.join(self.tmp.name, "ori.sock")
        self.server = Server(self.sock, Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        return self

    def __exit__(self, *exc):
        self.server.shutdown()
        self.server.server_close()
        self.tmp.cleanup()


class ServerStart(unittest.TestCase):
    """Сервер маршрута: ждем его, пока он жив, а упавший сразу показываем с его логом."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.route = ori_harness.Route(self.tmp)

    def fake_ori(self, script):
        path = os.path.join(self.tmp, "ori")
        Path(path).write_text("#!/bin/sh\n" + script)
        os.chmod(path, 0o755)
        return path

    def test_crashed_server_is_reported_with_its_log(self):
        ori = self.fake_ori('echo "ori: no OpenRouter API key" >&2; exit 3\n')
        with self.assertRaisesRegex(ValueError, "(кодом|code) 3: ori: no OpenRouter API key"):
            ori_harness.ensure_server(ori, self.route)

    def test_slow_server_is_waited_for(self):
        answers = iter([False, False, False, True])
        with patch.object(ori_harness, "alive", lambda sock: next(answers)), patch.object(ori_harness.time, "sleep"), \
                patch.object(ori_harness.subprocess, "Popen") as run, patch("sys.stderr"):
            run.return_value.poll.return_value = None  # сервер еще запускается
            ori_harness.ensure_server("/opt/ori", self.route)
        self.assertEqual(run.call_args.args[0][1:4], ["code", "serve", "--until-idle"])

    def test_running_server_is_reused(self):
        with patch.object(ori_harness, "alive", return_value=True), patch.object(ori_harness.subprocess, "Popen") as run:
            ori_harness.ensure_server("/opt/ori", self.route)
        run.assert_not_called()


class Watcher(unittest.TestCase):
    """Хуков у Ori нет: наблюдатель превращает смены статуса сессии в события уведомлений."""

    def test_status_changes_become_hook_events(self):
        self.assertEqual(ori_harness.events_for(None, "in_progress"), ["UserPromptSubmit"])
        self.assertEqual(ori_harness.events_for("in_progress", "requires_action"), ["Question"])
        self.assertEqual(ori_harness.events_for("requires_action", "in_progress"), ["UserPromptSubmit"])
        self.assertEqual(ori_harness.events_for("in_progress", "idle"), ["Stop"])
        # вкладка открылась на свободной сессии или повторный опрос: событий нет
        self.assertEqual(ori_harness.events_for(None, "idle"), [])
        self.assertEqual(ori_harness.events_for("idle", "idle"), [])
        self.assertEqual(ori_harness.events_for("idle", None), [])

    def test_question_and_last_reply_come_from_the_server(self):
        snapshot = {"session": {"id": "ses_am1"}, "documents": [{"kind": "core.run", "value": {"waits": [{"prompt": {
            "type": "ask_user", "questions": [{"question": "Proceed with migration?",
                                               "options": [{"label": "Yes"}, {"label": "No"}]}]}}]}}]}
        items = {"data": [{"type": "message", "role": "assistant",
                           "content": [{"type": "output_text", "text": "Migrated 3 tables."}]},
                          {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "go"}]}]}
        routes = {"/v1/agents/sessions/ses_am1": {"session": {"status": "idle", "default_thread_id": "thr_1",
                                                               "preview": "migrate db"}},
                  "/v1/agents/sessions/ses_am1/events": "event: session.snapshot\ndata: " + json.dumps(snapshot) + "\n\n",
                  "/v1/agents/sessions/ses_am1/threads/thr_1/items": items}
        with FakeOri(routes) as ori:
            self.assertEqual(ori_harness.question(ori.sock, "ses_am1"), "Proceed with migration? (Yes / No)")
            self.assertEqual(ori_harness.last_reply(ori.sock, "ses_am1", "thr_1"), "Migrated 3 tables.")
            self.assertEqual(ori_harness.session_info(ori.sock, "ses_am1")["preview"], "migrate db")
            self.assertEqual(ori_harness.question(ori.sock, "ses_other"), "")

    def test_events_reach_notify_as_ori(self):
        import notify
        sent = []
        with patch.object(notify, "hook", side_effect=lambda **kw: sent.append(kw)), \
                patch.object(ori_harness, "question", return_value="Proceed? (Yes / No)"), \
                patch.object(ori_harness, "last_reply", return_value="Done."):
            info = {"title": None, "preview": "migrate db", "default_thread_id": "thr_1"}
            for event in ("UserPromptSubmit", "Question", "Stop"):
                ori_harness.notify_event(event, "ses_am1", "/w/app", info, "/s")
        self.assertTrue(all(kw["ori"] for kw in sent))
        start, ask, stop = [kw["payload"] for kw in sent]
        self.assertEqual((start["hook_event_name"], start["title"], start["cwd"]), ("UserPromptSubmit", "migrate db", "/w/app"))
        self.assertEqual((ask["hook_event_name"], ask["notification_type"], ask["message"]),
                         ("Notification", "agent_needs_input", "Proceed? (Yes / No)"))
        self.assertEqual((stop["hook_event_name"], stop["last_assistant_message"]), ("Stop", "Done."))

    def test_watcher_stops_with_the_tui(self):
        calls = []
        statuses = iter(["in_progress", "requires_action", "in_progress", "idle"])
        alive = iter([True, True, True, True, False])
        with patch.object(ori_harness, "pid_alive", lambda pid: next(alive)), \
                patch.object(ori_harness, "session_info", lambda sock, sid: {"status": next(statuses)}), \
                patch.object(ori_harness, "notify_event", lambda event, *a: calls.append(event)), \
                patch.object(ori_harness.time, "sleep"):
            ori_harness.watch(["--socket", "/s", "--session", "ses_am1", "--pid", "1", "--cwd", "/w"])
        self.assertEqual(calls, ["UserPromptSubmit", "Question", "UserPromptSubmit", "Stop"])


class OriSessions(unittest.TestCase):
    """«Продолжить последнюю» для Ori: сессии из хранилищ маршрутов, с сервера или из ori code sessions."""

    def test_sessions_from_cli_and_server_newest_first(self):
        import app_state
        with tempfile.TemporaryDirectory() as tmp, routes(tmp):
            direct, kz = ori_harness.Route.of("direct"), ori_harness.Route.of("vps:kz")
            for route in (direct, kz):
                os.makedirs(route.dir)
                Path(route.db).touch()
            terminal = os.path.join(ori_harness.AGENT_DIR, "state.db")
            Path(terminal).touch()
            listing = ("ses_amold\tupdated_at_ms=1000000\tactive_model=x/y\tcwd=/w/app\tfix the login bug\n"
                       "ses_amempty\tupdated_at_ms=2000000\tactive_model=x/y\tcwd=/w/app\t(empty)\n")
            calls = []

            def ori_code(ori, *args, check=True):
                calls.append(args)
                return listing
            api = {"/v1/agents/sessions": {"data": [
                {"id": "ses_amnew", "updated_at_ms": 3000000, "title": None, "preview": "add dark mode\nplease",
                 "status": "in_progress", "turn_count": 2, "metadata": {"cwd": "/w/app"}},
                {"id": "ses_amblank", "updated_at_ms": 4000000, "turn_count": 0, "metadata": {"cwd": "/w/app"}}]}}
            with FakeOri(api) as server, patch.object(ori_harness, "executable", return_value="/opt/ori"), \
                    patch.object(ori_harness, "ori_code", ori_code):
                os.symlink(server.sock, kz.sock)
                cache = os.path.join(tmp, "ori.json")
                found = app_state.ori_sessions(cache)
                self.assertEqual([s["id"] for s in found], ["ses_amnew", "ses_amold"])
                self.assertEqual((found[0]["title"], found[0]["running"], found[0]["agent"]), ("add dark mode", True, "ori"))
                self.assertEqual((found[1]["title"], found[1]["mtime"], found[1]["cwd"]), ("fix the login bug", 1000, "/w/app"))
                # терминальное хранилище не читается, а хранилище без сервера читается только после изменения
                self.assertEqual(calls, [("sessions", "--store", direct.store)])
                app_state.ori_sessions(cache)
                self.assertEqual(len(calls), 1)

    def test_server_error_falls_back_to_the_store(self):
        import app_state
        with tempfile.TemporaryDirectory() as tmp, routes(tmp):
            route = ori_harness.Route.of("direct")
            os.makedirs(route.dir)
            Path(route.db).touch()
            listing = "ses_amold\tupdated_at_ms=1000000\tactive_model=x/y\tcwd=/w/app\tfix the login bug\n"
            with FakeOri({}) as server, patch.object(ori_harness, "executable", return_value="/opt/ori"), \
                    patch.object(ori_harness, "ori_code", lambda ori, *args, check=True: listing):
                os.symlink(server.sock, route.sock)
                found = app_state.ori_sessions(os.path.join(tmp, "ori.json"))
            self.assertEqual([s["id"] for s in found], ["ses_amold"])


class OriGuard(unittest.TestCase):
    """guard для Ori: .zshenv проверяет команду до zsh -l -c, а «да» пользователя пропускает тот же вызов."""
    PRELUDE = '__ori_p="${PATH:+:$PATH}:"; unset __ori_p __ori_d; '
    RISKY = "git -C /nonexistent-guard-test push --force origin main"  # безвредна, даже если выполнится

    def test_prelude_is_not_part_of_the_command(self):
        import claude_guard
        self.assertEqual(claude_guard.ori_command(self.PRELUDE + "echo hi"), "echo hi")
        self.assertEqual(claude_guard.ori_command("echo hi"), "echo hi")

    def test_route_server_gets_the_guard_environment(self):
        route = ori_harness.Route("/r/am/direct")
        with patch.dict(os.environ, {"ZDOTDIR": "/Users/me/.zsh"}):
            env = ori_harness.ori_env(route)
        self.assertEqual(env["ZDOTDIR"], ori_harness.GUARD_ZDOTDIR)
        self.assertEqual(env["AGENTMEISTER_ORI_ZDOTDIR"], "/Users/me/.zsh")
        self.assertEqual(env["AGENTMEISTER_ORI_SOCKET"], "/r/am/direct/ori.sock")
        self.assertTrue(env["AGENTMEISTER_ORI_GUARD"].endswith("claude_guard.py"))
        self.assertNotIn("AGENTMEISTER_ORI_GUARD", ori_harness.ori_env())

    def test_zshenv_blocks_a_risky_command_and_keeps_the_users_zshenv(self):
        with tempfile.TemporaryDirectory() as home:
            Path(home, ".zshenv").write_text("print -r -- USER-ZSHENV\n")
            env = {"HOME": home, "PATH": "/usr/bin:/bin", "ZDOTDIR": ori_harness.GUARD_ZDOTDIR,
                   "AGENTMEISTER_ORI_ZDOTDIR": "", "AGENTMEISTER_ORI_GUARD": ori_harness.GUARD_CHECK,
                   "AGENTMEISTER_LANG": "en"}
            safe = subprocess.run(["/bin/zsh", "-l", "-c", self.PRELUDE + "echo SAFE"], env=env, cwd=home,
                                  capture_output=True, text=True, timeout=30)
            self.assertEqual((safe.returncode, safe.stdout), (0, "USER-ZSHENV\nSAFE\n"))
            risky = subprocess.run(["/bin/zsh", "-l", "-c", self.PRELUDE + self.RISKY + "; echo RAN"], env=env,
                                   cwd=home, capture_output=True, text=True, timeout=30)
            self.assertEqual(risky.returncode, 126)
            self.assertNotIn("RAN", risky.stdout)
            self.assertIn("agentmeister guard", risky.stderr)
            # guard выключен в настройках: команда идет как есть
            Path(home, ".config", "agentmeister").mkdir(parents=True)
            Path(home, ".config", "agentmeister", "config").write_text("guard=off\n")
            off = subprocess.run(["/bin/zsh", "-l", "-c", self.PRELUDE + "echo OFF"], env=env, cwd=home,
                                 capture_output=True, text=True, timeout=30)
            self.assertEqual(off.stdout.strip().splitlines()[-1], "OFF")

    def test_yes_from_the_user_lets_the_same_command_through(self):
        import claude_guard
        sid, thread = "ses_amguard1", "thr_1"
        call = {"type": "function_call", "name": "shell", "arguments": json.dumps({"command": self.RISKY}),
                "created_at_ms": 1000}
        items = {"data": [call]}
        routes = {"/v1/agents/sessions": {"data": [{"id": sid, "status": "in_progress", "default_thread_id": thread},
                                                   {"id": "ses_amidle", "status": "idle", "default_thread_id": "t2"}]},
                  f"/v1/agents/sessions/{sid}/threads/{thread}/items": items}
        with tempfile.TemporaryDirectory() as state, FakeOri(routes) as ori, \
                patch.object(claude_guard, "GUARD_STATE", state), patch.object(claude_guard, "enabled", return_value=True), \
                patch.object(claude_guard, "log"), patch.object(claude_guard, "hold_badge") as badge, \
                patch.dict(os.environ, {"AGENTMEISTER_ORI_SOCKET": ori.sock}), patch("sys.stderr", new_callable=io.StringIO) as err:
            argv = ["/tmp", self.PRELUDE + self.RISKY]
            self.assertEqual(claude_guard.ori_guard(argv), 1)
            self.assertIn("ask_user", err.getvalue())
            self.assertEqual(badge.call_args.args[0], sid)
            # ответ «No» на ask_user: команда так и стоит
            answered = time.time() * 1000 + 5000
            items["data"].insert(0, {"type": "function_call_output", "name": "ask_user", "status": "completed",
                                     "created_at_ms": answered,
                                     "output": [{"type": "input_text", "text": 'Your questions have been answered: "Run it?"="No".'}]})
            self.assertEqual(claude_guard.ori_guard(argv), 1)
            # «Yes» после новой остановки пропускает ровно эту команду один раз
            items["data"][0] = dict(items["data"][0], created_at_ms=time.time() * 1000 + 10000,
                                    output=[{"type": "input_text", "text": 'Your questions have been answered: "Run it?"="Yes".'}])
            self.assertEqual(claude_guard.ori_guard(argv), 0)
            self.assertEqual(claude_guard.ori_guard(["/tmp", "echo fine"]), 0)


class Doctor(unittest.TestCase):
    """agentmeister doctor про Ori: подмена агентов через ori alias, вход и MCP."""

    def test_ori_alias_wrapper_in_front_of_claude_is_bad(self):
        import doctor
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = Path(tmp, "claude")
            wrapper.write_text("#!/bin/sh\n# managed by ori alias --binary\nexec ori claude -- \"$@\"\n")
            wrapper.chmod(0o755)
            plain = Path(tmp, "codex")
            plain.write_text("#!/bin/sh\nexec /opt/codex \"$@\"\n")
            plain.chmod(0o755)
            with patch.dict(os.environ, {"PATH": tmp}), patch.object(ori_harness, "executable", return_value=None):
                rows = doctor.check_ori()
        self.assertEqual(rows[0][0], "bad")
        self.assertIn("claude", rows[0][1])
        self.assertIn("ori unalias", rows[0][1])
        self.assertEqual([r for r in rows if r[0] == "bad"], rows[:1])

    def test_missing_mcp_points_to_setup(self):
        import doctor
        import app_state
        with tempfile.TemporaryDirectory() as tmp, routes(tmp), patch.dict(os.environ, {"PATH": tmp}), \
                patch.object(ori_harness, "executable", return_value="/opt/ori"), \
                patch("agent_update.version", return_value="0.18.5"), \
                patch.object(app_state, "signed_in", return_value={"signedIn": False}):
            rows = doctor.check_ori()
        self.assertEqual(rows[0], ("ok", "Ori 0.18.5"))
        self.assertEqual(rows[1][0], "warn")
        self.assertEqual(rows[2][0], "warn")
        self.assertIn("agentmeister --harness ori setup", rows[2][1])


class KeyUsage(unittest.TestCase):
    def test_usage_comes_from_any_running_route_server(self):
        key = {"label": "sk-or-v1-abc...3c0", "usage": 1.5, "usage_daily": 0.2, "usage_weekly": 0.9,
               "usage_monthly": 1.5, "limit": 10, "limit_remaining": 8.5, "is_free_tier": False}
        with tempfile.TemporaryDirectory() as tmp, routes(tmp), FakeOri({"/v1/server/openrouter-key": key}) as server:
            for name in ("direct", "proxy-kz"):
                os.makedirs(os.path.join(ori_harness.ROUTES_DIR, name))
            os.symlink(server.sock, os.path.join(ori_harness.ROUTES_DIR, "proxy-kz", "ori.sock"))
            out = io.StringIO()
            with redirect_stdout(out):
                ori_harness.usage()
            data = json.loads(out.getvalue())
            self.assertTrue(data["available"])
            self.assertEqual((data["usage_daily"], data["limit_remaining"]), (0.2, 8.5))
            self.assertNotIn("label", data)  # даже маскированный ключ приложению не нужен
        with tempfile.TemporaryDirectory() as tmp, routes(tmp):
            out = io.StringIO()
            with redirect_stdout(out):
                ori_harness.usage()
            self.assertEqual(json.loads(out.getvalue()), {"available": False})


class Mcp(unittest.TestCase):
    def test_setup_adds_and_removes_only_its_server(self):
        with tempfile.TemporaryDirectory() as tmp, routes(tmp):
            os.makedirs(ori_harness.AGENT_DIR)
            Path(ori_harness.MCP_FILE).write_text(json.dumps({"mcpServers": {"other": {"command": "x"}}, "keep": 1}))
            self.assertTrue(ori_harness.configure_mcp(False))
            data = json.loads(Path(ori_harness.MCP_FILE).read_text())
            self.assertEqual(data["mcpServers"]["agentmeister"]["args"], ["--harness", "ori", "mcp"])
            self.assertEqual((data["mcpServers"]["other"], data["keep"]), ({"command": "x"}, 1))
            self.assertFalse(ori_harness.configure_mcp(False))
            self.assertTrue(ori_harness.configure_mcp(True))
            self.assertEqual(json.loads(Path(ori_harness.MCP_FILE).read_text())["mcpServers"], {"other": {"command": "x"}})

    def test_foreign_server_with_our_name_is_kept(self):
        with tempfile.TemporaryDirectory() as tmp, routes(tmp), patch("sys.stderr"):
            os.makedirs(ori_harness.AGENT_DIR)
            foreign = {"mcpServers": {"agentmeister": {"command": "/somewhere/else"}}}
            Path(ori_harness.MCP_FILE).write_text(json.dumps(foreign))
            self.assertFalse(ori_harness.configure_mcp(False))
            self.assertEqual(json.loads(Path(ori_harness.MCP_FILE).read_text()), foreign)


class Catalog(unittest.TestCase):
    RAW = {"data": [
        {"id": "openrouter/auto", "name": "Auto Router", "pricing": {"prompt": "-1", "completion": "-1"},
         "context_length": 2000000, "supported_parameters": []},
        {"id": "google/gemini-2.5-flash-lite", "name": "Gemini Flash Lite", "context_length": 1048576,
         "pricing": {"prompt": "0.0000001", "completion": "0.0000004"}, "supported_parameters": ["tools"]},
        {"id": "nvidia/nemotron-3-ultra-550b-a55b:free", "name": "Nemotron (free)", "context_length": 1000000,
         "pricing": {"prompt": "0", "completion": "0"}, "supported_parameters": ["tools", "reasoning"]},
        {"id": "some/chat-only", "pricing": {"prompt": "0.000001", "completion": "0.000001"}, "supported_parameters": []},
        {"id": "google/gemini-2.5-flash-lite:batch", "pricing": {}, "supported_parameters": ["tools"]},
        {"id": "~anthropic/claude-fable-latest", "pricing": {}, "supported_parameters": ["tools"]},
    ]}

    def test_only_tool_models_with_prices_per_million(self):
        models = [m for m in map(ori_harness.catalog_entry, self.RAW["data"]) if m]
        self.assertEqual([m["id"] for m in models],
                         ["openrouter/auto", "google/gemini-2.5-flash-lite", "nvidia/nemotron-3-ultra-550b-a55b:free"])
        self.assertEqual((models[0]["input"], models[0]["output"]), (None, None))
        self.assertEqual((models[1]["input"], models[1]["output"], models[1]["context"]), (0.1, 0.4, 1048576))
        self.assertTrue(models[2]["free"])
        self.assertFalse(models[1]["free"])

    def run_models(self, cache, *args, fetch=None):
        out = io.StringIO()
        with patch.object(ori_harness, "CATALOG_CACHE", cache), \
                patch.object(ori_harness, "fetch_catalog", fetch or (lambda: [{"id": "a/b"}])), redirect_stdout(out):
            code = ori_harness.models(list(args))
        return code, json.loads(out.getvalue())

    def test_cache_for_a_day_and_stale_cache_when_offline(self):
        with tempfile.TemporaryDirectory() as tmp:
            cache = os.path.join(tmp, "ori-models.json")
            code, data = self.run_models(cache)
            self.assertEqual((code, data["models"], data["stale"]), (0, [{"id": "a/b"}], False))
            # свежий кеш: сеть не нужна
            code, data = self.run_models(cache, fetch=lambda: self.fail("fetched with a fresh cache"))
            self.assertEqual(data["models"], [{"id": "a/b"}])

            def offline():
                raise OSError("no network")
            code, data = self.run_models(cache, "--refresh", fetch=offline)
            self.assertEqual((code, data["stale"]), (0, True))
            os.remove(cache)
            with self.assertRaisesRegex(ValueError, "OpenRouter"):
                self.run_models(cache, fetch=offline)


class VersionAndSignIn(unittest.TestCase):
    def test_version_comes_from_semver_without_telemetry(self):
        import agent_update
        result = subprocess.CompletedProcess([], 0, stdout="0.18.5\n")
        with patch.object(agent_update.subprocess, "run", return_value=result) as run:
            self.assertEqual(agent_update.version("/x/bin/ori", "ori"), "0.18.5")
        self.assertEqual(run.call_args.args[0], ["/x/bin/ori", "version", "--semver"])
        self.assertEqual(run.call_args.kwargs["env"]["ORI_TELEMETRY"], "0")

    def test_latest_version_drops_the_build_number(self):
        import agent_update
        out = json.dumps({"ok": True, "data": {"release": {"currentVersion": "0.18.5+eeae653",
                                                           "latestVersion": "0.18.6+abc1234"}}})
        with patch.object(agent_update.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, stdout=out)):
            self.assertEqual(agent_update.latest_version("ori", "/home/u/.local/bin/ori"), "0.18.6")
        self.assertEqual(agent_update.installed_via("ori", "/home/u/.local/bin/ori"), "installer")

    def test_signed_in_by_the_saved_login_only(self):
        import app_state
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {"AGENTMEISTER_ORI_DIR": tmp}), \
                patch.dict(os.environ, {}, clear=False) as env:
            env.pop("OPENROUTER_API_KEY", None)
            self.assertEqual(app_state.signed_in("ori")["signedIn"], False)
            Path(tmp, "credentials.json").write_text(json.dumps({"version": 1, "storage": "encrypted",
                                                                 "credentialId": "c1"}))
            self.assertEqual(app_state.signed_in("ori"), {"signedIn": True, "email": None, "plan": "OpenRouter"})


class SocketSandbox(unittest.TestCase):
    """Строгий профиль закрывает всю сеть; Ori Code получает unix-сокеты только в папке своего маршрута."""

    def test_profile_opens_only_the_route_folder(self):
        with tempfile.TemporaryDirectory() as tmp:
            command = proxy.session_command(17890, ["true"], unix_dirs=[tmp])
        self.assertIn(f"UNIX_DIR0={os.path.realpath(tmp)}", command)
        profile = command[command.index("-p") + 1]
        self.assertIn('(allow network-bind (local unix-socket (subpath (param "UNIX_DIR0"))))', profile)
        self.assertIn('(allow network-outbound (remote unix-socket (subpath (param "UNIX_DIR0"))))', profile)
        self.assertNotIn("UNIX_DIR", " ".join(proxy.session_command(17890, ["true"])))

    @unittest.skipUnless(sys.platform == "darwin" and host_run.nested_sandbox_ok(), "requires the macOS sandbox")
    def test_server_and_client_work_in_the_folder_and_nowhere_else(self):
        client = """\
import errno, os, socket, sys

allowed, other = sys.argv[1:]
with socket.socket(socket.AF_UNIX) as server:
    server.bind(os.path.join(allowed, "ori.sock"))
    server.listen()
    with socket.socket(socket.AF_UNIX) as conn:
        assert conn.connect_ex(os.path.join(allowed, "ori.sock")) == 0
with socket.socket(socket.AF_UNIX) as server:
    try:
        server.bind(os.path.join(other, "ori.sock"))
    except PermissionError:
        pass
    else:
        sys.exit("bound a socket outside the route folder")
with socket.socket(socket.AF_UNIX) as conn:
    assert conn.connect_ex(os.path.join(other, "outside.sock")) == errno.EPERM
"""
        with tempfile.TemporaryDirectory(dir="/tmp") as allowed, tempfile.TemporaryDirectory(dir="/tmp") as other, \
                socket.socket(socket.AF_UNIX) as outside:
            outside.bind(os.path.join(other, "outside.sock"))
            outside.listen()
            command = proxy.session_command(17890, [sys.executable, "-c", client, allowed, other], unix_dirs=[allowed])
            subprocess.run(command, check=True, timeout=10)



class SecretFiles(unittest.TestCase):
    """Вкладка Ori не читает учетки агентов, облака, связку ключей и ключи подписи; сборкам нужное остается."""

    def test_only_ori_tabs_get_the_secret_rules(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(proxy_sandbox, "HOME", tmp):
            own = proxy.session_command(17890, ["true"], unix_dirs=[os.path.join(tmp, "route")])
            other = proxy.session_command(17890, ["true"])
        real = os.path.realpath(tmp)
        profile = own[own.index("-p") + 1]
        self.assertIn(f'(literal "{real}/.codex/auth.json")', profile)
        self.assertIn(f'(subpath "{real}/.aws")', profile)
        self.assertIn(".(p8|p12|pfx|mobileprovision)$", profile)
        self.assertNotIn(".codex/auth.json", other[other.index("-p") + 1])

    @unittest.skipUnless(sys.platform == "darwin" and host_run.nested_sandbox_ok(), "requires the macOS sandbox")
    def test_ori_tab_cannot_read_them_but_builds_still_can(self):
        client = """\
import os, sys
home = sys.argv[1]
for rel, readable in ((".aws/credentials", False), (".codex/auth.json", False), ("app/AuthKey_ABC.p8", False),
                      ("app/.env", True), (".ssh/id_ed25519", True), ("app/src/main.py", True)):
    try:
        open(os.path.join(home, rel)).read()
        ok = True
    except PermissionError:
        ok = False
    assert ok == readable, (rel, ok)
"""
        with tempfile.TemporaryDirectory(dir="/tmp") as home:
            for rel in (".aws/credentials", ".codex/auth.json", "app/AuthKey_ABC.p8", "app/.env", ".ssh/id_ed25519",
                        "app/src/main.py"):
                Path(home, rel).parent.mkdir(parents=True, exist_ok=True)
                Path(home, rel).write_text("x")
            route = os.path.join(home, "route")
            os.makedirs(route)
            with patch.object(proxy_sandbox, "HOME", home):
                command = proxy.session_command(17890, [sys.executable, "-c", client, os.path.realpath(home)],
                                                unix_dirs=[route])
            subprocess.run(command, check=True, timeout=10)


class KeyGuard(unittest.TestCase):
    """Ключ OpenRouter из ori login и сокеты Ori Code закрыты для вкладок Claude, Codex и терминала."""

    def test_other_sessions_get_the_guard_and_ori_does_not(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {"AGENTMEISTER_ORI_DIR": tmp}):
            real = os.path.realpath(tmp)
            for claude in (True, False):
                with self.subTest(claude=claude):
                    command = proxy.session_command(17890, ["true"], claude=claude)
                    self.assertIn(f"ORI_AUTH0={tmp}/auth", command)
                    if real != tmp:  # /var/folders и /private/var/folders: закрыты обе формы пути
                        self.assertIn(f"ORI_AGENT1={real}/agent", command)
                    profile = command[command.index("-p") + 1]
                    self.assertIn('(subpath (param "ORI_AUTH0"))', profile)
                    self.assertIn('(deny network-outbound (remote unix-socket (subpath (param "ORI_AGENT0")))', profile)
                    self.assertIn(f"ORI_ROUTES0={tmp}/agent/am", command)
                    self.assertIn('(deny file-write* file-link (subpath (param "ORI_ROUTES0"))', profile)
                    self.assertIn('(deny file-write* (literal (param "ORI_UP0"))', profile)
                    up = [a.partition("=")[2] for a in command if a.startswith("ORI_UP")]
                    self.assertIn(tmp, up)
                    # папки agent еще нет: ori создаст ее сам, и запрет ему бы помешал
                    self.assertNotIn(f"{tmp}/agent", up)
            os.mkdir(os.path.join(tmp, "agent"))
            self.assertIn(f"{tmp}/agent", [a.partition("=")[2] for a in proxy.session_command(17890, ["true"])
                                           if a.startswith("ORI_UP")])
            own = proxy.session_command(17890, ["true"], unix_dirs=[os.path.join(tmp, "agent", "am", "direct")])
            self.assertFalse([a for a in own if a.startswith("ORI_")])

    @unittest.skipUnless(sys.platform == "darwin" and host_run.nested_sandbox_ok(), "requires the macOS sandbox")
    def test_sessions_cannot_read_the_key_or_drive_the_server(self):
        client = """\
import errno, os, socket, sys

home, expect = sys.argv[1], sys.argv[2] == "open"
for path in (os.path.join(home, "credentials.json"), os.path.join(home, "auth", "credentials.key")):
    try:
        open(path).read()
    except PermissionError:
        assert not expect, path
    else:
        assert expect, path
with socket.socket(socket.AF_UNIX) as conn:
    result = conn.connect_ex(os.path.join(home, "agent", "am", "direct", "ori.sock"))
    assert result == (0 if expect else errno.EPERM), result
# свой сокет рядом с серверами Ori: приложение приняло бы его за сервер маршрута
with socket.socket(socket.AF_UNIX) as fake:
    try:
        fake.bind(os.path.join(home, "agent", "am", "direct", "fake.sock"))
    except PermissionError:
        assert not expect
    else:
        assert expect
# и папку над ними не переименовать: под другим именем запреты бы не действовали
if not expect:
    for path in (os.path.join(home, "agent"), home):
        try:
            os.rename(path, path + "-moved")
        except PermissionError:
            pass
        else:
            sys.exit("renamed " + path)
"""
        with tempfile.TemporaryDirectory(dir="/tmp") as home, socket.socket(socket.AF_UNIX) as server, \
                patch.dict(os.environ, {"AGENTMEISTER_ORI_DIR": home}):
            route = os.path.join(home, "agent", "am", "direct")
            os.makedirs(route)
            os.makedirs(os.path.join(home, "auth"))
            Path(home, "credentials.json").write_text("{}")
            Path(home, "auth", "credentials.key").write_text("k")
            server.bind(os.path.join(route, "ori.sock"))
            server.listen()
            for claude in (True, False):
                with self.subTest(claude=claude):
                    command = proxy.session_command(17890, [sys.executable, "-c", client, home, "closed"], claude=claude)
                    subprocess.run(command, check=True, timeout=10, env=dict(os.environ, AGENTMEISTER_ORI_DIR=home))
            own = proxy.session_command(17890, [sys.executable, "-c", client, home, "open"], unix_dirs=[route])
            subprocess.run(own, check=True, timeout=10)


if __name__ == "__main__":
    unittest.main()
