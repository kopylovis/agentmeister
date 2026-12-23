"""agentmeister skills: сравнение копий, сломанные ссылки, заголовок, которого не прочтет Codex, и замена копии ссылкой."""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "libexec", "agentmeister", "lib"))
import skills_check as sc  # noqa: E402


class Skills(unittest.TestCase):
    def setUp(self):
        self.home = os.path.realpath(tempfile.mkdtemp(prefix="cm-skills-"))
        self.addCleanup(shutil.rmtree, self.home, True)
        for name, value in (("HOME", self.home), ("CLAUDE_HOME", os.path.join(self.home, ".claude")),
                            ("STATE_HOME", os.path.join(self.home, "state"))):
            p = patch.object(sc, name, value)
            p.start()
            self.addCleanup(p.stop)
        env = patch.dict(os.environ, {"HOME": self.home})
        env.start()
        self.addCleanup(env.stop)
        os.environ.pop("CODEX_HOME", None)
        sc.SUBCOMMANDS.clear()
        self.claude, self.codex = sc.folders("claude")[0], sc.folders("codex")[0]
        os.makedirs(self.claude)
        os.makedirs(self.codex)

    def skill(self, folder, name, body="text", description="что делает", **files):
        path = os.path.join(folder, name)
        os.makedirs(path)
        for file, text in {"SKILL.md": f"---\nname: {name}\ndescription: {description}\n---\n{body}\n", **files}.items():
            with open(os.path.join(path, file), "w", encoding="utf-8") as f:
                f.write(text)
        return path

    def by_name(self):
        return {s["name"]: s for s in sc.report()["skills"]}

    def test_states(self):
        one = self.skill(self.claude, "linked")
        os.symlink(one, os.path.join(self.codex, "linked"))
        self.skill(self.claude, "copied")
        self.skill(self.codex, "copied")
        self.skill(self.claude, "drifted", body="new", **{"run.sh": "1"})
        old = self.skill(self.codex, "drifted", body="old")
        os.utime(os.path.join(old, "SKILL.md"), (1, 1))
        self.skill(self.codex, "alone")
        os.symlink("/nonexistent/skill", os.path.join(self.codex, "gone"))
        self.skill(self.claude, "synced")
        os.makedirs(os.path.join(self.claude, "no-skill-file"))
        got = self.by_name()
        self.assertEqual({n: s["state"] for n, s in got.items()},
                         {"linked": "ok", "copied": "copies", "drifted": "differs", "alone": "single", "gone": "broken"})
        self.assertEqual((got["drifted"]["differs"], got["drifted"]["newer"]), (["SKILL.md", "run.sh"], "claude"))
        self.assertEqual([s["name"] for s in sc.attention(list(got.values()))], ["drifted", "gone"])

    def codex_installed(self, yes=True):
        """Codex в PATH: заглушка, настоящий Codex этого Mac в тест не попадает."""
        programs = os.path.join(self.home, "programs")
        os.makedirs(programs, exist_ok=True)
        if yes:
            with open(os.path.join(programs, "codex"), "w") as f:
                f.write("#!/bin/sh\n")
            os.chmod(f.name, 0o755)
        return patch.dict(os.environ, {"PATH": programs + ":/usr/bin:/bin"})

    def test_header_codex_cannot_read(self):
        self.skill(self.codex, "bad", description="правило: так и так")
        self.skill(self.codex, "quoted", description="'правило: так и так'")
        self.skill(self.codex, "link", description="см. https://example.com")
        folded = self.skill(self.codex, "folded")
        with open(os.path.join(folded, "SKILL.md"), "w") as f:
            f.write("---\nname: folded\ndescription: >\n  first line: with a colon\n  second\n---\n")
        plain = self.skill(self.codex, "plain")
        with open(os.path.join(plain, "SKILL.md"), "w") as f:
            f.write("# no header\n")
        with self.codex_installed(False):
            self.assertEqual([s["name"] for s in self.by_name().values() if s["problems"]], [])
        with self.codex_installed():
            got = self.by_name()
        self.assertEqual({n for n, s in got.items() if s["problems"]}, {"bad", "plain"})
        self.assertEqual(got["folded"]["description"], "first line: with a colon second")

    def test_codex_rules_do_not_apply_to_a_skill_only_claude_code_reads(self):
        self.skill(self.claude, "mine", description="правило: так и так")
        # у Codex своя, исправная копия: заголовок версии Claude Code ему не мешает
        self.skill(self.claude, "both", description="правило: так и так")
        self.skill(self.codex, "both", description="правило")
        with self.codex_installed():
            self.assertEqual([s["name"] for s in self.by_name().values() if s["problems"]], [])
            with patch("builtins.print") as out:
                self.assertEqual(sc.main(["link", "mine", "--from", "claude"]), 0)
            # отдали Codex: теперь это ошибка, и команда говорит о ней сразу
            self.assertIn("description", out.call_args.args[0])
            self.assertTrue(self.by_name()["mine"]["problems"])

    def test_named_scripts_and_commands_must_exist(self):
        root = os.path.join(self.home, "tool")
        os.makedirs(os.path.join(root, "bin"))
        os.makedirs(os.path.join(root, "libexec", "mytool"))
        for name, text in (("bin/mytool", "#!/bin/sh\ncase $1 in\n  status|list) ;;\nesac\n"), ("libexec/mytool/disk.py", "")):
            with open(os.path.join(root, name), "w") as f:
                f.write(text)
        os.chmod(os.path.join(root, "bin", "mytool"), 0o755)
        self.skill(self.claude, "tools", body="`mytool disk`, `mytool list` и `mytool deps`, проза mytool words\n"
                                              "```sh\n~/.claude/skills/tools/run.sh\n~/.claude/skills/tools/gone.sh\nagentmeister myproject\n"
                                              "git commit\n```", **{"run.sh": ""})
        with patch.dict(os.environ, {"PATH": os.path.join(root, "bin") + ":/usr/bin:/bin"}):
            found = self.by_name()["tools"]["problems"]
        self.assertEqual([p.split()[1] if p.startswith("нет") else p.split()[0] for p in found], ["~/.claude/skills/tools/gone.sh", "mytool"])
        self.assertIn("mytool deps", found[1])

    def test_link_replaces_the_copy_and_keeps_it(self):
        mine = self.skill(self.claude, "drifted", body="new")
        self.skill(self.codex, "drifted", body="old")
        at, target, kept = sc.link("drifted", "claude")
        self.assertEqual((at, os.path.realpath(at), target), (os.path.join(self.codex, "drifted"), mine, mine))
        with open(os.path.join(kept, "SKILL.md")) as f:
            self.assertIn("old", f.read())
        self.assertEqual(sc.link("drifted", "claude")[2], None)  # второй раз делать нечего
        self.assertEqual(self.by_name()["drifted"]["state"], "ok")
        # обратно тоже нечего: ссылка на саму себя оставила бы обоих без скилла
        self.assertEqual(sc.link("drifted", "codex")[2], None)
        self.assertTrue(os.path.isfile(os.path.join(mine, "SKILL.md")))

    def test_link_adds_a_missing_one_and_unlink_drops_a_dead_one(self):
        self.skill(self.codex, "alone")
        at, _, kept = sc.link("alone", "codex")
        self.assertEqual((at, kept), (os.path.join(self.claude, "alone"), None))
        dead = os.path.join(self.codex, "gone")
        os.symlink("/nonexistent/skill", dead)
        sc.unlink("gone")
        self.assertFalse(os.path.lexists(dead))
        for wrong in ("alone", "nothing"):
            with self.assertRaises(ValueError):
                sc.unlink(wrong)
        self.assertTrue(os.path.lexists(at))

    def test_a_failed_link_puts_the_copy_back(self):
        self.skill(self.claude, "x", body="new")
        old = self.skill(self.codex, "x", body="old")
        with patch.object(sc.os, "symlink", side_effect=OSError("no")), self.assertRaises(OSError):
            sc.link("x", "claude")
        self.assertTrue(os.path.isfile(os.path.join(old, "SKILL.md")))

    def test_names_do_not_leave_the_folder(self):
        for name in ("../x", "/etc", "..", ""):
            with self.assertRaises(ValueError):
                sc.link(name, "claude")

    def test_command_line(self):
        self.skill(self.claude, "fine")
        env = dict(os.environ, HOME=self.home, MNRH_CLAUDE_HOME=os.path.join(self.home, ".claude"), AGENTMEISTER_LANG="ru")

        def cli(*args):
            return subprocess.run([os.path.join(ROOT, "bin", "agentmeister"), "skills", *args], capture_output=True, text=True, env=env)
        self.assertEqual(cli("check").returncode, 0)
        self.assertEqual([s["name"] for s in json.loads(cli("--json").stdout)["skills"]], ["fine"])
        os.symlink("/nonexistent/skill", os.path.join(self.codex, "gone"))
        got = cli()
        self.assertEqual(got.returncode, 1)
        self.assertIn("ссылка никуда не ведет", got.stdout)
        self.assertEqual(cli("link", "fine").returncode, 2)


if __name__ == "__main__":
    unittest.main()
