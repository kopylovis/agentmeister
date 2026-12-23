import json
import os
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest

LIB = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "libexec", "agentmeister", "lib")
sys.path.insert(0, LIB)
import host_run  # noqa: E402


def run(home, code, **env):
    full = {k: v for k, v in os.environ.items() if not k.startswith(("XDG_", "MNRH_", "AGENTMEISTER_"))}
    full.update(HOME=home, PYTHONDONTWRITEBYTECODE="1", **env)
    r = subprocess.run([sys.executable, "-c", f"import sys; sys.path.insert(0, {LIB!r})\n" + textwrap.dedent(code)],
                       env=full, capture_output=True, text=True)
    return r


class Migrate(unittest.TestCase):
    def home(self):
        home = tempfile.mkdtemp(prefix="cm-migrate-")
        for rel, text in {".config/mnrh/config": "lang=ru\n", ".config/mnrh/proxy/subscription.url": "x",
                          ".cache/mnrh/restart/ttys001": "{}", ".local/state/mnrh/lid.pid": "1",
                          ".local/state/mnrh/host-run/host-run.log": "", ".local/state/agentmeister/stray/x": ""}.items():
            path = os.path.join(home, rel)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write(text)
        return home

    def test_old_folders_are_used_until_migrated(self):
        home = self.home()
        r = run(home, "import mnrhlib; print(mnrhlib.CONFIG, mnrhlib.CACHE)")
        self.assertEqual(r.stdout.split(), [f"{home}/.config/mnrh/config", f"{home}/.cache/mnrh"])

    def test_a_folder_of_the_mnrh_utility_is_not_ours(self):
        home = tempfile.mkdtemp(prefix="cm-migrate-")
        for name in ("config", "scroll.json", "ipapi.key"):
            os.makedirs(f"{home}/.config/mnrh", exist_ok=True)
            with open(f"{home}/.config/mnrh/{name}", "w") as f:
                f.write("lang=ru\n")
        r = run(home, "import mnrhlib; print(mnrhlib.CONFIG, mnrhlib.CACHE)")
        self.assertEqual(r.stdout.split(), [f"{home}/.config/agentmeister/config", f"{home}/.cache/agentmeister"])
        os.makedirs(f"{home}/.config/mnrh/proxy")
        r = run(home, "import mnrhlib; print(mnrhlib.CONFIG)")
        self.assertEqual(r.stdout.strip(), f"{home}/.config/mnrh/config")

    def test_markers_are_the_same_everywhere(self):
        r = run(tempfile.mkdtemp(prefix="cm-migrate-"), "import mnrhlib; print(' '.join(mnrhlib.LEGACY_MARKERS))")
        markers = r.stdout.strip()
        repo = os.path.dirname(os.path.dirname(os.path.dirname(LIB)))
        for rel in ("libexec/agentmeister/cli.sh", "libexec/agentmeister/install_claude.sh",
                    "share/agentmeister/restart.zsh", "app/Sources/Agentmeister/TerminalTab.swift"):
            with open(os.path.join(repo, rel), encoding="utf-8") as f:
                self.assertIn(f"for m in {markers}; do", f.read(), rel)
        with open(os.path.join(repo, "app/Sources/Agentmeister/Backend.swift"), encoding="utf-8") as f:
            swift = f.read()
        self.assertIn("legacyMarkers = [" + ", ".join(f'"{m}"' for m in markers.split()) + "]", swift)

    def test_migrate_moves_everything_but_lid_and_flips_paths(self):
        home = self.home()
        r = run(home, """
            import migrate_dirs as m
            m.blockers = lambda: []
            sys.exit(m.main([]))
        """)
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertTrue(os.path.isfile(f"{home}/.config/agentmeister/proxy/subscription.url"))
        self.assertTrue(os.path.isfile(f"{home}/.cache/agentmeister/restart/ttys001"))
        self.assertTrue(os.path.isfile(f"{home}/.local/state/agentmeister/host-run/host-run.log"))
        self.assertTrue(os.path.isdir(f"{home}/.local/state/agentmeister/stray"))
        self.assertTrue(os.path.isfile(f"{home}/.local/state/mnrh/lid.pid"))
        self.assertFalse(os.path.exists(f"{home}/.config/mnrh"))
        r = run(home, "import mnrhlib, proxy; print(mnrhlib.CONFIG, proxy.CONF_DIR)")
        self.assertEqual(r.stdout.split(), [f"{home}/.config/agentmeister/config", f"{home}/.config/agentmeister/proxy"])

    def test_mnrh_keeps_its_files_and_a_separate_config(self):
        home = self.home()
        own = [f"{home}/.config/mnrh/ipapi.key", f"{home}/.cache/mnrh/maven/x"]
        for path in own:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write("mnrh")
        r = run(home, """
            import migrate_dirs as m
            m.blockers = lambda: []
            sys.exit(m.main([]))
        """)
        self.assertEqual(r.returncode, 0, r.stderr)
        for path in own:
            self.assertTrue(os.path.isfile(path), path)
        copy = f"{home}/.config/mnrh/config"
        self.assertFalse(os.path.islink(copy))
        with open(copy) as f:
            self.assertEqual(f.read(), "lang=ru\n")
        r = run(home, "import mnrhlib; print(mnrhlib.CONFIG)")
        self.assertEqual(r.stdout.strip(), f"{home}/.config/agentmeister/config")

    def test_leaves_mnrh_folders_alone_once_agentmeister_has_its_own(self):
        home = self.home()
        os.makedirs(f"{home}/.config/agentmeister")
        r = run(home, """
            import migrate_dirs as m
            m.blockers = lambda: []
            sys.exit(m.main([]))
        """)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(os.path.isfile(f"{home}/.config/mnrh/config"))
        self.assertTrue(os.path.isfile(f"{home}/.cache/mnrh/restart/ttys001"))

    PROFILE = """
        import json, proxy
        for kind in ({"claude": True}, {"claude": True, "strict": True}, {}):
            command = proxy.session_command(17890, sys.argv[1:] or ["true"], **kind)
            print(json.dumps(command))
    """

    def test_a_session_cannot_switch_the_folders(self):
        """Новые имена папок закрыты, пока настройки лежат в старых: их появление переключило бы agentmeister на них."""
        home = os.path.realpath(self.home())
        new = [f"{home}/.config/agentmeister", f"{home}/.local/state/agentmeister"]
        commands = [json.loads(line) for line in run(home, self.PROFILE).stdout.splitlines()]
        self.assertEqual(len(commands), 3)
        for command in commands:
            params = dict(a.split("=", 1) for a in command if a.startswith("MIHOMO_NEW"))
            self.assertEqual(list(params.values()), new)
            self.assertIn('(deny file-write* file-link (subpath (param "MIHOMO_NEW0"))', command[command.index("-p") + 1])
            self.assertIn('(deny file-write* file-link (regex #"^', command[command.index("-p") + 1])
            # 65 дала бы ошибка в профиле, 71 дает вложенная песочница
            self.assertIn(subprocess.run(command, capture_output=True, timeout=10).returncode, (0, 71))
        os.makedirs(new[0])
        self.assertNotIn("MIHOMO_NEW", run(home, self.PROFILE).stdout)

    @unittest.skipUnless(sys.platform == "darwin" and host_run.nested_sandbox_ok(), "requires the macOS sandbox")
    def test_the_sandbox_keeps_the_old_folders_in_use(self):
        """Живая проверка, запускать в обычном терминале (agentmeister host-run agentmeister-test)."""
        home = os.path.realpath(self.home())
        client = """
import os, sys
os.chdir(sys.argv[1])
attempts = {"config": lambda: os.makedirs(".config/agentmeister/proxy"), "link": lambda: os.symlink("/tmp", ".config/agentmeister"),
            "state": lambda: open(".local/state/agentmeister/x", "w"), "rename": lambda: os.rename("other", ".config/agentmeister"),
            "another case": lambda: os.mkdir(".config/AgentMeister")}
os.mkdir("other")
for name, action in attempts.items():
    try:
        action()
    except PermissionError:
        continue
    sys.exit("could " + name)
os.mkdir(".config/gh")
os.rmdir(".config/gh")
os.rmdir("other")
"""
        for line in run(home, self.PROFILE).stdout.splitlines():
            command = json.loads(line)
            command = command[:command.index("--") + 1] + [sys.executable, "-c", client, home]
            r = subprocess.run(command, capture_output=True, text=True, timeout=30)
            self.assertEqual((r.returncode, r.stderr), (0, ""))
        self.assertEqual(run(home, "import mnrhlib; print(mnrhlib.LEGACY_DIRS)").stdout.strip(), "True")

    def test_refuses_inside_a_proxy_session(self):
        home = self.home()
        r = run(home, "import migrate_dirs as m; sys.exit(m.main([]))", MNRH_PROXY="17890")
        self.assertEqual(r.returncode, 1)
        self.assertTrue(os.path.isdir(f"{home}/.config/mnrh/proxy"))

    def test_help_follows_lang(self):
        home = self.home()
        en = run(home, "import migrate_dirs as m; sys.exit(m.main(['-h']))", AGENTMEISTER_LANG="en")
        self.assertEqual(en.returncode, 0)
        self.assertIsNone(re.search("[А-Яа-яЁё]", en.stdout), en.stdout)
        self.assertIn("agentmeister migrate [--dry-run]", en.stdout)
        self.assertIn("lid.pid", en.stdout)
        ru = run(home, "import migrate_dirs as m; sys.exit(m.main(['--help']))", AGENTMEISTER_LANG="ru")
        self.assertTrue(ru.stdout.startswith("agentmeister migrate: перенести папки со старым именем mnrh"), ru.stdout)
        self.assertTrue(ru.stdout.endswith("\n\nagentmeister migrate [--dry-run]\n"), ru.stdout)

    def test_refusal_in_english(self):
        home = self.home()
        r = run(home, "import migrate_dirs as m; sys.exit(m.main([]))", MNRH_PROXY="17890", AGENTMEISTER_LANG="en")
        self.assertEqual(r.returncode, 1)
        self.assertIn("Not moving:", r.stderr)
        self.assertIsNone(re.search("[А-Яа-яЁё]", r.stdout + r.stderr), r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
