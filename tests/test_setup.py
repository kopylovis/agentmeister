import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest

LIB = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "libexec", "agentmeister", "lib")
RESTART_MD = "!`agentmeister restart $ARGUMENTS`\n"
LEGACY_MD = "!`/usr/local/bin/mnrh claude restart $ARGUMENTS`\n"
sys.path.insert(0, LIB)
from mnrhlib import HOOKS  # noqa: E402

ALL = ["commands", "hooks", "zsh", "mcp", "notify-app", "proxy", "promptsill"]


def sandbox(files, code, promptsill=False):
    """Код в отдельном процессе с временным HOME и файлами files {путь от HOME: текст или объект для JSON}.
    Печатает то, что напечатал код; второй элемент — содержимое файлов после него."""
    home = tempfile.mkdtemp(prefix="cm-test-")
    try:
        for rel, body in files.items():
            path = os.path.join(home, rel)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write(body if isinstance(body, str) else json.dumps(body))
        fake = os.path.join(home, "bin", "promptsill")
        if promptsill:
            os.makedirs(os.path.dirname(fake))
            with open(fake, "w") as f:
                f.write("#!/bin/sh\n")
            os.chmod(fake, 0o755)
        # тесты сверяют русский вывод, а без lang в config язык берется из macOS
        config = os.path.join(home, ".config", "agentmeister", "config")
        if not os.path.exists(config):
            os.makedirs(os.path.dirname(config), exist_ok=True)
            with open(config, "w") as f:
                f.write("lang=ru\n")
        env = dict(os.environ, HOME=home, XDG_CONFIG_HOME=os.path.join(home, ".config"), PYTHONDONTWRITEBYTECODE="1",
                   XDG_STATE_HOME=os.path.join(home, ".state"), MNRH_PROMPTSILL=fake, ZDOTDIR=home)
        env.pop("MNRH_CLAUDE_HOME", None)
        r = subprocess.run([sys.executable, "-c", f"import sys; sys.path.insert(0, {LIB!r})\n" + textwrap.dedent(code)],
                           env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
        if r.returncode != 0:
            raise AssertionError(r.stderr)
        after = {}
        for rel in files:
            path = os.path.join(home, rel)
            if os.path.exists(path):
                with open(path) as f:
                    text = f.read()
                try:
                    after[rel] = json.loads(text)
                except ValueError:
                    after[rel] = text
        return r.stdout, after
    finally:
        shutil.rmtree(home, True)


def hooks(*rows):
    """settings.json с хуками [(событие, команда, matcher[, async])]."""
    out = {}
    for event, command, matcher, *run_async in rows:
        hook = dict({"type": "command", "command": command}, **({"async": True} if run_async and run_async[0] else {}))
        out.setdefault(event, []).append(dict({"matcher": matcher} if matcher else {}, hooks=[hook]))
    return {"hooks": out}


def current_hooks():
    return dict(hooks(*[(e, f"agentmeister {c}", m, a) for e, c, a, m in HOOKS]), cleanupPeriodDays=365)


SETTINGS = ".claude/settings.json"
RESTART = ".claude/commands/restart.md"
STATE = ".config/agentmeister/claude-setup.json"
DONE = {"done": ALL, "skipped": []}


class Pending(unittest.TestCase):
    def pending(self, files, promptsill=False):
        out, _ = sandbox(files, """
            import setup_steps as c
            steps, fresh = c.pending()
            print(("fresh " if fresh else "") + " ".join(steps))
        """, promptsill)
        return out.split()

    def test_first_run(self):
        self.assertEqual(self.pending({}), ["fresh"] + ALL)

    def test_before_state_was_recorded(self):
        self.assertEqual(self.pending({RESTART: RESTART_MD}), ["proxy", "promptsill"])
        self.assertEqual(self.pending({RESTART: RESTART_MD}, promptsill=True), ["proxy"])

    def test_all_done(self):
        self.assertEqual(self.pending({RESTART: RESTART_MD, STATE: DONE, SETTINGS: current_hooks()}), [])

    def test_skipped_is_not_asked_again(self):
        state = {"done": ["commands", "hooks", "zsh", "mcp", "notify-app"], "skipped": ["proxy", "promptsill"]}
        self.assertEqual(self.pending({RESTART: RESTART_MD, STATE: state}), [])

    def test_new_step_after_update(self):
        state = {"done": ["commands", "hooks", "zsh", "mcp", "proxy", "promptsill"], "skipped": []}
        self.assertEqual(self.pending({RESTART: RESTART_MD, STATE: state}), ["notify-app"])

    def test_outdated_hooks(self):
        settings = current_hooks()
        settings["hooks"]["PreToolUse"][0]["matcher"] = "Bash|Read"
        self.assertEqual(self.pending({RESTART: RESTART_MD, STATE: DONE, SETTINGS: settings}), ["hooks"])
        del settings["hooks"]["PreToolUse"]
        self.assertEqual(self.pending({RESTART: RESTART_MD, STATE: DONE, SETTINGS: settings}), ["hooks"])
        # без settings.json хуки не проверить: не предлагаем
        self.assertEqual(self.pending({RESTART: RESTART_MD, STATE: DONE}), [])

    def test_hook_that_became_sync(self):
        # PreToolUse buildlog-hook был async, а updatedInput Claude Code берет только у синхронного
        settings = current_hooks()
        pre = [e for e in settings["hooks"]["PreToolUse"] if "buildlog-hook" in e["hooks"][0]["command"]][0]
        pre["hooks"][0]["async"] = True
        self.assertEqual(self.pending({RESTART: RESTART_MD, STATE: DONE, SETTINGS: settings}), ["hooks"])

    def test_new_hook_after_update(self):
        # установка до buildlog: хука PostToolUse нет, setup предлагают снова
        settings = current_hooks()
        del settings["hooks"]["PostToolUse"]
        self.assertEqual(self.pending({RESTART: RESTART_MD, STATE: DONE, SETTINGS: settings}), ["hooks"])

    def test_retention_not_set(self):
        settings = current_hooks()
        del settings["cleanupPeriodDays"]
        self.assertEqual(self.pending({RESTART: RESTART_MD, STATE: DONE, SETTINGS: settings}), ["hooks"])
        settings["cleanupPeriodDays"] = 30
        self.assertEqual(self.pending({RESTART: RESTART_MD, STATE: DONE, SETTINGS: settings}), [])

    def test_legacy_restart_command(self):
        files = {RESTART: LEGACY_MD, STATE: DONE, SETTINGS: current_hooks()}
        self.assertEqual(self.pending(files), ["commands", "hooks", "mcp"])
        files[STATE] = dict(DONE, legacy_declined=True)
        self.assertEqual(self.pending(files), [])

    def test_legacy_hook_and_statusline(self):
        settings = current_hooks()
        settings["hooks"]["Stop"].append({"hooks": [{"type": "command", "command": "/x/mnrh claude notify-hook"}]})
        self.assertEqual(self.pending({RESTART: RESTART_MD, STATE: DONE, SETTINGS: settings}),
                         ["commands", "hooks", "mcp"])
        settings = dict(current_hooks(), statusLine={"type": "command", "command": "mnrh claude statusline"})
        self.assertEqual(self.pending({RESTART: RESTART_MD, STATE: DONE, SETTINGS: settings}),
                         ["commands", "hooks", "mcp"])

    def test_legacy_mcp_server(self):
        base = {RESTART: RESTART_MD, STATE: DONE, SETTINGS: current_hooks()}
        ours = {"mcpServers": {"mnrh": {"command": "/usr/local/bin/mnrh", "args": ["claude", "mcp"]}}}
        foreign = {"mcpServers": {"mnrh": {"command": "npx", "args": ["mnrh-server"]}}}
        self.assertEqual(self.pending(dict(base, **{".claude.json": ours})), ["commands", "hooks", "mcp"])
        self.assertEqual(self.pending(dict(base, **{".claude.json": foreign})), [])

    def test_old_command_prompts_for_migration(self):
        self.assertEqual(self.pending({RESTART: "!`claudemeister restart $ARGUMENTS`", STATE: DONE,
                                       SETTINGS: current_hooks()}), ["commands", "hooks", "mcp"])

    def test_broken_files_do_not_crash(self):
        for settings in ("not json", "[]", '{"hooks": [1]}', '{"hooks": {"Stop": "x"}}'):
            self.assertEqual(self.pending({RESTART: RESTART_MD, STATE: DONE, SETTINGS: settings}), [], settings)
        self.assertEqual(self.pending({RESTART: RESTART_MD, STATE: "not json"}), ["proxy", "promptsill"])


class Check(unittest.TestCase):
    def check(self, files, answer):
        return sandbox(files, f"""
            import sys, setup_steps as c
            sys.stdin.isatty = sys.stdout.isatty = lambda: True
            c.ask = lambda *a, **k: {answer!r}
            c.check()
        """)

    def test_not_a_terminal_is_silent(self):
        out, _ = sandbox({}, "import setup_steps as c; print(c.check())")
        self.assertEqual(out, "0\n")

    def test_later_records_nothing(self):
        out, after = self.check({RESTART: RESTART_MD, STATE: {"done": ["commands"], "skipped": []}}, "later")
        self.assertIn("Спрошу при следующем запуске", out)
        self.assertEqual(after[STATE], {"done": ["commands"], "skipped": []})

    def test_never_skips_new_steps(self):
        out, after = self.check({RESTART: RESTART_MD, STATE: {"done": ["commands"], "skipped": []}}, "never")
        self.assertIn("Больше не спрошу", out)
        self.assertEqual(after[STATE]["done"], ["commands"])
        self.assertEqual(after[STATE]["skipped"], sorted(set(ALL) - {"commands"}))

    def test_never_on_legacy_remembers_the_refusal(self):
        out, after = self.check({RESTART: LEGACY_MD, STATE: DONE}, "never")
        self.assertIn("mnrh claude", out)
        self.assertTrue(after[STATE].get("legacy_declined"))
        self.assertEqual(after[STATE]["skipped"], [])


class Setup(unittest.TestCase):
    def test_mcp_rename_preserves_options_and_adds_before_removing(self):
        config = {"mcpServers": {"claudemeister": {"command": "/old/claudemeister", "args": ["mcp"],
                                                   "env": {"MODE": "test"}}}}
        sandbox({".claude.json": config}, """
            import json, setup_cmd as s
            from unittest.mock import patch
            with patch.object(s.subprocess, "run") as run:
                assert "claudemeister" in s.configure_mcp()
            add, remove = [call.args[0] for call in run.call_args_list]
            assert add[2:6] == ["add-json", "--scope", "user", "agentmeister"]
            assert json.loads(add[-1]) == dict(command=s.CM, args=["mcp"], type="stdio", env={"MODE":"test"})
            assert remove[2:] == ["remove", "--scope", "user", "claudemeister"]
        """)

    def test_mcp_entry_of_a_removed_install_is_rewritten(self):
        # agentmeister поставили в другое место: запись наша, а файла по старому пути нет
        config = {"mcpServers": {"agentmeister": {"command": "/opt/gone/bin/agentmeister", "args": ["mcp"],
                                                  "env": {"MODE": "test"}}}}
        out, _ = sandbox({".claude.json": config}, """
            import json, setup_cmd as s
            from unittest.mock import patch
            with patch.object(s.subprocess, "run") as run:
                s.configure_mcp()
            remove, add = [call.args[0] for call in run.call_args_list]
            assert remove[2:] == ["remove", "--scope", "user", "agentmeister"], remove
            assert add[2:6] == ["add-json", "--scope", "user", "agentmeister"], add
            assert json.loads(add[-1]) == dict(command=s.CM, args=["mcp"], type="stdio", env={"MODE": "test"})
        """)
        self.assertIn("было /opt/gone/bin/agentmeister", out)

    def test_mcp_entry_of_this_install_is_left_alone(self):
        sandbox({}, """
            import json, os, setup_cmd as s
            from unittest.mock import patch
            link = os.path.join(os.environ["HOME"], "agentmeister")
            os.symlink(s.CM, link)
            for command in (s.CM, link):
                with open(os.path.join(os.environ["HOME"], ".claude.json"), "w") as f:
                    json.dump({"mcpServers": {"agentmeister": {"command": command, "args": ["mcp"]}}}, f)
                with patch.object(s.subprocess, "run") as run:
                    s.configure_mcp()
                run.assert_not_called()
        """)

    def test_mcp_entry_comes_back_when_the_new_one_is_refused(self):
        old = {"command": "/opt/gone/bin/agentmeister", "args": ["mcp"]}
        sandbox({".claude.json": {"mcpServers": {"agentmeister": old}}}, f"""
            import json, subprocess, setup_cmd as s
            from unittest.mock import patch
            calls = []
            def run(cmd, **kw):
                calls.append(cmd)
                if cmd[2] == "add-json" and json.loads(cmd[-1])["command"] == s.CM:
                    raise subprocess.CalledProcessError(1, cmd)
            with patch.object(s.subprocess, "run", side_effect=run):
                try:
                    s.configure_mcp()
                except subprocess.CalledProcessError:
                    pass
                else:
                    raise AssertionError("the refusal was lost")
            assert json.loads(calls[-1][-1]) == {old!r}, calls
        """)

    def test_hooks_and_the_zsh_line_of_a_removed_install_are_found(self):
        settings = current_hooks()
        for entries in settings["hooks"].values():
            for entry in entries:
                for hook in entry["hooks"]:
                    hook["command"] = "/opt/gone/bin/" + hook["command"]
        line = '[ -f "/opt/gone/share/agentmeister/restart.zsh" ] && source "/opt/gone/share/agentmeister/restart.zsh"\n'
        out, after = sandbox({RESTART: RESTART_MD, STATE: DONE, SETTINGS: settings, ".zshrc": line}, """
            import doctor, setup_cmd, setup_steps
            print(doctor.check_settings()[0][0], doctor.check_zsh()[0][0], setup_steps.pending()[0])
            setup_cmd.notice_hook(True)
            setup_cmd.install_restart_hook()
            print("---")
            print(doctor.check_settings()[0][0], doctor.check_zsh()[0][0], setup_steps.pending()[0])
        """)
        before, _, fixed = out.partition("---\n")
        self.assertIn("bad warn ['hooks']", before)
        self.assertEqual(fixed, "ok ok []\n")
        self.assertNotIn("/opt/gone", after[".zshrc"])

    def test_foreign_mcp_name_collision_leaves_both_registrations(self):
        servers = {"agentmeister": {"command": "/bin/other", "args": []},
                   "claudemeister": {"command": "claudemeister", "args": ["mcp"]}}
        sandbox({".claude.json": {"mcpServers": servers}}, """
            import setup_cmd as s
            from unittest.mock import patch
            with patch.object(s.subprocess, "run") as run:
                try:
                    s.configure_mcp()
                except ValueError:
                    pass
                else:
                    raise AssertionError("expected a name collision")
                run.assert_not_called()
        """)

    def test_unreadable_zshrc_is_not_rewritten(self):
        sandbox({}, """
            import os, setup_cmd as s
            with open(s.ZSHRC, "wb") as f:
                f.write(b"export A=1\\xff\\n")
            s.write_zshrc(s.zshrc_lines() + ["b\\n"])
            assert open(s.ZSHRC, "rb").read() == b"export A=1\\xff\\nb\\n"
            os.chmod(s.ZSHRC, 0)
            try:
                s.zshrc_lines()
            except PermissionError:
                pass
            else:
                raise AssertionError("an unreadable file was taken for an empty one")
        """)

    def test_failed_setup_steps_are_retried(self):
        sandbox({}, """
            import notify, setup_steps, setup_cmd as s
            s.CLAUDE_BIN = "sh"
            s.configure_mcp = lambda remove: []
            notify.ensure_app = lambda: False
            setup_steps.proxy_step = lambda *args: "failed"
            setup_steps.write({"notify-app", "proxy"}, set())
            assert s.setup([]) == 1
            assert {"notify-app", "proxy"} <= set(setup_steps.pending()[0])
        """, promptsill=True)

    def test_broken_settings_json_fails_the_hooks_step(self):
        for state in ({"done": [], "skipped": []}, DONE):
            out, _ = sandbox({SETTINGS: '{"model": "opus",}', STATE: state, RESTART: RESTART_MD}, """
                import json, os, setup_cmd as s, setup_steps
                s.CLAUDE_BIN = "sh"
                assert s.setup(["--steps", "hooks"]) == 1
                print("hooks" in setup_steps.read()[0], "hooks" in setup_steps.pending()[0])
                with open(s.SETTINGS, "w") as f:
                    f.write("{}")
                print("hooks" in setup_steps.pending()[0])
                assert s.setup(["--steps", "hooks"]) == 0
                print("hooks" in setup_steps.read()[0], "hooks" in setup_steps.pending()[0])
            """)
            self.assertIn("не читается как JSON", out)
            # не сделано, но пока файл битый, при запуске не предлагаем: setup упал бы на нем же
            flags = [line for line in out.splitlines() if line.startswith(("True", "False"))]
            self.assertEqual(flags, ["False False", "True", "True False"])

    def test_steps_for_other_agents_work_without_claude_code(self):
        out, _ = sandbox({}, """
            import os, notify, setup_cmd as s
            s.CLAUDE_BIN = "/nonexistent/claude"
            notify.ensure_app = lambda: True
            print(s.setup(["--steps", "notify-app"]), os.path.exists(s.COMMANDS))
            print(s.setup(["--steps", "notify-app,mcp"]))
        """)
        self.assertIn("приложение уведомлений", out)
        self.assertNotIn("Настройки Claude Code", out)
        self.assertEqual(out.splitlines()[-2:], ["0 False", "1"])

    def test_remove_says_when_the_hooks_stayed(self):
        out, after = sandbox({SETTINGS: "{oops"}, """
            import setup_cmd as s
            s.CLAUDE_BIN = "sh"
            s.configure_mcp = lambda remove: []
            print(s.setup(["--remove"]))
        """)
        self.assertEqual(out.splitlines()[-1], "1")
        self.assertEqual(after[SETTINGS], "{oops")

    def test_remove_works_after_claude_code_is_gone(self):
        ours = json.dumps({"mcpServers": {"agentmeister": {"command": "/opt/gone/bin/agentmeister", "args": ["mcp"]}}})
        for config, code, note in (({}, "0", False), ({".claude.json": ours}, "1", True)):
            with self.subTest(code=code):
                out, after = sandbox({SETTINGS: "{}", ".zshrc": "alias x=y\n", **config}, """
                    import os, notify, setup_cmd as s
                    notify.ensure_app = lambda: True
                    s.CLAUDE_BIN = "sh"
                    s.configure_mcp, real = lambda remove: [], s.configure_mcp
                    assert s.setup(["--steps", "commands,hooks,zsh"]) == 0
                    s.configure_mcp = real
                    s.CLAUDE_BIN = "/nonexistent/claude"
                    print(s.setup(["--remove"]))
                """)
                self.assertEqual(out.splitlines()[-1], code)
                # без этого хуки звали бы пропавшую команду при каждом событии
                self.assertNotIn("hook", after[SETTINGS])
                self.assertEqual(after[".zshrc"], "alias x=y\n")
                self.assertNotIn(".claude/commands/restart.md", after)
                self.assertEqual("MCP-сервер" in out, not note)

    def test_yes_installs_promptsill_without_a_terminal(self):
        out, _ = sandbox({}, """
            import os, setup_steps
            fake = os.environ["MNRH_PROMPTSILL"]
            brew = os.path.join(os.environ["HOME"], "brew")
            with open(brew, "w") as f:
                f.write("#!/bin/sh\\necho \\"$@\\" > " + brew + ".args\\nmkdir -p " + os.path.dirname(fake) + " && touch " + fake
                        + " && chmod +x " + fake + "\\n")
            os.chmod(brew, 0o755)
            setup_steps.shutil.which = lambda name: brew if name == "brew" else None
            assert setup_steps.promptsill_step() is None
            assert not os.path.exists(brew + ".args")
            assert setup_steps.promptsill_step(yes=True) == "done"
            print(open(brew + ".args").read().strip())
        """)
        self.assertIn("не терминал", out)
        self.assertIn("install kopylovis/tap/promptsill", out)

    def test_user_commands_with_our_names_are_kept(self):
        mine = "---\ndescription: my own todo list\n---\ncat TODO.md\n"
        out, after = sandbox({".claude/commands/todo.md": mine, ".claude/commands/where.md": "old !`mnrh brief`\n"}, """
            import notify
            import setup_cmd as s

            s.CLAUDE_BIN = "sh"
            s.configure_mcp = lambda remove: []
            notify.ensure_app = lambda: True
            assert s.setup([]) == 0
            print("---")
            assert s.setup(["--remove"]) == 0
        """, promptsill=True)
        self.assertIn("/todo: в ~/.claude/commands/todo.md твоя команда", out)
        self.assertEqual(after[".claude/commands/todo.md"], mine)
        self.assertNotIn(".claude/commands/where.md", after)

    def test_codex_hint_in_help_and_after_setup_steps(self):
        out, _ = sandbox({}, """
            import notify
            import setup_cmd as s

            s.CLAUDE_BIN = "sh"
            s.configure_mcp = lambda remove: []
            notify.ensure_app = lambda: True

            assert s.setup(["--help"]) == 0
            print("---")
            assert s.setup([]) == 0
        """, promptsill=True)
        help_text, _, setup_output = out.partition("---\n")
        self.assertIn("agentmeister --harness codex setup", help_text)
        self.assertIn("Для Codex запусти agentmeister --harness codex setup", setup_output)
        self.assertIn("/hooks", setup_output)


class NoticeHook(unittest.TestCase):
    FOREIGN = {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "~/bin/stop.sh"}]}]},
               "permissions": {"allow": ["Bash(ls)"]}, "theme": "dark"}

    def run_hook(self, settings, code="s.notice_hook(True)", promptsill=False):
        out, _ = sandbox({SETTINGS: settings} if settings is not None else {}, f"""
            import setup_cmd as s
            {code}
            import os, json
            p = s.SETTINGS
            print("---")
            print(open(p).read() if os.path.exists(p) else "null")
        """, promptsill)
        text, _, data = out.partition("---\n")
        return text, json.loads(data)

    def test_install_keeps_foreign_and_remove_restores(self):
        text, data = self.run_hook(self.FOREIGN)
        commands = [h["command"] for e in data["hooks"]["Stop"] for h in e["hooks"]]
        self.assertEqual(commands[0], "~/bin/stop.sh")
        self.assertEqual(data["theme"], "dark")
        self.assertIn("Bash(ls)", data["permissions"]["allow"])
        self.assertIn("mcp__agentmeister__session_read", data["permissions"]["allow"])
        _, back = self.run_hook(self.FOREIGN, "s.notice_hook(True); s.notice_hook(False)")
        self.assertEqual(back, dict(self.FOREIGN, cleanupPeriodDays=365))

    def test_remove_keeps_old_transcripts(self):
        # без этой строки Claude Code при следующем запуске удалил бы переписки старше 30 дней
        text, data = self.run_hook({}, "s.notice_hook(True); s.notice_hook(False)")
        self.assertEqual(data, {"cleanupPeriodDays": 365})
        self.assertIn("и дальше хранятся 365 дней", text)
        text, data = self.run_hook({}, "s.notice_hook(False)")
        self.assertEqual(data, {})
        self.assertNotIn("365", text)

    def test_retention(self):
        text, data = self.run_hook({})
        self.assertEqual(data["cleanupPeriodDays"], 365)
        self.assertIn("365 дней вместо 30", text)
        text, data = self.run_hook({"cleanupPeriodDays": 90}, "s.notice_hook(True); s.notice_hook(False)")
        self.assertEqual(data["cleanupPeriodDays"], 90)

    def test_empty_settings_round_trip(self):
        _, back = self.run_hook(None, "s.notice_hook(True); s.notice_hook(False)")
        self.assertEqual(back, {"cleanupPeriodDays": 365})

    def test_statusline(self):
        text, data = self.run_hook({}, promptsill=True)
        self.assertTrue(data["statusLine"]["command"].endswith("/bin/promptsill"))
        self.assertIn("✓ строка состояния → statusLine (promptsill)", text)
        mine = {"type": "command", "command": "~/bin/line.sh"}
        text, data = self.run_hook({"statusLine": mine}, promptsill=True)
        self.assertEqual(data["statusLine"], mine)
        self.assertIn("уже своя statusLine", text)
        stub = {"type": "command", "command": "/x/mnrh claude statusline", "padding": 0}
        text, data = self.run_hook({"statusLine": stub})
        executable, subcommand = shlex.split(data["statusLine"]["command"])
        self.assertEqual(os.path.basename(executable), "agentmeister")
        self.assertEqual(subcommand, "statusline")
        self.assertIn("отдельная программа promptsill", text)
        _, data = self.run_hook({"statusLine": stub}, "s.notice_hook(False)")
        self.assertNotIn("statusLine", data)

    def test_old_mcp_rules_are_renamed(self):
        settings = {"permissions": {"allow": ["mcp__mnrh__todo_list", "mcp__mnrh__ask_project", "mcp__other__x"],
                                    "ask": ["mcp__claudemeister__ask_project", "Bash(claudemeister todo:*)"],
                                    "deny": ["mcp__mnrh", "mcp__claudemeister"]}}
        _, data = self.run_hook(settings, "s.notice_hook(True, rename_rules=s.OLD_MCP_NAMES)")
        allow = data["permissions"]["allow"]
        self.assertIn("mcp__agentmeister__ask_project", allow)
        self.assertIn("mcp__other__x", allow)
        self.assertFalse(any(r.startswith("mcp__mnrh__") for r in allow))
        self.assertEqual(allow.count("mcp__agentmeister__todo_list"), 1)
        self.assertEqual(data["permissions"]["deny"], ["mcp__agentmeister"])
        self.assertEqual(data["permissions"]["ask"], ["mcp__agentmeister__ask_project", "Bash(agentmeister todo:*)"])
        _, data = self.run_hook(settings, "s.notice_hook(True)")
        self.assertIn("mcp__mnrh__ask_project", data["permissions"]["allow"])
        self.assertIn("mcp__mnrh__todo_list", data["permissions"]["allow"])

    def test_broken_json_is_left_alone(self):
        out, after = sandbox({SETTINGS: "{oops"}, "import setup_cmd as s; s.notice_hook(True)")
        self.assertIn("не читается как JSON", out)
        self.assertEqual(after[SETTINGS], "{oops")

    def test_symlink_stays(self):
        out, _ = sandbox({"dotfiles/settings.json": self.FOREIGN}, """
            import os, stat, setup_cmd as s
            real = os.path.join(os.environ["HOME"], "dotfiles", "settings.json")
            os.chmod(real, 0o600)
            os.makedirs(os.path.dirname(s.SETTINGS))
            os.symlink(real, s.SETTINGS)
            s.notice_hook(True)
            print(os.path.islink(s.SETTINGS), oct(stat.S_IMODE(os.stat(real).st_mode)), "hooks" in open(real).read())
        """)
        self.assertEqual(out.split()[-3:], ["True", "0o600", "True"])


