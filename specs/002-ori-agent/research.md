# Research: Ori (OpenRouter CLI) as an agent

Spike on a live install, 2026-12-14: `ori` 0.18.5+eeae653 (stable), Ori Code 0.1-94843c9d, macOS 27 arm64,
run from a proxy sandbox session. Most checks ran without a key through Ori Code's `--faux-script` mode;
the rest ran on `google/gemini-2.5-flash-lite` for about $0.006 in total.

## Two products in one CLI

- **Ori Code** (`ori code`, alias of `ori ori-code`): OpenRouter's own coding agent. The first run downloads
  the build pinned to this `ori` into `~/.ori/code/bin/<version>/ori-code`; `ori update` fetches the next one.
- **Ori Harness** (`ori claude`, `ori codex`, `ori antigravity` and 15 more): runs an installed agent on the
  OpenRouter key instead of its subscription.
- Decision: Ori Code is a fourth agent (`LaunchSpec.Agent.ori`). The harness is a later, separate "billing"
  option on Claude Code and Codex tabs, because session status and ids attach only to `.claude` and `.codex`
  tabs (`Tabs.swift` `sync` and `trackCodexThreads`).

## Install, version, update

- `curl -fsSL https://openrouter.ai/labs/ori/install.sh | bash` writes `~/.local/bin/ori`. If that directory
  is not on `PATH`, the script also edits the shell rc file and may `sudo ln` into `/usr/local/bin`. On exit it
  posts install telemetry unless `ORI_TELEMETRY=0`.
- `ori version --json` returns `data.version` and `data.channel`; `ori version --semver` prints only the number.
  `ori update --check --json` returns `data.release.{currentVersion,latestVersion,updateAvailable}`.
- Every `ori` command takes `--json` and prints `{"ok": bool, "command": ..., "data"|"error": ...}`; output is
  JSON by default when piped.
- The Ori Code build has its own version: `server_info.version` from `GET /v1/server/discover` on its socket,
  or the directory name under `~/.ori/code/bin/`.

## Sign-in and credentials

- `ori login` runs OAuth with a callback on `127.0.0.1:<random port>`. It worked from inside the proxy sandbox.
  `--with-key` reads a key from stdin.
- `ori auth --json` returns `data.authenticated`, `data.source.location`, `data.userId`, `data.region` and
  `data.credentialStorage.custody`.
- Unsigned releases keep the key in `~/.ori/credentials.json` plus `~/.ori/auth/credentials.sqlite`, encrypted
  with `~/.ori/auth/credentials.key` next to it ("file" custody). Any process of the user can read both.
- `OPENROUTER_API_KEY` is not in the environment of Ori Code's tools. The wrapper hands the key to the server
  over its socket. `GET /v1/server/openrouter-key` returns only a masked label and usage, never the key.
- Decision: the proxy sandbox profiles of Claude, Codex and the terminal deny reading `~/.ori/auth`,
  `~/.ori/credentials.json` and `~/.ori/agent/credentials.toml`. The first-run wizard suggests a spending limit
  on the key.

## Ori Code is a client and a server

- `ori code` (TUI) and `ori code prompt "..."` connect to the server of their store (default
  `~/.ori/agent/state.db`, socket under `~/.ori/agent/run/`) and start it when none is running.
- The server and the environment daemon outlive the client. A second client of the same store reuses them.
  In the spike, tab A started both processes and tab B connected to the same pids, so B's model calls and
  tools ran with A's environment: A's proxy variables and A's sandbox.
- Decision: one store and socket per agentmeister route
  (`--store sqlite:~/.ori/agent/am-<route>.db --socket <short path>`) and `ORI_NO_ENVIRONMENT_DAEMON=true`,
  so tools run inside the server of that route.
- `ORI_NO_ENVIRONMENT_DAEMON` accepts only `true` or `false`; `1` aborts the launch.
- Unix socket paths are limited to 103 bytes; Ori refuses longer ones.
- The first start on a new store timed out in the client while the server fetched the model catalog. The
  launcher starts the server itself (`ori code serve --until-idle --store ... --socket ...`) and waits for the
  socket before opening the TUI.

