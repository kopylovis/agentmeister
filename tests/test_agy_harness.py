import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

CLI = Path(__file__).resolve().parents[1] / "bin/agentmeister"


class AntigravityLaunch(unittest.TestCase):
    def test_launch_preserves_cwd_arguments_and_exit_code(self):
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp) / "project folder"
            project.mkdir()
            agy = Path(tmp) / "agy"
            agy.write_text(f"#!{sys.executable}\n"
                           "import json, os, sys\n"
                           "print(json.dumps([os.getcwd(), sys.argv[1:], os.getenv('HTTPS_PROXY')]))\n"
                           "sys.exit(7)\n")
            agy.chmod(0o755)
            env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"],
                       XDG_CONFIG_HOME=tmp, HTTPS_PROXY="http://localhost:1")
            flags = ["--prompt-interactive", "one prompt with spaces"]
            args = [CLI, "--harness", "agy", project, "-n", "-d", "--new", "--", *flags]
            result = subprocess.run(args, env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 7, result.stderr)
            self.assertEqual(json.loads(result.stdout), [str(project.resolve()), flags, None])

            args[5] = "-x"
            result = subprocess.run(args, env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertNotIn(str(project.resolve()), result.stdout)
