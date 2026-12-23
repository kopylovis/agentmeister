"""Общие правила и скиллы закрыты для сессии через proxy, а то, куда Claude Code пишет сам, открыто."""
import os
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                "libexec", "agentmeister", "lib"))
import host_run  # noqa: E402
import mnrhlib  # noqa: E402
import proxy  # noqa: E402
import shared_rules as rules  # noqa: E402


def inside_any(path, *folders):
    return any(rules.inside(path, f) for f in folders)


class Home(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = os.path.realpath(tmp.name)
        self.addCleanup(os.chdir, os.getcwd())
        env = {k: v for k, v in os.environ.items() if k not in ("CLAUDE_CONFIG_DIR", "CODEX_HOME")}
        for p in (patch.multiple(rules, HOME=self.home, CLAUDE_HOME=self.path(".claude"), CONFIG_HOME=self.path(".config"),
                                 CACHE_HOME=self.path(".cache"), STATE_HOME=self.path(".local/state")),
                  patch.object(mnrhlib, "lang", lambda: "ru"), patch.dict(os.environ, env, clear=True)):
            p.start()
            self.addCleanup(p.stop)
        for d in (".claude/skills/synced", ".claude/agents", ".codex", ".agents/skills", "work"):
            os.makedirs(self.path(d))

    def path(self, name):
        return os.path.join(self.home, name)

    def write(self, name, text="x"):
        os.makedirs(os.path.dirname(self.path(name)), exist_ok=True)
        with open(self.path(name), "w") as f:
            f.write(text)

    def link(self, name, target):
        os.symlink(self.path(target), self.path(name))

    def linked(self):
        """Как у пользователя: правила ссылками ведут в свой репозиторий, один скилл в репозиторий проекта."""
        for name in ("rules/.git/hooks/post-merge", "rules/RULES.md", "rules/skills/git-pr/SKILL.md", "rules/README.md",
                     "lib/.git/config", "lib/skills/lib/SKILL.md", "lib/src/a.kt"):
            self.write(name)
        self.link(".claude/CLAUDE.md", "rules/RULES.md")
        self.link(".codex/AGENTS.md", "rules/RULES.md")
        self.link(".claude/skills/git-pr", "rules/skills/git-pr")
        self.link(".agents/skills/lib", "lib/skills/lib")

    def closed(self, cwd="work"):
        return [os.path.relpath(p, self.home) for p in rules.closed(self.path(cwd))[0]]


class Places(Home):
    BASE = [".claude/CLAUDE.md", ".codex/AGENTS.md", ".codex/AGENTS.override.md", ".claude/skills", ".claude/agents",
            ".claude/commands", ".claude/rules", ".claude/output-styles", ".agents/skills", ".codex/skills", ".codex/agents",
            ".codex/prompts"]

    def test_plain_files(self):
        self.write(".claude/CLAUDE.md")
        self.assertEqual(self.closed(), self.BASE)

    def test_links_close_the_whole_rules_repository_and_only_the_skill_elsewhere(self):
        self.linked()
        self.assertEqual(self.closed(), self.BASE + ["rules", "lib/skills/lib"])

    def test_session_in_the_project_keeps_its_own_skill_open(self):
        self.linked()
        self.assertEqual(self.closed("lib/src"), self.BASE + ["rules"])
        # а репозиторий правил закрыт и для сессии в нем
        self.assertEqual(self.closed("rules"), self.BASE + ["rules", "lib/skills/lib"])

    def test_a_repository_with_the_agents_home_is_not_closed_whole(self):
        os.makedirs(self.path(".git"))
        self.write("notes/RULES.md")
        self.link(".claude/CLAUDE.md", "notes/RULES.md")
        self.link(".claude/skills/all", ".")
        self.assertEqual(self.closed(), self.BASE + ["notes/RULES.md"])

    def test_linked_folders_and_skill_files(self):
        self.write("dot/skills/one/SKILL.md")
        self.write("elsewhere/SKILL.md")
        os.rmdir(self.path(".agents/skills"))
        self.link(".agents/skills", "dot/skills")
        os.makedirs(self.path(".claude/skills/two"))
        self.link(".claude/skills/two/SKILL.md", "elsewhere/SKILL.md")
        self.link(".claude/skills/dead", "gone/skill")
        self.assertEqual(self.closed(), self.BASE + ["gone/skill", "elsewhere/SKILL.md", "dot/skills"])
        keep = [os.path.relpath(p, self.home) for p in rules.closed(self.path("work"))[1]]
        self.assertEqual(keep, [".claude/skills/synced", ".claude/skills/.trash", ".codex/skills/.system"])

    def test_codex_keeps_only_its_own_system_skills(self):
        self.write("lib/.git/config")
        self.write("lib/skills/pet/SKILL.md")
        os.makedirs(self.path(".codex/skills"))
        self.link(".codex/skills/pet", "lib/skills/pet")
        shut, keep = rules.closed(self.path("work"))
        self.assertLessEqual({self.path(".codex/skills"), self.path(".codex/agents"), self.path("lib/skills/pet")}, set(shut))
        self.assertEqual([p for p in keep if inside_any(p, self.path(".codex"), self.path(".agents"))], [self.path(".codex/skills/.system")])
        self.assertNotIn(self.path(".claude/skills/.system"), keep)
        with patch.dict(os.environ, CODEX_HOME=self.path("other")):
            self.assertIn(self.path("other/skills"), rules.closed(self.path("work"))[0])

    def test_codex_gets_its_skills_folder_before_the_sandbox(self):
        for cmd, made in ((["claude"], False), (["caffeinate", "-is", "/opt/homebrew/bin/codex", "resume"], True)):
            rules.before_codex(cmd)
            self.assertEqual(os.path.isdir(self.path(".codex/skills")), made)

    def test_notice_only_inside_the_rules_repository(self):
        self.linked()
        os.chdir(self.path("work"))
        self.assertIsNone(rules.notice())
        os.chdir(self.path("rules/skills"))
        self.assertIn("только на чтение", rules.notice())


class Setup(Home):
    def test_setup_from_a_proxied_session_says_where_to_run_it(self):
        self.write("bin/claude", "#!/bin/sh\nexit 1\n")
        os.chmod(self.path("bin/claude"), 0o755)
        os.makedirs(self.path(".claude/commands"))
        os.chmod(self.path(".claude/commands"), 0o500)
        self.addCleanup(os.chmod, self.path(".claude/commands"), 0o700)
        env = {"HOME": self.home, "PATH": self.path("bin") + ":/usr/bin:/bin", "AGENTMEISTER_LANG": "ru"}
        r = subprocess.run([sys.executable, os.path.join(os.path.dirname(rules.__file__), "claude_restart.py"), "setup",
                            "--steps", "commands"], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("в обычном терминале", r.stderr)
        self.assertNotIn("Traceback", r.stderr)


class Profile(Home):
    def test_every_profile_closes_the_rules_before_the_last_lines(self):
        self.linked()
        os.chdir(self.path("work"))
        for kind in ({"claude": True}, {"claude": True, "strict": True}, {}):
            command = proxy.session_command(17890, ["true"], **kind)
            params = dict(a.split("=", 1) for a in command if a.startswith("RULES_"))
            shut = {v for k, v in params.items() if k.startswith("RULES_SHUT")}
            self.assertLessEqual({self.path("rules"), self.path(".claude/skills"), self.path(".claude/CLAUDE.md")}, shut)
            self.assertNotIn(self.path(".claude/settings.json"), shut)
            self.assertIn(self.path(".claude"), {v for k, v in params.items() if k.startswith("RULES_UP")})
            profile = command[command.index("-p") + 1]
            deny = profile.index('(deny file-write* file-link (subpath (param "RULES_SHUT0"))')
            allow = profile.index('(allow file-write* file-link (subpath (param "RULES_OPEN0"))')
            self.assertLess(deny, allow)
            # открытое не должно перекрыть запреты mihomo: они последние
            self.assertLess(allow, profile.index("MIHOMO_CONF0"))

    def test_names_that_do_not_exist_yet_are_closed_in_any_case(self):
        self.write(".codex/AGENTS.md")
        os.rmdir(self.path(".agents/skills"))
        os.rmdir(self.path(".agents"))
        missing = [".claude/CLAUDE.md", ".claude/rules", ".claude/output-styles", ".codex/AGENTS.override.md", ".agents/skills"]
        line = " ".join(rules.any_case_lines([self.path(p) for p in missing + [".codex/AGENTS.md", ".claude/skills"]]))
        found = [re.compile(r) for r in re.findall(r'\(regex #"([^"]*)"\)', line)]
        self.assertEqual(len(found), len(missing))  # у того, что уже есть, ядро знает настоящее имя

        def shut(name):
            return any(r.search(self.path(name)) for r in found)
        for name in missing + [".claude/Rules", ".claude/RULES/a.md", ".claude/rule\u017f", ".claude/output-\ufb06yles",
                               ".codex/agents.override.MD", ".Agents/s\u212aills/evil/SKILL.md"]:
            self.assertTrue(shut(name), name)
        for name in (".claude/rules2", ".claude/workflows/a", ".claude/settings.json", ".codex/config.toml", "work/rules/a"):
            self.assertFalse(shut(name), name)
        self.assertEqual(rules.any_case_lines([self.path(".claude/skills")]), [])

    @unittest.skipUnless(sys.platform == "darwin" and host_run.nested_sandbox_ok(), "requires the macOS sandbox")
    def test_the_sandbox_holds_names_in_another_case(self):
        """Живая проверка, запускать в обычном терминале (agentmeister host-run agentmeister-test)."""
        if not os.path.exists(self.path(".CLAUDE")):
            self.skipTest("the disk tells the case of names")
        client = """
import os, sys
os.chdir(sys.argv[1])
def write(p): open(p, "a").write("x")
shut = {"folder": lambda: os.mkdir(".claude/Rules"), "long s": lambda: os.mkdir(".claude/rule\u017f"),
        "styles": lambda: os.mkdir(".claude/OUTPUT-STYLES"), "file": lambda: write(".codex/agents.override.md"),
        "prompts": lambda: os.mkdir(".codex/Prompts"), "rename": lambda: os.rename("work/new", ".claude/Rules"),
        "link": lambda: os.symlink("/tmp", ".claude/Rules")}
os.mkdir("work/new")
for name, action in shut.items():
    try:
        action()
    except PermissionError:
        continue
    sys.exit("changed: " + name)
os.rmdir("work/new")
for name in (".claude/rules2", ".codex/other"):
    os.mkdir(name)
    os.rmdir(name)
"""
        os.chdir(self.path("work"))
        for kind in ({"claude": True}, {"claude": True, "strict": True}, {}):
            command = proxy.session_command(17890, [sys.executable, "-c", client, self.home], **kind)
            r = subprocess.run(command, capture_output=True, text=True, timeout=30)
            self.assertEqual((r.returncode, r.stderr), (0, ""))

    @unittest.skipUnless(sys.platform == "darwin" and host_run.nested_sandbox_ok(), "requires the macOS sandbox")
    def test_the_sandbox_holds(self):
        self.linked()
        self.write(".claude/settings.json", "{}")
        self.write("lib/skills/other/SKILL.md")
        self.write(".codex/skills/pet/SKILL.md")
        self.write(".codex/skills/.system/old/SKILL.md")
        self.write(".codex/agents/scout.toml")
        script = """
import os, sys
home = sys.argv[1]
os.chdir(home)
def write(p): open(p, "a").write("x")
def swap(p): os.symlink("/tmp", p + ".new"); os.replace(p + ".new", p)
shut = {
    "through the link": lambda: write(".claude/CLAUDE.md"), "the target": lambda: write("rules/RULES.md"),
    "the link": lambda: os.remove(".claude/CLAUDE.md"), "another link": lambda: swap(".codex/AGENTS.md"),
    "git hook": lambda: write("rules/.git/hooks/post-merge"), "a skill": lambda: write(".claude/skills/git-pr/SKILL.md"),
    "a new skill": lambda: os.mkdir(".claude/skills/evil"), "a new agent": lambda: write(".claude/agents/evil.md"),
    "a new command": lambda: os.mkdir(".claude/commands"), "the folder": lambda: os.rename(".claude/skills", "old"),
    "the parent": lambda: os.rename("rules", "rules2"), "a skill in a project": lambda: write("lib/skills/lib/SKILL.md"),
    "hard link": lambda: os.link("rules/RULES.md", "work/copy"),
    "a Codex skill": lambda: write(".codex/skills/pet/SKILL.md"), "a new Codex skill": lambda: os.mkdir(".codex/skills/evil"),
    "a Codex agent": lambda: write(".codex/agents/scout.toml"), "Codex prompts": lambda: os.mkdir(".codex/prompts"),
    "a system skill of Claude Code": lambda: os.mkdir(".claude/skills/.system"),
    "a synced skill of Codex": lambda: os.mkdir(".codex/skills/synced"),
}
for name, action in shut.items():
    try:
        action()
    except PermissionError:
        continue
    sys.exit("changed: " + name)
for path in (".claude/settings.json", ".claude/skills/synced/a", "lib/src/a.kt", "lib/skills/other/SKILL.md", "work/a"):
    write(path)
# сам Claude Code создает свою папку, если ее нет, и меняет настройки через временный файл
os.makedirs(".claude", exist_ok=True)
write(".claude/settings.json.tmp")
os.replace(".claude/settings.json.tmp", ".claude/settings.json")
os.makedirs(".claude/skills/.trash/1")
os.rename(".claude/skills/synced/a", ".claude/skills/.trash/1/a")
# Codex при запуске меняет свои скиллы целиком
import shutil
shutil.rmtree(".codex/skills/.system")
os.makedirs(".codex/skills/.system/new")
write(".codex/skills/.system/new/SKILL.md")
write(".codex/config.toml")
assert open(".claude/CLAUDE.md").read() == "x"
"""
        os.chdir(self.path("work"))
        for kind in ({"claude": True}, {}):
            command = proxy.session_command(17890, [sys.executable, "-c", script, self.home], **kind)
            r = subprocess.run(command, capture_output=True, text=True, timeout=30)
            self.assertEqual((r.returncode, r.stderr), (0, ""))
            # следующий профиль начинает с того же: рядом с закрытой ссылкой сессия успела создать свою
            subprocess.run(["rm", "-r", self.path(".claude/skills/.trash"), self.path(".codex/AGENTS.md.new")], check=True)


if __name__ == "__main__":
    unittest.main()
