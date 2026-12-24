import contextlib
import io
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LIB = os.path.join(ROOT, "libexec", "agentmeister", "lib")
sys.path.insert(0, LIB)

import claude_ask  # noqa: E402
import codex_harness  # noqa: E402
import proxy  # noqa: E402
import review  # noqa: E402


class Case(unittest.TestCase):
    """Репозиторий с правками и поддельный агент во временной папке. Настоящих агентов тесты не запускают."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = os.path.realpath(tmp.name)
        self.repo = os.path.join(self.tmp, "app")
        os.mkdir(self.repo)
        self.git("init", "-q")
        self.write("a.py", "one\ntwo\nthree\n")
        self.git("add", ".")
        self.git("commit", "-qm", "first")
        self.write("a.py", "one\n2\nthree\n")
        self.write("new.py", "fresh\n")
        self.bin = os.path.join(self.tmp, "bin")
        os.mkdir(self.bin)
        for p in (patch("mnrhlib.lang", return_value="ru"), patch.object(proxy, "in_session", return_value=False),
                  patch.object(proxy, "configured", return_value=False),
                  patch.object(claude_ask, "default_model", return_value="sonnet"),
                  patch.object(claude_ask, "CLAUDE_BIN", os.path.join(self.bin, "claude")),
                  patch.object(codex_harness, "executable", return_value=os.path.join(self.bin, "codex")),
                  patch.dict(os.environ, {"CODEX_HOME": os.path.join(self.tmp, "codex")})):
            p.start()
            self.addCleanup(p.stop)

    def git(self, *args):
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false",
                        "-C", self.repo, *args], check=True, capture_output=True)

    def write(self, path, text):
        full = os.path.join(self.repo, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w") as f:
            f.write(text)

    def agent(self, name, body, first=""):
        """Агент-скрипт: first до чтения stdin, потом пишет аргументы, stdin и окружение в call.json, дальше body."""
        path = os.path.join(self.bin, name)
        with open(path, "w") as f:
            f.write("#!/usr/bin/python3\nimport json, os, sys, time\n"
                    "if '--help' in sys.argv:\n    print('--no-daemon --ephemeral')\n    sys.exit()\n" + first +
                    f"json.dump([sys.argv[1:], sys.stdin.read(), dict(os.environ), os.getcwd()], open({self.tmp!r} + '/call.json', 'w'))\n"
                    + body)
        os.chmod(path, 0o755)

    def claude(self, answer):
        self.agent("claude", f"print({json.dumps({'result': answer, 'usage': {'input_tokens': 4000}})!r})\n")

    def call(self):
        with open(os.path.join(self.tmp, "call.json")) as f:
            return json.load(f)

    def run_main(self, *args):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = review.main([self.repo, *args])
        return code, out.getvalue(), err.getvalue()


class Changes(Case):
    def test_rows_carry_their_numbers(self):
        change = review.collect(self.repo)
        self.assertEqual([f["file"] for f in change["files"]], ["a.py", "new.py"])
        self.assertIn("    2 -two\n    2 +2\n", change["text"])
        self.assertIn("    1 +fresh", change["text"])
        self.assertEqual(review.size(change)["added"], 2)

    def test_secrets_binaries_and_large_files_stay_out(self):
        self.write(".env", "TOKEN=abc\n")
        self.write("logo.bin", "a\0b")
        self.write("lock.json", "x\n" * review.MAX_FILE)
        change = review.collect(self.repo)
        self.assertEqual({s["file"]: s["why"] for s in change["skipped"]},
                         {".env": "secret", "logo.bin": "binary", "lock.json": "size"})
        self.assertNotIn("TOKEN", review.prompt(change))

    def test_name_with_a_mask_brings_only_its_own_file(self):
        self.write(".env", "TOKEN=abc\n")
        self.write("*", "star\n")
        self.git("add", "-f", ".")
        self.git("commit", "-qm", "second")
        self.write(".env", "TOKEN=xyz\n")
        self.write("*", "stars\n")
        change = review.collect(self.repo)
        self.assertEqual([f["file"] for f in change["files"]], ["*"])
        self.assertNotIn("TOKEN", change["text"])

    def test_name_that_is_not_utf8(self):
        blob = subprocess.run(["git", "-C", self.repo, "hash-object", "-w", "--stdin"], input=b"a\0b", capture_output=True,
                              check=True).stdout.strip()
        subprocess.run(["git", "-C", self.repo, "update-index", "--index-info"], input=b"100644 " + blob + b"\tcaf\xe9.bin\n",
                       check=True)
        code, out, _ = self.run_main("--size", "--json")
        self.assertEqual((code, json.loads(out)["skipped"]), (0, [{"file": "caf?.bin", "why": "binary"}]))

    def test_repository_cannot_run_its_own_programs(self):
        mark = os.path.join(self.tmp, "ran")
        self.write(".gitattributes", "*.py filter=evil diff=evil\n")
        for key in ("filter.evil.clean", "diff.evil.textconv", "diff.external", "core.fsmonitor"):
            self.git("config", key, f"touch {mark}; cat")
        change = review.collect(self.repo)
        self.assertIn("a.py", [f["file"] for f in change["files"]])
        self.assertFalse(os.path.exists(mark))

    def test_repository_without_commits(self):
        empty = os.path.join(self.tmp, "empty")
        subprocess.run(["git", "init", "-q", empty], check=True)
        with open(os.path.join(empty, "x.txt"), "w") as f:
            f.write("hi\n")
        self.assertEqual([f["file"] for f in review.collect(empty)["files"]], ["x.txt"])

    def test_folder_without_git(self):
        with self.assertRaises(ValueError):
            review.collect(self.tmp)

    def test_size_starts_nobody(self):
        code, out, _ = self.run_main("--size", "--json")
        self.assertEqual(code, 0)
        info = json.loads(out)
        self.assertEqual((info["files"], info["added"], info["removed"]), (2, 2, 1))
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "call.json")))


class Answers(Case):
    def test_list_inside_other_text(self):
        for answer in ('{"findings": [{"file": "a.py", "line": 2, "text": "x"}]}',
                       'Вот список:\n```json\n{"findings": [{"file": "a.py", "line": 2, "text": "x"}]}\n```\nВсе.',
                       'if (a) { b } [1]\n[{"file": "a.py", "line": 2, "text": "x"}]'):
            with self.subTest(answer=answer):
                self.assertEqual(review.findings(answer, review.collect(self.repo)), [{"file": "a.py", "text": "x", "line": 2}])

    def test_not_a_list(self):
        change = review.collect(self.repo)
        self.assertIsNone(review.findings("Все хорошо", change))
        self.assertEqual(review.findings('{"findings": []}', change), [])

    def test_only_known_files_and_plain_text(self):
        answer = json.dumps({"findings": [
            {"file": "/etc/passwd", "line": 1, "text": "чужой файл"},
            {"file": "b/a.py", "line": 2, "end": 3, "text": "\x1b[2Jэкран\u202e\tтаб"},
            {"file": "a.py", "line": True, "text": "без номера"},
            {"file": "a.py", "old_line": 2, "text": "удаленная"},
            {"file": "a.py", "line": 1, "text": "  "}, "мусор", {"file": 5, "text": "y"}]})
        self.assertEqual(review.findings(answer, review.collect(self.repo)), [
            {"file": "a.py", "text": " [2Jэкран таб".strip(), "line": 2, "end": 3},
            {"file": "a.py", "text": "без номера"}, {"file": "a.py", "text": "удаленная", "old": 2}])

    def test_diff_cannot_close_its_own_frame(self):
        change = review.collect(self.repo)
        first, second = review.prompt(change), review.prompt(change)
        mark = next(w for w in first.split() if w.startswith("DIFF-"))
        self.assertEqual(first.count(f"\n{mark}\n"), 2)
        self.assertNotIn(mark, second)


class Launch(Case):
    def test_claude_reads_only_the_project(self):
        self.claude('{"findings": [{"file": "a.py", "line": 2, "end": 3, "text": "первая\\nвторая"}]}')
        code, out, err = self.run_main()
        self.assertEqual((code, out), (0, "a.py:2-3: первая\n    вторая\n"))
        self.assertIn("Claude Code, напрямую: 2 файла, +2 −1", err)
        args, text, env, cwd = self.call()
        self.assertEqual(args[args.index("--tools") + 1], "Read,Grep,Glob")
        self.assertEqual(args[args.index("--allowedTools") + 1], "Read(./**)")
        self.assertIn("Read(.env)", args[args.index("--disallowedTools"):args.index("--strict-mcp-config")])
        self.assertIn("--strict-mcp-config", args)
        self.assertIn("--no-session-persistence", args)
        self.assertEqual(args[-2:], ["--permission-mode", "default"])
        self.assertIn("    2 +2", text)
        self.assertEqual((env["MNRH_CHILD"], cwd), ("1", self.repo))

    def test_codex_is_read_only_without_mcp(self):
        os.makedirs(os.path.join(self.tmp, "codex"))
        with open(os.path.join(self.tmp, "codex", "config.toml"), "w") as f:
            f.write('model = "m"\n[mcp_servers.agentmeister]\ncommand = "x"\n[mcp_servers."other-one".env]\nA = "1"\n')
        os.makedirs(os.path.join(self.repo, ".codex"))
        self.write(".codex/config.toml", '[mcp_servers.mine]\ncommand = "x"\n')
        events = [{"type": "item.completed", "item": {"type": "agent_message", "text": '{"findings": []}'}},
                  {"type": "turn.completed", "usage": {"input_tokens": 9000}}]
        self.agent("codex", "".join(f"print({json.dumps(e)!r})\n" for e in events))
        code, out, _ = self.run_main("--agent", "codex", "--json", "--model", "gpt-x")
        self.assertEqual(code, 0, out)
        self.assertEqual((json.loads(out)["findings"], json.loads(out)["used"]), ([], 9000))
        args = self.call()[0]
        self.assertEqual(args[:5], ["--no-daemon", "exec", "--json", "--sandbox", "read-only"])
        self.assertIn('approval_policy="never"', args)
        self.assertIn("--ephemeral", args)
        self.assertEqual([a for a in args if a.startswith("mcp_servers")],
                         ["mcp_servers.agentmeister.enabled=false", "mcp_servers.other-one.enabled=false"])
        self.assertEqual(args[-3:], ["--model", "gpt-x", "-"])

    def test_project_mcp_of_a_trusted_project_is_off_too(self):
        os.makedirs(os.path.join(self.tmp, "codex"))
        with open(os.path.join(self.tmp, "codex", "config.toml"), "w") as f:
            f.write(f'[projects."{self.repo}"]\ntrust_level = "trusted"\n')
        self.write(".codex/config.toml", '[mcp_servers.mine]\ncommand = "x"\n')
        self.assertEqual(review.codex_servers(self.repo), ["mine"])

    def test_failures_are_told(self):
        cases = {"print('oops', file=sys.stderr); sys.exit(3)": "код 3",
                 f"print({json.dumps({'is_error': True, 'result': 'лимит'})!r})": "не справился: лимит",
                 f"print({json.dumps({'result': 'все хорошо'})!r})": "не списком замечаний: все хорошо"}
        for body, expected in cases.items():
            with self.subTest(body=body):
                self.agent("claude", body + "\n")
                code, out, _ = self.run_main("--json")
                self.assertEqual(code, 1)
                self.assertIn(expected, json.loads(out)["error"])

    def test_nothing_to_review(self):
        self.git("add", ".")
        self.git("commit", "-qm", "second")
        code, _, err = self.run_main()
        self.assertEqual(code, 1)
        self.assertIn("Проверять нечего", err)

    def test_large_diff_reaches_an_agent_that_reads_late(self):
        for name in ("b.txt", "c.txt", "d.txt"):
            self.write(name, "line of text\n" * 3500)
        self.agent("claude", "print(json.dumps({'result': json.dumps({'findings': []})}))\n", first="time.sleep(1.5)\n")
        with patch.object(review, "TIMEOUT", 6):
            code, out, err = self.run_main()
        self.assertEqual((code, out), (0, "Замечаний нет.\n"), err)
        self.assertGreater(len(self.call()[1]), 150_000)

    def test_time_limit_stops_the_agent(self):
        self.agent("claude", "time.sleep(60)\n")
        with patch.object(review, "TIMEOUT", 2):
            started = time.monotonic()
            code, _, err = self.run_main()
        self.assertEqual(code, 1)
        self.assertIn("не ответил", err)
        self.assertLess(time.monotonic() - started, 20)

    def test_stop_reaches_the_agent_behind_the_command(self):
        """Кнопка «Остановить» шлет TERM команде review, а тратит лимит ее внук."""
        self.agent("claude", f"open({self.tmp!r} + '/pid', 'w').write(str(os.getpid()))\ntime.sleep(60)\n")
        env = dict(os.environ, HOME=self.tmp, XDG_CONFIG_HOME=self.tmp + "/c", XDG_STATE_HOME=self.tmp + "/s",
                   XDG_CACHE_HOME=self.tmp + "/k", MNRH_CLAUDE_BIN=os.path.join(self.bin, "claude"), AGENTMEISTER_LANG="ru")
        env.pop("MNRH_PROXY", None)
        with subprocess.Popen([sys.executable, os.path.join(LIB, "review.py"), self.repo, "--json", "--direct"], env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True) as command:
            pid = os.path.join(self.tmp, "pid")
            for _ in range(200):
                if os.path.exists(pid) and os.path.getsize(pid):
                    break
                time.sleep(0.05)
            with open(pid) as f:
                agent = int(f.read())
            command.send_signal(signal.SIGTERM)
            out, _ = command.communicate(timeout=20)
        self.assertEqual(command.returncode, 130)
        self.assertIn("остановлена", json.loads(out)["error"])
        with self.assertRaises(ProcessLookupError):
            os.kill(agent, 0)


class Route(Case):
    def way(self, *args, agent="claude"):
        return review.route(agent, review.options([self.repo, *args]))

    def test_without_proxy_goes_direct(self):
        self.assertEqual(self.way()[:2], ("direct", None))

    def test_default_route_of_the_agent(self):
        with patch.object(proxy, "configured", return_value=True), patch.object(proxy, "resolve_sub"), \
                patch.object(proxy, "last", return_value="vps"), patch.object(proxy, "strict_setting", return_value=True), \
                patch.object(proxy, "target_routes", return_value={"codex": "vps:kz"}):
            self.assertEqual(self.way()[:2], ("vps", True))
            self.assertEqual(self.way("--no-strict")[:2], ("vps", False))
            self.assertEqual(self.way(agent="codex")[:2], ("vps:kz", False))
            self.assertEqual(self.way("--direct")[:2], ("direct", None))

    def test_asked_route_never_becomes_direct(self):
        with patch.object(proxy, "configured", return_value=True), patch.object(proxy, "target_routes", return_value={}), \
                patch.object(proxy, "last", return_value=proxy.ASK):
            with self.assertRaises(ValueError):
                self.way()

    def test_missing_proxy_or_subscription_never_becomes_direct(self):
        with self.assertRaises(ValueError):
            self.way("--proxy")
        with patch.object(proxy, "configured", return_value=True), \
                patch.object(proxy, "resolve_sub", side_effect=proxy.ProxyError("нет")):
            with self.assertRaises(ValueError):
                self.way("--via", "gone")

    def test_empty_subscription_name_is_an_error(self):
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            self.way("--via=")

    def test_session_keeps_its_route(self):
        with patch.object(proxy, "in_session", return_value=True):
            self.assertIsNone(self.way()[0])
            for flag in ("--direct", "--proxy", "--no-strict"):
                with self.assertRaises(ValueError):
                    self.way(flag)

    def test_proxied_review_runs_through_proxy_run(self):
        change = review.collect(self.repo)
        self.claude("")
        with patch.object(review, "run_agent", return_value=('{"result": "{\\"findings\\": []}"}', "", 0)) as run:
            review.review(change, "claude", None, "vps:kz", True)
            cmd = run.call_args.args[0]
            self.assertEqual(cmd[2:7], ["run", "--claude", "--via", "kz", "--strict"])
            self.assertEqual(cmd[7], "--")
            review.review(change, "claude", None, "vps", False)
            self.assertEqual(run.call_args.args[0][2:5], ["run", "--claude", "--no-strict"])
            with patch.object(codex_harness, "isolated", return_value=(["codex"], ["codex"])), \
                    patch.object(review, "codex_answer", return_value=('{"findings": []}', 0, None)):
                review.review(change, "codex", None, "vps:kz", False)
            self.assertEqual(run.call_args.args[0][2:6], ["run", "--via", "kz", "--"])

    def test_direct_review_drops_what_is_left_of_the_proxy(self):
        self.claude('{"findings": []}')
        with patch.dict(os.environ, {"HTTPS_PROXY": "http://127.0.0.1:1", "MNRH_PROXY_STRICT": "1"}):
            self.assertEqual(self.run_main("--direct")[0], 0)
        env = self.call()[2]
        self.assertNotIn("HTTPS_PROXY", env)
        self.assertNotIn("MNRH_PROXY_STRICT", env)


class Command(unittest.TestCase):
    def test_help_in_both_languages_through_the_cli(self):
        for lang, word in (("ru", "второй агент"), ("en", "a second agent")):
            r = subprocess.run([os.path.join(ROOT, "bin", "agentmeister"), "review", "-h"], capture_output=True, text=True,
                               env=dict(os.environ, AGENTMEISTER_LANG=lang), stdin=subprocess.DEVNULL, timeout=30)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn(word, r.stdout)


if __name__ == "__main__":
    unittest.main()
