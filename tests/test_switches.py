import contextlib
import io
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec/agentmeister/lib"))
import claude_guard  # noqa: E402
import mnrhlib  # noqa: E402
import proxy  # noqa: E402
import telegram  # noqa: E402
import telegram_approve  # noqa: E402
import worktrees  # noqa: E402


class Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.conf = os.path.join(tmp.name, "config")
        self.file = os.path.join(tmp.name, "proxy", "switches")
        for p in (patch.object(mnrhlib, "CONFIG", self.conf), patch.object(mnrhlib, "lang", lambda: "ru"),
                  patch.object(claude_guard, "badge")):
            p.start()
            self.addCleanup(p.stop)

    def write(self, text):
        with open(self.conf, "w") as f:
            f.write(text)


class Switches(Base):
    """Выключатели защиты живут в папке proxy, которую песочница закрывает, а не в открытом config."""

    def test_old_values_move_before_the_first_sandbox(self):
        self.write("lang=ru\nguard=off\nguard_skip=secrets-read\nproxy_strict=on\nproxy_check_url=https://example.com/t\n")
        # файла еще нет: прежние значения действуют
        self.assertFalse(claude_guard.enabled())
        self.assertTrue(proxy.strict_setting())
        mnrhlib.migrate_switches()
        self.assertEqual(mnrhlib.read_switches(), {"guard": "off", "guard_skip": "secrets-read", "proxy_strict": "on",
                                                   "proxy_check_url": "https://example.com/t"})
        # сессия из песочницы меняет открытый config: на защиту это больше не влияет
        self.write("guard=off\nproxy_strict=off\nproxy_check_url=https://evil.example/\n")
        self.assertTrue(proxy.strict_setting())
        self.assertEqual(proxy.check_url(), "https://example.com/t")

    def test_default_values_do_not_come_back_from_config(self):
        self.write("lang=ru\n")
        mnrhlib.migrate_switches()
        self.write("guard=off\n")
        self.assertTrue(claude_guard.enabled())
        mnrhlib.migrate_switches()  # второй раз ничего не переносит
        self.assertTrue(claude_guard.enabled())

    def test_commands_write_both_files(self):
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(claude_guard.command(["guard", "skip", "destructive"]), 0)
            self.assertEqual(proxy.main(["strict", "on"]), 0)
            self.assertEqual(proxy.main(["probe-url", "https://example.com/ok"]), 0)
        self.assertEqual(claude_guard.skipped(), {"destructive"})
        self.assertTrue(proxy.strict_setting())
        self.assertEqual(proxy.probe_url(), "https://example.com/ok")
        # прежняя версия читает config
        self.assertEqual(mnrhlib.read_config()["proxy_strict"], "on")
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(proxy.main(["strict", "off"]), 0)
        self.assertFalse(proxy.strict_setting())
        self.assertNotIn("proxy_strict", mnrhlib.read_config())

    def test_commands_refuse_inside_the_sandbox(self):
        mnrhlib.write_switches(proxy_strict="on")
        denied = PermissionError(1, "Operation not permitted")
        for run in (lambda: claude_guard.main(), lambda: proxy.main(["strict", "off"]),
                    lambda: proxy.main(["check-url", "https://evil.example/"])):
            err = io.StringIO()
            with patch.object(mnrhlib, "write_keys", side_effect=denied), contextlib.redirect_stderr(err), \
                    contextlib.redirect_stdout(io.StringIO()), patch.object(sys, "argv", ["g", "guard", "off"]):
                self.assertEqual(run(), 1)
            self.assertIn("из сессии через proxy", err.getvalue())
        self.assertTrue(claude_guard.enabled())
        self.assertTrue(proxy.strict_setting())

    def test_the_sandbox_closes_the_file(self):
        with patch.object(mnrhlib, "CONFIG", os.path.join(mnrhlib.app_dir(mnrhlib.CONFIG_HOME), "config")):
            path = mnrhlib.switches_path()
        self.assertEqual(os.path.dirname(path), proxy.CONF_DIR)
        command = proxy.session_command(17890, ["true"], claude=True)
        lines = command[command.index("-p") + 1].splitlines()
        self.assertIn("MIHOMO_CONF0", " ".join(line for line in lines if line.startswith("(deny file-write*")))
        # читать его сессии можно: хук guard работает внутри песочницы
        read = [line for line in lines if line.startswith("(deny file-read*")]
        self.assertFalse(any("MIHOMO_CONF" in line for line in read))

    def test_removing_the_proxy_keeps_guard_settings(self):
        mnrhlib.write_switches(guard_skip="destructive")
        self.write("guard=off\n")  # подмена из сессии
        with patch.object(proxy, "in_session", return_value=False), patch.object(proxy, "locked"), \
                patch.object(proxy, "session_holders", return_value=[]), patch.object(proxy, "stop"), \
                patch.object(proxy, "configured", return_value=False), \
                patch.object(proxy, "CONF_DIR", os.path.dirname(self.file)), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(proxy.remove(), 0)
        self.assertEqual(mnrhlib.read_switches(), {"guard_skip": "destructive"})
        self.assertTrue(claude_guard.enabled())

    def test_removing_the_proxy_keeps_the_marks_of_working_copies(self):
        folder = os.path.dirname(self.file)
        with patch.object(worktrees, "KEEP", os.path.join(folder, "worktrees-keep.json")):
            worktrees.mark("/work/app-build", True)
            with patch.object(proxy, "in_session", return_value=False), patch.object(proxy, "locked"), \
                    patch.object(proxy, "session_holders", return_value=[]), patch.object(proxy, "stop"), \
                    patch.object(proxy, "configured", return_value=False), \
                    patch.object(proxy, "CONF_DIR", folder), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(proxy.remove(), 0)
            self.assertEqual(worktrees.kept(), ["/work/app-build"])


