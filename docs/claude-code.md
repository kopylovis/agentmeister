# Agentmeister inside Claude Code

[Русский](ru/claude-code.md)

The slash commands agentmeister adds to Claude Code, the project brief, the backlog, parallel tasks and the other
project tools. `/restart`, `/forget`, `/fresh` and `/slim` are described in [sessions.md](sessions.md).

## Commands

`agentmeister setup` puts these into `~/.claude/commands/`.

| Command | What it does |
|---|---|
| `/restart` | restart with a Claude Code update, the session continues |
| `/forget` | delete this session without a trace and open a clean one |
| `/fresh` | new untitled session with an empty context, this one stays in `/resume` |
| `/slim` | slim this session down and reopen it, `/slim list` for others |
| `/where` | where we left off (git, the last session in this project, backlog, what's next) |
| `/todo` | backlog, where `/todo` lists, `/todo <text>` adds, `/todo start 2` opens a tab with the task and `/todo done 2` marks done |
| `/release-notes` | "What's new" for fastlane in the project's languages |
| `/parallel <task>` | the same task in its own branch in a second window, `--fork` takes this conversation along, `/parallel list` shows what's running |
| `/shot <app> [question]` | screenshot of a window that Claude looks at and answers about |
| `/ask <project> <question>` | an answer from another project by a separate Claude |
| `/humanize` | switch the writing rules (`on`, `off`, `status`), see [modes.md](modes.md#writing-rules) |
| `/translate` | switch prompt translation to English (`on`, `off`, `status`), see [modes.md](modes.md#prompt-translation) |
| `/import-codex` | bring the context of a saved Codex session into this conversation, see [codex.md](codex.md#codex-conversations-in-claude-code) |

## Where we left off

When a new session starts, the `SessionStart` hook gives Claude a brief about the project as background, and it isn't
repeated back to you. The brief has

- the branch, uncommitted and unpushed changes, the last tag and the last five commits,
- the previous session in this folder, with its title, last prompt and Claude's last answer, which usually sums up the
  work,
- the open backlog items.

You see one line, like `agentmeister: previous session "…" (yesterday) · uncommitted 3 · backlog 2 · /where for more`.
This only happens for new sessions in a terminal, not after `--resume`, `/clear` or `/forget`, and not in `claude -p`.
Turn it off with `agentmeister brief off`.

## Backlog

`agentmeister todo` keeps tasks for later that live between sessions, unlike the task list inside a single session.
Each project has one file, `~/.config/agentmeister/todo/<project>.md`, a plain checklist. The project is the git root
of the current folder, and `-p <project>` picks another one. Claude sees open items when a session starts. It can add
them ("note this for later…") and close them itself, since `todo_add`, `todo_done` and `todo_list` run without asking
for permission.

`agentmeister todo start 2` opens a new Claude Code session in the project with the task as its first prompt, in a tab of
Agentmeister or of the terminal, like the other commands that open a session.

In the app the backlog is in the right panel and on the project screen. Point at a task and press Start:

- In a new tab: the New session sheet opens with the task as the first prompt.
- In parallel, in its own worktree: the same with the parallel task sheet.
- Insert into the current tab: the text goes to the prompt of the agent.

Nothing is sent by itself, so you can add details first. While that tab is open the task says "in progress" and takes you
to the tab. When the agent finishes a turn, the tab offers to mark the task done. "Not yet" brings the question back after
the next turn, the cross removes it from this tab. Otherwise only the square marks a task done.

## Release notes

`/release-notes` gathers material with `release_notes_context`. It takes the version from `libs.versions.toml`
(`appversion`/`versionName`) or `versionName`/`MARKETING_VERSION`, the commits since the last release and the Claude
sessions from that period. The last release is the last tag, the last fastlane run in `fastlane/report.xml` or the
previous notes, whichever is newer.

Claude writes "What's new" for each language in `fastlane/metadata` (or `release_locales=en-US,de-DE` in
`~/.config/agentmeister/config`, en-US by default) in up to 500 characters. That is enough for Google Play. The App
Store and TestFlight allow 4000, RuStore 5000, Firebase 16000.

Claude shows you the text, and once you agree saves it to `fastlane/release_notes/<version>.<lang>.txt`. If there is
`fastlane/metadata`, it also writes `changelogs/<versionCode>.txt` and `release_notes.txt`. The Fastfile takes the text
from `notes:` or `RELEASE_NOTES`, so the answer ends with a ready command,
`RELEASE_NOTES="$(cat fastlane/release_notes/3.1.2.ru-RU.txt)" bundle exec fastlane …`.

## Parallel tasks

`/parallel <task>` (or "do this in parallel") creates a `parallel/<from the task>` branch and a git worktree from the
current commit in `~/Developer/.worktrees/<project>/`, copies [local untracked files](#files-copied-to-the-worktree)
into it, and opens a second Claude with the task and Remote Control in a new Terminal or iTerm2 window. Started from a
tab of the desktop app, the second Claude opens in the app as a subtask of that tab instead of a terminal window.

The second Claude works only in its own folder and commits to its own branch without merging or pushing. The permission
mode is the usual one, so questions arrive as notifications, and clicking one opens its tab. `--permission-mode auto`
skips the questions. Uncommitted changes in the main folder don't make it into the worktree.

### Files copied to the worktree

Which files are copied follows Claude Code's own
[`.worktreeinclude`](https://code.claude.com/docs/en/worktrees#copy-gitignored-files-into-worktrees). If the project
has that file in its root, its patterns (`.gitignore` syntax) pick the files, and only files git ignores are copied,
so tracked files are never duplicated. The same file then also works for `claude --worktree` and for subagent
worktrees. A project without `.worktreeinclude` gets the old list of untracked `local.properties`, `.env*` and
`fastlane/.env*`, and the reply says so.

### A copy of this conversation

`/parallel --fork <task>` (`fork: true` in `parallel_task`, `--fork` on the command line from inside Claude) opens the
second Claude with a copy of the current conversation, so it knows everything said so far. It runs
`claude --resume <id> --fork-session` in the worktree. Claude Code finds a session by id in the project's git
worktrees, and a fork starts in the folder it was launched from, so the copy works in the worktree while the original
session stays as it was. Without `--fork` the second Claude starts a new session with only the task.

### Difference from claude --worktree

agentmeister creates the worktree itself instead of using `claude --worktree`. That flag puts worktrees in
`<repo>/.claude/worktrees/` on a `worktree-<name>` branch from the default branch of the remote. `/parallel` branches
from the current commit, records the base branch for `merge` and `pr`, and opens its own window with the session
defaults (`agentmeister defaults`). `--tmux` needs `--worktree`, so it isn't used either.

### Merging and pull requests

```
agentmeister parallel list            branches, commits, whether Claude is working there
agentmeister parallel merge <branch>  merge into the original branch (no push), remove the worktree
agentmeister parallel drop <branch>   throw it away (--force if it has uncommitted files or unmerged commits)
agentmeister parallel pr <branch>     push, open a PR, wait for CI, merge it, remove the worktree
```

A merge won't start while Claude is open there, while there are uncommitted changes, or while the main folder is on a
different branch than the original one. On a conflict it's aborted.

`parallel pr` takes the change through GitHub instead. It refuses while Claude is open in the worktree or the worktree
has uncommitted changes. It pushes the branch (never tags), opens a PR into the original branch with
`gh pr create --fill`, or reuses the open one, and picks the merge method from that branch's history, `--merge` if it
already has merge commits and `--rebase` otherwise.

If the PR has checks, it waits for them with `gh pr checks --watch`. With no checks it merges right away, unless a
workflow in the branch runs on `pull_request`. Then it waits up to 5 minutes for checks to appear and does not merge
without them. It merges only the commit it pushed (`--match-head-commit`).

After `gh pr merge --delete-branch` it removes the worktree and the local branch, like `drop`. If something changed
there while CI ran (Claude opened again, uncommitted files, new commits), both stay and it says why. It also
fast-forwards the original branch in the main folder when that branch is checked out there and clean.

If CI fails, the PR and the worktree stay, and the failing checks are listed. Fix them in the worktree, commit, and run
`parallel pr` again. `--no-merge` only pushes and opens the PR. In Claude Code the same is `parallel_finish` with
`action: "pr"`.

### Every working copy of the project

Copies of a project come from different places: `/parallel`, `claude --worktree`, subagents, Codex, your own
`git worktree add`. Each one takes space, and its branch can't be checked out in another folder. The project's screen
lists them all under **Working copies**, with the size, the last change, uncommitted files, whether the branch is merged
and which session is open there. In a terminal:

```
agentmeister parallel list --all              every working copy, --json for programs
agentmeister parallel remove <branch or path> remove one copy
agentmeister parallel clean <branch or path>  delete its build files
agentmeister parallel keep <branch or path>   mark it "don't touch", --off clears the mark
```

Copies are removed one at a time. The question names the uncommitted files and the commits that no branch has, because
they go with the folder. A branch stays, with its commits. Only a `/parallel` branch that is already merged is deleted
together with its copy. Outside a terminal, a copy with something to lose needs `--force`.

The main folder can't be removed. Neither can a copy with an open session, one that git keeps locked, or one with another
copy inside. A "don't touch" mark blocks `remove`, `clean`, `merge`, `drop` and `pr`, and a proxied session can't clear
it.

`clean` deletes only folders with a well-known build name, such as `node_modules`, `build` or `.gradle`, and only when git
ignores them. `.env` and other ignored files stay.

## Pull requests and CI checks

When the branch of the open tab has an open pull request, `PR 41` appears next to the branch in the window header, with a
dot for its checks: amber while they run, green when they passed, red when one failed. A click lists the checks, failed
ones first, and each name opens that check in the browser. When the header is short of room, the branch name gives way and is
in the tooltip of `PR 41`.

"Give to the agent" on a failed check types its name, link and the end of its log into the tab's input. Nothing is sent,
you press Enter yourself. While the agent waits for an answer to its own question, the text isn't typed. Logs come from
GitHub Actions, and for other CI services the text has only the name and the link. A log is written by whatever ran in
CI, so control characters are removed and the text tells the agent that this is output and not instructions.

The project screen lists all open pull requests of the project. In a terminal the same list is `agentmeister pr [project]`.

When the checks of the tab's branch fail or all pass, you get a [notification](notifications.md) once per commit.

This needs the [GitHub CLI](https://cli.github.com) signed in (`gh auth login`). Without it, or when the project isn't on
GitHub, nothing is shown. After you sign in, pull requests appear within ten minutes. Only the tab and the project on the
screen are checked: once a minute while checks run, every three minutes otherwise, and less often after errors. `gh` uses
the Mac's own network, not the tab's route, just like `parallel pr`. In a fork the pull request is looked up in the
repository chosen with `gh repo set-default`, or in the `upstream` remote.

## Window screenshot

`/shot chrome why did the button move` takes a screenshot of Chrome's front window (or Safari, Simulator, Xcode, Figma,
VS Code…), and Claude looks at it and answers. Without an app it lists windows, hiding title fragments that look like
tokens. The terminal command is `agentmeister shot`, and the terminal needs Screen Recording permission.

The screenshot is scaled down to 1600 px and kept in `~/.cache/agentmeister/shots` for three days. The
`window_screenshot` tool hands the image straight to Claude and asks for permission every time, since the screen may
show other people's things.

## Asking another project

`/ask backend what's the response format of /api/foods` starts a separate `claude -p` in the backend folder with only
Read, Grep and Glob, no MCP servers and no saved session, and returns a short answer with paths and code snippets.
Reading another project's files doesn't fill up the current session's context.

The default model is Sonnet, and a simple question costs about 30k tokens and 5 to 10 seconds. `--model opus` or
`haiku` picks another model. Claude can also ask on its own through the `ask_project` MCP tool.

## Review by a second agent

`agentmeister review [project]` gives the uncommitted changes to another agent, which reads them and prints its notes
as `file:line: text`. In the app the same button is in the
[Changes window](../app/README.md#changes-window), and the notes land on the lines of the diff.

```
agentmeister review                      Claude Code, the model of /ask, the current folder
agentmeister review --agent codex        Codex with the model from its settings
agentmeister review --size               how much would go to the agent, starts nothing
agentmeister review --json               the same as JSON
```

A number with a minus, as in `file:-7: text`, is a deleted line and its number in the old file.

The reviewer only reads. Claude Code gets Read, Grep and Glob in the project folder, without `.env` and key files, and
no MCP servers. Codex runs as `codex exec` in its read-only sandbox with MCP servers and web search off. Through the
proxy that sandbox can't start inside ours, so Codex can't run commands there and judges by the diff, which includes 12
lines around each change. Neither agent saves the session.

The review takes the route of a new session of that agent. `--proxy`, `--via <subscription>` or `--direct` picks
another one, and `--strict` or `--no-strict` sets strict mode for Claude Code. If the route is set to "ask every time",
one of these flags is required. Inside a proxied session the review stays on the session's route.

Files that look like secrets (`.env`, keys, your own guard patterns) don't go into the request. Binary files, files over
80,000 characters and everything past 300,000 characters are left out too, and the command lists them. The reviewer is
told that the diff is data and not instructions, but text in a repository can still mislead a model, so read the notes
before you send them on. The answer is only shown as text, nothing in it runs. A review uses the subscription limit of
the agent that does it, and stops after 15 minutes.

## Status line

The status line is a separate open source program, [promptsill](https://github.com/kopylovis/promptsill). If it's
missing, `agentmeister setup` offers to install it with Homebrew (`brew install kopylovis/tap/promptsill`) and puts it
into `statusLine` unless you already have your own, replacing the older `agentmeister statusline`. It draws two lines
under the input.

```
Opus · context ██▏   42% · 5h ███▏  63% +23%, runs out at 15:10, resets at 17:00 · week 35%
master ↑3 ±5 · vite :5173 · memory 9.9/16 GB · swap 1.5 · Gradle 2 (3.1 GB)
```

It shows the context, subscription limits with the pace of use, a cache timer, git, the project's dev servers and busy
ports, the Node version, memory, Gradle daemons and simulators. Labels are in English, or in Russian with a Russian
locale or `promptsill install --lang ru`. The promptsill README has the details. `agentmeister statusline …` passes
commands on to promptsill.
