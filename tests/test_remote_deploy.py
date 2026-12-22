"""Обновление ретранслятора (remote/relay/deploy.sh): вместо сервера папка, вместо systemd подмена systemctl, которая
запускает настоящий relay.py. До настоящего сервера тест не доходит."""
import os
import shutil
import signal
import socket
import subprocess
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

SYSTEMCTL = """#!/bin/bash
cd "$FAKE_SERVER"
echo "$1" >> calls
case "$1" in
restart)
    [ ! -f pid ] || kill "$(cat pid)" 2>/dev/null
    python3 -I opt/relay.py --listen "$FAKE_LISTEN" --admin-token-file admin-token >> log 2>&1 &
    echo $! > pid ;;
is-active) kill -0 "$(cat pid)" 2>/dev/null ;;
show) echo "{ path=/usr/bin/python3 ; argv[]=/usr/bin/python3 -I opt/relay.py --listen $FAKE_LISTEN --open ; ignore_errors=no }" ;;
esac
"""


class DeployTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.server, self.repo = os.path.join(tmp.name, "server"), os.path.join(tmp.name, "repo")
        self.opt = os.path.join(self.server, "opt")
        shutil.copytree(os.path.join(ROOT, "remote", "relay"), os.path.join(self.repo, "remote", "relay"),
                        ignore=shutil.ignore_patterns("__pycache__"))
        self.write(os.path.join(self.repo, "VERSION"), "9.9.9\n")
        os.makedirs(self.opt)
        # на сервере прежняя версия: без VERSION рядом
        shutil.copy(os.path.join(ROOT, "remote", "relay", "relay.py"), self.opt)
        self.append(os.path.join(self.opt, "relay.py"), "\n# old\n")
        self.old = self.read(os.path.join(self.opt, "relay.py"))
        self.write(os.path.join(self.server, "admin-token"), "a" * 40)
        os.chmod(os.path.join(self.server, "admin-token"), 0o600)
        bin_ = os.path.join(tmp.name, "bin")
        os.makedirs(bin_)
        self.write(os.path.join(bin_, "systemctl"), SYSTEMCTL)
        os.chmod(os.path.join(bin_, "systemctl"), 0o755)
        with socket.create_server(("127.0.0.1", 0)) as s:
            port = s.getsockname()[1]
        self.env = {**os.environ, "PATH": bin_ + ":" + os.environ["PATH"], "FAKE_SERVER": self.server,
                    "FAKE_LISTEN": f"127.0.0.1:{port}", "RELAY": "env", "RELAY_DIR": self.opt, "RELAY_PAUSE": "0.3"}
        self.addCleanup(self.stop)
        subprocess.run(["systemctl", "restart"], env=self.env, check=True)

    def stop(self):
        try:
            os.kill(int(self.read(os.path.join(self.server, "pid"))), signal.SIGTERM)
        except (OSError, ValueError):
            pass

    @staticmethod
    def read(path):
        with open(path, encoding="utf-8") as f:
            return f.read()

    @staticmethod
    def write(path, text):
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)

    @staticmethod
    def append(path, text):
        with open(path, "a", encoding="utf-8") as f:
            f.write(text)

    def deploy(self, **env):
        return subprocess.run([os.path.join(self.repo, "remote", "relay", "deploy.sh")], env={**self.env, **env},
                              capture_output=True, text=True, timeout=90)

    def restarts(self):
        return self.read(os.path.join(self.server, "calls")).split().count("restart")

    def test_new_version_is_installed_and_checked(self):
        got = self.deploy()
        self.assertEqual(got.returncode, 0, got.stderr)
        self.assertIn("9.9.9", got.stdout)
        for name in ("relay.py", "letter-icon.png"):
            with open(os.path.join(self.opt, name), "rb") as a, open(os.path.join(self.repo, "remote", "relay", name), "rb") as b:
                self.assertEqual(a.read(), b.read())
        self.assertEqual(self.read(os.path.join(self.opt, "VERSION")), "9.9.9\n")
        self.assertEqual(self.read(os.path.join(self.opt, ".old", "relay.py")), self.old)
        self.assertEqual(self.restarts(), 2)
        # второй раз ставить нечего: соединения не рвутся
        again = self.deploy()
        self.assertEqual((again.returncode, self.restarts()), (0, 2), again.stderr)

    def test_broken_version_is_rolled_back(self):
        # запускается, но сервером не становится
        path = os.path.join(self.repo, "remote", "relay", "relay.py")
        self.write(path, self.read(path).replace("async def serve(relay, host, port):", "async def serve(relay, host, port):\n    return"))
        got = self.deploy()
        self.assertEqual(got.returncode, 1, got.stdout)
        self.assertIn("прежняя версия снова работает", got.stderr)
        self.assertEqual(self.read(os.path.join(self.opt, "relay.py")), self.old)
        self.assertFalse(os.path.exists(os.path.join(self.opt, "VERSION")))

    def test_nothing_changes_when_it_cannot_start_at_all(self):
        self.write(os.path.join(self.repo, "remote", "relay", "relay.py"), "import nothing_like_this\n")
        got = self.deploy()
        self.assertEqual((got.returncode, self.restarts()), (1, 1), got.stderr)
        self.assertEqual(self.read(os.path.join(self.opt, "relay.py")), self.old)
        self.assertEqual(sorted(os.listdir(self.opt)), ["relay.py"])

    def test_needs_to_know_the_server(self):
        got = self.deploy(RELAY="", GIT_CONFIG_GLOBAL="/dev/null")
        self.assertEqual(got.returncode, 2)
        self.assertIn("agentmeister.relay", got.stderr)


if __name__ == "__main__":
    unittest.main()
