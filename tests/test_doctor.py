import contextlib
import io
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "libexec", "agentmeister", "lib"))

import doctor  # noqa: E402


def hooks(*commands):
    return {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": c} for c in commands]}]}}


class Doctor(unittest.TestCase):
    def test_codex_hooks_count_only_enabled_and_trusted_handlers(self):
        base = {"command": "agentmeister humanize-hook --codex", "enabled": True,
                "trustStatus": "trusted"}
        hooks = [dict(base, eventName="sessionStart"),
                 dict(base, eventName="userPromptSubmit", trustStatus="untrusted"),
                 dict(base, eventName="stop", enabled=False)]

        with patch("mnrhlib.lang", return_value="ru"):
            level, text = doctor.check_codex_hooks(hooks)
        self.assertEqual(level, "bad")
        self.assertIn("1 из 3", text)
        with patch("mnrhlib.lang", return_value="en"):
            level, text = doctor.check_codex_hooks(hooks)
        self.assertEqual(level, "bad")
        self.assertIn("1 of 3 hooks trusted", text)

    def test_codex_mode_rows_follow_menu_switches_and_actual_hooks(self):
        with patch("main_menu.mode_on", side_effect=lambda mode: mode in ("translate", "buildlog")):
            rows = doctor.check_codex_modes([])
        self.assertEqual([level for level, _ in rows], ["off", "bad", "off", "off", "bad", "off"])
        hook = dict(command="agentmeister guard-hook", enabled=True, trustStatus="trusted", eventName="preToolUse")
        for matcher, level in (("Read", "bad"), ("Bash", "bad"), ("Bash|Edit", "ok"), (None, "ok")):
            self.assertEqual(doctor.check_codex_hooks([dict(hook, matcher=matcher)], "guard-hook")[0], level)
        self.assertEqual(doctor.check_codex_hooks([dict(hook, **{"async": True})], "guard-hook")[0], "bad")

    def test_codex_mcp_does_not_start_an_unrelated_command(self):
        config = {"mcp_servers": {"agentmeister": {"command": "/usr/bin/true", "enabled": True}}}
        with patch.object(doctor, "run") as run:
            self.assertEqual(doctor.check_codex_mcp(config)[0], "warn")
        run.assert_not_called()

    def doctor_in_fresh_home(self, lang, *agents):
        home = tempfile.mkdtemp(prefix="cm-doctor-")
        self.addCleanup(shutil.rmtree, home, True)
        # агенты этого Mac в тест не попадают: в PATH только заглушки из agents
        programs = os.path.join(home, "bin")
        os.makedirs(programs)
        for name in agents:
            with open(os.path.join(programs, name), "w") as f:
                f.write("#!/bin/sh\necho 1.0\n")
            os.chmod(f.name, 0o755)
        # без lang в config язык берется из macOS, тест закрепляет его
        config = os.path.join(home, ".config", "agentmeister", "config")
        os.makedirs(os.path.dirname(config))
        with open(config, "w") as f:
            f.write(f"lang={lang}\n")
        env = dict(os.environ, HOME=home, XDG_CONFIG_HOME=os.path.join(home, ".config"), ZDOTDIR=home,
                   PYTHONDONTWRITEBYTECODE="1", MNRH_CLAUDE_BIN="/nonexistent/claude",
                   PATH=programs + ":/usr/bin:/bin:/usr/sbin:/sbin")
        env.pop("MNRH_CLAUDE_HOME", None)
        env.pop("AGENTMEISTER_LANG", None)
        r = subprocess.run([os.path.join(ROOT, "bin", "agentmeister"), "doctor"], env=env, capture_output=True,
                           text=True, timeout=60)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("agentmeister setup", r.stdout)
        self.assertNotIn("Traceback", r.stdout + r.stderr)
        return r.stdout

    def test_fresh_home_is_reported_broken(self):
        out = self.doctor_in_fresh_home("ru")
        self.assertIn("✗ нет /nonexistent/claude в PATH", out)
        self.assertIn("Есть ошибки установки", out)

    def test_fresh_home_report_in_english(self):
        out = self.doctor_in_fresh_home("en")
        self.assertIn("/nonexistent/claude isn't in PATH: install Claude Code", out)
        self.assertIn("The install has errors", out)
        self.assertNotRegex(out, "[а-яА-ЯёЁ]")

    def test_another_agent_without_claude_code_gets_one_quiet_row(self):
        out = self.doctor_in_fresh_home("ru", "agy")
        self.assertIn("- Claude Code не установлен", out)
        for text in ("в PATH: поставь", "нет команд", "нет хуков", "MCP-сервер", "нет хука перезапуска", "проверка упала"):
            self.assertNotIn(text, out)

    def test_claude_checks_run_when_claude_is_there(self):
        with patch.object(doctor, "CLAUDE_BIN", "sh"), patch("setup_cmd.mcp_get", return_value=(False, [])):
            self.assertEqual(doctor.check_mcp()[0][0], "bad")
        with patch.object(doctor, "CLAUDE_BIN", "/nonexistent/claude"):
            self.assertEqual([check() for check in doctor.CHECKS if hasattr(check, "__wrapped__")], [[]] * 5)
        self.assertEqual(doctor.check_mcp.__name__, "check_mcp")


class ItermHooks(unittest.TestCase):
    def test_no_iterm_integration_says_nothing(self):
        self.assertEqual(doctor.iterm_rows(hooks("claudemeister notify-hook")), [])
        self.assertEqual(doctor.iterm_rows({}), [])

    def test_new_hook_is_ok(self):
        rows = doctor.iterm_rows(hooks("~/.config/iterm2/it2 handle-agent-hook", "claudemeister notify-hook"))
        self.assertEqual([r[0] for r in rows], ["ok"])

    def test_old_hook_that_still_exists_warns(self):
        path = tempfile.mkdtemp(prefix="cm-iterm-")
        binary = os.path.join(path, "cc-status")
        open(binary, "w").close()
        rows = doctor.iterm_rows(hooks(binary, binary))
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0][0], "warn")
        self.assertIn("Install Claude Code Integration", rows[0][1])

    def test_old_hook_with_missing_file_is_broken(self):
        rows = doctor.iterm_rows(hooks("/nonexistent-cm/iterm2/cc-status"))
        self.assertEqual(rows[0][0], "bad")
        self.assertIn("/nonexistent-cm/iterm2/cc-status", rows[0][1])

    def test_unparsable_command_is_skipped(self):
        self.assertEqual(doctor.iterm_rows(hooks("cc-status 'unclosed")), [])

    def test_crashed_check_text_follows_the_language(self):
        def check_boom():
            raise ValueError("x")

        for lang, expected in (("en", "boom: the check crashed (ValueError('x'))"),
                               ("ru", "boom: проверка упала (ValueError('x'))")):
            out = io.StringIO()
            with self.subTest(lang=lang), patch("mnrhlib.lang", return_value=lang), \
                    patch.object(doctor, "CHECKS", [check_boom]), contextlib.redirect_stdout(out):
                self.assertEqual(doctor.main([]), 1)
                self.assertIn(expected, out.getvalue())


if __name__ == "__main__":
    unittest.main()
