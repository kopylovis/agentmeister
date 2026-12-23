import json
import os
import plistlib
import shlex
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                "libexec", "agentmeister", "lib"))
import doctor  # noqa: E402
import proxy_shield as shield  # noqa: E402

# pfctl понарошку: правила, включенность и счетчик лежат файлами в $FAKE, каждый вызов пишется в calls
PFCTL = """#!/bin/sh
echo "$*" >> "$FAKE/calls"
case "$*" in
  *"-f -") [ -e "$FAKE/reject" ] && exit 1; cat > "$FAKE/rules" ;;
  *"-vvs rules") [ -e "$FAKE/rules" ] || exit 0
    echo "@0 pass out quick on utun0 from any to <agentmeister_claude:4> no state"
    echo "  [ Evaluations: 9         Packets: 900       Bytes: 0           States: 0     ]"
    echo "@1 block return out quick from any to <agentmeister_claude:4>"
    echo "  [ Evaluations: 9         Packets: $(cat "$FAKE/packets")         Bytes: 0           States: 0     ]" ;;
  *"-s rules") grep '^block' "$FAKE/rules" 2>/dev/null ;;
  "-s info") [ -e "$FAKE/enabled" ] && echo "Status: Enabled for 0 days" || echo "Status: Disabled" ;;
  "-E") touch "$FAKE/enabled"; echo "pf enabled" >&2; echo "Token : 1234567890" >&2 ;;
esac
exit 0
"""
NC = """#!/bin/sh
echo "$*" >> "$FAKE/nc"
[ -e "$FAKE/leaks" ] || echo $(($(cat "$FAKE/packets") + 1)) > "$FAKE/packets"
exit 1
"""


class RootScript(unittest.TestCase):
    """Скрипт, который launchd запускает от root, с подставными системными командами."""

    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.dir = d.name
        self.bin = os.path.join(d.name, "bin")
        os.mkdir(self.bin)
        self.state, self.token = os.path.join(d.name, "state.json"), os.path.join(d.name, "token")
        self.put("packets", "7")
        for name, text in {"pfctl": PFCTL, "nc": NC, "ifconfig": "#!/bin/sh\necho lo0 utun3 en5 en0\n",
                           "ipconfig": '#!/bin/sh\n[ "$2" = en0 ] && echo 192.168.1.5\n',
                           "route": "#!/bin/sh\nexit 0\n"}.items():
            self.put(f"bin/{name}", text)
            os.chmod(os.path.join(self.bin, name), 0o755)

    def put(self, name, text=""):
        with open(os.path.join(self.dir, name), "w") as f:
            f.write(text)

    def get(self, name):
        with open(os.path.join(self.dir, name)) as f:
            return f.read()

    def run_script(self):
        text = shield.script(path=f"{self.bin}:/usr/bin:/bin", state=self.state, token=self.token)
        r = subprocess.run(["/bin/sh", "-c", text], env={"FAKE": self.dir}, capture_output=True, text=True, timeout=20)
        self.assertEqual(r.stderr, "")
        return r.returncode, json.loads(self.get("state.json"))

    def test_first_run_loads_rules_enables_pf_and_proves_the_block(self):
        code, state = self.run_script()
        self.assertEqual(code, 0)
        self.assertEqual((state["loaded"], state["enabled"], state["probe"]), (True, True, "blocked"))
        self.assertEqual(self.get("rules"), shield.rules())
        self.assertEqual(self.get("token").strip(), "1234567890")
        # проба мимо туннеля и только на адрес для документации, не на серверы Anthropic
        self.assertEqual(self.get("nc").split(), ["-z", "-n", "-b", "en0", "-G", "1", "-w", "1", shield.PROBE, "443"])
        calls = self.get("calls")
        for net in shield.NETS:
            self.assertIn(f"-k {net}", calls)

    def test_next_run_keeps_one_pf_reference_and_connections(self):
        self.run_script()
        self.put("calls")
        code, _ = self.run_script()
        self.assertEqual(code, 0)
        calls = self.get("calls").splitlines()
        self.assertNotIn("-E", calls)
        self.assertFalse([c for c in calls if c.startswith("-k")])

    def test_pf_turned_off_by_another_program_is_turned_on_again(self):
        self.run_script()
        os.remove(os.path.join(self.dir, "enabled"))
        self.assertEqual(self.run_script()[1]["enabled"], True)

    def test_packet_that_got_through_is_reported(self):
        self.put("leaks")
        self.assertEqual(self.run_script()[1]["probe"], "open")

    def test_without_network_there_is_nothing_to_probe(self):
        self.put("bin/ipconfig", "#!/bin/sh\nexit 1\n")
        self.assertEqual(self.run_script()[1]["probe"], "offline")

    def test_rejected_rules_fail(self):
        self.put("reject")
        code, state = self.run_script()
        self.assertNotEqual(code, 0)
        self.assertEqual(state["loaded"], False)


