# The agentmeister command

[Русский](ru/cli.md)

Everything the app does also works from the terminal. This page lists the commands and describes the menu, the session
modes and staying awake with the lid closed.

## Commands

```
# Open the menu for Claude Code or Codex
agentmeister                menu: sessions, mode switches, proxy, install

# Codex from the shell
agentmeister --harness agy . -d          launch Antigravity CLI in the current folder (experimental)
agentmeister --harness agy install      install Antigravity CLI with Homebrew
agentmeister --harness agy setup        install hooks, MCP and the status line in agy
agentmeister --harness ori . -x          launch Ori Code (OpenRouter's agent) in the current folder (experimental)
agentmeister --harness ori install      install ori with the OpenRouter installer
agentmeister --harness ori setup        add the agentmeister MCP to Ori Code
agentmeister --harness ori logout       sign out of OpenRouter (ori logout outside the proxy sandbox)
agentmeister --harness ori usage        OpenRouter spend of Ori's key today, this week and month (JSON)
agentmeister --harness ori models       OpenRouter models that can run Ori Code, with prices (JSON, cached for a day)
agentmeister --harness codex orbit        choose a session in a project
agentmeister --harness codex install     install Codex CLI with Homebrew
agentmeister --harness codex setup       install hooks, the skill and MCP
agentmeister --harness codex statusline  print a promptsill snapshot

# Claude Code from the shell
agentmeister --harness claude install    install the Claude Code CLI from Anthropic
agentmeister orbit          straight into a project (a name prefix is enough)
agentmeister root           in the home folder
agentmeister ... -x         this session through the proxy
agentmeister ... -x home    only through the home subscription (agentmeister proxy add)
agentmeister ... -i         skip Claude Code prompt history
agentmeister sessions       saved sessions: resume, move, delete, search, slim
agentmeister ps             running and sleeping sessions, who is waiting, memory; jump to a tab
agentmeister restore        reopen sessions after a reboot or crash
agentmeister usage          tokens and active time per project and model
agentmeister headsup        Claude Code Heads up notes, including ones closed by accident

# From inside Claude Code, also as /restart, /forget, /fresh, /slim
agentmeister restart        quit, update Claude Code, reopen the same session
agentmeister forget         delete this session and open a clean one
agentmeister fresh          new session, this one stays in /resume
agentmeister slim           slim this session down and reopen it
agentmeister agent-update claude|codex|agy|ori  update the agent the same way it was installed

# Modes: on, off
agentmeister humanize       writing rules for Claude Code and Codex
agentmeister translate      translate prompts to English via OpenRouter; key, check
agentmeister guard          ask before touching keys and risky commands
agentmeister buildlog       Claude gets a digest of long build output
agentmeister notify         tell you when Claude is waiting; telegram, phone
agentmeister lid            stay awake with the lid closed; setup, remove

# Session proxy
agentmeister proxy          status; setup, add, list, test, update, restart, remove, run
agentmeister host-run <name>  a listed command outside the proxy sandbox; log [name] shows recent runs, stop <name> stops one
agentmeister browse [url]   Agentmeister browser through the proxy, --via <sub>, --chrome (browse -h)
agentmeister browser-check  check that Chrome accepted the proxy, WebRTC and language flags

# Phone
agentmeister remote         remote access from the phone: relay, token, on|off, rename, forget

# Project tools
agentmeister brief          where we left off: git, last session, backlog
agentmeister todo           project backlog between sessions; start <N> opens a session with the task
agentmeister parallel       a task in its own worktree, with a second Claude; list --all shows every working copy
agentmeister pr [project]   open pull requests on GitHub and their CI checks
agentmeister ask            ask a read-only Claude about another project
agentmeister review         a second agent reviews the uncommitted changes; --agent codex, --size (review -h)
agentmeister release-notes  material for "What's new" in a release
agentmeister shot [app]     screenshot of an app window
agentmeister codex-context  read Codex sessions, instructions and memory (codex-context -h)
agentmeister claude-context  list Claude Code sessions, digest of one for another agent (claude-context -h)

# Install
agentmeister setup          commands, hooks, MCP server, zsh hook, promptsill; --path checks a new terminal
agentmeister doctor         check the install
agentmeister skills         skills of Claude Code and Codex: copies that differ, broken links; link, unlink
agentmeister projects-dir   folders of projects; add, remove
agentmeister lang           interface language: ru, en, auto
agentmeister defaults       mode and Remote Control of sessions agentmeister opens, /restart update, /ask model
agentmeister alias          short name am; on, off
```

## Language

