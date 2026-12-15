# Installing and updating

[Русский](ru/install.md)

## Desktop app

Download `Agentmeister-<version>.dmg` from the [latest release](https://github.com/kopylovis/agentmeister/releases/latest),
open it and drag Agentmeister to Applications. The app is signed with Developer ID and notarized. It needs macOS 26
on Apple Silicon or Intel and the Xcode Command Line Tools (`xcode-select --install`). The `agentmeister` CLI and
promptsill ship inside the app. When the app runs from Applications, it links `~/.local/bin/agentmeister` and
`~/.local/bin/promptsill` to them if the commands aren't installed yet, so Homebrew is optional. A newer CLI from your
PATH, or a git checkout of this repository with the same version, takes precedence.

The app updates itself through Sparkle. Once a day it reads `appcast.xml` from the latest GitHub release, downloads
the new version and installs it when you quit, so agents in open tabs keep running. The "Restart to Update to"
item with the new version in the Agentmeister menu installs a downloaded update right away and reopens the tabs. After an update, if agentmeister or promptsill came from Homebrew, the app runs `brew update` and `brew upgrade` for
them in the background, so the terminal and the status line get the new version too. The log is in
`~/Library/Logs/Agentmeister/brew-upgrade.log`. What the
app does and how to build it is described in [app/README.md](../app/README.md), in Russian.

Terminal tabs follow the window colors by default. In Settings → Terminal → Color theme, Follow window gives the
light and the dark window a theme each, and One theme keeps a single theme. The grid has Agentmeister Dark and
Light, Catppuccin Mocha and Latte, Tokyo Night, Nord, One Dark, Rosé Pine and Rosé Pine Dawn, Kanagawa, Everforest
Dark, GitHub Dark and Light, Gruvbox Dark and Light, Solarized Dark and Light, Tomorrow Night and Dracula. Import
theme reads an iTerm2 `.itermcolors` file or a Ghostty theme (`background`, `foreground` and `palette = N=#rrggbb`
lines), and a right-click on an imported theme deletes it. Imported themes
are kept in `~/.config/agentmeister/terminal-themes/`.

The screenshots use made-up projects and data from the app's demo mode, see [app/README.md](../app/README.md).

## Command line only

```bash
brew install kopylovis/tap/agentmeister
agentmeister
```

`am` is the short name.

## Claude Code

Run `agentmeister setup` to configure Claude Code.

In Claude Code, `/import-codex` lists saved Codex sessions in the current directory. Pick a session or pass its
UUID to import the conversation, plan, Git branch and recorded file changes. Claude can also read the current
project instructions and selected Markdown notes in Codex memory. Imported text becomes part of the Claude
conversation. Run `agentmeister setup` after upgrading to install the command.

From a shell, use `agentmeister codex-context sessions`, then `agentmeister codex-context read <UUID>`. Use
`instructions` for project rules, `memories` to list notes, and `memory <name>` to read one.

The formula also installs `am`, a short name for `agentmeister`. `am kcalm`, `am ps` and `am proxy` work the same.
If `am` is missing, `agentmeister alias on` or the "Short name am" menu item adds it. Neither touches an `am`
that belongs to another program, and `agentmeister alias off` removes only its own.

Homebrew also installs mihomo for `agentmeister -x`. `agentmeister setup` puts `/restart`, `/forget`, `/slim`
and the other commands into `~/.claude/commands` (a command file of your own with the same name stays as it is), hooks into `~/.claude/settings.json` and a zsh hook into
`~/.zshrc`, and registers the `agentmeister` MCP server. If the proxy isn't set up yet, setup asks whether
to do it now (`--country KZ` sets the expected exit country). If the
[promptsill](https://github.com/kopylovis/promptsill) status line is missing, it offers to install it with Homebrew.

Claude Code deletes transcripts older than `cleanupPeriodDays`, 30 days by default, and with them goes everything
`session_search` and `/resume` could find. setup sets it to 365 unless you already have your own value.

setup records the steps it has done in `~/.config/agentmeister/claude-setup.json`. If you run `agentmeister` before
setup, or after an update that added a setup step, it lists what isn't configured and offers to do it. "Не
предлагать" (don't offer) stops asking about those steps; `agentmeister setup` still configures them.

Every session start records the session in `~/.cache/agentmeister/open/` with its folder, terminal tab, caffeinate,
proxy and launch flags, and a normal exit removes the record. `agentmeister ps` lists the open sessions with
their state (waiting for you, working, idle) and jumps to the chosen one's tab in Terminal or iTerm2. After a
reboot, a macOS update or a crash, `agentmeister restore` reopens the sessions whose records are left, each in
its own window with `--resume`, the same mode, proxy and flags. Sessions started with `-i` aren't recorded.

`agentmeister doctor` checks all of it in one go: Claude Code on PATH, the commands and whether they match this
version, the hooks, transcript retention, the status line, the MCP server answering `tools/list`, the zsh hook,
the notification app, the proxy, the lid mode and which modes are on. If the hooks still call the old iTerm2
`cc-status`, it warns that iTerm2 3.7.7 installs `it2 handle-agent-hook` instead. It exits with 1 when something
is broken and says what fixes it.
For Codex it checks the CLI, MCP response, the `$agentmeister` skill and footer fields. Each enabled hook
mode needs trusted handlers for its events. Diagnostics lists disabled modes and checks lid support under Mac.

Codex guard checks shell commands and patch paths. Confirm a held call in chat to retry it. With several calls
pending, use the confirmation shown for that call. Buildlog shortens output from direct build commands such as
`swift test` or `cd app && make test` and preserves the exit code. Interactive terminals, pipelines and
redirected output keep their usual behavior.

Update with `brew upgrade agentmeister`. Open sessions pick up the new version on their own: before each
request the MCP server checks whether its code changed (a `brew upgrade` or a `git pull` in a checkout) and, if
so, replaces itself with the new one on the same connection, without losing the request. `agentmeister setup --steps hooks,commands` installs only the listed steps (commands, hooks, zsh, mcp, notify-app,
proxy, promptsill) and leaves the rest alone; Settings → Agents → Hooks and MCP shows the same list as checkboxes.
`agentmeister setup --remove` takes everything out of Claude Code,
and `brew uninstall agentmeister` removes the program.

Environment variables you set yourself are named `AGENTMEISTER_*` (`AGENTMEISTER_PROJECTS`, `AGENTMEISTER_NO_MENU`,
`AGENTMEISTER_PLAIN_MENU`); the old `MNRH_*` names still work. Settings, cache and state live in `~/.config/agentmeister`, `~/.cache/agentmeister` and
`~/.local/state/agentmeister`. Older installs used `mnrh` folders and keep using them until you run
`agentmeister migrate` in a regular terminal with proxy sessions, the host-run runner and the app closed
(`--dry-run` shows what moves). `agentmeister doctor` reminds you while the old folders are in use.

Projects live in folders of projects, `~/Developer` by default. Each subfolder of such a folder is a project.
`agentmeister projects-dir add <folder>` adds another one, `remove` takes it out, `projects-dir` lists them. The same
list sits in `~/.config/agentmeister/config` as `projects=<folder>[:<folder>...]`, and `AGENTMEISTER_PROJECTS` overrides it. Projects
with the same name in two folders show with their folder, like `backend · Work`. The desktop app asks for the folders
on first run. setup puts the read-only MCP tools (`session_search`,
`session_read`, `usage_report` and others) into `permissions.allow` in `~/.claude/settings.json`, so Claude
doesn't ask before using them.

## Requirements

macOS, bash and `/usr/bin/python3` from the Xcode Command Line Tools (`xcode-select --install`). Notifications
need `swiftc` from the same tools. `agentmeister -x` needs mihomo.
