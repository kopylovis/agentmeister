# Codex and Antigravity

[Русский](ru/codex.md)

When both CLIs are installed, "Open a project" asks which agent to start. The menu lists saved Codex sessions
in the selected folder before starting Codex. From the shell, use `agentmeister --harness codex <project>`.
To resume a known session, pass `-- resume <id>` after the project.

`agentmeister --harness codex setup` installs the humanize, translate, guard and buildlog hooks and the `$agentmeister` skill. It also
installs notification hooks and registers MCP tools for the project backlog and release notes.

Trust the new hooks in Codex with `/hooks`. The `agentmeister humanize` command shows the current setting and
whether the Codex hooks are configured. Use `agentmeister humanize on` or `off` to change the setting for both
agents. With humanize enabled, Codex receives the writing rules through the hooks. After each reply, the
`Stop` hook checks the text and carries any findings into the next turn.

With `agentmeister notify on`, Codex CLI sends notifications for permission requests and long turns. It uses the same
channels and delay as Claude Code. When a hook can identify the terminal tab, clicking the Mac notification can return
to that tab. `agentmeister doctor` reports whether the Codex notification hooks are trusted.

Use `$agentmeister` in the Codex input field or pick it from `/skills`. [Codex skills](https://learn.chatgpt.com/docs/build-skills)

```text
$agentmeister humanize status
$agentmeister todo list
$agentmeister where
$agentmeister release-notes since v1.13.0
```

To reopen the same session in Codex CLI, choose "Restart Codex" in `/presets` or enter
`$agentmeister restart`. Enter `/quit` when prompted.
"Update and restart Codex" runs `agentmeister agent-update codex` after `/quit` and then reopens the session.
`agent-update` updates an agent the way it was installed: `brew upgrade` (with `--cask` for a cask) for
Homebrew, `claude update` or `codex update` for the official installer, npm and the rest. You can also enter
`$agentmeister restart --update`. The shell command is
`agentmeister --harness codex restart <id>`. If Agentmeister can identify the session's terminal and its
zsh hook is active, it queues the restart for that tab.

In Codex, `/new` starts a fresh session, `/delete` opens the confirmation to delete the current session, and
`/compact` summarizes the current context. The Claude Code `/slim` command reduces the size of the saved transcript.

With promptsill 0.8.0 or newer, setup also configures the live Codex footer with rate limits and context.
`agentmeister --harness codex setup --remove` removes the installed skill, hooks and MCP registration.

`agentmeister --harness agy setup` adds the humanize, translate, guard and notify hooks to `~/.gemini/config/hooks.json`, the agentmeister MCP server to `~/.gemini/config/mcp_config.json` and promptsill as the agy status line. agy has its own hook protocol, so every hook goes through `agentmeister agy-hook <hook>`, which turns agy's input into the Claude Code format, runs the same hook and turns the answer back. A hook with no decision prints nothing: agy reads `{}` as a denial. guard asks through agy's own prompt (`decision: ask`) and never answers allow, so agy's own checks stay in place. buildlog isn't connected to agy yet. `--remove` takes all of it out and leaves other hooks and servers alone.

`agentmeister --harness codex statusline` runs `promptsill codex` if your version of promptsill includes that command.
It prints a snapshot in the terminal. Use `/statusline` in Codex to change its live footer.