The menu and the commands follow the macOS language, Russian or English. `agentmeister lang ru` or
`agentmeister lang en` fixes the language with a `lang=ru` or `lang=en` line in `~/.config/agentmeister/config`, and
`lang auto` removes that line.

## Menu

Without arguments in a terminal, `agentmeister` opens an action menu. It runs the chosen action and prints the full
command, so you can type it directly next time. Afterwards you can go back to the menu.

The menu fills the screen. The list is on the left. On the right are a description of the selected item, the command
that does the same and the current setup (versions, modes that are on, the proxy). Tab hides the description, and a
narrow window hides it on its own. Submenus open on the same screen and look the same. The project list shows the
branch and the last three commits on the right, the session list shows the latest messages, and the session mode and
the network have their own submenus.

The humanize, guard, buildlog, notification and lid modes show as `[on]` or `[off]`, and Enter switches them in place
without leaving the menu. Harness holds setup and status for Claude Code and Codex. From the shell,
`agentmeister --harness claude status` shows the CLI version and open sessions, and
`agentmeister --harness codex statusline` shows the latest saved limits and context through promptsill.

Commands run from the menu stay in a frame too, with colored output and their own lists and questions on the same
screen. Afterwards Enter goes back to the menu, and `q` quits and leaves the output in the terminal. Only Claude Code
itself runs outside. Esc goes one step back, Ctrl+C quits.

iTerm2 and WezTerm show custom icons for the items, Terminal.app and other terminals show emoji. An `icons=emoji` or
`icons=images` line in `~/.config/agentmeister/config` (or `MNRH_ICONS`) picks one explicitly. iTerm2 3.7 asks once
whether to allow the pictures. Answer Yes with "Remember my choice". `tools/icons.py` draws the icons, and the PNGs
live in `share/agentmeister/icons`.

`AGENTMEISTER_PLAIN_MENU=1` brings back the plain inline lists. `AGENTMEISTER_NO_MENU=1` skips the menu and goes
straight to the project list.

## Choosing a project and a session

`agentmeister open` lists the folders in the projects folder with their current branch and last commit date. Move with
↑↓ and press Enter. A digit jumps to that item (`0` is the home folder, `1` then `0` is the tenth), letters filter the
list by name, and Esc clears the filter or exits.

If the project has saved sessions, you can then resume one of them or start a new one (Enter means new). Newest
sessions come first, with time, size, number of messages and title. Empty sessions (only `/clear` and the like) are
hidden, and so are sessions open in other windows, so two copies of Claude never write to one file. This step is
skipped with `--new` and when the arguments after `--` already include `--continue`, `--resume`, `--session-id` or
`--print`. `open_claude` passes `--new`.

## Caffeinate or normal

Then you pick a mode the same way.

- caffeinate (Enter) runs `caffeinate -is`, so the Mac doesn't sleep from inactivity or on AC power while the session
  runs. The screen can still turn off. Use it for long tasks and for Remote Control from your phone, since a sleeping
  Mac drops the session.
- normal runs `claude` as is.

`-k` and `-n` choose the mode without asking, and everything after `--` goes to claude, for example
`agentmeister orbit -k -- --continue`.

Sessions that `open_claude`, `/parallel` and the menu open start without caffeinate and without Remote Control. To
change that, use `agentmeister defaults mode caffeinate` and `agentmeister defaults remote-control on`.
`agentmeister defaults restart-update off` makes `/restart` skip `claude update` (`agentmeister restart --update` still
updates), and `agentmeister defaults ask-model opus` picks the model for `/ask`.

## Closed lid

caffeinate doesn't help with a closed lid on battery, the Mac sleeps anyway. `agentmeister lid setup` gets around that.
It asks for your sudo password and installs `/etc/sudoers.d/mnrh-pmset`, a passwordless rule for exactly
`pmset -a disablesleep 1` and `pmset -a disablesleep 0`. In the app the lid tile at the bottom of the sidebar does the
same, and the password is asked in a macOS window.

From then on each caffeinate session starts a watcher. It turns `disablesleep` on while at least one such session is
alive and off two minutes after the last one ends, which covers a restart with `claude update`. It also lets go when
the battery drops to 15% (`agentmeister lid battery <%>` sets another level), with a notification. A Mac in a closed bag gets hot, so keep an eye on that yourself.

`agentmeister lid` shows whether the watcher holds the lid now. `off` turns the mode off and keeps the rule, so `on`
brings it back without a password. `release` lets go until the next caffeinate session, and `remove` turns the mode off
and deletes the rule. The watcher's log is `~/.local/state/mnrh/lid.log`.