if __name__ == "__main__":
    unittest.main()


class Steps(unittest.TestCase):
    def test_only_chosen_steps_run_and_are_recorded(self):
        out, after = sandbox({".zshrc": "# mine\n", ".claude/settings.json": {"theme": "dark"}}, """
            import notify, setup_steps
            import setup_cmd as s
            s.CLAUDE_BIN = "sh"
            s.configure_mcp = lambda remove: (_ for _ in ()).throw(AssertionError("mcp is not chosen"))
            notify.ensure_app = lambda: (_ for _ in ()).throw(AssertionError("notify-app is not chosen"))
            setup_steps.proxy_step = lambda *a: (_ for _ in ()).throw(AssertionError("proxy is not chosen"))
            assert s.setup(["--steps", "commands"]) == 0
            print(sorted(setup_steps.current()[0]))
        """, promptsill=True)
        self.assertIn("['commands']", out)
        self.assertEqual(after[".zshrc"], "# mine\n")
        self.assertEqual(after[".claude/settings.json"], {"theme": "dark"})

    def test_unknown_step_is_refused(self):
        out, _ = sandbox({}, """
            import setup_cmd as s
            s.CLAUDE_BIN = "sh"
            print(s.setup_args(["--steps", "hooks,bogus"]))
        """)
        self.assertIn("None", out)
