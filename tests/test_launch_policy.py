import json
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "libexec/agentmeister/lib"))
import launch_policy  # noqa: E402

CASES = json.loads((ROOT / "tests/fixtures/launch_policy.json").read_text(encoding="utf-8"))


class Policy(unittest.TestCase):
    """Те же примеры проверяет тест приложения: правило у них одно."""

    def test_decide(self):
        for case in CASES["decide"]:
            with self.subTest(case["name"]):
                args = (case["request"], case["record"], case.get("vouched", False))
                options = {"opening": case.get("opening", False), "proxy_ready": case.get("proxyReady", True),
                           "inside": case.get("inside", False)}
                if case["expect"] == "refused":
                    with self.assertRaises(launch_policy.Refused):
                        launch_policy.decide(*args, **options)
                    continue
                plan = launch_policy.decide(*args, **options)
                self.assertEqual({"proxy": plan.proxy, "strict": plan.strict, "flags": plan.flags}, case["expect"])

    def test_open_flags(self):
        for case in CASES["openFlags"]:
            with self.subTest(case["flags"]):
                if case["ok"]:
                    self.assertEqual(launch_policy.check_open_args(case["flags"]), case["flags"])
                else:
                    with self.assertRaises(launch_policy.Refused):
                        launch_policy.check_open_args(case["flags"])

    def test_changes_are_explained(self):
        plan = launch_policy.decide({"proxy": False, "flags": ["--settings", "/tmp/a b"]}, None)
        self.assertEqual(len(plan.notes), 3)
        self.assertIn("--settings '/tmp/a b'", plan.notes[-1])

    def test_codex_has_no_strictness(self):
        plan = launch_policy.decide({"kind": "codex", "proxy": False}, None)
        self.assertEqual((plan.proxy, plan.strict, len(plan.notes)), (True, False, 1))


class Client(unittest.TestCase):
    """host-run open: строгость определяет исполнитель по записи лаунчера, а не по словам клиента."""

    def client(self, inside, parents, holders, records):
        import host_run
        import restart_job
        import tempfile
        with tempfile.TemporaryDirectory() as state, patch.object(restart_job, "PROXY_STATE", state), \
                patch.object(restart_job, "TABS", os.path.join(state, "tabs")), \
                patch.object(host_run, "sandboxed", return_value=inside), \
                patch("claude_proc.ps", lambda field, pid: str(parents[pid][field == "tty"])):
            os.makedirs(os.path.join(state, "holders"))
            for pid in holders:
                open(os.path.join(state, "holders", str(pid)), "w").close()
            for tty, strict in records.items():
                restart_job.note_launch("/dev/" + tty, True, strict, ["claude"])
            return host_run.client_launch(30)

    def test_finds_the_launcher_among_the_parents(self):
        parents = {30: (20, "ttys001"), 20: (10, "ttys001"), 10: (1, "ttys001")}
        record, vouched = self.client(True, parents, [10], {"ttys001": True})
        self.assertFalse(vouched)
        self.assertTrue(record["strict"])
        self.assertFalse(self.client(True, parents, [10], {"ttys001": False})[0]["strict"])

    def test_detached_client_has_no_record(self):
        # отвязался от родителей и подставил чужой терминал: записи нет, сессия будет строгой
        parents = {30: (1, "ttys005")}
        self.assertEqual(self.client(True, parents, [10], {"ttys005": False}), (None, False))
        self.assertEqual(self.client(True, {30: (10, "??"), 10: (1, "??")}, [10], {}), (None, False))

    def test_client_outside_the_sandbox_is_trusted(self):
        self.assertEqual(self.client(False, {}, [], {}), (None, True))

    def test_kernel_knows_the_client(self):
        import socket
        import tempfile
        import host_run
        with tempfile.TemporaryDirectory(dir="/tmp") as folder:
            path = os.path.join(folder, "s")
            with socket.socket(socket.AF_UNIX) as server, socket.socket(socket.AF_UNIX) as client:
                server.bind(path)
                server.listen(1)
                client.connect(path)
                conn, _ = server.accept()
                with conn:
                    self.assertEqual(host_run.peer_pid(conn), os.getpid())
        self.assertFalse(host_run.sandboxed(1))
        self.assertEqual(host_run.peer_pid(socket.socket()), 0)


if __name__ == "__main__":
    unittest.main()
