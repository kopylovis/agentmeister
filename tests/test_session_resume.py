"""agentmeister sessions resume идет обычным запуском: сеть, proxy и строгий режим решает cli.sh."""
import os
import pty
import select
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from unittest.mock import patch

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "libexec", "agentmeister", "lib"))
import claude_sessions as cs  # noqa: E402

SID = "21111111-2222-3333-4444-555555555555"


class Started(Exception):
    pass


class Resume(unittest.TestCase):
    def command(self, session, *args):
        """Что запустит agentmeister sessions resume <id> <args>."""
        with patch.object(cs, "lookup", return_value=session), patch.object(sys, "argv", ["sessions", "resume", SID, *args]), \
                patch.object(cs.os, "execv", side_effect=Started) as execv, patch("builtins.print"):
            with self.assertRaises(Started):
                cs.main()
        program, argv = execv.call_args.args
        self.assertEqual((program, argv[0]), (cs.LOCAL_CLI, cs.LOCAL_CLI))
        return argv[1:]

    def test_goes_through_the_usual_start(self):
        s = {"id": SID, "cwd": "/tmp", "title": "t", "running": None}
        self.assertEqual(self.command(s), ["/tmp", "-k", "--", "--resume", SID])
        self.assertEqual(self.command(s, "-n"), ["/tmp", "-n", "--", "--resume", SID])
        self.assertEqual(self.command(s, "--normal", "-x", "--strict"), ["/tmp", "-n", "-x", "--strict", "--", "--resume", SID])

    def test_recorded_folder_is_never_a_flag(self):
        with tempfile.TemporaryDirectory() as tmp:
            os.mkdir(os.path.join(tmp, "-d"))
            was = os.getcwd()
            os.chdir(tmp)
            try:
                got = self.command({"id": SID, "cwd": "-d", "title": "", "running": None})
            finally:
                os.chdir(was)
        self.assertEqual(os.path.basename(got[0]), "-d")
        self.assertTrue(os.path.isabs(got[0]))

    def test_open_session_and_missing_folder_do_not_start(self):
        for s in ({"id": SID, "cwd": "/tmp", "title": "", "running": 42},
                  {"id": SID, "cwd": "/no/such/folder", "title": "", "running": None}):
            with patch.object(cs.os, "execv") as execv, self.assertRaises(SystemExit):
                cs.resume(s, "normal")
            execv.assert_not_called()


class Hints(unittest.TestCase):
    """Подсказки вернуться к сессии дают ту же команду: claude --resume ушел бы мимо proxy, и только из ее папки."""

    def test_fresh_note_and_refused_restore(self):
        import claude_live
        import claude_open
        import claude_restart
        import launch_policy
        with patch.object(claude_open, "trusted", return_value=True), \
                patch.object(claude_live, "launch_plan", side_effect=launch_policy.Refused):
            text, bad = claude_live.reopen({"sid": SID, "cwd": "/tmp"})
        self.assertTrue(bad)
        for text in (text, claude_restart.notice_text({"kind": "fresh", "title": "t", "old_sid": SID})):
            self.assertIn(f"agentmeister sessions resume {SID}", text)
            self.assertNotIn("claude --resume", text)


class Launch(unittest.TestCase):
    """cli.sh в псевдотерминале, вместо вопросов, proxy и Claude Code заглушки."""

    def setUp(self):
        self.home = os.path.realpath(tempfile.mkdtemp(prefix="cm-resume-"))
        self.addCleanup(shutil.rmtree, self.home, True)
        lib = os.path.join(self.home, "libexec", "lib")
        os.makedirs(lib)
        shutil.copy(os.path.join(ROOT, "libexec", "agentmeister", "cli.sh"), os.path.dirname(lib))
        for name, code in (
                ("setup_steps.py", ""), ("claude_lid.py", ""),
                ("open_flow.py", """\
                    import os, sys
                    sys.path.insert(0, os.environ["REAL_LIB"])
                    import open_flow
                    from unittest.mock import patch
                    def flow(screen, dir, ask_session, mode, net):
                        print("ASKED", ask_session, mode, net, file=sys.stderr)
                        return {"dir": dir, "sid": "new", "mode": mode, "net": os.environ["ANSWER"]}
                    with patch.object(open_flow, "flow", flow), patch.object(open_flow, "Screen"):
                        sys.exit(open_flow.main())
                    """),
                ("proxy.py", """\
                    import os, sys
                    if sys.argv[1] == "run":
                        print("PROXY", *sys.argv[2:])
                    """)):
            with open(os.path.join(lib, name), "w") as f:
                f.write(textwrap.dedent(code))
        self.agent = os.path.join(self.home, "agent")
        with open(self.agent, "w") as f:
            f.write('#!/bin/sh\necho "DIRECT $*"\n')
        os.chmod(self.agent, 0o755)

    def run_cli(self, *args, answer="direct"):
        env = {k: v for k, v in os.environ.items() if not k.startswith(("XDG_", "AGENTMEISTER_", "MNRH_"))}
        env.update(HOME=self.home, MNRH_CLAUDE_BIN=self.agent, ANSWER=answer, PYTHONDONTWRITEBYTECODE="1",
                   REAL_LIB=os.path.join(ROOT, "libexec", "agentmeister", "lib"), AGENTMEISTER_LANG="en")
        master, slave = pty.openpty()
        try:
            p = subprocess.Popen(["/bin/bash", os.path.join(self.home, "libexec", "cli.sh"), *args],
                                 stdin=slave, stdout=slave, stderr=slave, env=env)
            os.close(slave)
            out = b""
            while select.select([master], [], [], 30)[0]:
                try:
                    chunk = os.read(master, 65536)
                except OSError:
                    break
                if not chunk:
                    break
                out += chunk
            p.wait(30)
        finally:
            os.close(master)
        return [line for line in out.decode("utf-8", "replace").replace("\r", "").split("\n") if line]

    def resumed(self, folder, *route):
        with patch.object(cs.os, "execv", side_effect=Started) as execv, patch("builtins.print"), \
                self.assertRaises(Started):
            cs.resume({"id": SID, "cwd": folder, "title": "", "running": None}, "normal", route)
        return execv.call_args.args[1][1:]

    def test_network_is_asked_and_the_answer_is_used(self):
        lines = self.run_cli(*self.resumed(self.home), answer="vps")
        self.assertIn("ASKED False normal None", lines)
        self.assertEqual(lines[-1], f"PROXY --claude -- {self.agent} --resume {SID}")
        self.assertEqual(self.run_cli(*self.resumed(self.home))[-1], f"DIRECT --resume {SID}")

    def test_route_flags_skip_the_question(self):
        lines = self.run_cli(*self.resumed(self.home, "-x", "--strict"))
        self.assertFalse([line for line in lines if line.startswith("ASKED")])
        self.assertEqual(lines[-1], f"PROXY --claude --strict -- {self.agent} --resume {SID}")

    def test_folder_name_cannot_answer_the_network_question(self):
        # папку выбирает переписка, а ее может написать и сессия в песочнице
        folder = os.path.join(self.home, "a\nnew\nnormal\ndirect")
        os.makedirs(folder)
        os.makedirs(os.path.join(self.home, "a"), exist_ok=True)
        lines = self.run_cli(*self.resumed(folder), answer="vps")
        self.assertEqual(lines[-1], f"PROXY --claude -- {self.agent} --resume {SID}")


if __name__ == "__main__":
    unittest.main()
