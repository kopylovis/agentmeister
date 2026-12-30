# Your phone and another Mac

[Русский](ru/remote.md)

Answering agents from the Agentmeister phone app, and controlling another Mac from the main window.

## Phone app

The Agentmeister app for Android and iPhone sees the Mac's tabs and answers agents without the phone ever talking to
Anthropic, OpenAI or Google. Only the Mac does, on its own route, so the phone doesn't reveal your region. It works for
Claude Code, Codex and Antigravity. The iPhone app installs [from TestFlight](https://testflight.apple.com/join/vsGDyrRV).
For Android, download [the APK](https://github.com/kopylovis/agentmeister-mobile-releases/releases/latest/download/agentmeister.apk),
and all its versions are in [agentmeister-mobile-releases](https://github.com/kopylovis/agentmeister-mobile-releases).

<p>
  <img src="screenshots/iphone-tabs-dark.png#gh-dark-mode-only" width="260" alt="Tabs on an iPhone"><img src="screenshots/iphone-tabs-light.png#gh-light-mode-only" width="260" alt="Tabs on an iPhone">
  <img src="screenshots/iphone-approval-dark.png#gh-dark-mode-only" width="260" alt="A permission request on an iPhone"><img src="screenshots/iphone-approval-light.png#gh-light-mode-only" width="260" alt="A permission request on an iPhone">
  <img src="screenshots/iphone-project-dark.png#gh-dark-mode-only" width="260" alt="A project on an iPhone"><img src="screenshots/iphone-project-light.png#gh-light-mode-only" width="260" alt="A project on an iPhone">
</p>

### Connecting a phone

1. Turn access on in Settings › Remote access (or with `agentmeister remote relay <url> --page <url>` and
   `agentmeister remote on`).
2. Press Connect and choose Phone by QR code. The code works for 2 minutes.
3. Scan the code in the app or with the camera, then type the six digits from the phone on the Mac.

Each phone gets its own key. The relay decides how many devices can be online at once, usually 4. The same pane renames
and revokes devices, in the terminal it is `agentmeister remote rename <id> <name>` and `agentmeister remote forget <id>`.
Disconnecting the Mac in the phone app also removes the phone from this list. If the Mac was offline or the app is older, the
phone stays here until you revoke it. Next to a device is the version of its app. If the app is too old for this Mac, the pane asks you to update it.

The menu on a device's row sets what it may do. "Everything" is the default. "View and answer" shows tabs, answers
requests and writes to open tabs, but doesn't open sessions, close tabs, switch modes or use the browser. "Notifications
only" leaves just push. In the terminal it is `agentmeister remote access <id> all|answer|alerts`. The list button opens
the last actions made from that device, finished parallel tasks and a tab's strict mode among them. The journal keeps
where a prompt went, not its text, and stays on the Mac in `~/.config/agentmeister/remote/journal.json`.

<p>
  <img src="screenshots/settings-remote-dark.png#gh-dark-mode-only" width="720" alt="Remote access settings with the Mac, the relay and a phone online"><img src="screenshots/settings-remote-light.png#gh-light-mode-only" width="720" alt="Remote access settings with the Mac, the relay and a phone online">
</p>

### Several Macs

A phone can pair with several Macs, and while the app is open it stays connected to all of them. **Settings → Tabs of several
Macs** picks how the tabs screen shows them:

- **Pages** (default): each Mac has its own page of tabs and projects, with a row of your Macs above it. If a Mac is offline, its
  page shows the path from the phone to the Mac, where it breaks, and **Retry**.
- **One list**: whoever waits for an answer is on top, then a section for each Mac. Tap a section title to fold it.
- **Overview**: a card for each Mac, tap it to open the Mac's page.

In Pages and on a Mac's page in Overview, a request from another Mac shows in a window above the tabs, and you can answer it
there. The number on a Mac is how many agents are waiting on it.

Tap the line above the tabs for the list of Macs, where you drag them to reorder or pair one more. The list also shows the
battery, CPU, RAM and SSD of every Mac that is online. The line itself has the battery and the most alarming number once one turns yellow or red. This
needs Agentmeister 1.95 or newer on the Mac. A new session and a search
ask which Mac to use. Hold a tab and drag it to change the order of tabs, on the Mac too. The views need Android build 87 or
iPhone build 41. Builds 85 and 40 only have the list, and older ones stay connected to one Mac at a time. Settings have a page
for each Mac with its name, notifications, key check and disconnecting.

### Relay

The Mac and the phone meet on a relay. By default it is the shared `relay.monoroh.com`, which needs a key
([ask for one](https://remote.monoroh.com/access/)). You can also run your own `remote/relay/relay.py` behind TLS (see
[`remote/relay/README.md`](../remote/relay/README.md)).

The relay only connects them. It can't read the content or see device names, because the two talk Noise
([`remote/PROTOCOL.md`](../remote/PROTOCOL.md)). It does see IP addresses, when and how much you use it, and can tell your
devices apart, since each one logs in with its own token. The Mac connects out to it, and the app opens no listening port.

### Tabs and prompts

The app shows tabs with their status, route and project icon, and the tab's screen with colors, rewrapped to the
phone's width, with history above it that keeps your place. New output shows at once if the Mac runs Agentmeister 1.68
or newer. Find in the tab menu searches the tab and its history. The context and plan limits show as bars. Hold a tab
and drag it to change the order, on the Mac it changes too. A phone with full access can do this if the Mac's
Agentmeister is newer than 1.92. Rename in the menu of a Claude Code tab gives its session a new title, as `/rename`
does. It needs full access too and Agentmeister newer than 1.93.

You can prompt agent tabs, attach files and photos, pick slash commands and past prompts, and take the agent's
suggestion. Long press on send gives Send now (Ctrl+Enter in Claude Code) for a busy agent. Text already in the Claude
Code input on the Mac, such as a note after Chat in main session, shows above the prompt bar, and your prompt follows
it. The keys are Esc, Ctrl-C, arrows, y/n and digits.

You can start, resume and close agent sessions. A new one takes the agent's default route from the Mac, and you can pick
another: the cascade, a subscription or Direct, which shows a warning because the agent then runs without the proxy and
the sandbox. Files and translation to English work in the first prompt too. A new Ori Code session can use any
OpenRouter model, the Mac's default is filled in. Share with Claude Code in a Codex tab's menu opens a new Claude Code
tab with its context on the same route. These need a current Agentmeister on the Mac, with an older one the phone offers
proxied routes only. Terminal tabs are view-only.

### Answers

From the phone you can answer Claude Code permission requests, questions and plans. Heads up and You should know notes
come with their own buttons. New [host-run](proxy.md#commands-outside-the-sandbox) commands can be allowed from the
phone or the Mac window, whichever answers first.

The agent can't forge a permission answer. The Mac writes the phone's answer into
`~/.config/agentmeister/remote-answers`, which proxied sessions can't write, and binds it to a hash of what the phone
was shown. The first answer counts, whether it comes from the terminal, the phone or Telegram.

### Projects, parallel tasks and search

The Projects page shows the Mac's projects. A project has its branch, uncommitted changes, backlog and recent commits,
and a tap on a file opens its diff. Changes in a tab's menu shows the same for that tab's working copy.

From a project you can start a [parallel task](claude-code.md#parallel-tasks), which gives Claude Code its own branch and worktree, with a
copy of an open tab's conversation if you want one. When it's done, merge it through a PR or locally, or drop it. The app
warns you first if dropping would lose work.

The magnifier searches all Claude Code and Codex conversations on the Mac. You can read the end of one and resume it.

Settings on the phone switch the Mac's [modes](modes.md) and update Agentmeister there. Parallel tasks and search need
Agentmeister 1.71 or newer on the Mac, modes and updates need 1.75.

### Hiding a tab

The phone button on each tab picks Agentmeister or Claude Remote Control and can hide the tab from the phone. A hidden
conversation stays out of the session list, notes, search and past prompts after the tab is closed. To show it again,
resume it on the Mac and show the tab.

### Browser on the phone

With Browser through this Mac's proxy turned on in Remote access, the app opens sites through the Mac's proxy.
They go through the tab's subscription, or through the route chosen in New, where no session is needed. Sites see the proxy exit and its
time zone, WebRTC is off so the phone's address stays hidden, and the language stays the phone's.

### Push and phone lock

The Mac wakes the phone through the relay's push gateway (FCM and APNs). The push carries an encrypted box with the
kind of event and the start of the agent's last reply, which only the phone can open, so the relay can't read it.

The app locks with the phone's fingerprint, Face ID or PIN at launch and when you open it from a push, and its key
works only on an unlocked phone.

### Tabs outside the sandbox

Direct and Antigravity tabs run without the sandbox and can read `~/.config/agentmeister/remote` and write answers,
like any other secret of this user.

## Another Mac

The main window can control another Mac the way the phone does. The switcher above the projects picks whose tabs the
window shows. Agents on this Mac keep running, and their notifications keep coming.

<img src="screenshots/remote-mac-dark.png#gh-dark-mode-only" width="900" alt="The window controls another Mac"><img src="screenshots/remote-mac-light.png#gh-light-mode-only" width="900" alt="The window controls another Mac">

### Connecting a Mac

1. On the Mac you want to control, open Settings › Remote access, press Connect, choose
   Another Mac by link and copy the link. Access must be on
   there.
2. On this Mac, open the switcher, choose Connect another Mac, paste the link, and type the six digits it shows on the
   other Mac. Keep the QR window open there until you've typed them, because the link works only while it's open, for
   up to two minutes.

The key lives in the Secure Enclave and works after Touch ID or your password, when you switch to the other Mac and
again after the screen locks. To close access, revoke this Mac in the other one's settings. On the relay it takes one
device slot, like a phone.

While it connects, the window draws the path from this Mac through the relay to the other one. If the connection fails,
the break is on the part that didn't answer. If the other Mac allows this one notifications only, the window says so
and stops trying until you press Retry. With View and answer there, New session, the browser and closing tabs are
hidden, and the modes are only shown.

### Working with its tabs

You see the tabs and their screens, send prompts, answer questions, plans and permission requests, and open, resume
and close sessions. New sessions go through that Mac's proxy or directly, files and translation work in the first prompt too. Terminal tabs are view-only. The screen refreshes as
soon as the agent prints something. If you go back to this Mac, unsent prompts and their files wait for you to return,
until you quit the app.

Files up to 100 MB go with the prompt. Paste them with ⌘V, drop them on the tab or use the paperclip. The file is
copied to the other Mac, and the agent gets its path there. ⌘⇧T translates the prompt with that Mac's key. "Edit"
takes messages back from the Claude Code queue, and "Now" next to it sends the queue without waiting for the turn to
end. If the connection drops before the messages arrive, they go back into the prompt on that Mac. Esc, ⌃C and ⌃O in the
prompt field go to the agent, as in its terminal.
The chip on the left shows the model and effort of a Claude Code or Codex tab, and a click changes either. Claude Code also
keeps the choice for new sessions, except the `max` effort, Codex changes only this one. The levels offered are those of the
current model. Phones do the same on the model sheet of a tab.
⌃O opens and closes Claude Code's full transcript, and a new prompt closes it too. While the field is empty and the
agent shows a menu, so do the up and down arrows, Enter and Tab. Text that already stands in the prompt on that Mac,
such as an inserted note, is sent with the same buttons.

The menu bar panel follows the window. It lists that Mac's tabs, New session opens there, and this Mac shrinks to one
row that brings the window back. The icon shows when an agent waits on either Mac.

The globe in the header, ⇧⌘B and the menu bar open a browser through that Mac's proxy, without an agent tab. Pick the
cascade or one of its subscriptions, and sites see that Mac's exit. Browser through this Mac's proxy has to be on there,
in Settings › Remote access. If no proxied session is running there, that Mac starts its proxy first, which takes a few
seconds. The home network of that Mac opens only by an address you type. Pages from the internet can't reach its router
or NAS. Links from that Mac's terminal, reports, plans, notes and found conversations open the same way.

The bulb in the header opens that Mac's Claude Code notes, and a note can go straight into the prompt of its tab. ⌘F
searches the tab's screen and its history, ⌘K opens that Mac's tabs, projects and slash commands. The magnifier in the
header searches every conversation on that Mac, shows how the found one ended and resumes it.

The tab's menu has Stay awake and Strict mode, and the switcher's menu can restart Agentmeister on the other Mac.

The bottom of the sidebar is marked Remote Mac with its name and shows that Mac's modes, so humanize, guard and the rest are switched there from here. Below
them you can check that Mac for an Agentmeister update and install the downloaded one, which restarts it. Both Macs need
1.75.0 or newer for this.

### Subtasks and changes

The row under the tabs shows the agent's subtasks. Click a background agent for its task and report, or a command for
its output. A workflow is one chip, and a click opens its agents by phase. They can be watched but not stopped one by one.
An older Agentmeister on the other Mac doesn't send workflows, and an older phone app shows their agents in the common
list. Click a project to see its uncommitted changes with the diff of every file, parallel tasks, backlog and
recent commits. The Changes chip of a tab shows the diff of the folder that tab works in.

Parallel tasks can be started there, opened in a tab and finished through a PR, by a local merge or by dropping them.

### Notifications from the other Mac

Notifications from the other Mac come even while the window shows this one, when an agent asks for permission, waits
for an answer or finishes a turn. Clicking one opens that tab. They start after you first switch to that Mac and keep
coming while Agentmeister runs, on a locked screen too. Both Macs need a version that has this. Each Mac has its own
switch in Settings › Remote access.

Notifications use a separate key without Touch ID. It can't control the other Mac, but their text (title, project,
command, the start of the agent's reply) can also be read by programs on this Mac outside the sandbox, including
agents in direct tabs and Antigravity. Sessions in the proxy sandbox can't reach the key. If that doesn't suit you,
turn notifications off. The key is erased here, and the other Mac forgets it the next time the window switches to it.
