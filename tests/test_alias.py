import contextlib
import io
import os
import shutil
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                "libexec", "agentmeister", "lib"))
import alias as a  # noqa: E402


class Alias(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.bin = os.path.join(self.tmp, "bin")
        os.makedirs(self.bin)
        self.saved = os.environ.get("PATH"), a.HOME
        os.environ["PATH"] = self.bin + os.pathsep + "/usr/bin:/bin"
        a.HOME = self.tmp
        os.symlink(a.TARGET, os.path.join(self.bin, "agentmeister"))
        # настоящую оболочку этого Mac тест не запускает
        patcher = mock.patch.object(a.login_path, "read", return_value="/usr/bin:/bin")
        patcher.start()
        self.addCleanup(patcher.stop)

    def tearDown(self):
        os.environ["PATH"], a.HOME = self.saved
        shutil.rmtree(self.tmp)

    def test_on_puts_am_next_to_agentmeister_and_off_removes_it(self):
        self.assertFalse(a.enabled())
        self.assertEqual(a.main(["on"]), 0)
        self.assertTrue(a.enabled())
        self.assertEqual(os.path.dirname(a.found()), self.bin)
        self.assertEqual(a.main(["on"]), 0)
        self.assertEqual(a.main(["off"]), 0)
        self.assertFalse(os.path.lexists(os.path.join(self.bin, "am")))

    def test_path_hint_can_be_pasted_into_zshrc(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), mock.patch.object(a.login_path, "HOME", self.tmp), \
                mock.patch.object(a.login_path, "shell", return_value="/bin/zsh"):
            self.assertEqual(a.main(["on"]), 0)
        # ~ в кавычках zsh не раскрывает
        self.assertIn('export PATH="$HOME/bin:$PATH"', out.getvalue())

    def test_foreign_am_is_left_alone(self):
        other = os.path.join(self.bin, "am")
        with open(other, "w") as f:
            f.write("#!/bin/sh\n")
        os.chmod(other, 0o755)
        self.assertFalse(a.enabled())
        self.assertEqual(a.main(["on"]), 1)
        self.assertEqual(a.main(["off"]), 1)
        self.assertTrue(os.path.isfile(other) and not os.path.islink(other))

    def test_menu_icon_shows_the_same_name(self):
        icon = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "share", "agentmeister", "icons", "alias.svg")
        with open(icon, encoding="utf-8") as f:
            self.assertIn(f">{a.NAME}</text>", f.read())

    def test_unknown_command(self):
        self.assertEqual(a.main(["sideways"]), 2)


if __name__ == "__main__":
    unittest.main()
