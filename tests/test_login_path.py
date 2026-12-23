"""agentmeister setup --path: найдет ли команду новое окно терминала, если приложение дописало PATH только себе."""
import contextlib
import io
import os
import shutil
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "libexec", "agentmeister", "lib"))
import doctor  # noqa: E402
import login_path as lp  # noqa: E402
import setup_cmd  # noqa: E402


class LoginPath(unittest.TestCase):
    def setUp(self):
        self.home = os.path.realpath(tempfile.mkdtemp(prefix="cm-path-"))
        self.addCleanup(shutil.rmtree, self.home, True)
        self.bin = os.path.join(self.home, ".local", "bin")
        os.makedirs(self.bin)
        os.symlink(os.path.join(ROOT, "bin", "agentmeister"), os.path.join(self.bin, "agentmeister"))
        # как у команд приложения: ~/.local/bin в унаследованном PATH есть, а в .zshrc ее нет
        env = patch.dict(os.environ, {"HOME": self.home, "PATH": self.bin + ":/usr/bin:/bin", "AGENTMEISTER_LANG": "ru"})
        env.start()
        self.addCleanup(env.stop)
        os.environ.pop("ZDOTDIR", None)
        for target, name, value in ((lp, "HOME", self.home), (lp, "shell", lambda: "/bin/zsh")):
            p = patch.object(target, name, value)
            p.start()
            self.addCleanup(p.stop)
        self.zshrc = os.path.join(self.home, ".zshrc")

    def run_setup(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = setup_cmd.setup(["--path", *args])
        return code, out.getvalue()

    def zshrc_text(self):
        with open(self.zshrc) as f:
            return f.read()

    def test_inherited_path_does_not_count(self):
        text, fixable = lp.problem()
        self.assertTrue(fixable)
        self.assertIn('export PATH="$HOME/.local/bin:$PATH"', text)
        self.assertTrue(lp.lacks(self.bin))

    def test_line_is_shown_but_not_written_without_consent(self):
        with open(self.zshrc, "w") as f:
            f.write("alias x=y\n")
        code, out = self.run_setup()
        self.assertEqual(code, 1)
        self.assertIn('export PATH="$HOME/.local/bin:$PATH"', out)
        self.assertEqual(self.zshrc_text(), "alias x=y\n")

    def test_agreed_line_works_in_a_new_terminal(self):
        with open(self.zshrc, "w") as f:
            f.write("alias x=y")  # без перевода строки в конце
        code, out = self.run_setup("--yes")
        self.assertEqual(code, 0, out)
        self.assertEqual(self.zshrc_text(), 'alias x=y\nexport PATH="$HOME/.local/bin:$PATH"\n')
        self.assertIsNone(lp.problem())
        self.assertFalse(lp.lacks(self.bin))
        # второй раз дописывать нечего
        self.assertEqual(self.run_setup("--yes")[0], 0)
        self.assertEqual(self.zshrc_text().count("export PATH"), 1)

    def test_line_that_did_not_help_is_not_a_success(self):
        with open(self.zshrc, "w") as f:
            f.write("return 0\n")
        self.assertEqual(self.run_setup("--yes")[0], 1)

    def test_file_that_cannot_be_written_is_said_plainly(self):
        with patch.object(lp, "write_text", side_effect=PermissionError(1, "Operation not permitted")):
            code, out = self.run_setup("--yes")
        self.assertEqual(code, 1)
        self.assertIn("не дописал", out)
        self.assertIn('export PATH="$HOME/.local/bin:$PATH"', out)

    def test_command_inside_the_app_only_has_no_line(self):
        with patch.object(lp.shutil, "which", side_effect=lambda name, path=None:
                          None if path else "/Volumes/Agentmeister/Agentmeister.app/Contents/Resources/agentmeister/bin/agentmeister"):
            text, fixable = lp.problem()
        self.assertFalse(fixable)
        self.assertNotIn("export", text)

    def test_shell_that_does_not_answer_is_not_a_problem(self):
        with patch.object(lp, "shell", return_value="/opt/homebrew/bin/fish"):
            self.assertIsNone(lp.problem())
            self.assertEqual(self.run_setup("--yes")[0], 1)
        with open(self.zshrc, "w") as f:
            f.write("sleep 30\n")
        self.assertIsNone(lp.read(timeout=1))

    def test_program_left_running_by_the_shell_is_not_waited_for(self):
        with open(self.zshrc, "w") as f:
            f.write('export PATH="$HOME/.local/bin:$PATH"\n(sleep 15 &)\n')
        start = time.monotonic()
        self.assertIsNone(lp.problem())
        self.assertIn(self.bin, (lp.read() or "").split(":"))
        self.assertLess(time.monotonic() - start, 5)

    def test_unknown_shell_falls_back_to_the_inherited_path(self):
        with patch.object(lp, "read", return_value=None):
            self.assertFalse(lp.lacks(self.bin))
            self.assertTrue(lp.lacks(os.path.join(self.home, "other")))

    def test_bash_keeps_its_own_profile(self):
        with patch.object(lp, "shell", return_value="/bin/bash"):
            self.assertEqual(lp.rc_file(), os.path.join(self.home, ".bash_profile"))
            open(os.path.join(self.home, ".profile"), "w").close()
            self.assertEqual(lp.rc_file(), os.path.join(self.home, ".profile"))

    def test_folder_with_special_characters(self):
        self.assertEqual(lp.line('/opt/a"b$c'), 'export PATH="/opt/a\\"b\\$c:$PATH"')

    def test_doctor_row_offers_the_line(self):
        with patch.object(doctor, "CLAUDE_BIN", "/nonexistent/claude"):
            rows = [doctor.fields(row) for row in doctor.check_install()]
        row = next(r for r in rows if "новом окне терминала" in r[1])
        self.assertEqual((row[0], row[2]), ("warn", ["setup", "--path", "--yes"]))


if __name__ == "__main__":
    unittest.main()
