"""app/release.sh: что скрипт проверяет до сборки. Сама сборка, подпись и нотаризация здесь не идут: xcrun подменен и
отказывает, поэтому отказ "профиль notarytool" значит, что все проверки репозитория пройдены."""
import json
import os
import shutil
import subprocess
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SIGNATURE = "\n\n-----BEGIN SSH SIGNATURE-----\nx\n-----END SSH SIGNATURE-----"


class ReleaseChecks(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = os.path.join(tmp.name, "repo")
        stubs = os.path.join(tmp.name, "bin")
        os.makedirs(stubs)
        for name in ("xcrun", "curl", "swift", "security"):
            path = os.path.join(stubs, name)
            with open(path, "w") as f:
                f.write("#!/bin/sh\nexit 1\n")
            os.chmod(path, 0o755)
        self.env = {**os.environ, "PATH": stubs + ":/usr/bin:/bin", "HOME": tmp.name, "GIT_CONFIG_GLOBAL": os.devnull,
                    "GIT_CONFIG_NOSYSTEM": "1", "AGENTMEISTER_SIGN": "Developer ID Application: Test (TEST)",
                    "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
                    "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}
        os.makedirs(os.path.join(self.root, "app"))
        shutil.copy(os.path.join(ROOT, "app", "release.sh"), os.path.join(self.root, "app", "release.sh"))
        self.write("VERSION", "1.2.0\n")
        self.news("1.2.0")
        self.git("init", "-q")
        self.commit("version: 1.2.0")

    def write(self, name, text):
        path = os.path.join(self.root, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)

    def news(self, *versions):
        self.write("share/agentmeister/whats-new.json", json.dumps([{"version": v, "groups": []} for v in versions]))

    def git(self, *args):
        return subprocess.run(["git", "-C", self.root, *args], env=self.env, check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, title):
        self.git("add", "-A")
        self.git("commit", "-q", "-m", title)

    def refusal(self):
        got = subprocess.run([os.path.join(self.root, "app", "release.sh")], env=self.env, capture_output=True, text=True, timeout=60)
        self.assertNotEqual(got.returncode, 0)
        return got.stderr

    def test_builds_only_the_commit_of_the_signed_tag(self):
        self.assertIn("нет тега v1.2.0", self.refusal())
        self.git("tag", "v1.2.0")
        self.assertIn("без подписи", self.refusal())
        self.git("tag", "-f", "-a", "v1.2.0", "-m", "v1.2.0" + SIGNATURE)
        self.assertIn("профиль notarytool", self.refusal())
        # после версии в main влили еще один PR
        self.write("bin/agentmeister", "new\n")
        self.commit("menu: something else")
        self.assertIn("git checkout --detach v1.2.0", self.refusal())
        self.git("checkout", "-q", "--detach", "v1.2.0")
        self.assertIn("профиль notarytool", self.refusal())
        self.write("bin/agentmeister", "edited\n")
        self.assertIn("незакоммиченные", self.refusal())

    def test_version_has_its_notes(self):
        self.news("1.1.0")
        self.commit("notes of the previous version")
        self.git("tag", "-a", "v1.2.0", "-m", "v1.2.0" + SIGNATURE)
        self.assertIn("whats-new.json про 1.1.0", self.refusal())


if __name__ == "__main__":
    unittest.main()
