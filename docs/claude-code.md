# Agentmeister inside Claude Code

[Русский](ru/claude-code.md)

## Commands in Claude Code

`agentmeister setup` puts these into `~/.claude/commands/`:

| Command | What it does |
|---|---|
| `/restart` | restart with a Claude Code update, the session continues |
| `/forget` | delete this session without a trace and open a clean one |
| `/fresh` | new untitled session with an empty context, this one stays in `/resume` |
| `/slim` | slim this session down and reopen it; `/slim list` for others |
| `/where` | where we left off: git, the last session in this project, backlog, what's next |
| `/todo` | backlog: `/todo` lists, `/todo <text>` adds, `/todo done 2` marks done |
| `/release-notes` | "What's new" for fastlane in the project's languages |
| `/parallel <task>` | the same task in its own branch in a second window; `--fork` takes this conversation along; `/parallel list` |
| `/shot <app> [question]` | screenshot of a window that Claude looks at and answers about |
| `/ask <project> <question>` | an answer from another project by a separate Claude |
| `/humanize` | switch the writing rules; `on`, `off`, `status` |
| `/translate` | switch prompt translation to English; `on`, `off`, `status` |
| `/import-codex` | bring the context of a saved Codex session into this conversation |

## Where we left off

When a new session starts, the `SessionStart` hook gives Claude a brief about the project as background (it
isn't repeated back to you): branch, uncommitted and unpushed changes, the last tag, the last five commits, the
previous session in this folder (title, last prompt and Claude's last answer, which usually sums up the work)
and the open backlog items. You see one line, like
"agentmeister: прошлая сессия «…» (вчера) · незакоммичено 3 · в бэклоге 2 · /where — подробнее". This only
happens for new sessions in a terminal, not after `--resume`, `/clear` or `/forget`, and not in `claude -p`.
Turn it off with `agentmeister brief off`.

## Backlog: `agentmeister todo`

Tasks for later that live between sessions, unlike the task list inside a single session. One file per project,
`~/.config/agentmeister/todo/<project>.md`, a plain checklist. The project is the git root of the current folder;
`-p <project>` picks another one. Claude sees open items when a session starts and can add ("note this for
later…") and close them itself (`todo_add`, `todo_done`, `todo_list` run without asking for permission).

## Release notes

`/release-notes` gathers material (`release_notes_context`): the version from `libs.versions.toml`
(`appversion`/`versionName`) or `versionName`/`MARKETING_VERSION`, the commits since the last release (counted
from the last tag, the last fastlane run in `fastlane/report.xml` or the previous notes, whichever is newer) and
the Claude sessions from that period. Claude writes "What's new" for each language in `fastlane/metadata` (or `release_locales=en-US,de-DE` in
`~/.config/agentmeister/config`, en-US by default) in up to 500 characters
(enough for Google Play; the App Store and TestFlight allow 4000, RuStore 5000, Firebase 16000), shows it to
you, and once you agree saves it to `fastlane/release_notes/<version>.<lang>.txt`. If there is
`fastlane/metadata`, it also writes `changelogs/<versionCode>.txt` and `release_notes.txt`. The Fastfile takes
the text from `notes:` or `RELEASE_NOTES`, so the answer ends with a ready command:
`RELEASE_NOTES="$(cat fastlane/release_notes/3.1.2.ru-RU.txt)" bundle exec fastlane …`.

## Parallel tasks

`/parallel <task>` (or "do this in parallel") creates a `parallel/<from the task>` branch and a git worktree from
the current commit in `~/Developer/.worktrees/<project>/`, copies local untracked files into it (see below), and
opens a second Claude with the task and Remote Control in a new Terminal or iTerm2 window. It works only in its own
folder and commits to its own branch without merging or pushing. The permission mode is the usual one: questions
arrive as notifications, and clicking one opens its tab. `--permission-mode auto` skips the questions.
Uncommitted changes in the main folder don't make it into the worktree. Started from a tab of the desktop app,
the second Claude opens in the app as a subtask of that tab instead of a terminal window.

Which files are copied follows Claude Code's own
[`.worktreeinclude`](https://code.claude.com/docs/en/worktrees#copy-gitignored-files-into-worktrees): if the
project has that file in its root, its patterns (`.gitignore` syntax) pick the files, and only files git ignores
are copied, so tracked files are never duplicated. The same file then also works for `claude --worktree` and for
subagent worktrees. A project without `.worktreeinclude` gets the old list: untracked `local.properties`, `.env*`
and `fastlane/.env*`, and the reply says so.

`/parallel --fork <task>` (`fork: true` in `parallel_task`, `--fork` on the command line from inside Claude) opens
the second Claude with a copy of the current conversation, so it knows everything said so far:
`claude --resume <id> --fork-session` started in the worktree. Claude Code finds a session by id in the
project's git worktrees, and a fork starts in the folder it was launched from, so the copy works in the worktree
while the original session stays as it was. Without `--fork` the second Claude starts a new session with only
the task.

agentmeister keeps creating the worktree itself instead of using `claude --worktree`: that flag puts worktrees
in `<repo>/.claude/worktrees/` on a `worktree-<name>` branch from the default branch of the remote, while
`/parallel` branches from the current commit, records the base branch for `merge` and `pr`, and opens its own
window with the session defaults (`agentmeister defaults`). `--tmux` needs `--worktree`, so it isn't used either.

```
agentmeister parallel list            branches, commits, whether Claude is working there
agentmeister parallel merge <branch>  merge into the original branch (no push), remove the worktree
agentmeister parallel drop <branch>   throw it away (--force if it has uncommitted files or unmerged commits)
agentmeister parallel pr <branch>     push, open a PR, wait for CI, merge it, remove the worktree
```

A merge won't start while Claude is open there, while there are uncommitted changes, or while the main folder is
on a different branch than the original one. On a conflict it's aborted.

`parallel pr` takes the change through GitHub instead. It refuses while Claude is open in the worktree or the
worktree has uncommitted changes. It pushes the branch (never tags), opens a PR into the original branch with
`gh pr create --fill`, or reuses the open one, and picks the merge method from that branch's history: `--merge`
if it already has merge commits, `--rebase` otherwise. If the PR has checks, it waits for them with
`gh pr checks --watch`; with no checks it merges right away, unless a workflow in the branch runs on
`pull_request`: then it waits up to 5 minutes for checks to appear and does not merge without them. It merges only
the commit it pushed (`--match-head-commit`). After `gh pr merge --delete-branch` it removes the worktree and the
local branch, like `drop`, unless something changed there while CI ran (Claude opened again, uncommitted files,
new commits): then both stay and it says why. It also fast-forwards the original branch in the main folder when that
branch is checked out there and clean. If CI fails, the PR stays open, the worktree stays, and the failing checks
are listed: fix them in the worktree, commit, and run `parallel pr` again. `--no-merge` only pushes and opens the
PR. In Claude Code the same is `parallel_finish` with `action: "pr"`.

## Window screenshot: `agentmeister shot`

`/shot chrome why did the button move` takes a screenshot of Chrome's front window (or Safari, Simulator,
Xcode, Figma, VS Code…), and Claude looks at it and answers. Without an app it lists windows, hiding
title fragments that look like tokens. The screenshot is scaled down to 1600 px and kept in
`~/.cache/agentmeister/shots` for three days. The terminal needs Screen Recording permission. The `window_screenshot`
tool hands the image straight to Claude and asks for permission every time, since the screen may show other
people's things.

## Asking another project: `/ask`

`/ask backend what's the response format of /api/foods` starts a separate `claude -p` in the backend folder with
only Read, Grep and Glob, no MCP servers and no saved session, and returns a short answer with paths and code
snippets. Reading another project's files doesn't fill up the current session's context. The default model is
Sonnet; a simple question costs about 30k tokens and 5 to 10 seconds. `--model opus` or `haiku` picks another
model. Claude can also ask on its own through the `ask_project` MCP tool.

## Status line

The status line is a separate open source program,
[promptsill](https://github.com/kopylovis/promptsill). If it's missing, `agentmeister setup` offers to install
it with Homebrew (`brew install kopylovis/tap/promptsill`) and puts it into `statusLine` unless you already have
your own, replacing the older `agentmeister statusline`. Two lines under the input:

```
Opus · context ██▏   42% · 5h ███▏  63% +23%, runs out at 15:10, resets at 17:00 · week 35%
master ↑3 ±5 · vite :5173 · memory 9.9/16 GB · swap 1.5 · Gradle 2 (3.1 GB)
```

It shows the context, subscription limits with the pace of use, a cache timer, git, the project's dev servers
and busy ports, the Node version, memory, Gradle daemons and simulators. Labels are in English, or in Russian
with a Russian locale or `promptsill install --lang ru`. See the promptsill README for details.
`agentmeister statusline …` passes commands on to promptsill.
