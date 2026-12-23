"""Настройки агентов, которые человек держит ссылками в папке dotfiles: setup пишет в сам файл, а ссылка остается."""
import contextlib
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec" / "agentmeister" / "lib"))
import agy_harness  # noqa: E402
import codex_harness  # noqa: E402
import mnrhlib  # noqa: E402
import ori_harness  # noqa: E402


class DotfilesLinks(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = os.path.realpath(tmp.name)
        self.dotfiles = os.path.join(self.home, "dotfiles")
        os.mkdir(self.dotfiles)

    def linked(self, name, mode=0o644):
        """Ссылка <home>/live/<name> на файл в dotfiles с чужой настройкой внутри."""
        real, link = os.path.join(self.dotfiles, name), os.path.join(self.home, "live", name)
        with open(real, "w") as f:
            f.write("{}")
        os.chmod(real, mode)
        os.makedirs(os.path.dirname(link), exist_ok=True)
        os.symlink(real, link)
        return real, link

    def check(self, real, link, mode=0o644):
        self.assertTrue(os.path.islink(link))
        with open(real) as f:
            self.assertIn("agentmeister", f.read())
        self.assertEqual(os.stat(real).st_mode & 0o777, mode)
        self.assertEqual([n for n in os.listdir(self.dotfiles) if n.endswith(".tmp")], [])

    def test_setup_writes_through_the_link(self):
        with contextlib.redirect_stdout(io.StringIO()):
            real, link = self.linked("codex.json")
            with patch.object(codex_harness, "hooks_path", return_value=Path(link)):
                codex_harness.configure_hooks(False)
            self.check(real, link)
            for name, configure, attr in (("agy-hooks.json", agy_harness.configure_hooks, "HOOKS_FILE"),
                                          ("agy-mcp.json", agy_harness.configure_mcp, "MCP_FILE")):
                real, link = self.linked(name, 0o600)
                with self.subTest(name), patch.object(agy_harness, attr, link):
                    configure(False)
                    self.check(real, link, 0o600)
            real, link = self.linked("ori-mcp.json")
            with patch.object(ori_harness, "MCP_FILE", link), patch.object(ori_harness, "AGENT_DIR", os.path.dirname(link)):
                ori_harness.configure_mcp(False)
            self.check(real, link)

    def test_new_file_and_a_link_to_a_missing_one(self):
        path = os.path.join(self.home, "new", "hooks.json")
        mnrhlib.write_json(path, {"a": 1}, mode=0o600, keep=True)
        self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
        real, link = os.path.join(self.dotfiles, "later", "mcp.json"), os.path.join(self.home, "mcp.json")
        os.symlink(real, link)
        mnrhlib.write_json(link, {"a": 1}, mode=0o600, keep=True)
        self.assertTrue(os.path.islink(link))
        with open(real) as f:
            self.assertEqual(json.load(f), {"a": 1})


if __name__ == "__main__":
    unittest.main()
