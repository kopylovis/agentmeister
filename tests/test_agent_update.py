import json
import os
import subprocess
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec/agentmeister/lib"))
import agent_update


class UpdateCommand(unittest.TestCase):
    def link(self, tmp, target):
        target = Path(tmp) / target
        target.parent.mkdir(parents=True)
        target.write_text("#!/bin/sh\n")
        target.chmod(0o755)
        link = Path(tmp) / "bin" / target.name
        link.parent.mkdir(exist_ok=True)
        link.symlink_to(target)
        return str(link)

    def test_homebrew_cask_and_formula_use_brew_upgrade(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(agent_update, "brew", return_value="brew"):
            cask = self.link(tmp, "Caskroom/claude-code/2.1.0/claude")
            self.assertEqual(agent_update.update_argv("claude", cask), ["brew", "upgrade", "--cask", "claude-code"])
            self.assertEqual(agent_update.installed_via("claude", cask), "homebrew")
            formula = self.link(tmp, "Cellar/codex/0.1.0/bin/codex")
            self.assertEqual(agent_update.update_argv("codex", formula), ["brew", "upgrade", "codex"])
            agy = self.link(tmp, "Caskroom/antigravity-cli/1.5.20,672/.homebrew-command-wrappers/agy")
            self.assertEqual(agent_update.update_argv("agy", agy), ["brew", "upgrade", "--cask", "antigravity-cli"])
            self.assertEqual(agent_update.installed_via("agy", agy), "homebrew")

    def test_other_installs_update_themselves(self):
        with tempfile.TemporaryDirectory() as tmp:
            installer = self.link(tmp, ".local/share/claude/versions/2.1.0/claude")
            self.assertEqual(agent_update.update_argv("claude", installer), [installer, "update"])
            self.assertEqual(agent_update.installed_via("claude", installer), "installer")
            npm = self.link(tmp, "lib/node_modules/@openai/codex/bin/codex")
            self.assertEqual(agent_update.update_argv("codex", npm), [npm, "update"])
            self.assertEqual(agent_update.installed_via("codex", npm), "npm")

    def test_shim_in_front_is_skipped(self):
        with tempfile.TemporaryDirectory() as tmp:
            shim_dir = Path(tmp) / "local"
            shim_dir.mkdir()
            shim = shim_dir / "codex"
            shim.write_text("#!/usr/bin/env python3\n# promptsill wrapper\n")
            shim.chmod(0o755)
            real = self.link(tmp, "Caskroom/codex/0.1.0/codex")
            path = os.pathsep.join([str(shim_dir), str(Path(real).parent)])
            with patch.dict(os.environ, {"PATH": path}):
                self.assertEqual(agent_update.binary_path("codex"), real)
            with patch.dict(os.environ, {"PATH": str(shim_dir)}):
                self.assertEqual(agent_update.binary_path("codex"), str(shim))  # другого нет, берем обертку

    def test_check_compares_with_the_source_of_the_install(self):
        with tempfile.TemporaryDirectory() as tmp:
            cask = self.link(tmp, "Caskroom/claude-code/2.1.0/claude")
            urls = []

            def fake(url):
                urls.append(url)
                return {"version": "2.1.10,abc"}

            with patch.object(agent_update, "binary_path", return_value=cask), \
                    patch.object(agent_update, "version", return_value="2.1.9"), \
                    patch.object(agent_update, "fetch_json", side_effect=fake), \
                    patch("sys.stdout") as out:
                agent_update.check("claude")
            result = json.loads("".join(call.args[0] for call in out.write.call_args_list))
            self.assertEqual(urls, ["https://formulae.brew.sh/api/cask/claude-code.json"])
            self.assertEqual((result["current"], result["latest"], result["update"]), ("2.1.9", "2.1.10", True))

    def test_versions_compare_as_numbers(self):
        self.assertGreater(agent_update.parse_version("0.172.0"), agent_update.parse_version("0.99.9"))
        self.assertEqual(agent_update.parse_version("2.1.325 (Claude Code)"), ((2, 1, 325), 1))
        self.assertLess(agent_update.parse_version("0.47.0-alpha.1"), agent_update.parse_version("0.47.0"))
        self.assertEqual(agent_update.parse_version("1.2.3b4"), ((1, 2, 3), 0))
        self.assertIsNone(agent_update.parse_version(""))

    def test_version_manager_from_homebrew_is_not_the_agent(self):
        with tempfile.TemporaryDirectory() as tmp:
            mise = self.link(tmp, "Cellar/mise/2025.1.0/bin/mise")
            self.assertIsNone(agent_update.brew_package(os.path.realpath(mise), "claude"))
            self.assertEqual(agent_update.update_argv("claude", mise), [mise, "update"])
            npm = self.link(tmp, "opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js")
            self.assertEqual(agent_update.installed_via("claude", npm), "npm")

    def test_only_known_wrappers_are_skipped(self):
        with tempfile.TemporaryDirectory() as tmp:
            plain = Path(tmp) / "pnpm-claude"
            plain.write_text("#!/bin/sh\nexec node cli.js \"$@\"\n")
            wrapper = Path(tmp) / "codex"
            wrapper.write_text("#!/usr/bin/env python3\nPROFILE = 'Codex with promptsill'\n")
            self.assertFalse(agent_update.is_shim(str(plain)))
            self.assertTrue(agent_update.is_shim(str(wrapper)))

    def test_missing_agent(self):
        with patch.object(agent_update, "binary_path", return_value=None):
            self.assertIsNone(agent_update.update_argv("codex"))


class Reroute(unittest.TestCase):
    """agent-update из терминала тоже идет маршрутом обновлений, а под proxy run себя второй раз не запускает."""

    def test_terminal_run_takes_the_route(self):
        import proxy
        prefix = ["/am", "proxy", "run", "--no-sandbox", "--via", "kz", "--"]
        clean = {k: v for k, v in os.environ.items() if k != "MNRH_PROXY"}
        with patch.object(proxy, "update_prefix", return_value=prefix), patch.object(agent_update, "check", return_value=0), \
                patch.object(agent_update.os, "execv") as run:
            with patch.dict(os.environ, clean, clear=True):
                agent_update.main(["--check", "claude"])
            self.assertEqual(run.call_args.args, ("/am", prefix + [agent_update.LOCAL_CLI, "agent-update", "--check", "claude"]))
            run.reset_mock()
            with patch.dict(os.environ, {"MNRH_PROXY": "17890"}):
                agent_update.main(["--check", "claude"])
            run.assert_not_called()


if __name__ == "__main__":
    unittest.main()


class Progress(unittest.TestCase):
    def test_cask_download_path_and_size(self):
        url = "https://downloads.claude.ai/claude-code-releases/2.1.330/darwin-arm64/claude"

        def fake_run(argv, **kw):
            out = json.dumps({"casks": [{"url": url}]}) if "info" in argv else "/cache/Homebrew\n"
            return subprocess.CompletedProcess(argv, 0, out, "")

        class Resp:
            headers = {"Content-Length": "363855808"}

            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

        with patch.object(agent_update.subprocess, "run", side_effect=fake_run), \
                patch.object(agent_update, "brew", return_value="brew"), \
                patch.object(agent_update.urllib.request, "urlopen", return_value=Resp()):
            path, size = agent_update.cask_download("claude-code")
        self.assertEqual(path, "/cache/Homebrew/downloads/9827d30e1ff3bb8bf3156c34241a3a6164dd3e29037569897dbfe4d7888970cb--claude")
        self.assertEqual(size, 363855808)

    def test_status_file_follows_the_update(self):
        with tempfile.TemporaryDirectory() as tmp:
            seen = []

            def fake_run(argv, **kw):
                with open(os.path.join(tmp, "claude.json")) as f:
                    seen.append(json.load(f)["phase"])
                return subprocess.CompletedProcess(argv, 0)

            with patch.object(agent_update, "STATUS_DIR", tmp), \
                    patch.object(agent_update, "binary_path", return_value="/x/Caskroom/claude-code/2.1.9/claude"), \
                    patch.object(agent_update, "update_argv", return_value=["brew", "upgrade", "--cask", "claude-code"]), \
                    patch.object(agent_update, "nested_sandbox_ok", return_value=True), \
                    patch.object(agent_update, "version", side_effect=["2.1.9", "2.1.10"]), \
                    patch.object(agent_update, "cask_download", return_value=("/c/d--claude", 100)), \
                    patch.object(agent_update.subprocess, "run", side_effect=fake_run), \
                    patch("sys.stdout"):
                self.assertEqual(agent_update.update("claude"), 0)
            with open(os.path.join(tmp, "claude.json")) as f:
                final = json.load(f)
        self.assertEqual(seen, ["running"])
        self.assertEqual((final["phase"], final["code"]), ("done", 0))
        self.assertIn("2.1.10", final["line"])


class Channel(unittest.TestCase):
    def test_homebrew_package_is_the_channel(self):
        with patch.object(agent_update, "npm_channel", return_value="latest"):
            self.assertEqual(agent_update.channel("claude", "/opt/homebrew/Caskroom/claude-code/2.1.352/claude"), "stable")
            self.assertEqual(agent_update.channel("claude", "/opt/homebrew/Caskroom/claude-code@latest/2.1.354/claude"), "latest")
        with patch.object(agent_update, "npm_channel", return_value="stable"):
            self.assertEqual(agent_update.channel("claude", "/Users/x/.local/share/claude/versions/2.1.3/claude"), "stable")
        self.assertIsNone(agent_update.channel("codex", "/opt/homebrew/Caskroom/codex/0.1/codex"))

    def run_switch(self, path, value, codes, nested=True, after=None):
        """after: что лежит в PATH, когда установки прошли, по умолчанию то же самое."""
        calls = []

        def fake_run(argv, **kw):
            calls.append(argv)
            return subprocess.CompletedProcess(argv, codes.pop(0) if codes else 0)

        with tempfile.TemporaryDirectory() as tmp, \
                patch.object(agent_update, "STATUS_DIR", tmp), \
                patch.object(agent_update, "binary_path", side_effect=[path] + [path if after is None else after or None] * 3), \
                patch.object(agent_update, "remember_channel") as remember, \
                patch.object(agent_update, "nested_sandbox_ok", return_value=nested), \
                patch.object(agent_update, "brew", return_value="brew"), \
                patch.object(agent_update, "version", return_value="2.1.352"), \
                patch.object(agent_update, "cask_download", return_value=(None, None)), \
                patch.object(agent_update.subprocess, "run", side_effect=fake_run), \
                patch("sys.stdout"), patch("sys.stderr"):
            code = agent_update.switch_channel("claude", value)
            try:
                with open(os.path.join(tmp, "claude.json")) as f:
                    self.line = json.load(f).get("line")
            except FileNotFoundError:
                self.line = None
        remember.assert_called_once_with(value)
        return code, calls

    def test_homebrew_swaps_the_package_after_the_download(self):
        code, calls = self.run_switch("/h/Caskroom/claude-code/2.1.352/claude", "latest", [])
        self.assertEqual(code, 0)
        self.assertEqual(calls, [["brew", "fetch", "--cask", "claude-code@latest"],
                                 ["brew", "uninstall", "--cask", "claude-code"],
                                 ["brew", "install", "--cask", "claude-code@latest"]])

    def test_failed_install_puts_the_old_package_back(self):
        code, calls = self.run_switch("/h/Caskroom/claude-code@latest/2.1.354/claude", "stable", [0, 0, 1, 0])
        self.assertEqual(code, 1)
        self.assertEqual(calls[-1], ["brew", "install", "--cask", "claude-code@latest"])
        self.assertIn("claude-code@latest 2.1.352", self.line)
        self.assertNotIn("brew install", self.line)

    def test_both_installs_failed_says_claude_is_gone(self):
        # в PATH либо ничего, либо другая установка, не из Homebrew
        for after in ("", "/Users/x/.local/share/claude/versions/2.1.3/claude"):
            code, _ = self.run_switch("/h/Caskroom/claude-code/2.1.352/claude", "latest", [0, 0, 1, 1], after=after)
            self.assertEqual(code, 1)
            self.assertIn("brew install --cask claude-code@latest", self.line)
            self.assertNotIn("2.1.352", self.line)

    def test_failed_download_leaves_the_install_alone(self):
        code, calls = self.run_switch("/h/Caskroom/claude-code/2.1.352/claude", "latest", [1])
        self.assertEqual(code, 1)
        self.assertEqual(calls, [["brew", "fetch", "--cask", "claude-code@latest"]])

    def test_same_channel_and_sandbox_do_nothing(self):
        self.assertEqual(self.run_switch("/h/Caskroom/claude-code/2.1.352/claude", "stable", []), (0, []))
        self.assertEqual(self.run_switch("/h/Caskroom/claude-code/2.1.352/claude", "latest", [], nested=False), (1, []))

    def test_installer_saves_the_channel_and_updates_itself(self):
        with patch.object(agent_update, "update", return_value=0) as update:
            code, calls = self.run_switch("/Users/x/.local/share/claude/versions/2.1.3/claude", "latest", [])
        self.assertEqual((code, calls), (0, []))
        update.assert_called_once_with("claude")

    def test_remember_channel_writes_settings(self):
        import claude_settings
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "settings.json")
            with open(path, "w") as f:
                json.dump({"model": "opus"}, f)
            with patch.object(claude_settings, "PATH", path), \
                    patch.object(claude_settings.update, "__defaults__", (path, 5)):
                agent_update.remember_channel("stable")
            with open(path) as f:
                self.assertEqual(json.load(f), {"model": "opus", "autoUpdatesChannel": "stable"})

    def test_cli_arguments(self):
        with patch("sys.stderr"):
            self.assertEqual(agent_update.main(["--channel", "codex", "latest"]), 2)
            self.assertEqual(agent_update.main(["--channel", "claude", "beta"]), 2)
        with patch.object(agent_update, "reroute"), \
                patch.object(agent_update, "switch_channel", return_value=0) as switch:
            self.assertEqual(agent_update.main(["--channel", "claude", "latest"]), 0)
        switch.assert_called_once_with("claude", "latest")
