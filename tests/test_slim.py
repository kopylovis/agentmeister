import contextlib
import errno
import io
import json
import os
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                "libexec", "agentmeister", "lib"))
import claude_restart  # noqa: E402
import claude_slim as slim  # noqa: E402
import session_slim  # noqa: E402
import session_store  # noqa: E402


class Race(unittest.TestCase):
    def test_lines_added_after_scan_stop_the_rewrite(self):
        folder = tempfile.mkdtemp()
        src, dst = os.path.join(folder, "s.jsonl"), os.path.join(folder, "out")
        with open(src, "w") as f:
            f.write('{"type":"user"}\n{"type":"assistant"}\n')
        info = slim.scan(src)
        with open(src, "a") as f:
            f.write('{"type":"user"}\n')
        prot = {"flags": [True] * len(info)}
        with self.assertRaises(slim.SlimError):
            slim.write_slim(src, dst, info, prot)


def line(o):
    return json.dumps(o, separators=(",", ":")) + "\n"


class Undo(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.folder, True)
        self.saved = slim.BACKUPS
        slim.BACKUPS = os.path.join(self.folder, "backups")
        self.addCleanup(setattr, slim, "BACKUPS", self.saved)
        self.path = os.path.join(self.folder, "11111111-2222-3333-4444-555555555555.jsonl")
        self.sid = "11111111-2222-3333-4444-555555555555"
        cwd = "/Users/x/proj"
        lines = [{"type": "user", "uuid": "u1", "cwd": cwd, "message": {"content": "x" * 20000}},
                 {"type": "system", "subtype": "compact_boundary", "uuid": "b1", "cwd": cwd},
                 {"type": "user", "uuid": "u2", "parentUuid": "b1", "cwd": cwd, "message": {"content": "y" * 20000}},
                 {"type": "system", "subtype": "compact_boundary", "uuid": "b2", "cwd": cwd},
                 {"type": "user", "uuid": "u3", "parentUuid": "b2", "cwd": cwd, "message": {"content": "hi"}}]
        with open(self.path, "w") as f:
            f.writelines(line(o) for o in lines)
        with open(self.path, "rb") as f:
            self.original = f.read()
        stats = slim.apply(self.path, self.sid)
        self.assertTrue(stats["changed"])
        with open(self.path, "rb") as f:
            self.slimmed = f.read()

    def test_appended_lines_survive_undo(self):
        extra = line({"type": "assistant", "uuid": "a1", "cwd": "/Users/x/proj"}).encode()
        with open(self.path, "ab") as f:
            f.write(extra)
        self.assertEqual(slim.undo(self.path, self.sid), len(extra))
        with open(self.path, "rb") as f:
            self.assertEqual(f.read(), self.original + extra)
        self.assertEqual(slim.backups_of(self.sid), [])

    def test_undo_works_for_each_compaction_in_turn(self):
        added = "".join(line(o) for o in (
            {"type": "user", "uuid": "u4", "parentUuid": "u3", "cwd": "/Users/x/proj", "message": {"content": "z" * 20000}},
            {"type": "system", "subtype": "compact_boundary", "uuid": "b3", "cwd": "/Users/x/proj"},
            {"type": "user", "uuid": "u5", "parentUuid": "b3", "cwd": "/Users/x/proj", "message": {"content": "hi"}})).encode()
        with open(self.path, "ab") as f:
            f.write(added)
        with patch.object(slim.time, "strftime", return_value="29991231-000000"):  # вторая копия новее первой
            self.assertTrue(slim.apply(self.path, self.sid)["changed"])
        self.assertEqual(len(slim.backups_of(self.sid)), 2)
        slim.undo(self.path, self.sid)
        with open(self.path, "rb") as f:
            self.assertEqual(f.read(), self.slimmed + added)
        self.assertEqual(slim.undo(self.path, self.sid), len(added))
        with open(self.path, "rb") as f:
            self.assertEqual(f.read(), self.original + added)

    def test_failed_compaction_does_not_block_undo(self):
        with open(self.path, "ab") as f:
            f.write("".join(line(o) for o in (
                {"type": "user", "uuid": "u4", "parentUuid": "u3", "message": {"content": "z" * 20000}},
                {"type": "system", "subtype": "compact_boundary", "uuid": "b3"},
                {"type": "user", "uuid": "u5", "parentUuid": "b3", "message": {"content": "hi"}})).encode())
        before = sorted(os.listdir(slim.BACKUPS))
        with patch.object(slim.time, "strftime", return_value="29991231-000000"), \
                patch.object(slim.os, "replace", side_effect=OSError("disk full")), self.assertRaises(OSError):
            slim.apply(self.path, self.sid)
        self.assertEqual(sorted(os.listdir(slim.BACKUPS)), before)
        slim.undo(self.path, self.sid)
        with open(self.path, "rb") as f:
            self.assertTrue(f.read().startswith(self.original))

    def test_moved_session_is_not_spliced(self):
        session_store.rewrite(self.path, self.path, {"/Users/x/proj"}, "/Users/x/a-much-longer-project-path")
        with open(self.path, "rb") as f:
            moved = f.read()
        self.assertGreater(len(moved), len(self.slimmed))
        with self.assertRaises(slim.SlimError) as e:
            slim.undo(self.path, self.sid)
        self.assertIn("переписали", str(e.exception))
        with open(self.path, "rb") as f:
            self.assertEqual(f.read(), moved)
        self.assertEqual(len(slim.backups_of(self.sid)), 1)

    def test_rewrite_in_place_is_noticed(self):
        with open(self.path, "r+b") as f:
            f.write(self.slimmed.replace(b"/Users/x/proj", b"/Users/x/prok"))
        with self.assertRaises(slim.SlimError):
            slim.undo(self.path, self.sid)

    def test_backup_without_fingerprint_is_refused(self):
        meta_path = slim.backups_of(self.sid)[-1][:-9] + ".json"
        with open(meta_path) as f:
            meta = json.load(f)
        for k in ("slim_sha256", "slim_ino", "slim_dev"):
            meta.pop(k)
        with open(meta_path, "w") as f:
            json.dump(meta, f)
        with self.assertRaises(slim.SlimError):
            slim.undo(self.path, self.sid)
        with open(self.path, "rb") as f:
            self.assertEqual(f.read(), self.slimmed)


