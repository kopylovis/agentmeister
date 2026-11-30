import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec/agentmeister/lib"))
import agy_hook

SID = "30af8db7-e595-422b-862f-9b02e259e781"


def agy(event, **extra):
    """Вход хука в том виде, в каком его шлет agy 1.5.20 (снят вживую)."""
    return dict({"conversationId": SID, "cwd": "/tmp/proj", "hookEventName": event, "lastUserInput": "привет",
                 "modelName": "gemini-4-hydrogen-high", "workspacePaths": ["/tmp/proj"]}, **extra)


def run(name, payload, hook_out=None):
    """agy_hook.main с подмененным хуком agentmeister. Возвращает (stdout, что получил хук)."""
    got = []

    def fake(hook, claude):
        got.append((hook, claude))
        return hook_out

    out = io.StringIO()
    with patch.object(agy_hook, "run_hook", fake), patch("sys.stdin", io.StringIO(json.dumps(payload))), \
            patch("sys.stdout", out):
        agy_hook.main([name])
    return out.getvalue(), got


class Mapping(unittest.TestCase):
    def test_turn_start_is_the_first_invocation_only(self):
        _, got = run("humanize-hook", agy("PreInvocation", invocationNum=0, initialNumSteps=1))
        self.assertEqual(got[0][1]["hook_event_name"], "UserPromptSubmit")
        self.assertEqual(got[0][1]["prompt"], "привет")
        self.assertEqual(got[0][1]["session_id"], SID)
        _, got = run("humanize-hook", agy("PreInvocation", invocationNum=1, initialNumSteps=4))
        self.assertEqual(got, [])

    def test_tools_get_claude_names(self):
        _, got = run("guard-hook", agy("PreToolUse", toolCall={"name": "run_command", "args": {"CommandLine": "ls -la"}}))
        self.assertEqual((got[0][1]["tool_name"], got[0][1]["tool_input"]), ("Bash", {"command": "ls -la"}))
        self.assertEqual(got[0][1]["permission_mode"], "default")
        _, got = run("guard-hook", agy("PreToolUse", toolCall={"name": "write_file",
                                                               "args": {"Path": "/tmp/.env", "Content": "A=1"}}))
        self.assertEqual((got[0][1]["tool_name"], got[0][1]["tool_input"]),
                         ("Write", {"file_path": "/tmp/.env", "content": "A=1"}))
        _, got = run("guard-hook", agy("PreToolUse", toolCall={"name": "browser_click_element", "args": {}}))
        self.assertEqual(got, [])

    def test_stop_takes_the_reply_from_the_transcript(self):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
            for step in ({"source": "USER_EXPLICIT", "type": "USER_INPUT", "content": "hi"},
                         {"source": "MODEL", "type": "PLANNER_RESPONSE", "content": "первый"},
                         {"source": "MODEL", "type": "GENERIC", "status": "ERROR", "error": "x"},
                         {"source": "MODEL", "type": "PLANNER_RESPONSE", "content": "последний ответ"}):
                f.write(json.dumps(step, ensure_ascii=False) + "\n")
        try:
            _, got = run("humanize-hook", agy("Stop", transcriptPath=f.name, continuationActive=False))
        finally:
            os.unlink(f.name)
        self.assertEqual(got[0][1]["last_assistant_message"], "последний ответ")

    def test_events_the_hook_is_not_for_are_ignored(self):
        _, got = run("translate-hook", agy("Stop"))
        self.assertEqual(got, [])

    def test_bad_session_id_is_ignored(self):
        _, got = run("humanize-hook", dict(agy("SessionStart"), conversationId="not-a-uuid"))
        self.assertEqual(got, [])