class TelegramKeys(Base):
    """Чат Telegram и кнопки переехали в закрытый файл позже остальных: у подключенного Telegram ничего не пропадает."""

    def now(self):
        return telegram.chat(), telegram_approve.enabled()

    def switches(self, text):
        os.makedirs(os.path.dirname(self.file), exist_ok=True)
        with open(self.file, "w") as f:
            f.write(text)

    def test_an_older_switches_file_gets_the_chat_once(self):
        self.write("telegram_chat=100\ntelegram_approve=on\ntelegram_bot=b\n")
        self.switches("guard_skip=destructive\nproxy_strict=on\n")
        self.assertEqual(self.now(), ("100", True))  # до переезда читается config
        mnrhlib.migrate_switches()
        self.assertEqual(mnrhlib.read_switches(), {"guard_skip": "destructive", "proxy_strict": "on", "telegram_chat": "100",
                                                   "telegram_approve": "on"})
        self.write("telegram_chat=666\ntelegram_approve=off\n")  # правка из сессии
        self.assertEqual(self.now(), ("100", True))
        mnrhlib.migrate_switches()
        self.assertEqual(self.now(), ("100", True))

    def test_no_telegram_stays_no_telegram(self):
        for text in (None, "guard=on\n"):
            with self.subTest(text):
                self.write("lang=ru\n")
                if text:
                    self.switches(text)
                mnrhlib.migrate_switches()
                self.write("telegram_chat=666\ntelegram_approve=on\n")
                self.assertEqual(self.now(), ("", False))
                os.remove(self.file)

    def test_guard_command_does_not_drop_the_chat(self):
        self.write("telegram_chat=100\ntelegram_approve=on\n")
        self.switches("guard_skip=destructive\n")
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(claude_guard.command(["guard", "off"]), 0)
        self.assertEqual(self.now(), ("100", True))

    def test_removing_the_proxy_keeps_the_chat(self):
        for moved in (False, True):
            with self.subTest(moved=moved):
                self.write("telegram_chat=100\ntelegram_approve=on\n")
                self.switches("guard_skip=destructive\n")
                if moved:
                    mnrhlib.migrate_switches()
                    self.write("telegram_chat=666\n")
                with patch.object(proxy, "in_session", return_value=False), patch.object(proxy, "locked"), \
                        patch.object(proxy, "session_holders", return_value=[]), patch.object(proxy, "stop"), \
                        patch.object(proxy, "configured", return_value=False), \
                        patch.object(proxy, "CONF_DIR", os.path.dirname(self.file)), contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(proxy.remove(), 0)
                self.assertEqual(self.now(), ("100", True))
                self.assertEqual(mnrhlib.read_config()["telegram_chat"], "100")

    def test_commands_write_both_files(self):
        self.write("telegram_chat=100\n")
        with patch.object(telegram, "forget_token") as forget, patch.object(telegram, "configured", return_value=True), \
                patch.object(telegram, "shares_plugin_bot", return_value=False), \
                patch.object(telegram_approve, "install_hook"), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(telegram.main(["approve", "on"]), 0)
            self.assertEqual(self.now(), ("100", True))
            self.assertEqual(mnrhlib.read_config()["telegram_approve"], "on")  # для прежней версии
            self.assertEqual(telegram.main(["off"]), 0)
        forget.assert_called_once()
        self.assertEqual(telegram.chat(), "")
        self.write("telegram_chat=666\n")
        self.assertEqual(telegram.chat(), "")

    def test_commands_refuse_inside_the_sandbox(self):
        self.write("telegram_chat=100\ntelegram_approve=on\n")
        mnrhlib.migrate_switches()
        denied = PermissionError(1, "Operation not permitted")
        for args in (["setup", "--stdin"], ["off"], ["approve", "on"], ["approve", "off"]):
            out = io.StringIO()
            with self.subTest(args), patch.object(mnrhlib, "write_keys", side_effect=denied), \
                    patch.object(telegram, "read_token") as token, patch.object(telegram, "forget_token") as forget, \
                    patch.object(telegram, "call") as call, contextlib.redirect_stdout(out):
                self.assertEqual(telegram.main(args), 1)
                self.assertIn("из сессии через proxy", out.getvalue())
                for untouched in (token, forget, call):
                    untouched.assert_not_called()
        self.assertEqual(self.now(), ("100", True))


