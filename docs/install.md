# Installing and updating

[Русский](ru/install.md)

Installing the app or only the command line tool, what `agentmeister setup` changes on your Mac, and how to check,
update and remove the install.

## Requirements

macOS, bash and `/usr/bin/python3` from the Xcode Command Line Tools (`xcode-select --install`, and the first-run setup
of the desktop app offers them when they are missing). Notifications need `swiftc` from the same tools, and
`agentmeister -x` needs mihomo. The desktop app needs macOS 26 on Apple Silicon or Intel.

## Desktop app

Download `Agentmeister-<version>.dmg` from the
[latest release](https://github.com/kopylovis/agentmeister/releases/latest), open it and drag Agentmeister to
Applications. The app is signed with Developer ID and notarized. What it does and how to build it is described in
[app/README.md](../app/README.md).

The `agentmeister` CLI and promptsill ship inside the app. When the app runs from Applications, it links
`~/.local/bin/agentmeister` and `~/.local/bin/promptsill` to them if the commands aren't installed yet, so Homebrew is
optional. A newer CLI from your PATH, or a git checkout of this repository with the same version, takes precedence.

A clean Mac has no `~/.local/bin` in PATH, so Terminal or iTerm2 answers `command not found: agentmeister` while the
app works. The modes step of the first run and Settings › Diagnostics notice this, show the line and add it once you
agree. You can also add it to `~/.zshrc` yourself and open a new terminal window:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

`agentmeister setup --path` runs the same check from a tab in the app and asks before it changes the file.

### App updates

The app updates itself through Sparkle. At launch and then once a day it reads `appcast.xml` from the latest GitHub
release, downloads the new version and installs it when you quit, so agents in open tabs keep running. If a newer
release comes out while a downloaded version waits for the quit, the next check (or "Check for Updates…") drops the
old download and fetches the latest one, so you never step through versions one by one. The "Restart to Update to"
item with the new version in the Agentmeister menu installs a downloaded update right away and reopens the tabs.

After an update the What's New window opens once, with the changes of every version you skipped, starting from 1.85.0.
Restoring tabs, agent updates and other sheets wait until you close it. You can open it again from the Help menu.

Every version since 1.60.0 is in the version history: Help › Version History, the All versions button in the What's New
window, or Settings › General. When you open it, the app reads `share/agentmeister/whats-new.json` from this repository on
GitHub, so it also shows versions newer than the installed one. Offline you see the list built into the app.

After an update, if agentmeister or promptsill came from Homebrew, the app runs `brew update` and `brew upgrade` for
them in the background, so the terminal and the status line get the new version too. The log is in
`~/Library/Logs/Agentmeister/brew-upgrade.log`.

### Terminal colors

Terminal tabs follow the window colors by default. In Settings › Terminal › Color theme, Follow window gives the light
and the dark window a theme each, and One theme keeps a single theme. The grid has Agentmeister Dark and Light,
Catppuccin Mocha and Latte, Tokyo Night, Nord, One Dark, Rosé Pine and Rosé Pine Dawn, Kanagawa, Everforest Dark,
GitHub Dark and Light, Gruvbox Dark and Light, Solarized Dark and Light, Tomorrow Night and Dracula.

Import reads an iTerm2 `.itermcolors` file or a Ghostty theme (`background`, `foreground` and `palette = N=#rrggbb`
lines), and a right-click on an imported theme deletes it. Importing never replaces a theme you already have: the same
colors pick the existing one, and other colors under the same name get a number. Imported themes are kept in
`~/.config/agentmeister/terminal-themes/`.

## Command line only

```bash
brew install kopylovis/tap/agentmeister
agentmeister
```

The formula also installs mihomo for `agentmeister -x` and `am`, a short name for `agentmeister`. `am orbit`, `am ps`
and `am proxy` work the same. If `am` is missing, `agentmeister alias on` or the "Short name am" menu item adds it.
Neither touches an `am` that belongs to another program, and `agentmeister alias off` removes only its own.

## Setup for Claude Code

Run `agentmeister setup` to configure Claude Code. It puts `/restart`, `/forget`, `/slim` and the other commands into
`~/.claude/commands` (a command file of your own with the same name stays as it is), hooks into
`~/.claude/settings.json` and a zsh hook into `~/.zshrc`, and registers the `agentmeister` MCP server. The read-only
MCP tools (`session_search`, `session_read`, `usage_report` and others) go into `permissions.allow` in
`~/.claude/settings.json`, so Claude doesn't ask before using them. The commands are described in
[claude-code.md](claude-code.md).

<img src="screenshots/settings-agents-dark.png#gh-dark-mode-only" width="900" alt="Agents in Settings with hooks and updates"><img src="screenshots/settings-agents-light.png#gh-light-mode-only" width="900" alt="Agents in Settings with hooks and updates">

If the proxy isn't set up yet, setup asks whether to do it now (`--country KZ` sets the expected exit country). If the
[promptsill](https://github.com/kopylovis/promptsill) status line is missing, it offers to install it with Homebrew.

Claude Code deletes transcripts older than `cleanupPeriodDays`, 30 days by default, and with them goes everything
`session_search` and `/resume` could find. setup sets it to 365 unless you already have your own value.

setup records the steps it has done in `~/.config/agentmeister/claude-setup.json`. If you run `agentmeister` before
setup, or after an update that added a setup step, it lists what isn't configured and offers to do it. "Don't offer"
stops asking about those steps, and `agentmeister setup` still configures them.

`agentmeister setup --steps hooks,commands` installs only the listed steps (commands, hooks, zsh, mcp, notify-app,
proxy, promptsill) and leaves the rest alone. Settings › Agents › Hooks and MCP shows the same list as checkboxes.

Setup for Codex and Antigravity is in [codex.md](codex.md).

## Checking the install

`agentmeister doctor` checks all of it in one go. It looks at Claude Code on PATH, the commands and whether they match
this version, the hooks, transcript retention, the status line, the MCP server answering `tools/list`, the zsh hook,
the notification app, the proxy, the lid mode and which modes are on. If the hooks still call the old iTerm2
`cc-status`, it warns that iTerm2 3.7.7 installs `it2 handle-agent-hook` instead. It exits with 1 when something is
broken and says what fixes it. If you work only with Codex, Antigravity or Ori Code, one line says that Claude Code
isn't installed, and its checks are skipped. In Settings › Diagnostics the Fix button runs the command for that
row, and a row that no command fixes has no button.

For Codex it checks the CLI, the MCP response, the `$agentmeister` skill and the footer fields. Each enabled hook mode
needs trusted handlers for its events. Diagnostics lists disabled modes and checks lid support under Mac.

## Updating and removing

Update with `brew upgrade agentmeister`. Open sessions pick up the new version on their own. Before each request the
MCP server checks whether its code changed (a `brew upgrade` or a `git pull` in a checkout) and, if so, replaces
itself with the new one on the same connection, without losing the request.

### Removing

First take agentmeister out of the agents, then delete the program. Their hooks call the `agentmeister` command, so
without it every hook ends with an error.

1. If the shield or the lid mode is on, turn them off with `agentmeister proxy shield off` and
   `agentmeister lid remove`. Both ask for the administrator password.
2. In Settings › Agents, press Remove in the "Hooks and MCP" row of each agent. In a terminal, Claude Code takes
   `agentmeister setup --remove` and Codex takes `agentmeister --harness codex setup --remove` (`agy` and `ori` for the
   others). Your settings, sign-ins and transcripts stay. So does `cleanupPeriodDays` in `~/.claude/settings.json`:
   without it Claude Code would delete every transcript older than 30 days at its next start.
3. If you turned on the short name `am`, run `agentmeister alias off`.
4. Quit the app and move it to the Trash, then delete the links it made, `~/.local/bin/agentmeister` and
   `~/.local/bin/promptsill`. An install from Homebrew goes with `brew uninstall agentmeister`, and promptsill from
   there with `brew uninstall promptsill`.

If the terminal can't find `agentmeister`, use the full path
`/Applications/Agentmeister.app/Contents/Resources/agentmeister/bin/agentmeister`. If the app is already gone and the
agents report hook errors, put it back in Applications, open it once and go through the steps.

Settings, cache and the notification app stay in `~/.config/agentmeister`, `~/.cache/agentmeister`,
`~/.local/state/agentmeister` and `~/Library/Application Support/agentmeister`. Delete them if you don't plan to come
back. The proxy subscriptions are in the first one.

## Project folders

Projects live in folders of projects, `~/Developer` by default. Each subfolder of such a folder is a project.
`agentmeister projects-dir add <folder>` adds another one, `remove` takes it out, `projects-dir` lists them. The same
list sits in `~/.config/agentmeister/config` as `projects=<folder>[:<folder>...]`, and `AGENTMEISTER_PROJECTS`
overrides it. Projects with the same name in two folders show with their folder, like `backend · Work`. The desktop
app asks for the folders on first run.

## Variables and settings folders

Environment variables you set yourself are named `AGENTMEISTER_*` (`AGENTMEISTER_PROJECTS`, `AGENTMEISTER_NO_MENU`,
`AGENTMEISTER_PLAIN_MENU`). The old `MNRH_*` names still work.

Settings, cache and state live in `~/.config/agentmeister`, `~/.cache/agentmeister` and `~/.local/state/agentmeister`.
Older installs used `mnrh` folders and keep using them until you run `agentmeister migrate` in a regular terminal with
proxy sessions, the host-run runner and the app closed (`--dry-run` shows what moves). `agentmeister doctor` reminds
you while the old folders are in use.
