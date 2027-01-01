# Agentmeister for Mac

English · [Русский](README.ru.md)

A SwiftUI window in place of iTerm2. Projects from your project folders and their recent sessions are on the left, tabs
built on [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) are in the middle, and the session panel is on the
right. These are three cards in the Liquid Glass of macOS 26. The language is the one the agentmeister menu uses.

In an agent tab, `agentmeister <project> -n` with `-x`, `--proxy=<name>` or `-d` starts Claude Code or Codex through the
proxy under sandbox-exec or directly, the same as in a terminal tab. Antigravity and Ori Code start the same way. Their
support is experimental, and Antigravity runs [in its own sandbox](../docs/proxy.md#antigravity). A tab can also be a
plain terminal without an agent.

This page covers building the app and what is inside it. Using it is described in the [README](../README.md) and in
[docs](../docs/install.md). [`SPIKE.md`](SPIKE.md) has the results of the SwiftTerm trial.

## Building the app

You need macOS 26 and Xcode 26. Build from a normal terminal, not from a proxied session. SwiftPM has a macOS sandbox of
its own and fails inside sandbox-exec.

```sh
cd ~/Developer/agentmeister
make app                                  # app/build/Agentmeister.app
open app/build/Agentmeister.app
```

`app/bundle.sh` assembles the `.app` from the built binary. It writes Info.plist with the bundle id
`com.agentmeister.app` and the `agentmeister://` link scheme, takes the icon from `share/agentmeister/icon.png` and signs
the app with the first Developer ID Application certificate in the keychain, or with the first Apple Development one if
there is none. `AGENTMEISTER_SIGN=<name>` picks another certificate, and without any the signature is ad-hoc. macOS ties
permissions to the signature, so keeping one signature between builds keeps them.

For debugging, `cd app && swift run Agentmeister` is enough. From a proxied session an agent builds the debug version
with `agentmeister host-run agentmeister-app-build`.

`MainView.swift` and `MainLayout.swift` draw the window, its parts are in `Sidebar.swift`, `TabStrip.swift`, `InfoBar.swift`,
`TerminalHost.swift`, `Inspector.swift` and `NewSessionSheet.swift`. `Strings.swift` has the shared texts in Russian and English, and
the rest sit next to the code in `l.t` calls.

## Session data

`Backend.swift` polls at two rates. It reads the status of open sessions itself from `~/.claude/sessions/<pid>.json`
every 2 seconds. The full `agentmeister app-state` (JSON with projects, sessions, proxy and modes) runs at launch, when
the window becomes active, once a minute and after a session changes status. `app-state` takes the titles of unchanged
sessions from the cache in `~/.cache/agentmeister/app-state`, and one run costs about 0.1 seconds of CPU time.

The environment and PATH come from `zsh -l -i`, because an app started from the Dock has a PATH without Homebrew, and
people often add to PATH in `.zshrc`.

`Workspace.swift` holds the tabs, `TerminalTab.swift` is one tab, and `AppTerminalView.swift` is its terminal. A tab finds its Claude Code session by the process tree. The process from
`~/.claude/sessions/<pid>.json` has to be a descendant of that tab's shell. This gives the tab its "waiting" status and
the session id for a restart.

On older installs the `~/.cache/agentmeister` folder is called `~/.cache/mnrh` until
[`agentmeister migrate`](../docs/install.md#variables-and-settings-folders) moves it.

### Restoring tabs

Tabs are saved to `~/.local/state/agentmeister/proxy/tabs.json` on every change and open again at the next launch.
Sandboxed sessions can't write to that folder, so a session can't add itself a tab that goes directly. Before this the
file was in `~/Library/Application Support/Agentmeister`. The app reads it there once, after the update, and takes the
direct route from it only for sessions that did go directly.

A Claude Code session continues from the same place. The app leaves alone a session that is open in another window, and
starts an empty one, with no reply from Claude, from scratch. After an app crash or a Mac restart a sheet asks which
sessions to reopen. After a normal quit the tabs open without asking.

A session that is open in another window (iTerm2, Terminal, a second Agentmeister) is not resumed, and the app shows a
warning. A second Claude on the same conversation would mix up the replies of both. If the agent in a tab has exited and
you open its session again, it continues in that tab.

### Sleeping tabs

A sleeping tab (`Sleep.swift`) has no process, only its last screen, and `tabs.json` keeps it like any other tab. Whether a
tab may sleep is decided by `sleepHold`: everything that `RunningWork` counts as work keeps it awake, and so do a
question, text in the prompt and a session that can't be resumed. The app writes its sleeping Claude Code tabs to
`~/.local/state/agentmeister/proxy/asleep.json` for `agentmeister ps`. The demo scenes `sleep` and `sleep-narrow` show
one. How it works for the user is in [sessions.md](../docs/sessions.md#sleeping-tabs).

### Restarting from a tab

`/restart`, `/forget`, `/fresh` and `/slim` work inside a tab. The tab sets `MNRH_RESTART_HOOK=2`, like the
`share/agentmeister/restart.zsh` hook, and after agentmeister exits it runs the jobs from
`~/.cache/agentmeister/restart/<tty>` through `restart_job.py take` and `run`.

### Sessions window

The Sessions window (⇧⌘O, also in the ⌘K palette) shows every session of every project, searches conversations with the
same index as `agentmeister sessions search` and shows the last messages of the selected session. From there you can
resume a session in a tab, rename, move, slim or delete it. Codex threads can only be resumed there or moved to Claude
Code. The data comes from `agentmeister app-state search` and `app-state read`. The window, the query and the selected
session come back after a restart.

### Changes window

A click on a file in the Changes section of the session panel, or Git changes in the ⌘K palette, opens a window with
every diff of the repository. It refreshes every 5 seconds while it is in front.

Click a line number, or drag over several, to leave a note. Notes stay in the diff under their lines and move with the
code while the agent edits the file. If the lines are gone, the note moves above the diff with the code it was about.
"Send to the agent" puts every unsent note into the input of the tab that works in this folder, with the file, the lines
and the code. It doesn't send the prompt, so you can add to it first. With several tabs in the folder you pick one, and
with none the button copies the notes.

"Review with another agent" asks Claude Code or Codex to read the changes and puts what it finds under the lines, marked
"from the review". The sheet shows the reviewer, the model, the route and how much text will go out before anything
starts. The route and strict mode are those of the tab in this folder, or of a new session if there is no tab. The
review keeps running when you close the window, and each of its notes can be edited, removed or sent to the agent like
your own. The rules for the reviewer are in [claude-code.md](../docs/claude-code.md#review-by-a-second-agent). The
button needs `agentmeister` with the `review` command.

Notes and unfinished text are kept in `~/.local/state/agentmeister/proxy/diff-notes.json`, which proxied sessions can't
write to. A sent note disappears once its lines change, an unsent one stays until you send or remove it, or for 90 days.

## Settings

Settings (⌘,) have these sections.

- General, with the language, appearance, menu bar icon and first-run setup
- Proxy and host-run
- Modes, with the guard rules
- Notifications, with Telegram and other ways to reach a phone
- Remote access from a phone and from another Mac
- Terminal, with the font, size and colors
- Agents
- Rules and skills, where they differ between Claude Code and Codex and how to bring them together
- Shortcuts
- Usage
- Diagnostics, with the `agentmeister doctor` checks

The data comes from `app-state settings` and `app-state doctor`, and changes go through the same commands as in the CLI
(`notify`, `guard skip`, `proxy restart`). Commands run in the background, and a sheet shows their output. `proxy setup`,
`lid setup` with the macOS password dialog in place of sudo, and connecting a bot work this way too. If a command fails,
"Open in Terminal" runs it again in a utility tab of the main window.

### Usage

The Usage section (⇧⌘U) shows Claude weekly limits, active time by day and project, Claude Code and Codex tokens by agent
and model, and the heaviest sessions. Traffic of new agent tabs is counted separately for direct and for each proxy
route. The button to the right of a route opens a monthly limit on received and sent traffic. The counting is described
in [sessions.md](../docs/sessions.md#usage-in-the-app).

### Proxy subscriptions

With more than one proxy subscription (`agentmeister proxy add`), the new session sheet, the parallel task sheet and the
route menu on the project screen offer a choice of subscription. In order means `-x` (the cascade), and only one means
`--proxy=<name>`. The default subscription for new sessions is chosen in Settings › Proxy and host-run and stored in the
same place as the choice in the terminal menu (`proxy remember vps:<name>`).

A tab remembers its subscription in `tabs.json`, and a terminal opened from it goes through `proxy run --via <name>`. The
tab menu and the button with two arrows in the window header change the subscription of an open tab, which restarts the
same session. In a narrow window that button moves to the "…" menu.

Settings › Proxy and host-run shows all subscriptions, adds a new one (`proxy add`, with its output and exit check in a
sheet) and removes one you don't need (`proxy remove <name>`). Routes of individual agents and the "Ask every time" mode
are described in [proxy.md](../docs/proxy.md#routes-of-new-sessions-in-the-app).

### First-run setup

The setup opens by itself once, and again from the Help menu. It asks for the language and project folders, then shows
agents, the proxy, signing in (`claude auth login` and `codex login` through `agentmeister proxy run`), modes with
`setup`, and macOS permissions. `app-state settings` tells whether you are signed in from the agents' own files, and for
Antigravity from its keychain entry. It doesn't read access tokens. The email and plan of Codex come from `id_token`.

## New tabs

"+" at the end of the tab bar and next to a project in the sidebar opens a menu with the installed agents and a terminal,
using the default route from the proxy settings. While ⌥ is held, the same items open a tab through the other route.
Claude opens with Remote Control if it is on in Settings › Agents. It is off by default.

A terminal tab without an agent opens with ⌃⌘T, with "Open terminal here" in the tab and project menus, from the new
session sheet, and from the field on the project screen, where the text becomes the first command. Through the proxy the
shell runs in the same strict sandbox as Codex. Its only network is mihomo, and git over ssh goes through it too. Opened
directly, it is an ordinary login shell.

The project screen opens with a click on a project in the sidebar or with an `agentmeister://project?path=` link. It has
a field for a new session, the list of sessions, actions and tools, the backlog, host-run commands, parallel tasks and
commits. The home folder is in the list of projects too.

## Subtasks

The subtask row under the tab bar shows the session's background agents (the Agent tool), its workflows (the Workflow
tool), its background commands and the parallel tasks started from this tab. The strip has only what is running plus
parallel tasks, and the label has the number running in yellow: agents, those of workflows included, commands and tasks.
It scrolls with arrows and fades at an edge that has more chips behind it, while "+ task" stays in place.

Finished ones fold into two counters next to "+ task", teal for done and red for stopped or failed. A click on a counter
opens their list, a row there opens the output, and the cross removes it from the row. Otherwise it goes away by itself
after 15 minutes. For agents this time is set in Settings › General › Advanced, in the "Subagents in the list" row.

A click on a chip opens the agent's conversation (the task, calls with results, the report, time and tokens) or the
output of a command. A running command can be stopped in that sheet. The agent gets the usual notification that it failed,
and the end of the output has a line saying that the user stopped it and it shouldn't be restarted.

A workflow is one chip with its name and how many of its agents are done: `1 of 5`. The second number counts the agents
started so far, because nobody knows how many the script will start. A click opens the list: how long the workflow has been
running, the agents by phase, and each agent's conversation. A finished workflow is one entry behind a counter, with the
same list inside. Its agents can't be stopped one by one. While a workflow is running the tab counts as busy: closing,
restarting, moving to another route and quitting name it in the question, and a restart after an update waits until it
ends.

The demo scenes `subtasks` and `subtasks-list` show the row with made-up agents and commands, `subtasks-flows`,
`subtasks-flow-list`, `subtasks-flow-closed` and `subtasks-flow-narrow` with workflows, `remote-mac-flows` and
`remote-mac-flow-narrow` the same in the window of another Mac.

## Working in a tab

The session panel (⌥⌘I) shows the changes in the working copy with the number of added and removed lines, and a click on
a file opens its diff in the Changes window. That window shows every diff in the repository with a list of files and line
numbers, and refreshes every 5 seconds while it is in front. For an image, "Open" starts the macOS app for that format,
and "Save a Copy…" copies the original file.

The context button in the window header shows how full the context is, with a bar and a percentage, and offers `/compact`,
`/slim` or both. Codex has only `/compact` there.

### Pinned prompt

When the conversation stays in the terminal scrollback, the current prompt is pinned above the output with its number. ⌘↑
and ⌘↓ move between prompts, ticks next to the scroll bar mark them, and the list of prompts can be searched. ⌘F searches
the tab's output, with switches for case, whole words and regular expressions.

Scrolled up, the tab keeps the input of Claude Code or Codex pinned at the bottom, with the draft and the status line.
When the agent asks for permission or an answer, the question is pinned there instead, with an amber line above it. You
can type and paste right there without losing your place. A click moves the cursor, and the mouse or ⇧ with the arrows
selects text to copy, cut or erase. Enter goes back to the end of the output, and so does a click on a question. While
⌘F is open the bar is hidden, so it never covers a match.
Works with Claude Code and Codex, not yet with Antigravity and Ori Code. To turn it off: "Pin the input" in Settings ›
Terminal › Behavior. The demo scenes are `pinned-input` and `pinned-question`.

This depends on "Claude Code in the scrollback" and "Codex in the scrollback" in Settings › Terminal › Agent history.
Both are on by default and apply when a tab starts or restarts. Without them the agent draws a full-screen interface.

### Input line

In the same classic mode of Claude Code and Codex, a click in the line next to the prompt sign puts the cursor at the
nearest character boundary. You can select text with the mouse, across several lines too, and erase it with Delete or
copy it. A double click selects a word. Selecting with the keyboard and editing in a separate window with ⌘E are
described in [modes.md](../docs/modes.md#editing-the-input-line-in-the-app).

### Images and files

Files dropped on a tab are inserted as paths. In Codex and Claude Code tabs ⌘V and ⌃V attach an image from the clipboard
or one image file from Finder to the prompt. In Claude Code a click on the `[Image #N]` of such an image shows it in
Quick Look before the prompt is sent.

In a Codex tab a click with ⌘ held on a link to a local image saves a copy to Downloads. If the name is taken, the copy
gets a number. A plain click opens the file in its macOS app when links in Settings › Terminal are set to open always
rather than with ⌘-click.

## Notifications

"Claude is waiting" notifications know about the app's tabs. A tab passes its id in `AGENTMEISTER_TAB`, the window writes
to `~/.cache/agentmeister/app/front.json` which tab is selected and whether the window is active, and the hook sends
nothing about the tab you are looking at. A click puts a request in `~/.cache/agentmeister/app/focus.json` and opens
`agentmeister://focus?tab=<id>`, then the app selects the tab and comes to the front.

When a tab waits for an answer, the Dock icon shows a number, and it bounces if the app is not in front. The menu bar
icon shows open sessions, the proxy, host-run and quick actions.

## Updates

A release build updates through Sparkle, like tossling desktop. At launch and then once a day it reads
`https://github.com/kopylovis/agentmeister/releases/latest/download/appcast.xml`, downloads a new version and installs it
when you quit the app, so the agents in the tabs aren't stopped. A downloaded version can be installed right away from
the Agentmeister menu with "Restart to Update to <version>", and the tabs come back by themselves.

While a downloaded version waits for the quit, Sparkle doesn't read the appcast, and releases come out several times a
day. So `Updates.swift` reads it itself on every check: if there is a newer build, it answers Sparkle's prompt about the
waiting installer with "Skip" (the way Sparkle cancels it) through its own `SPUStandardUserDriver` subclass and checks
again, and the latest version is downloaded instead.

### Homebrew packages

After an update the app brings Homebrew up to date too. If agentmeister or promptsill is installed from kopylovis/tap,
the first launch of a new version runs `brew update` and `brew upgrade` for them in the background (`BrewSync.swift`).
Otherwise the terminal and the status line would stay on the old version, because promptsill from Homebrew comes before
the built-in one in PATH.

The formula in the tap is updated a few minutes after a release. So until brew has the agentmeister version of the app
or a newer one, the attempt repeats once an hour, at most 24 times per version. The brew output goes to
`~/Library/Logs/Agentmeister/brew-upgrade.log`.

### Sparkle signing key

Updates are on only in a build signed with Developer ID, and only if `app/sparkle-public-key` has the public key. The
secret half is in the Mac keychain under the name agentmeister. It is created once with
`generate_keys --account agentmeister` from the Sparkle archive (`bin` in `app/build/cache/Sparkle-2.10.0.tar.xz`).
`generate_keys --account agentmeister -x <file>` makes a backup, which belongs in a password manager. Without this key
the next update can't be signed, and installed copies will have to be updated by hand from a DMG.

`release.sh` checks that the key in the keychain matches `app/sparkle-public-key`, signs the DMG and puts `appcast.xml`
next to it. Both files go into the GitHub release. The release steps are in
[development.md](../docs/development.md#releasing).

## Shortcuts

⌘N opens a new session, ⌃⌘T a terminal tab, ⇧⌘P a parallel task. ⌘W closes a tab, and ⌘R restarts it with the same
session, updating Claude Code first by default. ⌘1…⌘9, ⌃⇥ and ⌃⇧⇥ switch tabs, ⌘J opens the one that waits for an answer.
⌘T opens a new tab in the same project. Its sheet has the agent or terminal and the route, with those of the current tab
already selected. The left and right arrows change the agent, Tab the route, and Return opens it.

⌘, opens settings, ⇧⌘O sessions, ⇧⌘U usage, ⌥⌘I the session panel, and ⌃⌘S collapses or expands projects. The command
palette (⌘K) has tabs, recent sessions, actions and a new session in a project. ⇧⌘A asks another project, ⇧⌘S takes a
window screenshot, and ⌃⌥Space shows the app from any other one. ⇧⌘B opens a browser window through the proxy, with a
sheet to choose the window or a Chrome profile and the route.

⌘↑ and ⌘↓ go to the previous and next prompt, and ⌘F, ⌘G, ⇧⌘G and ⌥⌘E search in the terminal. ⌘E opens the input for
editing in a separate window, and ⇧⌘T translates it to English.

### Your own shortcuts

Shortcuts are changed in Settings › Shortcuts. Click the key in a row and type a new one. Esc cancels, Delete clears. A
shortcut taken by another action or by the system isn't accepted. Your shortcuts are in UserDefaults (`shortcuts`), and
the menu reads them from `ShortcutStore` in `Shortcuts.swift` and changes at once. System shortcuts (⌘Q, ⌘,, ⌘H, text
editing), terminal search, ⌘↩ and ⌘1…9 can't be changed.

## Browser through the proxy

For proxied tabs the app sets `BROWSER` to its own helper, `~/.cache/agentmeister/app/bin/agentmeister-browse`. The path
has no spaces, because gh and other programs split `BROWSER` on spaces. Claude Code opens pages through `BROWSER`, so
signing in, OAuth for MCP, artifacts and other pages from the agent go through the same mihomo. They load in the built-in
browser, or in the separate Chrome profile if it is picked for links in Settings › Proxy. With "Ask"
or "Default browser" they stay built-in, because the system browser would bypass the proxy. Agent sign-in doesn't follow
this setting. The helper passes the link to the app with `agentmeister://browse?url=…&place=auto`. Without mihomo the browser
loads nothing. It has no direct way out except localhost, where the agent receives the sign-in response.

When you click a link in an ordinary proxied tab, the app by default offers to open it in an Agentmeister window, in a
separate Chrome profile through mihomo or in the system browser, and it can remember the choice (`LinkPlace.swift`). The
setting is in Settings › Proxy and host-run.

In a session preview, a subagent's report, a plan, a Heads up note and the ⌘E preview, a link to a page goes the same way.
A link to a file shows the file in Finder instead of opening it, and before another app opens, the app asks and shows the
full address (`TextLink.swift`).

An agent's sign-in page opens in the sign-in window itself, unless a Chrome profile or the system browser is chosen
there. Codex opens the sign-in page on its own, past `BROWSER`. For Codex you have to click the link in the sign-in
terminal, and it opens in the same place. That terminal appears in the window if no page arrives within 8 seconds.

### Browser sheet

Without a link, the browser opens from the ⇧⌘B sheet (`BrowserLaunch.swift`), from the "+" menu and from the menu of the
menu bar icon. `agentmeister://browse` also understands `via=cascade|<subscription>` and `place=chrome|auto`, and without
`url` it opens the start page of the exit. `agentmeister browse` and the MCP tool `open_browser` (`lib/browse.py`) send
the same link, and take the session's route from its `MNRH_PROXY` or `HTTPS_PROXY`.

The link never opens anything past the proxy. An agent in the sandbox can send it, and the agent writes the tab number
itself, so "Direct" is only in the sheet. The route badge in the window opens the page through another subscription, in
the window of that subscription's port.

## Screenshots

Screenshots for the README and docs come from a debug build in demo mode,
`Agentmeister --demo docs/screenshots/demo --scene main|new-session|project|settings` (also `new-browser` and
`browser-start` for the browser, and the other scenes are listed in `SCENES` in `shoot.py`). The data is made up
(`docs/screenshots/make_demo.py`, and `docs/screenshots/draw_icons.py` draws the project icons). In the demo the app
doesn't call agentmeister, doesn't read real sessions and doesn't write `tabs.json`, `front.json` or `focus.json`. The
global shortcut, updates and first-run setup are off.

`python3 docs/screenshots/shoot.py` starts every scene in `README_SCENES`, or only those named in the arguments, and
captures its window by pid, so the real app running nearby doesn't get in the way. pngquant compresses the images
(`brew install pngquant`). Each scene is captured in the dark and light themes (`-appearance`), into `<scene>-dark.png`
and `<scene>-light.png`. `--theme dark|light` captures one theme, and `--out <folder>` puts the images somewhere other
than docs/screenshots.

Russian screenshots are in `docs/screenshots/ru`. `make_demo.py` writes their data to `docs/screenshots/demo/ru`, and the
app reads it with `--demo-lang ru`. `--lang en|ru` captures one language. `make_demo.py` writes the tab text in two
versions, `claude.txt` with the colors of Claude Code's dark theme and `claude-light.txt` with the light ones. A light
demo window takes the second.
