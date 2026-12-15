# Your phone and another Mac

[Русский](ru/remote.md)

## Phone app: Agentmeister for Android and iPhone

The Agentmeister phone app sees the Mac's tabs and answers agents without the phone ever talking to Anthropic,
OpenAI or Google: only the Mac does, on its own route, so the phone doesn't reveal your region. It works for
Claude Code, Codex and Antigravity. Testers get the Android app through Firebase App Distribution and the iPhone
app through TestFlight; [remote.monoroh.com](https://remote.monoroh.com) explains how to join.

- **Relay.** The Mac and the phone meet on a relay: the shared `relay.monoroh.com` by default, which needs a
  key ([ask for one](https://remote.monoroh.com/access/)), or your own
  `remote/relay/relay.py` behind TLS (see `remote/relay/README.md`). It only connects them and sees neither content
  nor which phone connected: the two talk Noise (`remote/PROTOCOL.md`). The Mac connects out to it, the app opens no
  listening port.
- **Setup.** Settings › Remote access (or `agentmeister remote relay <url> --page <url>`, `agentmeister remote on`).
- **Pairing.** Pair a phone or a Mac shows a QR code for 2 minutes. Scan it in the app or with the camera, then type the six
  digits from the phone on the Mac. Up to 3 phones, each with its own key; revoke one in the same pane or with
  `agentmeister remote forget <id>`.
- **Tabs and screens.** Tabs with their status, route and project icon; the tab's screen with colors, rewrapped
  to the phone's width, with history above it that keeps your place; the context and plan limits as bars.
- **Prompts.** Prompt agent tabs, attach files and photos, pick slash commands and past prompts, take the agent's
  suggestion. Long press on send gives Send now (Ctrl+Enter in Claude Code) for a busy agent. Text already in the
  Claude Code input on the Mac, such as a note after Chat in main session, shows above the prompt bar and your
  prompt follows it. Keys: Esc, Ctrl-C, arrows, y/n and digits.
- **Answers.** Claude Code permission requests, questions and plans; Heads up and You should know notes with their
  own buttons; new host-run commands, allowed from the phone or the Mac window, whichever answers first.
- **Sessions.** Start a session on the agent's default proxied route (never direct) and close agent tabs.
  Terminal tabs are view-only. The phone button on each tab picks Agentmeister or Claude Remote Control and can
  hide the tab from the phone. A hidden conversation stays out of the session list, notes and search after the tab is
  closed; to show it again, resume it on the Mac and show the tab.
- **Browser through the proxy.** With Browser from the phone turned on in Remote access, the app opens sites
  through the Mac's proxy: the tab's subscription, or the cascade when opened from New. Sites see the proxy exit
  and its time zone, WebRTC is off so the phone's address stays hidden, and the language stays the phone's.
- **Permission answers can't be forged by the agent.** The Mac writes the phone's answer into
  `~/.config/agentmeister/remote-answers`, which proxied sessions can't write, and binds it to a hash of what the
  phone was shown. The first answer counts: terminal, phone or Telegram.
- **Push the relay can't read.** The Mac wakes the phone through the relay's push gateway (FCM and APNs). The
  push carries an encrypted box with the kind of event and the start of the agent's last reply, which only the
  phone can open.
- **Phone lock.** The app locks with the phone's fingerprint, Face ID or PIN at launch and when you open it from
  a push, and its key works only on an unlocked phone.
- **Known limit.** Direct and Antigravity tabs run without the sandbox and can read `~/.config/agentmeister/remote`
  and write answers, like any other secret of this user.

<img src="docs/icon.png" width="48" alt="agentmeister Notify">

The build converts the opaque 1024×1024 PNG at `share/agentmeister/icon.png` to `AppIcon.icns`.
macOS rounds the corners. Notify rebuilds the helper when the PNG changes. Notification Center can
show the previous icon until you log out or restart.

Log: `~/Library/Logs/mnrh-claude-restart.log`.

## Control another Mac

The main window can control another Mac the way the phone does. The switcher above the projects picks whose tabs the
window shows. Agents on this Mac keep running, and their notifications keep coming.

Notifications from the other Mac come even while the window shows this one: an agent asks for permission, waits for an
answer or finishes a turn. Clicking one opens that tab. They start after you first switch to that Mac and keep coming while
Agentmeister runs, on a locked screen too. Both Macs need a version that has this. Each Mac has its own switch in
Settings › Remote access.

Notifications use a separate key without Touch ID. It can't control the other Mac, but their text (title, project, command,
the start of the agent's reply) can also be read by programs on this Mac outside the sandbox, including agents in direct
tabs and Antigravity. Sessions in the proxy sandbox can't reach the key. If that doesn't suit you, turn notifications off:
the key is erased here, and the other Mac forgets it the next time the window switches to it.

1. On the Mac you want to control: Settings › Remote access, Pair a phone or a Mac, Copy link. Access must be on there.
2. On this Mac: the switcher, Connect another Mac, paste the link, and type the six digits it shows on the other Mac.
   Keep the QR window open there until you've typed them: the link works only while it's open, for up to two minutes.

You see the tabs and their screens, send prompts, answer questions, plans and permission requests, and open, resume and
close sessions. Files up to 100 MB go with the prompt: paste them with ⌘V, drop them on the tab or use the paperclip. The
file is copied to the other Mac, and the agent gets its path there. ⌘⇧T translates the prompt with that Mac's key, and Edit
takes messages back from the Claude Code queue. The bulb in the header opens that Mac's Claude Code notes, and a note can go
straight into the prompt of its tab. ⌘F searches the tab's screen and its history, ⌘K opens that Mac's tabs, projects and
slash commands. Sessions open only through that Mac's proxy. Terminal tabs are view-only.

Esc and ⌃C in the prompt field go to the agent, as in its terminal. While the field is empty and the agent shows a menu, so do
the up and down arrows, Enter and Tab.

The row under the tabs shows the agent's subtasks: click a background agent for its task and report, or a command for its
output. Click a project to see its uncommitted changes with the diff of every file, parallel tasks, backlog and recent
commits; the Changes chip of a tab shows the diff of the folder that tab works in. Parallel tasks can be started there, opened in
a tab and finished through a PR, by a local merge or by dropping them. The magnifier in the header searches every
conversation on that Mac, shows how the found one ended and resumes it. The screen refreshes as soon as the agent prints
something. The tab's menu has Stay awake and Strict mode, and the switcher's menu can restart Agentmeister on the other Mac.

The key lives in the Secure Enclave and works after Touch ID or your password: when you switch to the other Mac and again
after the screen locks. To close access, revoke this Mac in the other one's settings. It counts towards the same limit of 3 devices as phones.