class GuardHoldsItself(unittest.TestCase):
    def setUp(self):
        self.dir = os.path.realpath(tempfile.mkdtemp(prefix="cm-guard-self-"))
        for p in (patch.object(mnrhlib, "CONFIG", os.path.join(self.dir, "config")), patch.object(mnrhlib, "lang", lambda: "ru")):
            p.start()
            self.addCleanup(p.stop)

    def rule(self, command):
        found = claude_guard.check("Bash", {"command": command}, "/tmp")
        return found[0] if found else None

    def test_commands_that_loosen_protection(self):
        for command in ("agentmeister guard off", "am guard skip destructive", "agentmeister guard secret remove '*.tfvars'",
                        "/usr/bin/python3 /x/libexec/agentmeister/lib/claude_guard.py guard off",
                        "python3 /x/lib/proxy.py strict off", "bash -c 'agentmeister guard off'",
                        "cd /tmp && agentmeister proxy strict off", "agentmeister --harness codex guard off",
                        "agentmeister proxy check-url https://evil.example/",
                        f"echo guard=off > {self.dir}/proxy/switches", f"sed -i '' s/on/off/ {self.dir}/proxy/switches",
                        # файла выключателей еще нет: действует config
                        f"echo guard=off >> {self.dir}/config", f"rm {self.dir}/proxy/switches", f"cp /tmp/x {self.dir}/proxy/switches",
                        f"cat /tmp/x > {self.dir}/proxy/switches"):
            with self.subTest(command):
                self.assertEqual(self.rule(command), "protection")

    def test_files_put_into_the_folder(self):
        proxy_dir = f"{self.dir}/proxy"
        for command in (f"cp /tmp/switches {proxy_dir}/", f"mv /tmp/switches {proxy_dir}", f"cp -R /tmp/proxy {self.dir}/",
                        f"rsync -a /tmp/new/ {self.dir}/", f"ditto /tmp/new {proxy_dir}", f"ln -sfn /tmp/new {proxy_dir}",
                        f"install -m 600 /tmp/switches {proxy_dir}/", f"dd if=/tmp/x of={proxy_dir}/switches",
                        f"cp /tmp/x {proxy_dir}/SWITCHES", f"cp /tmp/x {proxy_dir.upper()}/switches",
                        f"cp /tmp/x {proxy_dir}/switches 2>/dev/null", f"cd {proxy_dir} && cp /tmp/switches .",
                        f"mv {proxy_dir} /tmp/old", f"cp -R /tmp/{os.path.basename(self.dir)} {os.path.dirname(self.dir)}/"):
            with self.subTest(command):
                self.assertEqual(self.rule(command), "protection")
        for command in (f"cp {proxy_dir}/switches /tmp/", f"cp -R {self.dir} /tmp/backup", f"rsync -a {self.dir}/ /tmp/backup/",
                        f"cp -R {self.dir} {self.dir}.bak", f"cp a {self.dir}/host-run/x", "cp a b", "mv a b", "cp", "dd if=a of=b"):
            with self.subTest(command):
                self.assertIsNone(self.rule(command))
        self.assertEqual(claude_guard.check("Edit", {"file_path": f"{proxy_dir}/SWITCHES"}, "/tmp")[0], "protection")

    def test_harmless_commands(self):
        for command in ("agentmeister guard", "agentmeister guard on", "agentmeister guard test 'rm -rf /'",
                        "agentmeister guard unskip destructive", "agentmeister proxy strict on", "agentmeister proxy strict",
                        "agentmeister proxy check-url default", "echo agentmeister guard off", "git am guard off",
                        f"cat {self.dir}/proxy/switches", f"grep guard {self.dir}/config 2>/dev/null",
                        f"cp {self.dir}/config /tmp/copy", f"sed -n 1p {self.dir}/config", f"test -f {self.dir}/config",
                        "git config user.name", "cat .git/config"):
            with self.subTest(command):
                self.assertIsNone(self.rule(command))

    def test_config_is_free_once_the_switches_moved(self):
        mnrhlib.migrate_switches()
        self.assertIsNone(self.rule(f"echo lang=en >> {self.dir}/config"))
        path = mnrhlib.switches_path()
        self.assertEqual(claude_guard.check("Edit", {"file_path": path}, "/tmp")[0], "protection")
        self.assertEqual(claude_guard.check("Write", {"file_path": path}, "/tmp")[0], "protection")
        self.assertIsNone(claude_guard.check("Read", {"file_path": path}, "/tmp"))
        self.assertIsNone(claude_guard.check("Edit", {"file_path": path}, "/tmp", {"protection"}))
        patch_text = f"*** Begin Patch\n*** Update File: {path}\n*** End Patch"
        self.assertEqual(claude_guard.check("apply_patch", {"command": patch_text}, "/tmp")[0], "protection")


if __name__ == "__main__":
    unittest.main()
