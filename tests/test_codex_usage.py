import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec/agentmeister/lib"))
from codex_usage import read_rollout


class CodexUsage(unittest.TestCase):
    def test_append_model_switch_and_partial_line(self):
        with tempfile.TemporaryDirectory() as folder:
            rollout, cache = (Path(folder) / name for name in ("rollout.jsonl", "cache.json"))
            sid = "aaaaaaaa-0000-0000-0000-000000000000"

            def line(kind, payload):
                return json.dumps(dict(type=kind, timestamp="2026-12-10T12:00:00Z", payload=payload)).encode() + b"\n"

            first = dict(input_tokens=20, cached_input_tokens=8, cache_write_input_tokens=2, output_tokens=5)
            modern = line("token_usage_record", dict(model="model-a", response_id="r", usage=first,
                          thread_id=sid, thread_token_usage={"total_tokens": 25}))
            legacy = line("event_msg", dict(type="token_count", info=dict(last_token_usage=first,
                          total_token_usage=dict(total_tokens=25, input_tokens=20))))
            next_record = line("event_msg", dict(type="token_count", info=dict(last_token_usage={"output_tokens": 3},
                               total_token_usage={"total_tokens": 28})))
            rollout.write_bytes(modern + legacy + modern + line("turn_context", {"model": "model-b"}) + next_record[:-2])
            def totals():
                return next(iter(read_rollout(rollout, sid, cache)["days"].values()))
            self.assertEqual(totals(), {"model-a": [10, 5, 8, 2, 1]})
            with rollout.open("ab") as f:
                f.write(next_record[-2:] + line("token_usage_record", {"usage": {"output_tokens": "bad"}}))
            self.assertEqual(totals(), {"model-a": [10, 5, 8, 2, 1], "model-b": [0, 3, 0, 0, 1]})
            self.assertEqual(totals()["model-b"][-1], 1)

    def test_incomplete_record_does_not_consume_response_or_total(self):
        for retry in ("modern", "legacy"):
            with self.subTest(retry=retry), tempfile.TemporaryDirectory() as folder:
                rollout, cache = (Path(folder) / name for name in ("rollout.jsonl", "cache.json"))
                sid = "aaaaaaaa-0000-0000-0000-000000000000"
                total = {"total_tokens": 25}
                def event(kind, fields):
                    return json.dumps({"type": kind, "timestamp": "2026-12-10T12:00:00Z", "payload": fields}) + "\n"
                fields = dict(thread_id=sid, response_id="r", thread_token_usage=total)
                rollout.write_text(event("token_usage_record", dict(fields, usage={"input_tokens": "bad"})))
                self.assertEqual(read_rollout(rollout, sid, cache)["days"], {})
                usage = {"input_tokens": 20, "output_tokens": 5}
                with rollout.open("a") as f:
                    if retry == "modern":
                        f.write(event("token_usage_record", dict(fields, usage=usage)))
                    else:
                        f.write(event("event_msg", dict(type="token_count", info=dict(last_token_usage=usage, total_token_usage=total))))
                self.assertEqual(next(iter(read_rollout(rollout, sid, cache)["days"].values()))["unknown"], [20, 5, 0, 0, 1])