class SideFolder(unittest.TestCase):
    """Папка рядом с сессией: файлы, о которых модель не знает, уходят в копию, остальные остаются."""

    def setUp(self):
        self.folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.folder, True)
        self.saved = slim.BACKUPS
        slim.BACKUPS = os.path.join(self.folder, "backups")
        self.addCleanup(setattr, slim, "BACKUPS", self.saved)
        self.sid = "11111111-2222-3333-4444-555555555555"
        self.path = os.path.join(self.folder, self.sid + ".jsonl")
        side = self.path[:-6]
        os.makedirs(os.path.join(side, "tool-results"))
        os.makedirs(os.path.join(side, "subagents"))
        self.old_shot = os.path.join(side, "tool-results", "old.png")
        self.new_shot = os.path.join(side, "tool-results", "new.png")
        self.old_agent = os.path.join(side, "subagents", "agent-aold1.jsonl")
        self.new_agent = os.path.join(side, "subagents", "agent-anew2.jsonl")
        for p in (self.old_shot, self.new_shot):
            with open(p, "wb") as f:
                f.write(b"\x89PNG" + b"0" * 50000)
        self.agent_text = line({"type": "user", "uuid": "s1", "message": {"content": "z" * 30000}})
        for p in (self.old_agent, self.new_agent):
            with open(p, "w") as f:
                f.write(self.agent_text)
        lines = [{"type": "user", "uuid": "u1", "message": {"content": f"{self.old_shot} agentId: aold1"}},
                 {"type": "system", "subtype": "compact_boundary", "uuid": "b1"},
                 {"type": "user", "uuid": "u2", "parentUuid": "b1", "message": {"content": "y" * 20000}},
                 {"type": "system", "subtype": "compact_boundary", "uuid": "b2"},
                 {"type": "user", "uuid": "u3", "parentUuid": "b2", "message": {"content": f"{self.new_shot} anew2"}},
                 {"type": "assistant", "uuid": "a3", "parentUuid": "u3",
                  "message": {"usage": {"input_tokens": 5, "cache_read_input_tokens": 250000}}}]
        with open(self.path, "w") as f:
            f.writelines(line(o) for o in lines)

    def test_old_files_go_and_come_back(self):
        _, _, planned = slim.plan(self.path)
        self.assertEqual((planned["side_files"], planned["side_agents"]), (1, 1))
        self.assertTrue(os.path.exists(self.old_shot))
        st = slim.apply(self.path, self.sid)
        self.assertEqual(st["side_after"], planned["side_after"])
        self.assertFalse(os.path.exists(self.old_shot))
        self.assertTrue(os.path.exists(self.new_shot))
        with open(self.new_agent) as f:
            self.assertEqual(f.read(), self.agent_text)
        with open(self.old_agent) as f:
            self.assertIn("mnrh slim", f.read())
        slim.undo(self.path, self.sid)
        self.assertTrue(os.path.exists(self.old_shot))
        with open(self.old_agent) as f:
            self.assertEqual(f.read(), self.agent_text)
        self.assertEqual(slim.side_backups_of(self.sid), [])

    def test_workflow_agents_are_compacted_too(self):
        # модель знает только папку запуска wf_*: у видимого ей запуска переписки не трогаем
        with open(self.path, "a") as f:
            f.write(line({"type": "user", "uuid": "u4", "parentUuid": "a3", "message": {"content": "see wf_new1"}}))
        old, new = (os.path.join(self.path[:-6], "subagents", "workflows", wf, "agent-aold1.jsonl")
                    for wf in ("wf_old1", "wf_new1"))
        for p in (old, new):
            os.makedirs(os.path.dirname(p))
            with open(p, "w") as f:
                f.write(self.agent_text)
        self.assertEqual(slim.plan(self.path)[2]["side_agents"], 2)
        self.assertEqual(slim.apply(self.path, self.sid)["side_agents"], 2)
        with open(old) as f:
            self.assertIn("mnrh slim", f.read())
        with open(new) as f:
            self.assertEqual(f.read(), self.agent_text)
        slim.undo(self.path, self.sid)
        for p in (old, self.old_agent):
            with open(p) as f:
                self.assertEqual(f.read(), self.agent_text)

    def test_unfinished_folder_archive_does_not_break_undo(self):
        with open(self.path) as f:
            before = line({"type": "user", "uuid": "u0", "message": {"content": "z" * 30000}}) + f.read()
        with open(self.path, "w") as f:
            f.write(before)
        full = OSError(errno.ENOSPC, os.strerror(errno.ENOSPC))
        with patch.object(slim.tarfile.TarFile, "add", side_effect=full):
            self.assertFalse(slim.apply(self.path, self.sid)["side_backup"])
        self.assertEqual(slim.side_backups_of(self.sid), [])
        with open(self.old_agent) as f:
            self.assertEqual(f.read(), self.agent_text)
        slim.undo(self.path, self.sid)
        with open(self.path) as f:
            self.assertEqual(f.read(), before)

    def test_line_with_half_an_emoji_is_compacted(self):
        with open(self.path) as f:
            rows = [json.loads(raw) for raw in f]
        rows[0]["message"]["content"] = "z" * 30000 + "\ud83d"
        with open(self.path, "w") as f:
            f.writelines(json.dumps(o) + "\n" for o in rows)
        self.assertEqual(slim.apply(self.path, self.sid)["changed"], 1)
        with open(self.path) as f:
            self.assertTrue(json.loads(f.readline())["message"]["content"].endswith("z\ud83d"))

    def test_context_tokens(self):
        self.assertEqual(slim.context_tokens(self.path), 250005)
        with open(self.path, "a") as f:
            f.write(line({"type": "system", "subtype": "compact_boundary", "uuid": "b3",
                          "compactMetadata": {"postTokens": 21000}}))
        self.assertEqual(slim.context_tokens(self.path), 21000)


