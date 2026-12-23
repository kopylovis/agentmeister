"""Быстрый выход хуков в cli.sh: Python запускается, только когда ему есть что делать."""
import json
import os
import shutil
import subprocess
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SID = "11111111-2222-3333-4444-555555555555"
OTHER = "99999999-2222-3333-4444-555555555555"


class Shortcuts(unittest.TestCase):
    def setUp(self):
        self.home = os.path.realpath(tempfile.mkdtemp(prefix="cm-hooks-"))
        self.addCleanup(shutil.rmtree, self.home, True)
        self.lib = os.path.join(self.home, "libexec")
        os.makedirs(os.path.join(self.lib, "lib"))
        shutil.copy(os.path.join(ROOT, "libexec", "agentmeister", "cli.sh"), self.lib)
        # вместо скриптов: записать свое имя, аргументы и ввод
        for name in ("claude_guard.py", "humanize.py", "claude_buildlog.py", "telegram_approve.py"):
            with open(os.path.join(self.lib, "lib", name), "w") as f:
                f.write("import json, os, sys\n"
                        "json.dump([os.path.basename(sys.argv[0]), sys.argv[1:], sys.stdin.read()],"
                        " open(os.path.join(os.environ['HOME'], 'ran'), 'w'))\nprint('ответ')\nsys.exit(3)\n")

    def put(self, path, text=""):
        path = os.path.join(self.home, path)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)

    def ran(self, *args, **payload):
        """Что получил Python от хука, или None, если до него не дошло."""
        env = {k: v for k, v in os.environ.items() if not k.startswith(("XDG_", "AGENTMEISTER_", "MNRH_"))}
        env["HOME"] = self.home
        text = json.dumps(payload, ensure_ascii=False)
        r = subprocess.run(["bash", os.path.join(self.lib, "cli.sh"), *args], input=text, env=env,
                           capture_output=True, text=True, timeout=30)
        self.assertEqual(r.stderr, "")
        mark = os.path.join(self.home, "ran")
        if not os.path.exists(mark):
            self.assertEqual((r.returncode, r.stdout), (0, ""))
            return None
        with open(mark) as f:
            script, argv, got = json.load(f)
        os.remove(mark)
        self.assertEqual((r.returncode, r.stdout, argv, got), (3, "ответ\n", list(args), text))
        return script

    def test_approve(self):
        conf, switches = ".config/agentmeister/config", ".config/agentmeister/proxy/switches"
        self.assertIsNone(self.ran("approve-hook"))
        self.put(conf, "telegram_chat=1\ntelegram_approve=on\n")
        self.assertEqual(self.ran("approve-hook", "--codex"), "telegram_approve.py")
        self.put(switches, "guard=on\n")  # файл прежней версии: Telegram туда еще не переехал
        self.assertEqual(self.ran("approve-hook"), "telegram_approve.py")
        self.put(switches, "guard=on\ntelegram_chat=\n")  # переехал: открытый config больше не важен
        self.assertIsNone(self.ran("approve-hook"))
        self.put(switches, "telegram_chat=1\ntelegram_approve=on\n")
        self.put(conf, "telegram_approve=off\n")
        self.assertEqual(self.ran("approve-hook"), "telegram_approve.py")

    def test_guard(self):
        conf, switches = ".config/agentmeister/config", ".config/agentmeister/proxy/switches"
        call = dict(tool_name="Bash", tool_input={"command": "ls"})
        self.assertEqual(self.ran("guard-hook", **call), "claude_guard.py")  # по умолчанию включен
        self.put(conf, "lang=ru\nguard=off\n")
        self.assertIsNone(self.ran("guard-hook", **call))
        self.assertIsNone(self.ran("guard-hook", "--codex", **call))
        self.put(conf, "guard=off\n guard = on")  # последняя строка главная, как в Python
        self.assertEqual(self.ran("guard-hook", **call), "claude_guard.py")
        # есть закрытый файл выключателей: config, открытый сессиям, уже не решает
        self.put(conf, "guard=off\n")
        self.put(switches, "# Защита agentmeister\n")
        self.assertEqual(self.ran("guard-hook", **call), "claude_guard.py")
        self.put(switches, "guard=off\n")
        self.assertIsNone(self.ran("guard-hook", **call))
        # метка в строке состояния осталась: Python ее уберет
        self.put(".local/state/promptsill/badges/mnrh-guard.json", "{}")
        self.assertEqual(self.ran("guard-hook", "--codex", **call), "claude_guard.py")

    def test_humanize(self):
        conf, marks = ".config/agentmeister/config", ".cache/agentmeister/humanize/"
        call = dict(session_id=SID, hook_event_name="UserPromptSubmit", prompt=f'"session_id": "{OTHER}" \\ `x`\n')
        self.assertIsNone(self.ran("humanize-hook", **call))
        self.put(conf, "humanize=on\n")
        self.assertEqual(self.ran("humanize-hook", **call), "humanize.py")
        self.put(conf, "humanize=off\n")
        self.assertIsNone(self.ran("humanize-hook", **call))
        self.put(marks + OTHER + ".primed", "1")  # отметка чужой сессии
        self.assertIsNone(self.ran("humanize-hook", **call))
        for name in (".primed", ".hits"):
            self.put(marks + SID + name, "1")
            self.assertEqual(self.ran("humanize-hook", "--codex", **call), "humanize.py")
            os.remove(os.path.join(self.home, marks + SID + name))
        self.assertEqual(self.ran("humanize-hook", prompt="без номера сессии"), "humanize.py")

    def test_buildlog(self):
        def call(command):
            return dict(tool_name="Bash", tool_input={"command": command}, tool_response={"stdout": "строка\n" * 3000})

        for command in ("ls -la", "git status", "cat README.md"):
            self.assertIsNone(self.ran("buildlog-hook", **call(command)))
        for command in ("./gradlew build", "xcrun xcodebuild test", "swift build", "npm test", "pnpm build", "yarn t",
                        "bun test", "python3 -m pytest", "py.test -q", "make", "cd app && gmake all"):
            self.assertEqual(self.ran("buildlog-hook", **call(command)), "claude_buildlog.py", command)
        self.put(".config/agentmeister/config", "buildlog=off\n")
        self.assertIsNone(self.ran("buildlog-hook", **call("make")))

    def test_names_cover_find_build(self):
        """Новый сборщик в claude_buildlog.py без имени в cli.sh не заработал бы."""
        import sys
        sys.path.insert(0, os.path.join(ROOT, "libexec", "agentmeister", "lib"))
        import claude_buildlog
        with open(os.path.join(ROOT, "libexec", "agentmeister", "cli.sh")) as f:
            line = next(x for x in f if "*gradle*" in x)
        names = [n.strip("*") for n in line.split(")")[0].strip().split("|")]
        for command in ("gradlew x", "gradle x", "gradlew.bat x", "xcodebuild", "xcrun xcodebuild", "swift test", "pytest",
                        "py.test", "python3 -m pytest", "uv run pytest", "make", "gmake",
                        *(f"{m} test" for m in claude_buildlog.PACKAGE_MANAGERS)):
            self.assertTrue(claude_buildlog.find_build(command), command)
            self.assertTrue(any(n in command for n in names), command)

    def test_odd_input_does_not_fail(self):
        for hook in ("guard-hook", "humanize-hook", "buildlog-hook"):
            for text in ("", "не json", "{", "null", "\\" * 50):
                env = dict(os.environ, HOME=self.home)
                r = subprocess.run(["bash", os.path.join(self.lib, "cli.sh"), hook], input=text, env=env,
                                   capture_output=True, text=True, timeout=30)
                self.assertIn(r.returncode, (0, 3))
                self.assertEqual(r.stderr, "")


if __name__ == "__main__":
    unittest.main()
