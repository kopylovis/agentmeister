"""Хеш запроса разрешения на телефон (libexec/agentmeister/lib/remote_approve.py): v2 покрывает cut, title и agent,
ответ приложения старее (только hash) все еще принимается, v3 покрывает правило "больше не спрашивать"."""
import json
import os
import shutil
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "libexec", "agentmeister", "lib"))
import allow_rules  # noqa: E402
import remote_approve  # noqa: E402

# тот же вектор, что в RemoteHostTests.remoteApprovalHashMatchesTheHook
DIGEST2 = "6433f4294fe0fab22507a15267634787c429f30d229a9f61ef241f97b7a0a543"
# тот же вектор, что в RemoteOfferTests
DIGEST3 = "0f55ca8b7e2befe5a8ccdec35ce724fde75b5c31f965952f3b96d74e720bdc51"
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

    def test_vector_with_a_rule(self):
        self.assertEqual(remote_approve.digest3("0123456789abcdef", SID, "Bash", "swift build", "Сборка", "", "app", False, "Релиз",
                                                "", "session", ["Bash(swift build:*)", "Read(//private/tmp/**)"]), DIGEST3)

    def test_the_hook_takes_only_the_rule_it_offered(self):
        rules = [{"toolName": "Bash", "ruleContent": "ls:*"}]
        payload = {"tool_name": "Bash", "tool_input": {"command": "ls"}, "session_id": SID}
        want = remote_approve.request("0123456789abcdef", payload, "", lambda t, i, private: ("ls", "", False), "", "app",
                                      {"rules": rules, "destinations": ["session"]})
        shown = ("0123456789abcdef", SID, "Bash", "ls", "", "", "app")
        v1, v2 = remote_approve.digest(*shown), remote_approve.digest2(*shown, False, "", "")

        def v3(where, *texts):
            return remote_approve.digest3(*shown, False, "", "", where, list(texts))
        self.put_answer(shown[0], hash=v1, hash2=v2, hash3=v3("session", "Bash(ls:*)"))
        self.assertEqual(remote_approve.answer(shown[0], want),
                         {"decision": "allow", "grant": {"type": "addRules", "rules": rules, "behavior": "allow", "destination": "session"}})
        # другое правило, другое место, мусор: ни правила, ни простого "да", хотя hash и hash2 верны
        for bad in (v3("session", "Bash(rm:*)"), v3("localSettings", "Bash(ls:*)"), v3("session"), "", None, 5, []):
            self.put_answer(shown[0], hash=v1, hash2=v2, hash3=bad)
            self.assertIsNone(remote_approve.answer(shown[0], want), bad)
            self.assertIsNone(remote_approve.answer(shown[0], v1), bad)
        # простое "да" к тому же запросу правила не несет
        self.put_answer(shown[0], hash=v1, hash2=v2)
        self.assertEqual(remote_approve.answer(shown[0], want), {"decision": "allow"})


def suggest(*rules, destination="localSettings", type="addRules", behavior="allow"):
    made = [{"toolName": name, "ruleContent": content} if content is not None else {"toolName": name} for name, content in rules]
    return {"type": type, "rules": made, "behavior": behavior, "destination": destination}


