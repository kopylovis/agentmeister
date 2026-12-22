"""Хеш запроса разрешения на телефон (libexec/agentmeister/lib/remote_approve.py): v2 покрывает cut, title и agent,
ответ приложения старее (только hash) все еще принимается."""
import json
import os
import shutil
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "libexec", "agentmeister", "lib"))
import remote_approve  # noqa: E402

# тот же вектор, что в RemoteHostTests.remoteApprovalHashMatchesTheHook
DIGEST2 = "6433f4294fe0fab22507a15267634787c429f30d229a9f61ef241f97b7a0a543"
SID = "11111111-2222-3333-4444-555555555555"


class Digest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir, True)
        for name, path in (("REQ_DIR", "req"), ("ANSWERS_DIR", "ans")):
            p = mock.patch.object(remote_approve, name, os.path.join(self.dir, path))
            p.start()
            self.addCleanup(p.stop)
        os.makedirs(remote_approve.ANSWERS_DIR)

    def test_vector(self):
        self.assertEqual(remote_approve.digest2("0123456789abcdef", SID, "Bash", "rm -rf build", "Remove build", "", "app",
                                                True, "Релиз", "agent"), DIGEST2)

    def put_answer(self, rid, **obj):
        with open(os.path.join(remote_approve.ANSWERS_DIR, f"{rid}.json"), "w") as f:
            json.dump(dict(decision="allow", **obj), f)

    def request(self, title="Сессия"):
        payload = {"tool_name": "Bash", "tool_input": {"command": "ls"}, "session_id": SID, "agent_type": "main"}
        want = remote_approve.request("0123456789abcdef", payload, title, lambda t, i, private: ("ls", "List", False), "", "app")
        with open(os.path.join(remote_approve.REQ_DIR, "0123456789abcdef.json")) as f:
            return want, json.load(f)

    def test_answer_checks_v2_when_the_app_sends_it(self):
        want, r = self.request()
        v1 = remote_approve.digest(r["rid"], r["sid"], r["tool"], r["text"], r["note"], r["warning"], r["project"])
        v2 = remote_approve.digest2(r["rid"], r["sid"], r["tool"], r["text"], r["note"], r["warning"], r["project"],
                                    r["cut"], r["title"], r["agent"])
        self.put_answer(r["rid"], hash=v1, hash2=v2)
        self.assertEqual(remote_approve.answer(r["rid"], want)["decision"], "allow")
        # приложение показало другое название: v1 совпал бы, v2 нет
        forged = remote_approve.digest2(r["rid"], r["sid"], r["tool"], r["text"], r["note"], r["warning"], r["project"],
                                        r["cut"], "Релиз", r["agent"])
        self.put_answer(r["rid"], hash=v1, hash2=forged)
        self.assertIsNone(remote_approve.answer(r["rid"], want))

    def test_answer_of_an_older_app_and_of_host_run(self):
        want, r = self.request()
        v1 = remote_approve.digest(r["rid"], r["sid"], r["tool"], r["text"], r["note"], r["warning"], r["project"])
        self.put_answer(r["rid"], hash=v1)
        self.assertEqual(remote_approve.answer(r["rid"], want)["decision"], "allow")
        self.assertEqual(remote_approve.answer(r["rid"], v1)["decision"], "allow")  # host_run передает строку v1
        self.put_answer(r["rid"], hash="0" * 64)
        self.assertIsNone(remote_approve.answer(r["rid"], want))


if __name__ == "__main__":
    unittest.main()
