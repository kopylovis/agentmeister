# Codex and Antigravity

[Русский](ru/codex.md)

Running Codex CLI through agentmeister, the hooks it gets, and what differs for Antigravity CLI. Ori Code is described
in [proxy.md](proxy.md#ori-code).

## Starting Codex

When both CLIs are installed, "Open a project" asks which agent to start. The menu lists saved Codex sessions in the
selected folder before starting Codex. From the shell, use `agentmeister --harness codex <project>`. To resume a known
session, pass `-- resume <id>` after the project.

## Questions and files in the terminal

Press Shift+Left when Codex shows `⇧← to answer`. Otherwise Shift+Left selects text.
On another Mac or phone, tap **Answer ⇧←**. Choose an option or tap **Other**, type your answer in the
prompt field and send it. At startup, check the path under **Folder access** before choosing a Codex option.

A Codex tab has the same dot as a Claude Code one: yellow while it works, green when it is free, blue while a question
or a permission waits for you, a collapsed question too. The phone gets a push about a question and a finished turn.

In a local tab, Command-click the path in parentheses to open the file in Quick Look. Option-Command-click
an image path to save a copy in Downloads. Relative paths start at the project folder.
On another Mac or phone, tap the path to preview an image or the beginning of a text file. Previews work
for supported files inside the project linked from Codex replies. Update the app on both devices.

**to Claude Code** above a Codex tab on another Mac opens Claude Code there with this session's context, in the same
folder and over the same route. The app asks first.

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
reopens the session, on the current version if the update fails. You can also enter `$agentmeister restart --update`.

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

The arrow above the terminal and **Move to Claude Code…** in the tab menu ask for confirmation. Check the
working folder and route. The new Claude tab inherits both from Codex, even when Claude has a different default.
A direct connection runs without the proxy or sandbox-exec. For a proxy connection, check Claude's separate
strict mode setting. Press Esc to cancel. The original Codex tab stays open.

From the session library, the transfer uses Claude's default route. If **Ask every time** is on, choose a route
in the next window after confirmation.

In Claude Code, `/import-codex` lists saved Codex sessions in the current directory. Pick a session or pass its UUID to
import the conversation, plan, Git branch and recorded file changes. Claude can also read the current project
instructions and selected Markdown notes in Codex memory. Imported text becomes part of the Claude conversation. Run
`agentmeister setup` after upgrading to install the command.

From a shell, use `agentmeister codex-context sessions`, then `agentmeister codex-context read <UUID>`. Use
`instructions` for project rules, `memories` to list notes, and `memory <name>` to read one.

## Claude Code conversations in Codex

**Continue in Codex…** is in the tab menu of a Claude Code tab and in the session library when Codex is installed. It
always asks first, because the conversation goes to another provider, OpenAI. The question shows the route and the working
folder. From a tab, Codex inherits both. From the library it uses its own default route, and with **Ask every time** on you
choose the route in the next window. The Claude Code session stays as it was.

Codex opens in a new tab with a digest as its first request, not with the whole session: the last summary (from `/compact`),
the plan, the list of changed files and the last messages, up to 16,000 characters. Tool output and Claude's reasoning are
left out. The digest is not saved to a file. Codex compares it with the working copy, says what is left and waits for you.

There is no such item for a session without an answer, a session started with `-i` (Claude Code doesn't save it), and a tab
or conversation you hid from the phone.

From a shell, `agentmeister claude-context sessions` lists the Claude Code sessions of the current folder and
`agentmeister claude-context read <UUID>` prints the digest. These commands don't know what is hidden from the phone.

## Antigravity

`agentmeister --harness agy setup` adds the humanize, translate, guard and notify hooks to
`~/.gemini/config/hooks.json`, the agentmeister MCP server to `~/.gemini/config/mcp_config.json` and promptsill as the
agy status line. `--remove` takes all of it out and leaves other hooks and servers alone.

agy has its own hook protocol, so every hook goes through `agentmeister agy-hook <hook>`. It turns agy's input into the
Claude Code format, runs the same hook and turns the answer back. A hook with no decision prints nothing, because agy
reads `{}` as a denial. guard asks through agy's own prompt (`decision: ask`) and never answers allow, so agy's own
checks stay in place. buildlog isn't connected to agy yet.

Running agy through the proxy is described in [proxy.md](proxy.md#antigravity).
