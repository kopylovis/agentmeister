# Notifications

[Русский](ru/notifications.md)

`agentmeister setup` installs the `UserPromptSubmit`, `Stop` and `Notification` hooks (asynchronous, Claude
doesn't wait for them). A macOS notification arrives when Claude:

- asks for permission to use a tool or asks a question (including one from an MCP server);
- finishes a turn that took longer than 20 seconds (`agentmeister notify after <sec>`);
- has been waiting for an answer for a minute with no "done" notification.

The title is the project and what happened; below it are the session title and the start of the answer. If you're
already looking at that tab (Terminal or iTerm2 in front with that tab selected) or at the IDE window Claude runs
in, there's no notification. Clicking it opens the right tab in Terminal and iTerm2 (by tty, like `/restart`) and
the app window in Android Studio, VS Code and others. A new notification from the same session replaces the old
one, and after your next prompt it's removed from Notification Center.

They're shown by a small app, `~/Library/Application Support/agentmeister/agentmeister Notify.app`, built from
`share/agentmeister/notify/main.swift`. The first time, macOS asks whether it may show notifications, and on the
first click, whether it may control Terminal or iTerm2. `agentmeister notify test` sends a test notification,
`notify off` and `on` turn them off and on, and `notify sound off` mutes the Prompt chime.

The desktop app also plays a shorter, higher and quieter chime when a session's background agent or background
command finishes. It's a separate switch in Settings, Notifications, Subtask sound.

### Phone channels

The same notifications can also go to your phone through one or more channels. Each channel is set up on its own
in Settings, Notifications, To your phone (Add channel) or with `agentmeister notify <channel>`, and each has its own
mode: off, when you're away from the Mac, or always. "Away" is shared by all channels: the screen is locked or the
mouse and keyboard sat idle for `agentmeister notify away <sec>` (2 minutes by default). Where the service has
priorities, questions and permission requests go with a higher one than "done".

| Channel | Phones | Server | Text by default | Source |
| --- | --- | --- | --- | --- |
| Telegram | any | Telegram's | full | [Bot API](https://core.telegram.org/bots/api) |
| Tossling | Android, iPhone | your own | full | [tossling-server](https://github.com/Tossling/tossling-server) |
| ntfy | Android, iPhone | ntfy.sh or your own | title on ntfy.sh | [ntfy](https://github.com/binwiederhier/ntfy) |
| Bark | iPhone | api.day.app or your own | title, full when encrypted | [Bark](https://github.com/Finb/Bark) |
| Gotify | Android | your own | full | [gotify/server](https://github.com/gotify/server) |
| Webhook | any | your own URL | full | |
| Pushover | Android, iPhone | Pushover's | title | [API](https://pushover.net/api) |
| Apprise | any | per apprise config | title | [apprise](https://github.com/caronc/apprise) |

A push has the agent and the project in the title, for example `Claude Code: agentmeister`, and the session name
and the message in the text: `Fix the picker: Permission needed. Bash` for a question or a permission request,
`Fix the picker: <the last answer>` when the agent is done. Telegram gets the same two lines. The webhook keeps its
own fields, see below.

"Title" means only the agent, the project and what happened are sent, without the session name, the question or
the command: on a server that isn't yours the text can hold a command the agent asks to allow.
`<channel> body full | title` switches it. Tokens and keys live in the macOS Keychain under `agentmeister.notify`,
never in the config. Both the settings window and the CLI pass them through stdin, and they reach `security` through
stdin too, so they don't show up in `ps`. A failed send is logged to `~/.cache/agentmeister/notify/errors.log` and shown on
the channel's card until the next successful send or `<channel> test`.

There's no channel that pushes through Firebase or APNs directly. A device token there belongs to one app, and
sending needs that app's server key (a Firebase service account or an Apple .p8 key), which only the app's author
has. Bark and ntfy hold such keys on their servers, and Tossling's server sends through its own Firebase project.

The same notifications can go to Telegram when you're away from the Mac: the screen is locked or nobody has
touched the mouse and keyboard for 2 minutes. `agentmeister notify telegram` connects a bot: create it with
@BotFather, enter the token (or copy it and run the command outside a terminal, and agentmeister takes the token
from the clipboard and clears it), then press Start in the chat with the bot. The token is kept in the Keychain
(service `agentmeister.notify`, account `telegram`; before 1.28.1 it was `mnrh-telegram`, which is copied over and kept
for older versions until `telegram off`); the config only holds the chat id. `telegram test` sends a test message,
`agentmeister notify away <sec>` sets how long without input counts as away for all phone channels
(`telegram away <sec>` does the same), `telegram always` sends every time, and
`telegram off` disconnects and deletes the token. If you're looking at Claude's tab but have walked away, the
notification only goes to Telegram. Send errors are logged to `~/.cache/agentmeister/notify/errors.log`.

Permission requests can also be answered from Telegram. `agentmeister notify telegram approve on` turns it on
(off by default) and adds a blocking `PermissionRequest` hook to `~/.claude/settings.json` (`agentmeister setup`
installs it too, with a 600-second timeout). When Claude asks for permission and you're away from the Mac, the bot
sends the project, session title, tool and command or path with "Разрешить" and "Отклонить" buttons, and Claude
gets your answer. If you come back to the Mac, nobody answers within 9.5 minutes, or Telegram can't be reached,
the hook exits without a decision and Claude asks in the terminal as usual; the message then says so and loses its
buttons. While you're at the Mac, the hook exits at once and changes nothing. Questions (`AskUserQuestion`) and
plan approval stay on the Mac. Only presses from the chat that pressed Start during setup count, and each
message's buttons carry a random id that is valid for that one request. When the request is already in Telegram
with buttons, the regular "permission needed" message isn't sent there a second time.
`agentmeister notify telegram approve off` turns it off.

Codex CLI gets the same hook in `~/.codex/hooks.json` (`agentmeister --harness codex setup`, then trust it in
`/hooks`). Codex runs it before showing its own dialog and waits for it, so Codex requests go to Telegram and to the
Agentmeister phone app only while you're away from the Mac. The moment you're back, the hook exits without a decision
and Codex asks in the terminal as usual. While it waits, Codex shows "Agentmeister approvals".

The trade-off: anyone who can open your Telegram (an unlocked phone, a logged-in Telegram Desktop or web session)
can allow a command on your Mac, and so can anyone holding the bot token, which sits in the Keychain. The message
shows at most 600 characters of the command and hides values that look like passwords and tokens, so a long or
masked command can't be fully read from the phone; the message says so, and then it's safer to deny or wait. An
"allow" from Telegram doesn't bypass your `deny` rules in Claude Code settings. A request that guard held because
it touches keys comes with guard's warning, but the button allows it just like the terminal prompt would. Turn it
on only if your Telegram account has a password and two-step verification.

Or to [Tossling](https://github.com/Tossling/tossling-server) on your phone, through your own Tossling server. If
Tossling is installed on the Mac and connected to that server ([install](https://tossling.github.io/docs/install/)),
agentmeister takes the server and token from `tossling config`. `agentmeister notify tossling away` sends when you're
away from the Mac, `tossling always` every time, `tossling off` turns it off, `tossling test` sends a test
(`notify phone ...` is the old name and still works). Subscribe to `agentmeister` in Tossling's notification
settings. The title starts with Claude Code or Codex, and the icon is the round one from `docs/icon-round.png`. Questions and permission requests use high priority.
`tossling body title` sends only the title and the project, without the session name, the question or the command;
`tossling body full` brings the text back.

Without the Tossling app on the Mac, set the server by hand and give a
[project publisher token](https://tossling.github.io/docs/server/projects/) for the `agentmeister` channel. The
token is read from the prompt or from stdin and kept in the Keychain (`agentmeister.notify`, account `tossling`).
A token saved before 1.30 under `agentmeister.tossling` is still read.

```sh
agentmeister notify tossling server https://tossling.example.com
agentmeister notify tossling token
agentmeister notify tossling away
```

`tossling server auto` goes back to the settings of the Tossling app.

Or to [ntfy](https://github.com/binwiederhier/ntfy): ntfy.sh or your own server, with the ntfy app for
[Android](https://github.com/binwiederhier/ntfy-android) or [iPhone](https://github.com/binwiederhier/ntfy-ios).
`agentmeister notify ntfy setup` picks a random topic like `agentmeister-` plus 20 letters and digits, turns the
channel on for when you're away and prints the topic to subscribe to. On ntfy.sh anyone who knows the topic name can
read it, so keep it private; `ntfy topic new` makes a new one. For the same reason on ntfy.sh only the title and the
project are sent by default (`ntfy body full` sends everything). Your own server:
`ntfy setup --server https://ntfy.example.com`; if it requires login, `ntfy token` takes a token (`tk_...`) or
`user:password` from the prompt or stdin into the Keychain (`agentmeister.notify`, account `ntfy`). For instant push
on iPhone your server needs `upstream-base-url: "https://ntfy.sh"`. Also `ntfy away | always | off | test`,
`ntfy token off` and `ntfy forget`, which removes the settings and the token.

Or to [Bark](https://github.com/Finb/Bark) on an iPhone: push through APNs without building your own app. Apple's key
stays on the Bark server, the public api.day.app or your own [bark-server](https://github.com/Finb/bark-server).
`agentmeister notify bark setup` asks for the device key or the whole URL from the Bark main screen
(`https://api.day.app/<key>/...`), keeps the key in the Keychain (`agentmeister.notify`, account `bark`) and turns
the channel on for when you're away. Through api.day.app only the title and the project go by default.
`bark encrypt on` encrypts the title and the text with AES-256-CBC with a random IV in every push and prints the key
to enter in the app (Push Encryption, AES256, CBC, pkcs7); then the full text goes and the server sees only the
device key. Questions and permission requests arrive as Time Sensitive. Also `bark away | always | off | test`,
`bark body full | title`, `bark server <url> | auto` and `bark forget`.

Or to [Gotify](https://github.com/gotify/server) on your own server, with the
[Android app](https://github.com/gotify/android) (Gotify has no iPhone app).
`agentmeister notify gotify setup https://gotify.example.com` asks for an application token (Apps in the Gotify web
UI, not a client token) or reads it from stdin, keeps it in the Keychain (`agentmeister.notify`, account `gotify`) and
turns the channel on for when you're away. The Android app picks the notification by priority: 0 none, 1-3 an icon
only, 4-7 with sound, 8-10 with sound and vibration. Questions and permission requests go with 8, "done" with 4;
`gotify priority <questions> <done>` changes that. Also `gotify away | always | off | test`, `gotify body full | title`
and `gotify forget`.

Or to a webhook: a POST with JSON to any URL, for Home Assistant, n8n or your own script.
`agentmeister notify webhook setup` reads the URL from the prompt or stdin and keeps it whole in the Keychain
(`agentmeister.notify`, account `webhook`), since a URL often carries a token. `webhook auth` adds an `Authorization`
header the same way (for example `Bearer <token>`). The body has `agent`, `title` (the agent and what happened),
`message`, `project`, `session`, `urgent`, plus `text` and `content` with the title and the message in one string.
With `webhook body title` the session name and the text stay out. Also `webhook away | always | off | test` and
`webhook forget`.

Or to [Pushover](https://pushover.net/api), a paid service that needs no server of your own.
`agentmeister notify pushover setup` asks for the User Key and the application API Token, or reads them from stdin as
two lines, and keeps both in the Keychain (`agentmeister.notify`, accounts `pushover-user` and `pushover`). Questions
and permission requests use priority 1, which gets through quiet hours. Only the title and the project go by default
(`pushover body full` sends everything). Also `pushover away | always | off | test` and `pushover forget`.

Or through [Apprise](https://github.com/caronc/apprise) to any of its services. agentmeister doesn't keep the
service URLs: it runs `apprise` without URLs, so apprise takes them from its own
[config](https://github.com/caronc/apprise/wiki/config) (`~/.config/apprise/apprise.yml` and the other paths it
reads), and the text goes to apprise through stdin. `agentmeister notify apprise away` turns it on once `apprise` is
installed (`brew install apprise`) and the config exists. `apprise tag <tag>` limits it to services with that tag.
Only the title and the project go by default (`apprise body full` sends everything). `apprise forget` turns it off
and leaves the apprise config alone.

With Remote Control, Claude Code pushes to the Claude app on your phone itself. If the session is connected
(`/remote-control`, `--remote-control` or "Enable Remote Control for all sessions") and **Push when actions
required** is on in `/config` (`inputNeededNotifEnabled`), agentmeister doesn't send permission requests and
questions to phone channels for that session, so they don't arrive twice; the Mac notification stays.
agentmeister sees the connection through `CLAUDE_CODE_BRIDGE_SESSION_ID`, which Claude Code v2.1.199 and later
sets in hook commands while Remote Control is connected. "Done" and "waiting for you" still go out as before:
Claude sends its own push for those only when it decides to. If `/config` shows "No mobile registered",
open the Claude app on the phone, or turn the toggle off to get these through agentmeister again.

Remote Control and the region: the phone opens claude.ai from its own address under the same account. If the tab goes
through the proxy, Anthropic sees both the proxy exit and your real region. The QR popover of a proxied tab and the
Remote Control chip's tooltip say so. Open the session on the phone while it's on a VPN with the same exit.