class Answers(unittest.TestCase):
    def test_context_becomes_a_system_message(self):
        out, _ = run("humanize-hook", agy("SessionStart"),
                     {"hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext": "правила"}})
        self.assertEqual(json.loads(out), {"injectSteps": [{"systemMessage": {"systemMessage": "правила"}}]})

    def test_guard_deny_and_ask_pass_through(self):
        for decision in ("deny", "ask"):
            out, _ = run("guard-hook", agy("PreToolUse", toolCall={"name": "run_command", "args": {"CommandLine": "x"}}),
                         {"hookSpecificOutput": {"permissionDecision": decision, "permissionDecisionReason": "why"}})
            self.assertEqual(json.loads(out), {"decision": decision, "reason": "why"})

    def test_no_opinion_prints_nothing(self):
        # agy читает {} и {"decision": ""} как запрет, а пустой вывод как "без мнения"
        call = agy("PreToolUse", toolCall={"name": "run_command", "args": {"CommandLine": "ls"}})
        for hook_out in (None, {}, {"hookSpecificOutput": {"permissionDecision": "allow"}},
                         {"hookSpecificOutput": {"permissionDecision": ""}}, "garbage"):
            with self.subTest(hook_out=hook_out):
                out, _ = run("guard-hook", call, hook_out)
                self.assertEqual(out, "")
        out, _ = run("humanize-hook", agy("SessionStart"), {"hookSpecificOutput": {"additionalContext": "  "}})
        self.assertEqual(out, "")

    def test_a_crash_prints_nothing(self):
        def boom(*_):
            raise RuntimeError("boom")

        out = io.StringIO()
        payload = agy("PreToolUse", toolCall={"name": "run_command", "args": {"CommandLine": "ls"}})
        with patch.object(agy_hook, "run_hook", boom), patch("sys.stdin", io.StringIO(json.dumps(payload))), \
                patch("sys.stdout", out):
            self.assertEqual(agy_hook.main(["guard-hook"]), 0)
        self.assertEqual(out.getvalue(), "")

    def test_stop_block_continues_the_turn(self):
        out, _ = run("humanize-hook", agy("Stop"), {"decision": "block", "reason": "еще"})
        self.assertEqual(json.loads(out), {"decision": "continue", "reason": "еще"})


class Setup(unittest.TestCase):
    def setUp(self):
        import agy_harness
        self.h = agy_harness
        self.tmp = tempfile.TemporaryDirectory()
        root = self.tmp.name
        os.makedirs(f"{root}/config")
        os.makedirs(f"{root}/antigravity-cli")
        self.patch = patch.multiple(agy_harness, HOOKS_FILE=f"{root}/config/hooks.json",
                                    MCP_FILE=f"{root}/config/mcp_config.json",
                                    SETTINGS_FILE=f"{root}/antigravity-cli/settings.json")
        self.patch.start()
        Path(f"{root}/config/hooks.json").write_text(json.dumps({"mine": {"Stop": [{"command": "echo hi"}]}}))
        Path(f"{root}/config/mcp_config.json").write_text("")
        Path(f"{root}/antigravity-cli/settings.json").write_text(json.dumps({"trustedWorkspaces": ["/x"]}))

    def tearDown(self):
        self.patch.stop()
        self.tmp.cleanup()

    def read(self, path):
        return json.loads(Path(path).read_text())

    def test_setup_and_remove_keep_foreign_entries(self):
        with patch.object(self.h, "promptsill_path", return_value="/bin/true"), patch("sys.stdout", io.StringIO()):
            self.h.setup([])
            hooks = self.read(self.h.HOOKS_FILE)
            self.assertEqual(sorted(hooks), ["agentmeister-guard", "agentmeister-humanize", "agentmeister-notify",
                                             "agentmeister-translate", "mine"])
            guard = hooks["agentmeister-guard"]["PreToolUse"][0]
            self.assertEqual(guard["matcher"], "run_command|read_file|edit_file|write_file")
            self.assertIn("agy-hook guard-hook", guard["hooks"][0]["command"])
            self.assertEqual(self.read(self.h.MCP_FILE)["mcpServers"]["agentmeister"]["args"], ["--harness", "agy", "mcp"])
            self.assertIn("--harness agy statusline", self.read(self.h.SETTINGS_FILE)["statusLine"]["command"])
            self.h.setup(["--remove"])
        self.assertEqual(self.read(self.h.HOOKS_FILE), {"mine": {"Stop": [{"command": "echo hi"}]}})
        self.assertEqual(self.read(self.h.MCP_FILE), {"mcpServers": {}})
        self.assertEqual(self.read(self.h.SETTINGS_FILE), {"trustedWorkspaces": ["/x"]})

    def test_foreign_status_line_and_hook_names_stay(self):
        Path(self.h.SETTINGS_FILE).write_text(json.dumps({"statusLine": {"type": "command", "command": "my.sh"}}))
        Path(self.h.HOOKS_FILE).write_text(json.dumps({"agentmeister-guard": {"Stop": [{"command": "custom.sh"}]}}))
        with patch.object(self.h, "promptsill_path", return_value="/bin/true"), patch("sys.stdout", io.StringIO()), \
                patch("sys.stderr", io.StringIO()):
            self.h.setup([])
        self.assertEqual(self.read(self.h.SETTINGS_FILE)["statusLine"]["command"], "my.sh")
        self.assertEqual(self.read(self.h.HOOKS_FILE)["agentmeister-guard"], {"Stop": [{"command": "custom.sh"}]})


if __name__ == "__main__":
    unittest.main()
