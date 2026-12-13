"""Incremental token and activity summaries from Codex rollouts."""
import json
import os
from pathlib import Path
import time

from mnrhlib import UUID_RE, write_json
from claude_usage import GAP, epoch, merge_spans


def total_key(total):
    return total.get("total_tokens", total) if isinstance(total, dict) else None


def read_rollout(path, sid, cache):
    st = path.stat()
    try:
        data = json.loads(cache.read_bytes())
    except (OSError, ValueError):
        data = {}
    if (not isinstance(data, dict) or data.get("schema") != 2 or data.get("identity") != [st.st_dev, st.st_ino] or data.get("path") != str(path)
            or data.get("offset", 0) > st.st_size
            or (data.get("size") == st.st_size and data.get("mtime") != st.st_mtime_ns)):
        data = {"schema": 2, "identity": [st.st_dev, st.st_ino], "path": str(path), "agent": "codex", "offset": 0,
                "days": {}, "spans": [], "model": "", "cwd": "", "last": None, "seen": [], "total": None}
    if st.st_size == data.get("size") and st.st_mtime_ns == data.get("mtime"):
        return data
    spans = []
    with path.open("rb") as f:
        f.seek(data["offset"])
        for raw in f:
            if not raw.endswith(b"\n"):
                break
            data["offset"] += len(raw)
            if not any(k in raw for k in (b'"turn_context"', b'"token_count"', b'"token_usage_record"',
                                          b'"session_meta"', b'"user_message"', b'"task_complete"')):
                continue
            try:
                o = json.loads(raw)
            except ValueError:
                continue
            if not isinstance(o, dict) or not isinstance(o.get("payload"), dict):
                continue
            x, kind = o["payload"], o.get("type")
            if kind == "session_meta":
                if isinstance(x.get("cwd"), str):
                    data["cwd"] = x["cwd"]
                continue
            if kind == "turn_context":
                data["model"] = x.get("model") or ""
            if kind not in ("turn_context", "event_msg", "token_usage_record"):
                continue
            t = epoch(o["timestamp"]) if isinstance(o.get("timestamp"), str) else None
            if t is None:
                continue
            last = data["last"]
            if last is not None and 0 <= t - last < GAP:
                spans.append([round(last), round(t)])
            data["last"] = t
            if kind == "event_msg" and x.get("type") == "user_message" and not data.get("prompt"):
                data["prompt"] = str(x.get("message") or "")[:120]
            rid = None
            if kind == "token_usage_record":
                usage, total = x.get("usage"), x.get("thread_token_usage")
                if x.get("thread_id", sid) != sid:
                    data["total"] = total_key(total)
                    continue
                model = x.get("model")
                rid = x.get("response_id")
                if rid and rid in data["seen"]:
                    continue
            elif kind == "event_msg" and x.get("type") == "token_count" and isinstance(x.get("info"), dict):
                info = x["info"]
                usage, total, model = info.get("last_token_usage"), info.get("total_token_usage"), data["model"]
            else:
                continue
            total = total_key(total)
            if not isinstance(usage, dict) or (total is not None and total == data["total"]):
                continue
            day = time.strftime("%Y-%m-%d", time.localtime(t))
            counts = [usage.get(k, 0) for k in ("input_tokens", "cached_input_tokens",
                                                 "cache_write_input_tokens", "output_tokens")]
            if not any(k in usage for k in ("input_tokens", "output_tokens")) or any(type(n) is not int or n < 0 for n in counts):
                continue
            data["total"] = total
            if rid:
                data["seen"] = (data["seen"] + [rid])[-64:]
            inp, cached, written, out = counts
            name = model if isinstance(model, str) and model else "unknown"
            row = data["days"].setdefault(day, {}).setdefault(name, [0] * 5)
            cached = min(cached, inp)
            written = min(written, inp - cached)
            for i, count in enumerate([inp - cached - written, out, cached, written, 1]):
                row[i] += count
    data["spans"] = merge_spans(data["spans"] + spans)
    data.update(size=st.st_size, mtime=st.st_mtime_ns)
    cache.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    write_json(str(cache), data, mode=0o600, separators=(",", ":"))
    return data


def summaries():
    home = Path(os.environ.get("CODEX_HOME") or "~/.codex").expanduser()
    import claude_usage
    claude_usage.migrate()
    cache = Path(claude_usage.STORE) / "codex"
    seen = set()
    for folder in ("sessions", "archived_sessions"):
        for path in (home / folder).rglob("rollout-*.jsonl"):
            sid = path.stem[-36:]
            if not UUID_RE.fullmatch(sid) or sid in seen:
                continue
            try:
                data = read_rollout(path, sid, cache / (sid + ".json"))
            except OSError:
                continue
            seen.add(sid)
            yield sid, data
    # Codex удалил rollout: итоги остаются, как у Claude Code
    for f in cache.glob("*.json") if cache.is_dir() else ():
        if f.stem in seen or not UUID_RE.fullmatch(f.stem):
            continue
        try:
            data = json.loads(f.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if isinstance(data, dict) and isinstance(data.get("days"), dict) and isinstance(data.get("spans"), list):
            yield f.stem, data