class Rules(unittest.TestCase):
    def test_pass_only_on_tunnels_without_state_then_block(self):
        table, allow, block = shield.rules().splitlines()
        for net in ("160.79.104.0/23", "153.61.224.0/22", "2607:6bc0::/48"):
            self.assertIn(net, table)
        self.assertIn("utun0", allow)
        self.assertNotIn("en0", allow)
        self.assertTrue(allow.endswith("no state"))
        self.assertEqual(block, "block return out quick to <agentmeister_claude>")

    def test_pf_parses_the_rules(self):
        # -n только разбирает правила, в ядро ничего не попадает
        r = subprocess.run(["/sbin/pfctl", "-n", "-a", shield.ANCHOR, "-f", "-"], input=shield.rules(),
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)


class Install(unittest.TestCase):
    """Текст для root здесь только разбирается, ничего из него не выполняется."""

    def test_root_text_is_valid_shell_and_carries_the_files_inline(self):
        for on in (True, False):
            text = shield.root_script(on)
            self.assertEqual(subprocess.run(["/bin/sh", "-n"], input=text, text=True).returncode, 0)
            self.assertNotIn("/tmp", text)
            self.assertNotIn(os.path.expanduser("~"), text)
        self.assertEqual(plistlib.loads(shield.plist().encode())["ProgramArguments"], [shield.SCRIPT])

    def test_sudo_in_terminal_and_password_window_in_app(self):
        self.assertEqual(shield.root_command(True, gui=False)[:3], ["sudo", "/bin/sh", "-c"])
        cmd = shield.root_command(False, gui=True)
        self.assertEqual(cmd[:2], ["/usr/bin/osascript", "-e"])
        self.assertIn("with administrator privileges", cmd[2])
        # строка AppleScript возвращает ту же команду, что ушла бы в sudo
        literal = cmd[2].split("do shell script ", 1)[1].split(" with prompt ", 1)[0]
        line = literal[1:-1].replace('\\"', '"').replace("\\\\", "\\")
        self.assertEqual(shlex.split(line), ["/bin/sh", "-c", shield.root_script(False)])

    def test_proxied_session_cannot_switch_it(self):
        with mock.patch.object(shield.subprocess, "run") as run, mock.patch("sys.stderr"):
            self.assertEqual(shield.main(["off"], sandboxed=True), 1)
            self.assertEqual(shield.main(["maybe"]), 2)
        run.assert_not_called()


class Status(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        for name in ("SCRIPT", "PLIST", "STATE"):
            p = mock.patch.object(shield, name, os.path.join(d.name, name))
            p.start()
            self.addCleanup(p.stop)

    def install(self, **state):
        state = dict({"time": 1000, "loaded": True, "enabled": True, "probe": "blocked"}, **state)
        for path, text in ((shield.SCRIPT, shield.script()), (shield.PLIST, shield.plist()),
                           (shield.STATE, json.dumps(state))):
            with open(path, "w") as f:
                f.write(text)

    def test_off(self):
        self.assertEqual(shield.status(), {"on": False, "ok": False, "problem": None, "time": None})
        self.assertEqual(doctor.check_shield(), [])

    def test_problems(self):
        for state, now, problem in (({}, 1030, None), ({"probe": "offline"}, 1030, None),
                                    ({}, 1000 + shield.STALE + 1, "stale"), ({"enabled": False}, 1030, "off"),
                                    ({"loaded": False}, 1030, "off"), ({"probe": "open"}, 1030, "open")):
            self.install(**state)
            info = shield.status(now=now)
            self.assertEqual((info["on"], info["ok"], info["problem"]), (True, problem is None, problem))
            self.assertTrue(shield.describe(info))

    def test_json_for_the_app(self):
        with mock.patch("builtins.print") as out:
            self.assertEqual(shield.main(["--json"]), 0)
        self.assertEqual(json.loads(out.call_args.args[0]), shield.status())

    def test_script_from_another_version(self):
        self.install()
        with open(shield.SCRIPT, "a") as f:
            f.write("# old\n")
        self.assertEqual(shield.status(now=1030)["problem"], "outdated")
        level, _, fix = doctor.check_shield()[0]
        self.assertEqual((level, fix), ("warn", ["proxy", "shield", "on", "--gui"]))


if __name__ == "__main__":
    unittest.main()