class Offer(unittest.TestCase):
    def setUp(self):
        p = mock.patch.object(allow_rules, "managed_only", lambda: False)
        p.start()
        self.addCleanup(p.stop)

    def offer(self, *suggestions, tool="Bash"):
        got = allow_rules.offer(tool, list(suggestions))
        return got and ([allow_rules.text(r) for r in got["rules"]], got["destinations"])

    def test_project_rule_can_also_last_for_the_session(self):
        self.assertEqual(self.offer(suggest(("Bash", "swift build:*"))), (["Bash(swift build:*)"], ["session", "localSettings"]))
        # на сессию Claude Code предложил, в проект нет: шире его предложения не берем
        self.assertEqual(self.offer(suggest(("Read", "//private/tmp/**"), destination="session")),
                         (["Read(//private/tmp/**)"], ["session"]))
        self.assertEqual(self.offer(suggest(("Read", "//private/tmp/**"), destination="session"), suggest(("Bash", "git log:*"))),
                         (["Read(//private/tmp/**)", "Bash(git log:*)"], ["session"]))

    def test_only_allow_rules_for_the_session_or_the_project(self):
        rule = ("Bash", "git log:*")
        self.assertIsNone(self.offer({"type": "setMode", "mode": "acceptEdits", "destination": "session"},
                                     {"type": "addDirectories", "directories": ["/x"], "destination": "session"}))
        for other in (suggest(rule, type="replaceRules"), suggest(rule, type="removeRules"), suggest(rule, behavior="deny"),
                      suggest(rule, behavior="ask"), suggest(rule, destination="userSettings"),
                      suggest(rule, destination="projectSettings"), suggest(rule, destination=None)):
            self.assertIsNone(self.offer(other), other)
            self.assertIsNone(self.offer(suggest(("Bash", "swift build *")), other), other)  # половина не избавит от вопроса
        for other in ({"type": "setMode", "mode": "acceptEdits", "destination": "session"},
                      {"type": "addDirectories", "directories": ["/x"], "destination": "session"}):
            self.assertIsNone(self.offer(suggest(rule), other), other)

    def test_junk_is_no_offer(self):
        for junk in (None, {}, "x", [None], [5], [{}], [{"type": "addRules"}], [suggest()],
                     [{"type": "addRules", "behavior": "allow", "destination": "session", "rules": ["Bash(ls)"]}],
                     [suggest(("Bash", 5))], [suggest((None, "ls"))], [suggest(("Bash(ls", "x"))], [suggest(("", "x"))]):
            self.assertIsNone(allow_rules.offer("Bash", junk), junk)

    def test_too_broad_rules_are_not_offered(self):
        for content in (None, "", "*", ":*", " *", "swi*", "*install", "bash:*", "bash -lc:*", "sh -c \"cd:*", "/bin/zsh *", "python3:*",
                        "python3 -c print:*", "python3 *", "node -e:*", "env:*", "env A=1 bash:*", "FOO=1 bash:*", "xargs:*",
                        "timeout 30:*", "sudo:*", "sudo rm:*", "sudo -u root ls:*", "nice sudo ls:*", "swift:*", "ssh host:*",
                        "Python3 *", "python3.12 *", "/opt/homebrew/bin/python3.13 *", "'bash' *", "\\bash *", "$SHELL *", "xcrun *",
                        "xcrun swift *", "npx *", "uv run *", "uv run python *", "docker exec *", "npm *", "npm run *", "pnpm dlx *",
                        "git *", "gh *", "direnv exec . bash *", "rm *", "rm -rf build *", "rm -rf *.o"):
            self.assertIsNone(self.offer(suggest(("Bash", content))), content)
        for content in ("swift build:*", "swift build -c release:*", "git log *", "python3 -m unittest:*", "npm run test:*",
                        "time swift test:*", "A=1 make test:*", "python3 -c 'print(1)'", "bash", "ssh host uptime", "rm -rf node_modules",
                        "npm test *", "yarn build *", "go test *", "uv run pytest *", "docker compose up *", "xcrun simctl list *",
                        "git -C /x log *", "gh pr view *", "ls *.py", "make *"):
            self.assertEqual(self.offer(suggest(("Bash", content)))[0], [f"Bash({content})"])

    def test_paths_and_other_tools(self):
        home = allow_rules.HOME
        for tool, content in (("Read", None), ("Edit", None), ("Write", "**"), ("Edit", "/**"), ("Read", "//**"), ("Read", "~/**"),
                              ("Read", f"/{home}/**"), ("Read", f"/{os.path.dirname(home)}/**"), ("Read", f"/{home}/x/../**"),
                              ("WebFetch", None), ("WebFetch", "domain:*"), ("mcp__a__b", "x"), ("mcp__a", None), ("mcp__a__c", None)):
            self.assertIsNone(self.offer(suggest((tool, content)), tool="mcp__a__b" if tool.startswith("mcp") else tool), (tool, content))
        for content in ("/.claude/**", ".claude/**", "~/.claude/**", "/.Claude/settings.json", f"/{home}/.codex/**", "/.git/hooks/**"):
            self.assertIsNone(self.offer(suggest(("Edit", content), destination="session"), tool="Edit"), content)
        for tool, content in (("Read", f"/{home}/Developer/app/**"), ("Edit", "/src/**"), ("Read", "~/.claude/**"),
                              ("Edit", "/.github/**"), ("WebFetch", "domain:example.com"), ("WebSearch", None), ("mcp__a__b", None), ("Skill", "deploy")):
            self.assertIsNotNone(self.offer(suggest((tool, content)), tool=tool), (tool, content))

    def test_a_suggestion_is_taken_whole_or_not_at_all(self):
        self.assertIsNone(self.offer(suggest(("Bash", "git log:*"), ("Bash", "bash:*"))))
        self.assertIsNone(self.offer(suggest(*[("Bash", f"git log{i}:*") for i in range(6)])))
        self.assertEqual(self.offer(suggest(("Bash", "git log:*"), ("Bash", "git log:*")), suggest(("Bash", "git log:*")))[0],
                         ["Bash(git log:*)"])

    def test_the_rule_must_be_shown_as_it_is(self):
        for content in ("ls\nrm:*", "ls \u202egnp.exe", "ls\u200b x", "ls " + "я" * 200):
            self.assertIsNone(self.offer(suggest(("Bash", content))), content)
        self.assertIsNone(allow_rules.offer("Bash", [suggest(("Bash", "deploy --token abc"))], lambda shown: "token" not in shown))

    def test_managed_rules_only(self):
        with mock.patch.object(allow_rules, "managed_only", lambda: True):
            self.assertIsNone(self.offer(suggest(("Bash", "git log:*"))))


class ManagedOnly(unittest.TestCase):
    def test_reads_the_managed_file(self):
        import claude_settings
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "managed.json")
            with mock.patch.object(claude_settings, "MANAGED", path):
                self.assertFalse(allow_rules.managed_only())
                for text, only in (('{"allowManagedPermissionRulesOnly": true}', True), ("{}", False), ("{", True)):
                    with open(path, "w") as f:
                        f.write(text)
                    self.assertIs(allow_rules.managed_only(), only, text)


if __name__ == "__main__":
    unittest.main()
