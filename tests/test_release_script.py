"""app/release.sh и app/pinned.sh: что проверяется до сборки. Сама сборка, подпись и нотаризация здесь не идут: xcrun подменен и
отказывает, поэтому отказ "профиль notarytool" значит, что все проверки репозитория пройдены."""
import hashlib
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
        for name in ("release.sh", "pinned.sh"):
            shutil.copy(os.path.join(ROOT, "app", name), os.path.join(self.root, "app", name))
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
        # новый файл попал бы в сборку, даже если настройки git прячут такие из git status
        os.remove(os.path.join(self.root, "bin", "agentmeister"))
        self.git("config", "status.showUntrackedFiles", "no")
        self.write("app/Sources/Agentmeister/Extra.swift", "\n")
        self.assertIn("Extra.swift", self.refusal())

    def test_version_has_its_notes(self):
        self.news("1.1.0")
        self.commit("notes of the previous version")
        self.git("tag", "-a", "v1.2.0", "-m", "v1.2.0" + SIGNATURE)
        self.assertIn("whats-new.json про 1.1.0", self.refusal())


class PinnedFiles(unittest.TestCase):
    """Скачанный инструмент сверяется при каждой сборке, а не только при скачивании. curl подменен: отдает файл remote."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = tmp.name
        self.cached, self.out, self.remote = (os.path.join(tmp.name, n) for n in ("cache/tool", "out", "remote"))
        os.mkdir(os.path.join(tmp.name, "bin"))
        curl = os.path.join(tmp.name, "bin", "curl")
        with open(curl, "w") as f:
            f.write(f'#!/bin/sh\n[ "$3" = -o ] && echo x >> "{tmp.name}/downloads" && cat "{self.remote}" > "$4"\n')
        os.chmod(curl, 0o755)
        self.put(self.remote, "good")

    def put(self, path, text):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)

    def pinned(self):
        sha = hashlib.sha256(b"good").hexdigest()
        script = '. "$1"; pinned "$2" "$3" https://example.com/tool "$4"'
        got = subprocess.run(["/bin/bash", "-c", script, "-", os.path.join(ROOT, "app", "pinned.sh"), self.cached, sha, self.out],
                             env={"PATH": os.path.join(self.dir, "bin") + ":/usr/bin:/bin"}, capture_output=True, text=True, timeout=60)
        return got.returncode == 0

    def read(self, path):
        with open(path) as f:
            return f.read()

    def downloads(self):
        path = os.path.join(self.dir, "downloads")
        return len(self.read(path).split()) if os.path.exists(path) else 0

    def test_a_changed_file_in_the_cache_is_downloaded_again(self):
        self.assertTrue(self.pinned())
        self.assertTrue(self.pinned())
        self.assertEqual(self.downloads(), 1)      # целый файл второй раз не качается
        self.put(self.cached, "replaced")
        self.assertTrue(self.pinned())
        self.assertEqual((self.read(self.out), self.read(self.cached), self.downloads()), ("good", "good", 2))

    def test_a_wrong_download_never_reaches_the_build(self):
        self.put(self.remote, "bad")
        self.assertFalse(self.pinned())
        self.assertFalse(os.path.exists(self.out) or os.path.exists(self.cached))


if __name__ == "__main__":
    unittest.main()
