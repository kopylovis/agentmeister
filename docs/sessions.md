# Sessions

[Русский](ru/sessions.md)

Finding, moving, searching and slimming saved Claude Code sessions, restarting the open one, and the usage report.

## Saved sessions

Claude Code keeps sessions in `~/.claude/projects/<folder-path>/<id>.jsonl`, next to an `<id>/` folder with subagents
and large tool outputs. `claude --resume` only sees sessions of the current folder, so after you move a project its old
sessions disappear from the list. `agentmeister sessions` shows them all.

<img src="screenshots/palette-dark.png#gh-dark-mode-only" width="900" alt="Palette with sessions, projects and actions"><img src="screenshots/palette-light.png#gh-light-mode-only" width="900" alt="Palette with sessions, projects and actions">

Without arguments you get every session, newest first, with time, size, folder and title (your own from `/rename`,
otherwise the one Claude made up, otherwise the last prompt). `● открыта` (`● open` in English) means the session is
open in another window and won't be touched. Pick one with the arrows, then resume it (caffeinate or normal), move it
or delete it.

- `mv <id> <folder>` moves the files into the new folder's storage and rewrites `cwd` inside the session, including
  subagents. Nothing else in the file changes, the date included.
- `rm <id>...` deletes the session together with its `file-history`, its lines in `history.jsonl` and the links to it from
  the folders of other projects.
- `clean` removes broken symlinks, sessions where Claude never answered, and folders of projects that no longer exist
  on disk (with their `memory`). It also finds folders misnamed by the old `mv`, which Claude Code can't see, and
  moves their sessions to correctly named ones. It asks about each group separately, and
  `--only empty,broken,orphans,misnamed` picks the groups.
- `resume <id> [-n] [-x|-d]` resumes a session in its own folder (caffeinate unless `-n`). Like any start, it asks about
  the network when the proxy is set up and follows the strict mode setting. `-x` and `-d` answer the question in advance.
