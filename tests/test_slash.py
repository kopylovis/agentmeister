"""Команды Claude Code: текст человека не должен попадать в строку оболочки."""
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "libexec", "agentmeister", "lib"))
import mnrh_todo  # noqa: E402


def pages(lang):
    """Команды на этом языке: язык slash.py выбирает при импорте."""
    code = ("import json, slash; print(json.dumps(dict(slash.EXTRA_SLASH, restart=slash.SLASH, slim=slash.SLIM_SLASH, "
            "forget=slash.FORGET_SLASH, fresh=slash.FRESH_SLASH)))")
    return json.loads(subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, check=True,
                                     env=dict(os.environ, AGENTMEISTER_LANG=lang, PYTHONPATH=os.path.dirname(mnrh_todo.__file__),
                                              PYTHONDONTWRITEBYTECODE="1")).stdout)


class Shell(unittest.TestCase):
    # им пишут готовое слово (on, off, list, id), а не фразу
    WORDS = {"humanize", "translate", "restart", "slim", "forget", "fresh"}

    def test_free_text_never_reaches_the_shell(self):
        for lang in ("ru", "en"):
            for name, text in pages(lang).items():
                for command in re.findall(r"!`([^`]*)`", text):
                    if "$ARGUMENTS" in command:
                        self.assertIn(name, self.WORDS, f"{lang}: {command}")

    def test_todo_uses_its_tools(self):
        for lang in ("ru", "en"):
            text = pages(lang)["todo"]
            allowed = re.search(r"^allowed-tools: (.*)$", text, re.M).group(1)
            for tool in mnrh_todo.TOOLS:
                self.assertIn(f"mcp__agentmeister__{tool['name']}", allowed)
                self.assertIn(tool["name"], text.split("---", 2)[2])
            self.assertIn("$ARGUMENTS", text)
            self.assertEqual("Show the tool" in text, lang == "en")
            self.assertIn("!`agentmeister todo`", text)

    def test_task_with_shell_characters_is_kept_word_for_word(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(mnrh_todo, "TODO_DIR", tmp), \
                patch.object(mnrh_todo, "root_for", return_value=(os.path.join(tmp, "demo"), None)):
            for task in ("почему падает?", "don't forget (iOS)", "цена $5", "fix #12 now", "a > b; c & d `e`"):
                text, bad = mnrh_todo.handle("todo_add", {"text": task})
                self.assertFalse(bad, text)
                self.assertEqual(mnrh_todo.open_items(os.path.join(tmp, "demo"))[-1]["text"], task)


if __name__ == "__main__":
    unittest.main()