## Session API on the socket

- The socket speaks plain HTTP/1.1 and HTTP/2 and needs no token (the file is `0600`). TCP (`--http`) needs a
  bearer token.
- `--session ses_<id>` creates a session with our id or continues it, for the TUI and for `prompt`. A tab knows
  its session id up front.
- `GET /v1/agents/sessions` and `GET /v1/agents/sessions/{id}`: `status`, `title`, `preview`, `active_model`,
  `metadata.cwd`, `turn_count`, `usage_totals` (tokens and `cost` in USD).
- `GET /v1/agents/sessions/{id}/events` is SSE: `session.snapshot` first, then `session.batch` with
  `session.updated`, `thread.updated` and `document.changed`. It returns 404 until the session exists.
- Status goes `idle` → `in_progress` → `idle`. An `ask_user` call sets `requires_action`; the question and its
  options are in the `core.run` document under `waits[].prompt.questions`.
- `POST /v1/agents/sessions/{id}/threads/{tid}/waits/{wait_token}/resolve` with
  `{"payload": {"type": "answered", "answers": {"<question id>": {"selected": ["<option label>"]}}}}` answers it.
  The `ask_user` call then completes with `Your questions have been answered: "<question>"="<label>"`. A payload
  without `type` (the shape first noted here) also returns 200 and lets the turn go on, but the tool call fails with
  "invalid ask_user resolution: missing field `type`", so a 200 alone doesn't prove the answer arrived.
- `POST /v1/server/stop` stops the server.
- Anyone who can connect to the socket can create sessions, send prompts and answer questions, and the server
  runs tools with the rights of whoever started it. Decision: a separate socket directory per route; the
  sandbox profiles of other agents deny `network-outbound (remote unix-socket (subpath "~/.ori/agent"))`
  (a `file-read` deny does not stop a socket connect); an Ori tab reaches only the socket of its route.

## Transcripts, headless runs, MCP

- `ori code debug dump-thread <session>` prints a Markdown transcript; `GET .../threads/{tid}/items` returns JSON.
  With `--store jsonl:<dir>` the history is `threads/<tid>/history.jsonl`.
- `ori code prompt "..."` runs one prompt to completion and prints the answer. It cannot answer `ask_user`
  and stops with "the turn is waiting for user input".
- MCP servers come from `~/.ori/agent/mcp.json` (`mcpServers`, Claude Code format, `${VAR:-default}`
  expansion). The agentmeister server connected with state `ready` and 5 tools.
- Ori Code reads `AGENTS.md`, `CLAUDE.md`, `.claude/skills` and `.agents/skills` from the project.
- Ori Code writes nothing into the project. Launch logs go to `~/.ori/logs/launches/`.

## Sandbox

- The Ori Code binary has no Seatbelt profile and no approval modes.
- Decision: run it like Codex, inside agentmeister's `SESSION_PROFILE`, not like agy (`sandbox=False`).

## Usage

- Per session: `usage_totals.cost` in USD. "Reply with exactly: OK" cost $0.0011, almost all of it the system
  prompt of about 10.8k tokens.
- Per key: `GET /v1/server/openrouter-key` returns `usage`, `usage_daily`, `usage_weekly`, `usage_monthly` and
  `is_free_tier`. No key is needed in agentmeister itself.

## Telemetry

- `ori` sends anonymous usage telemetry by default. With `ORI_TELEMETRY=0` events are queued in
  `~/.ori/telemetry-delivery/`, and the next run without the variable sends the queue.
- Decision: every `ori` call agentmeister makes sets `ORI_TELEMETRY=0`, with a switch in the agent card.

## Other notes

- `ori alias` can write `~/.local/bin/claude` that runs `ori claude` and moves the real binary to
  `.ori-real/`. Plain Claude Code tabs would then bill OpenRouter. Doctor should report it.
- `ORI_NOTIFY_COMMAND` is not needed: the SSE stream gives status and the question text.