- `rename <id> <title>` renames it, like `/rename` in Claude Code.
- `-l` prints a plain list with ids, no menu.
- `search <words>` [searches](#searching-past-sessions) all sessions of all projects, and `show <id> [N]` reads a
  session from message `N` (`-10` shows the last ten).

## Open sessions and recovery

Every session start records the session in `~/.cache/agentmeister/open/` with its folder, terminal tab, caffeinate,
proxy and launch flags, and a normal exit removes the record. Sessions started with `-i` aren't recorded.

`agentmeister ps` lists the open sessions with their state (waiting for you, working, idle) and the memory of the agent
with everything it has started, and jumps to the chosen one's tab in Terminal or iTerm2.
[Sleeping tabs](#sleeping-tabs) of the app are in the list too, marked "asleep". If the last turn was cut off by an error
or a limit, the state is "error" and the reason stands at the end of the line. A free session that
[still waits](notifications.md#when-the-session-still-waits-for-something) for background work or its own schedule says so
there too.

After a reboot, a macOS update or a crash, `agentmeister restore` reopens the sessions whose records are left, each in its
own window with `--resume`, the same mode, proxy and flags. The list shown before the question says which ones aren't
strict and which flags loosen their protection.

When two sessions work in the same git working copy, `ps` says so under the list. They edit the same files, and a commit
or a branch switch in one affects the other. A worktree and a submodule are separate copies.

## The app window

- The window header shows the open tab: its title, then the folder, branch and route, Heads up notes and the tab's controls.
- Next to the branch stands its open pull request with the state of its [CI checks](claude-code.md#pull-requests-and-ci-checks).
- Every tab shows the country of its route next to the project, for example KZ, or direct. The tooltip has the full route.
- A restart, Slim, Fresh start, Forget, another subscription, a switch to or from the proxy and strict mode ask first: what
  stops and which route comes next. Esc cancels, Enter does nothing.
- The tab's buttons in the header: phone, stay awake (a cup), context with its percentage, restart and route (two arrows). In
  a narrow window the rarely used ones move to the "…" menu.
- A click on the context opens the condense menu. It also shows the mark at which Claude Code condenses the conversation on
  its own, the size of the session file and the "Show percentage" switch. The mark follows Claude Code's rules and your
  `/autocompact` setting, so it is approximate.
- When a session asks you something, an amber "2 waiting" button appears in the header. It lists who is waiting on this Mac,
  in other windows and on your other Macs, whose turn was [cut off](notifications.md#when-a-turn-is-cut-off) and which tabs have
  finished since you last looked. A permission request can be
  answered Yes or No right in the list. A long one opens in its tab first, so that you see all of it. Requests get into the
  list while [remote access](remote.md) is on and at least one device is paired.
- When Claude Code offers a rule for such a request, the list has "Don't ask again" next to Yes and No, with the exact rule
  above it, for example `Bash(swift build *)`. "Yes, until the session ends" lasts while this Claude Code is open, and a
  restart of the tab drops it. "Yes, always in this project" saves the rule in the project's `.claude/settings.local.json`,
  for a worktree in the main checkout. `/permissions` in Claude Code shows the rules and removes them. There is no such
  button when guard held the command, when the command isn't shown in full or has something hidden, when Claude Code also
  wants to change the mode or add a folder, when the rule is too broad (`Bash(python3 *)` allows any code), and for Codex.
  The phone and Telegram answer only yes or no.
- When another agent works in the same working copy, "1 more agent here" appears next to the branch in the header. Its
  menu names the agents and opens their tabs. The new session sheet and the project's screen say the same before you
  start, with a "Start in its own worktree" button. It's only a hint, you can start in the same folder.
- ⌘J goes to the next waiting tab, round and round. When no one else is waiting, it goes to the next finished one.
- On a project's screen the right panel belongs to that project: its backlog, open pull requests, host-run commands,
  parallel tasks, [working copies](claude-code.md#every-working-copy-of-the-project) and latest commits. ⌘K acts on the
  open project too. The preview of a saved session shows its project the same way. The tab beneath can't be restarted or
  forgotten from there.
- The modes at the bottom of the sidebar are tiles, a click turns one on or off. The tooltip says what the mode does.
- Settings have a search field. It finds a single setting by its name in Russian or English, opens its section and
  scrolls to it. ⌘K finds settings as well.
- Settings › Rules and skills shows which skills Claude Code and Codex see, which copies of a skill differ, which links are
  broken and how much text the agent reads in every session. Merge turns the other copy into a link to this one, and the
  old folder goes to `~/.local/state/agentmeister/skills-backup`. `agentmeister skills` does the same in a terminal.

### Sleeping tabs

An agent that waits for your next prompt keeps its memory, often several hundred megabytes. "Put to sleep" in the tab's
menu or in ⌘K stops the agent and leaves the tab in place with its last screen and a moon. Enter, a click in the terminal
or on the selected tab resumes the same session with the same route and strict mode. A click on another sleeping tab only
shows its last screen.

Settings › General › "Put idle tabs to sleep" does it on its own after 2 or 8 hours without use. It is off by default.

- A tab stays awake while its agent works, waits for an answer or has something running in the background, and while the
  prompt has text. The menu says what is in the way.
- An agent that will go on by itself stays awake too: one waiting for a limit to reset or for its own schedule. If
  [the turn was cut off](notifications.md#when-a-turn-is-cut-off), retry it or close the notice about it first.
- A session that couldn't be resumed stays awake as well: one without an answer yet, one started with `-i`, and any
  Antigravity tab. On its own, a tab connected to Remote Control or with "Stay awake" on doesn't fall asleep either.
- The first request after a long sleep reads the whole context again and uses more of the limit.
- After a restart of the app a sleeping tab opens as a normal one.
- The phone shows a sleeping tab as one whose agent has exited. To wake it from there, resume its session from the
  project's list.
- The tooltip of a tab shows the memory of its processes, and for a sleeping one how much it has freed.
- Moving, slimming and deleting the session of a sleeping tab in the app waits until you close the tab.

## Slimming old sessions

A big session is mostly screenshots and tool outputs. In one 481 MB session about 330 MB were images (each stored
twice, once for the model and once for the screen), while the conversation text was a few megabytes.
`agentmeister sessions slim` cuts the old part down.

After `/compact`, Claude Code sends the model only the summary, the messages `/compact` kept (`preservedMessages`) and
whatever came after the boundary. When resuming it walks back from the last message and stops at `compact_boundary`.
The old part is only there for scrolling up, but `--resume` still parses the whole file, which makes opening slow and
memory hungry.

### What slim changes

Before the last two `/compact`s (`--keep N`), `slim` replaces screenshots with a caption
`[screenshot 1.2 MB removed: mnrh slim]` (a 1×1 image in the screen copy, so the display doesn't break) and trims outputs
longer than 8000 characters to their beginning and end. It leaves alone everything after that boundary, the messages
kept by `/compact`, the chain up to the last message, Claude's messages (they carry thinking signatures) and the file
history for `/rewind`.

The folder next to the session file (`<id>/`) is slimmed too. Saved outputs and screenshots in `tool-results` that
nothing in the model's context mentions go to the backup, and transcripts of subagents the model no longer sees are
slimmed the same way as the old part.

You lose old screenshots when scrolling up, and, if you `/rewind` to a point before those two `/compact`s, the images
and full long outputs in that old part of the conversation. `slim` doesn't shrink the context itself. When it holds
more than 200 thousand tokens, `/slim` suggests `/compact`.

### Checks and undo

Before writing, the slimmed file is checked against the original. Line count, `uuid`, `parentUuid`, types and
timestamps must match, and everything that goes into the model's context must match byte for byte. Otherwise nothing
is written. The original is compressed into `~/.cache/agentmeister/slim-backup/` and kept for 14 days.
`slim <id> --undo` restores it, along with any messages added after slimming. The session date doesn't change. Open
sessions are never slimmed.

```
agentmeister sessions slim              how much all closed sessions could free up
agentmeister sessions slim <id> --copy  a slimmed copy with a new id, to open and check
agentmeister sessions slim <id>         slim it (asks first; -y doesn't)
agentmeister sessions slim <id> --undo  restore the original
```

### Slimming the current session

From inside Claude Code use `/slim` (or ask "slim this session", which calls the `slim` MCP tool). An open session
can't be slimmed, so `/slim` works like `/restart`. It first estimates how much it would free, and if that's under 5
MB it closes nothing and says so. Otherwise Claude quits, the tab runs `agentmeister sessions slim <id> -y`, and the
session reopens with the same flags and caffeinate. After it reopens, Claude shows the size before and after, or why
slimming failed (the session is then opened as it was). `/slim list` shows what can be slimmed among closed sessions,
and `/slim <id>` slims one of them.

## Searching past sessions

Claude gets the same search as `agentmeister sessions search` through the MCP tools `session_search` and
`session_read`. Ask "how did we set up RuStore signing in recipes?" and Claude finds it in past sessions and reads the
right spot.

The index covers your prompts, Claude's answers, the commands it ran (`$ …`, or the file or pattern for other tools),
the errors those tools returned and the summaries after `/compact`. Normal tool output and system messages aren't
indexed. Of a long error only the first 600 and the last 900 characters are kept, and Claude Code's own refusals
(permission denied, "read the file first") are skipped. `roles=["error"]` (in the terminal
`agentmeister sessions search -r error <words>`) searches errors only, to find how the same error was fixed before.

### Matching words

All words must appear in one message. If no message has them all, messages with at least half of them are shown. Case
and word form don't matter, because words are reduced to their stems (a Snowball stemmer for Russian, the first Porter
steps for English). So `сессия` finds `сессии` and `signing` finds `signed`. Hyphens split words, and a hyphenated
word or a phrase in quotes must appear in that order, so `прокси-соединение` finds `прокси-соединения`. A fragment
that is already a stem, 3 letters or longer, also matches longer words (`fastl` finds `fastlane`). Common words such
as `как`, `мы`, `the` are skipped.

Results are ranked with BM25 over messages. Sessions with the best-matching messages come first, with a small bonus for
recent ones, and within a session the best snippets are shown first. The current session is excluded.

### Index files

The index lives in `~/.cache/agentmeister/sessions-index/`. `<id>.json` holds only text (about 1 MB for a 481 MB
session) and `<id>.terms.json` the stems of each message (about 40% of the text size). The first pass over all sessions
takes a few seconds (4 s for 700 MB of transcripts). After that only new lines are read, and a query takes under 0.1 s.
The `SessionStart` hook refreshes the index in the background when each session starts. When a session is deleted,
including through `/forget` and `sessions rm`, its index goes with it.

## Usage

`agentmeister usage [--days N] [--project P] [--top N]` reports local Claude Code and Codex usage over the last N days
(7 by default, today included; `--days 0` means all time). Claude gets the same report through the `usage_report` MCP
tool ("how many tokens did orbit take this week?").

<img src="screenshots/settings-usage-dark.png#gh-dark-mode-only" width="900" alt="Usage by project, model and day"><img src="screenshots/settings-usage-light.png#gh-light-mode-only" width="900" alt="Usage by project, model and day">

- Per project it shows the number of sessions, active time, model requests and tokens by kind (input without cache,
  output, cache read, cache write).
- Per model it shows the same without time.
- The heaviest sessions are listed by total tokens, with their titles.

Tokens come from the `usage` field of the model's answers in the transcripts, counted once per answer even when the
answer spans several lines, subagents included. Active time is the sum of gaps under 5 minutes between transcript
events, with the subagents' time merged in, so a long break or a night with an open session doesn't count. There are no
dollar amounts, because on a subscription tokens and time are what matter.

### Usage in the app

The Usage section of Settings (Shift-Command-U) shows Claude's weekly limits, active time by day and project, the
heaviest sessions, and token totals for each agent with its models. Codex counts come from local rollouts.

The traffic table tracks uploads and downloads through each route in newly opened agent tabs. Use the sliders beside a
route to set its monthly allowance in GB. The allowance covers all tabs using that route and renews on the first day of
the month. When it runs out, Agentmeister closes the agent connections. The shell and commands using their own sockets
keep running.

Proxy routes are counted by mihomo itself, so the count covers everything sent through that route, and running out
closes all of the route's connections. A connection that opens and closes within about two seconds can be missed.

### Stored totals

Per-day totals are kept in `~/.local/state/agentmeister/usage/<id>.json` (260 KB for 700 MB of transcripts) and, like
the search index, only new lines are read. The first run over all sessions takes about 3 s, later ones 0.05 s, and the
totals are also refreshed in the background when a session starts. A rewritten session (`slim`) is counted again from
scratch.

Totals outlive the transcripts Claude Code deletes, deleted sessions and the "Clear the cache" checkbox in the
"Restart…" window. They go only with `agentmeister usage reset -y`, the "Reset Usage…" button at the bottom of the
Usage section, or `/forget` for its own session.

## Restarting a session

`agentmeister setup` puts `restart.md`, `forget.md`, `fresh.md` and `slim.md` into `~/.claude/commands/` and registers
the `agentmeister` MCP server with the tools `restart`, `forget`, `fresh`, `slim`, `open_claude`, `open_codex`, `open_terminal`, `session_search`,
`session_read` and others (user scope, in every project). They then work in any session.

`/restart` restarts right away without involving the model, and `/restart --no-update` skips the update. You can also
ask Claude to "restart" or "update itself", and it calls the `restart` tool.

Claude Code has its own `/restart` since 2.1.288. It applies an installed update and resumes the session, on a native
install with a Pro or Max plan. agentmeister's `/restart` takes the name. It also updates Claude Code, keeps
caffeinate, the proxy and your launch flags, and works in Terminal, iTerm2 and other terminals through the zsh hook.
The built-in one stays available as `/update`.

### Forgetting a session

`/forget` (or "forget this session", the `forget` tool) makes a throwaway session. Claude quits, the conversation is
deleted from disk together with its lines in `history.jsonl`, `file-history` and `session-env`, the screen and terminal
scrollback are cleared, and a clean Claude opens in the same folder. Unlike the built-in `/clear`, nothing stays behind
in `/resume`.

To keep a session off the disk from the start, launch it with `agentmeister -i`. It sets
`CLAUDE_CODE_SKIP_PROMPT_HISTORY=1`, so Claude Code writes neither the transcript nor the prompt history. Such a
session can't be reopened, so `/restart` and `/slim` refuse in it.

### Starting a new session

`/fresh` (or "start a new session", the `fresh` tool) does the same as `/forget` but leaves the old session alone, so
it stays in `/resume`. The built-in `/clear` now does almost the same (it no longer carries the AI title over, and
`/clear <name>` labels the session you leave). `/fresh` also starts a new Claude Code process, so settings, MCP
servers, CLAUDE.md and an installed update are loaded again, with caffeinate, the proxy and your flags kept.

### What happens on restart

agentmeister finds its own `claude` in the process tree and its record in `~/.claude/sessions/<pid>.json` (session id,
folder, terminal). A separate detached process sends it SIGTERM, so Claude quits cleanly with the session already on
disk, and the same tab runs `cd <folder> && { agentmeister agent-update claude; claude --resume <id>; }`. Launch flags
(`--model`, `--dangerously-skip-permissions`, …) and caffeinate are kept. The log is
`~/Library/Logs/mnrh-claude-restart.log`.

The zsh hook is the main way to get the command back into the tab and works in any terminal (Android Studio, VS Code,
Terminal, iTerm2). `agentmeister setup` adds a line with `share/agentmeister/restart.zsh` to `~/.zshrc`. Before Claude
quits, a job is written to `~/.cache/agentmeister/restart/<tty>`, and zsh runs it before the next prompt. Jobs older
than two minutes are ignored. The hook works in tabs opened after setup.

The job is JSON data (session id, folder, mode, flags), not a shell command, because a session through proxy writes it
from its sandbox. The hook passes it to `libexec/agentmeister/lib/restart_job.py`, which accepts only known `claude`
flags and an existing folder and builds the command itself. A tab opened before the update has the old hook that ran
the job with `eval`. agentmeister no longer queues jobs for such a tab, so open a new one.

AppleScript is the fallback for Terminal and iTerm2 when the hook isn't loaded in that tab. The first time, macOS may
ask for permission to control the terminal. This is checked before quitting, so without permission Claude doesn't
quit.

After it starts, Claude shows under the input line what happened, for example
`Claude Code restarted (updated 2.1.278 → 2.1.280). Session "…" continues.`, or that the previous session was deleted
and this is a clean one. The `SessionStart` hook in `~/.claude/settings.json`, installed by `agentmeister setup`, does
this. Before quitting, a note is written to `~/.cache/agentmeister/notice/<session id>.json`, and the hook shows and
deletes it. The model doesn't see it. That's why `/forget` starts the new session with a known `--session-id`.

## Opening Claude in another project

Ask "open Claude in orbit", and Claude uses the `open_claude` tool. Without a project it returns the list of projects
(branch, last commit) and modes to the chat, and Claude asks which one. Then it opens a tab in the current iTerm2
window or a new Terminal window with `agentmeister <project> -k|-n`. Use `placement: window` for a separate iTerm2
window. From a tab of the Agentmeister app the session opens as a new app tab instead.

`settings: defaults` (the default) takes the agent's launch flags and route from the app settings. `settings: current`
copies this session's model, effort and permission mode plus its tab's route, caffeinate and Remote Control. With a
proxy set up such a tab always goes through it, and a tab limited to one subscription opens new ones through the same
one.

You can pass a first prompt and `--continue`. A first prompt with line breaks and quotes is typed as a single `$'...'`
word. Remote Control (`/rc`) is on from the start (`--remote-control <project>`), and `remote_control: false` turns it
off. The reply contains the tab or window, tty, pid and the claude.ai/code link to the session, so you can continue
from your phone or a browser.

### Codex and a terminal

`open_codex` opens Codex the same way. Its route can't be chosen: in Agentmeister it's the default Codex route from
the settings (always through the proxy when one is set up), in a terminal the same as this session. Without the app it
runs `agentmeister --harness codex <project> -k|-n <route> --new`.

`open_terminal` opens a login shell in the project folder as a new Agentmeister tab and works only from an app tab. Its
route is chosen with `route`: `default` (the terminal route from the settings), `direct`, `proxy` or a subscription
name. It can't run a command, the terminal opens empty. A direct terminal bypasses the sandbox, so
Agentmeister opens it only after you confirm it in a warning sheet; Return declines, and the question closes
by itself after two minutes.

### Opening from a proxied session

In a proxied session iTerm2 rejects Apple Events from the sandbox (`-10004`), so `open_claude` asks the
[host-run](proxy.md#commands-outside-the-sandbox) runner to open the tab, and gives you the command for ⌘T only if the
runner isn't running. The same path is available as `agentmeister host-run open <project> [-k|-n] -- [claude args]`. It
always adds `-x` and `--new` and refuses `-d`. A strict session opens a strict one: the runner looks that up in the
record the launcher left before the sandbox, not in what the session says. Claude flags that loosen protection
(`--dangerously-skip-permissions`, `--permission-mode bypassPermissions`, `--settings`, `--mcp-config`, `--plugin-dir`
and others) are refused, while `--model`, `--effort`, `--permission-mode auto` or `--resume <id>` pass.

Tabs of the Agentmeister app work the same way: the runner passes the request on and tells the app which session asks,
so a strict session gets a strict tab. Codex and Ori Code can't reach the runner, and a session started by an older
version doesn't ask it. The app doesn't know for certain who sent such a request, so while a strict Claude Code tab is
open, it opens the new one strict too.

### Folders Claude Code doesn't trust

If Claude Code doesn't trust the folder yet (no `hasTrustDialogAccepted` for it or a parent in `~/.claude.json`), no
window opens. The "Do you trust the files in this folder?" prompt can't be answered over Remote Control, and the
session would wait forever. Claude asks you in the chat and, if you agree, calls again with `trust: true`, which sets
the flag before launch. Worktrees from `/parallel` inherit trust from their project.

## Empty sessions

After `/clear` Claude starts a new session, and if you quit right away, `/resume` is left with a session that contains
only the `/clear` record and metadata. `agentmeister setup` installs a `SessionEnd` hook that deletes its own session
on exit if it has no answer from Claude and no message from you (service `/commands` don't count).

If Claude was closed with the window's close button and the hook didn't get to run, the next `SessionStart` in the
same project removes such empty sessions older than a minute in the background, as long as they aren't open in other
windows. A session with an actual conversation is never touched, and `!` commands count as conversation.