class FullDisk(unittest.TestCase):
    """На диске нет места: причина словами, а не трассировка, и сессия открывается как была."""
    SID = "11111111-2222-3333-4444-555555555555"

    def setUp(self):
        self.folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.folder, True)
        self.full = OSError(errno.ENOSPC, os.strerror(errno.ENOSPC))
        self.note = os.path.join(self.folder, self.SID + ".json")
        with open(self.note, "w") as f:
            json.dump({"kind": "slim", "status": "pending", "title": "t"}, f)
        session = {"id": self.SID, "path": os.path.join(self.folder, "x.jsonl"), "title": "t", "running": None, "link": False}
        for target, name, value in ((session_slim, "NOTICES", self.folder), (session_slim, "fast_session", lambda sid: session)):
            stack = patch.object(target, name, value)
            stack.start()
            self.addCleanup(stack.stop)

    def run_quiet(self, call, *args):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = call(*args)
        return code, out.getvalue() + err.getvalue()

    def test_in_the_tab(self):
        with patch.object(slim, "apply", side_effect=self.full):
            code, text = self.run_quiet(session_slim.slim_cmd, [self.SID, "-y", "--notice"], True)
        self.assertEqual(code, 1)
        self.assertIn("на диске нет места", text)
        with open(self.note) as f:
            note = json.load(f)
        self.assertEqual((note["status"], note["error"]), ("failed", "на диске нет места"))
        self.assertIn("сжать не удалось (на диске нет места)", claude_restart.notice_text(note))

    def test_in_the_tab_when_even_the_note_does_not_fit(self):
        with patch.object(slim, "apply", side_effect=self.full), patch.object(session_slim, "write_json", side_effect=self.full):
            code, text = self.run_quiet(session_slim.slim_cmd, [self.SID, "-y", "--notice"], True)
        self.assertEqual(code, 1)
        self.assertIn("Открываю как есть", text)

    def test_sessions_slim(self):
        for flags, name, untouched in (([], "plan", True), (["--copy"], "copy", True), (["--undo"], "undo", False)):
            with patch.object(slim, name, side_effect=self.full), self.assertRaises(SystemExit) as caught:
                session_slim.slim_cmd([self.SID, *flags], True)
            self.assertIn("на диске нет места", str(caught.exception))
            self.assertEqual("Ничего не изменено" in str(caught.exception), untouched)
            self.assertEqual("--undo можно повторить" in str(caught.exception), not untouched)

    def test_slash_slim_before_closing_claude(self):
        with patch.object(claude_restart, "find_claude", return_value=1), \
                patch.object(claude_restart, "session_file", return_value=self.note), \
                patch.object(claude_restart, "session_path", return_value="x"), \
                patch.object(slim, "plan", side_effect=self.full), patch.object(claude_restart, "restart") as restart:
            with open(self.note, "w") as f:
                json.dump({"sessionId": self.SID}, f)
            code, text = self.run_quiet(claude_restart.cli_slim, [])
        self.assertEqual(code, 1)
        self.assertIn("agentmeister slim: на диске нет места, сессия не тронута", text)
        restart.assert_not_called()

    def test_other_disk_errors_keep_their_text(self):
        self.assertEqual(slim.reason(PermissionError(errno.EACCES, "Permission denied")), "Permission denied")
        self.assertEqual(slim.reason(slim.SlimError("why")), "why")


if __name__ == "__main__":
    unittest.main()
