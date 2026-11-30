"""Хуки agentmeister в Antigravity CLI (agy): переходник между протоколом хуков agy и хуками Claude Code.

agentmeister agy-hook <хук>   вход agy в stdin, ответ agy в stdout

agy присылает свой JSON (camelCase, conversationId, toolCall) и ждет свой ответ (injectSteps, decision). Переходник
перекладывает вход в формат Claude Code, запускает тот же хук agentmeister, что и у Claude, и переводит его ответ
обратно. Так humanize, translate, guard и notify работают в agy без отдельной логики.

Что выяснено на agy 1.5.20 вживую:
- начало хода, то есть аналог UserPromptSubmit, это PreInvocation с invocationNum 0;
- текст в контекст модели уходит через injectSteps с systemMessage;
- на PreToolUse пустой вывод значит "без мнения", а {} и {"decision": ""} agy считает запретом. Поэтому переходник
  печатает что-то, только когда есть настоящее решение, и никогда не печатает allow: allow одобрил бы вызов мимо
  проверок самого agy;
- ответа модели во входе Stop нет, он берется из транскрипта (transcript_full.jsonl, последняя запись модели).
"""

import json
import os
import subprocess
import sys

from mnrhlib import LOCAL_CLI, UUID_RE

# хук agentmeister: события agy, на которые он подписан
HOOKS = {
    "humanize-hook": ("SessionStart", "PreInvocation", "Stop"),
    "translate-hook": ("PreInvocation",),
    "guard-hook": ("PreToolUse",),
    "notify-hook": ("PreInvocation", "Stop"),
}
# инструменты agy под именами Claude Code, по таблице agy plugin import
TOOLS = {"run_command": "Bash", "read_file": "Read", "edit_file": "Edit", "write_file": "Write"}
TOOL_MATCHER = "|".join(TOOLS)
PATH_KEYS = ("Path", "AbsolutePath", "TargetFile", "FilePath", "File")


def file_path(args):
    return next((args[k] for k in PATH_KEYS if isinstance(args.get(k), str) and args[k]), "")


def last_reply(path):
    """Последний ответ модели из транскрипта agy: запись MODEL / PLANNER_RESPONSE с текстом."""
    if not isinstance(path, str) or not path:
        return ""
    reply = ""
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                try:
                    step = json.loads(line)
                except ValueError:
                    continue
                if (isinstance(step, dict) and step.get("source") == "MODEL" and step.get("type") == "PLANNER_RESPONSE"
                        and isinstance(step.get("content"), str) and step["content"].strip()):
                    reply = step["content"]
    except OSError:
        return ""
    return reply


def claude_payload(payload):
    """Вход agy в формате Claude Code. None, если этому событию хук Claude не нужен."""
    event = payload.get("hookEventName")
    sid = payload.get("conversationId")
    if not isinstance(sid, str) or not UUID_RE.fullmatch(sid):
        return None
    base = {"session_id": sid, "cwd": payload.get("cwd") or os.getcwd(), "agent": "agy"}
    if event == "SessionStart":
        return dict(base, hook_event_name="SessionStart", source="startup")
    if event == "PreInvocation":
        # PreInvocation приходит перед каждым вызовом модели, новый ход только у первого
        if payload.get("invocationNum") != 0:
            return None
        prompt = payload.get("lastUserInput")
        return dict(base, hook_event_name="UserPromptSubmit", prompt=prompt if isinstance(prompt, str) else "")
    if event in ("PreToolUse", "PostToolUse"):
        call = payload.get("toolCall") if isinstance(payload.get("toolCall"), dict) else {}
        tool = TOOLS.get(call.get("name"))
        args = call.get("args") if isinstance(call.get("args"), dict) else {}
        if not tool:
            return None
        if tool == "Bash":
            tool_input = {"command": args.get("CommandLine") if isinstance(args.get("CommandLine"), str) else ""}
        else:
            tool_input = {"file_path": file_path(args)}
            if tool == "Write" and isinstance(args.get("Content"), str):
                tool_input["content"] = args["Content"]
        # обычный режим: guard спрашивает через ask, как у Claude Code без auto
        return dict(base, hook_event_name=event, tool_name=tool, tool_input=tool_input, permission_mode="default")
    if event == "Stop":
        return dict(base, hook_event_name="Stop", stop_hook_active=bool(payload.get("continuationActive")),
                    last_assistant_message=last_reply(payload.get("transcriptPath")))
    return None


def agy_output(event, out):
    """Ответ хука Claude Code в формате agy. None значит ничего не печатать: для agy это "без мнения"."""
    if not isinstance(out, dict):
        return None
    specific = out.get("hookSpecificOutput") if isinstance(out.get("hookSpecificOutput"), dict) else {}
    if event in ("SessionStart", "PreInvocation"):
        context = specific.get("additionalContext")
        if isinstance(context, str) and context.strip():
            return {"injectSteps": [{"systemMessage": {"systemMessage": context}}]}
        return None
    if event == "PreToolUse":
        decision = specific.get("permissionDecision")
        reason = specific.get("permissionDecisionReason")
        reason = reason if isinstance(reason, str) else ""
        # allow не переводим: решение "разрешить" у agy пропустило бы вызов мимо его собственных проверок
        if decision in ("deny", "ask"):
            return {"decision": decision, "reason": reason}
        return None
    if event == "Stop" and out.get("decision") == "block":
        reason = out.get("reason")
        return {"decision": "continue", "reason": reason if isinstance(reason, str) else ""}
    return None


def run_hook(name, payload):
    """Хук agentmeister как для Claude Code: через тот же CLI, чтобы работали его проверки (translate=on и т. п.)."""
    args = [LOCAL_CLI, name] + (["--agy"] if name == "notify-hook" else [])
    try:
        result = subprocess.run(args, input=json.dumps(payload, ensure_ascii=False), capture_output=True, text=True,
                                timeout=55)
    except (OSError, subprocess.TimeoutExpired):
        return None
    out = None
    for line in result.stdout.splitlines():
        line = line.strip()
        if line.startswith("{"):
            try:
                out = json.loads(line)
            except ValueError:
                continue
    return out


def main(argv):
    name = argv[0] if argv else ""
    if name not in HOOKS:
        print("agentmeister agy-hook " + "|".join(HOOKS), file=sys.stderr)
        return 2
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        return 0
    if not isinstance(payload, dict) or payload.get("hookEventName") not in HOOKS[name]:
        return 0
    try:
        claude = claude_payload(payload)
        if claude is None:
            return 0
        answer = agy_output(payload["hookEventName"], run_hook(name, claude))
    except Exception:
        # любой сбой переходника: молчим, и agy решает сам. {} он принял бы за запрет
        return 0
    if answer is not None:
        print(json.dumps(answer, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
