# Codex and Antigravity

[Русский](ru/codex.md)

Running Codex CLI through agentmeister, the hooks it gets, and what differs for Antigravity CLI. Ori Code is described
in [proxy.md](proxy.md#ori-code).

## Starting Codex

When both CLIs are installed, "Open a project" asks which agent to start. The menu lists saved Codex sessions in the
selected folder before starting Codex. From the shell, use `agentmeister --harness codex <project>`. To resume a known
session, pass `-- resume <id>` after the project.

## Hooks, skill and MCP

`agentmeister --harness codex setup` installs the humanize, translate, guard, notification and buildlog hooks and the
`$agentmeister` skill, and registers MCP tools for the project backlog and release notes. With promptsill 0.8.0 or
newer it also configures the live Codex footer with rate limits and context. Trust the new hooks in Codex with
`/hooks`. `agentmeister --harness codex setup --remove` removes the installed skill, hooks and MCP registration.

The `agentmeister humanize` command shows the current setting and whether the Codex hooks are configured.
`agentmeister humanize on` and `off` change the setting for both agents. With humanize enabled, Codex receives the
writing rules through the hooks. After each reply, the `Stop` hook checks the text and carries any findings into the
next turn.

With `agentmeister notify on`, Codex CLI sends notifications for permission requests and long turns. It uses the same
channels and delay as Claude Code. When a hook can identify the terminal tab, clicking the Mac notification can return
to that tab. `agentmeister doctor` reports whether the Codex notification hooks are trusted. Answering Codex requests
from the phone is described in [notifications.md](notifications.md#codex-requests).

guard checks shell commands and patch paths. Confirm a held call in chat to retry it. With several calls pending, use
the confirmation shown for that call.

buildlog shortens output from direct build commands such as `swift test` or `cd app && make test` and preserves the
exit code. Interactive terminals, pipelines and redirected output keep their usual behavior.

## The agentmeister skill

Use `$agentmeister` in the Codex input field or pick it from `/skills` (see
[Codex skills](https://learn.chatgpt.com/docs/build-skills)).

```text
$agentmeister humanize status
$agentmeister todo list
$agentmeister where
$agentmeister release-notes since v1.13.0
```

## Restarting and updating Codex

To reopen the same session in Codex CLI, choose "Restart Codex" in `/presets` or enter `$agentmeister restart`, then
enter `/quit` when prompted. "Update and restart Codex" runs `agentmeister agent-update codex` after `/quit` and then
reopens the session. You can also enter `$agentmeister restart --update`.

`agent-update` updates an agent the way it was installed. For Homebrew that is `brew upgrade` (with `--cask` for a
cask), and for the official installer, npm and the rest it is `claude update` or `codex update`.

The shell command is `agentmeister --harness codex restart <id>`. If Agentmeister can identify the session's terminal
and its zsh hook is active, it queues the restart for that tab.

In Codex, `/new` starts a fresh session, `/delete` opens the confirmation to delete the current session, and `/compact`
summarizes the current context. `/slim`, a Claude Code command, reduces the size of the saved transcript.

## Codex footer

`agentmeister --harness codex statusline` runs `promptsill codex` if your version of promptsill includes that command.
It prints a snapshot in the terminal. Use `/statusline` in Codex to change its live footer.

## Codex conversations in Claude Code

In Claude Code, `/import-codex` lists saved Codex sessions in the current directory. Pick a session or pass its UUID to
import the conversation, plan, Git branch and recorded file changes. Claude can also read the current project
instructions and selected Markdown notes in Codex memory. Imported text becomes part of the Claude conversation. Run
`agentmeister setup` after upgrading to install the command.

From a shell, use `agentmeister codex-context sessions`, then `agentmeister codex-context read <UUID>`. Use
`instructions` for project rules, `memories` to list notes, and `memory <name>` to read one.

## Antigravity

`agentmeister --harness agy setup` adds the humanize, translate, guard and notify hooks to
`~/.gemini/config/hooks.json`, the agentmeister MCP server to `~/.gemini/config/mcp_config.json` and promptsill as the
agy status line. `--remove` takes all of it out and leaves other hooks and servers alone.

agy has its own hook protocol, so every hook goes through `agentmeister agy-hook <hook>`. It turns agy's input into the
Claude Code format, runs the same hook and turns the answer back. A hook with no decision prints nothing, because agy
reads `{}` as a denial. guard asks through agy's own prompt (`decision: ask`) and never answers allow, so agy's own
checks stay in place. buildlog isn't connected to agy yet.

Running agy through the proxy is described in [proxy.md](proxy.md#antigravity).
