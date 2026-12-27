# Notifications

[Русский](ru/notifications.md)

When agentmeister notifies you on the Mac, which channels can send the same to your phone, and how to answer permission
requests from Telegram.

## On the Mac

`agentmeister setup` installs the `UserPromptSubmit`, `Stop`, `StopFailure` and `Notification` hooks (asynchronous,
Claude doesn't wait for them). If you set agentmeister up before one of them appeared, the app, `agentmeister doctor` and
`agentmeister notify` say that a hook is missing. A macOS notification arrives when Claude

- asks for permission to use a tool or asks a question (including one from an MCP server),
- finishes a turn that took longer than 20 seconds (`agentmeister notify after <sec>` changes that),
- has been waiting for an answer for a minute with no "done" notification,
- was cut off by an error or a limit, however short the turn was,
- goes on after a usage limit has reset, or stopped waiting for the reset.

The title is the project and what happened, followed by the session title and the start of the answer. If you're
already looking at that tab (Terminal or iTerm2 in front with that tab selected) or at the IDE window Claude runs in,
there's no notification. Clicking it opens the right tab in Terminal and iTerm2 (by tty, like `/restart`) and the app
window in Android Studio, VS Code and others. A new notification from the same session replaces the old one, and after
your next prompt it's removed from Notification Center.

If an agent of a workflow asks for permission, the text names it: "Agent build:api from api-review asks to allow Bash: …".

`agentmeister notify test` sends a test notification, and `notify off` and `on` turn them off and on.

The desktop app also notifies you when the [CI checks](claude-code.md#pull-requests-and-ci-checks) of the open tab's pull
request fail or all pass, once per commit and through the same phone channels.

### When a turn is cut off

A limit, an expired sign-in or a server error ends the turn without an answer. The tab gets a red dot, and "waiting" in the
header and the menu bar list it with the reason, for example "turn cut off: limit until 15:45". A banner over the terminal says
the same and offers what helps:

- Retry types "continue" into the prompt and sends it. It does so only when you click, and only into an empty prompt.
- Sign in opens the sign-in window.
- Keep the Mac awake until 15:45 turns on the tab's Stay awake button and turns it off by itself after the reset, once
  the agent is done. Claude Code usually continues after a reset on its own, but not while the Mac sleeps. If the reset is
  more than a day away, Claude Code doesn't wait for it, and the button isn't there.

The close button on the banner also removes the red dot. The state goes away by itself as soon as the session works again.
It takes Claude Code's `StopFailure` hook, so only Claude Code tabs have it. The error text is shown without links and is
never run or opened.

### When the session still waits for something

A turn can end while a background command, an agent or a monitor is still running, or with a wakeup scheduled (`/loop`,
a reminder). Claude goes on by itself, so instead of "Done" the notification says "Turn finished, waits for 1 command"
or "Turn finished, wakes up at 14:30". It comes once per prompt of yours, however often the session wakes up, and only
after a turn longer than the same 20 seconds. "Done" comes when nothing is left, with the time since your prompt. A
server you keep running in the background counts too: while it runs, you get "Turn finished, waits for 1 command" and no
"Done".

In the app such a tab has a clock instead of the green dot, and the row under the tabs shows when the session wakes up and why.
Closing, restarting or changing the route of the tab asks first and names the schedules. Claude Code usually brings recurring
ones back when the session is reopened, one-time ones may be lost. A recurring run starts up to half an hour later than
scheduled, so its time is given as "about". `agentmeister ps` shows the same at the end of the line.

It takes a Claude Code version that lists background work in the `Stop` hook. With an older one everything works as before.

### Sounds

Each event has its own sound: the agent finished, the agent asks, a subtask finished (a background agent, a background
command or a whole workflow). Pick them in Settings › Notifications › Sounds: a click only plays a sound, the Choose
button sets it. A question plays one sound, even when both the app and the banner report it.

| Group | What's in it |
|---|---|
| Agentmeister | eleven sounds of our own, from the quiet Glow to the insistent Knock |
| iPhone | the alert tones that come with macOS (Chord, Tri-tone, Note and others). They're played from the system; if this Mac doesn't have them, the group isn't shown |
| macOS | the system alert sounds |
| Your files | any sound you add: mp3, m4a, m4r, wav, aiff, ogg, up to 20 MB, the first 5 seconds are played |

Samsung, Pixel and other phone sounds belong to their makers, so they aren't bundled. Copy the file from your phone and add it.

By default "finished" plays Chord from the iPhone group (Prompt if there are no such tones), a question plays Question, a
subtask plays Subtask.

The same from the terminal:

```sh
agentmeister notify sound                    # what is chosen and the list
agentmeister notify sound ask Knock          # done, ask or subtask
agentmeister notify sound subtask off        # no sound for this event
agentmeister notify sound done default       # back to the default
agentmeister notify sound add ~/Downloads/Whistle.ogg
agentmeister notify sound remove file:Whistle
```

### The Notify app

<img src="icon.png" width="48" alt="agentmeister Notify">

Notifications are shown by a small app, `~/Library/Application Support/agentmeister/agentmeister Notify.app`, built
from `share/agentmeister/notify/main.swift`. The first time, macOS asks whether it may show notifications, and on the
first click, whether it may control Terminal or iTerm2.

The build converts the opaque 1024×1024 PNG at `share/agentmeister/icon.png` to `AppIcon.icns`, and macOS rounds the
corners. Notify rebuilds the helper when the PNG changes. Notification Center can show the previous icon until you log
out or restart.

## Phone channels

The same notifications can also go to your phone through one or more channels. Each channel is set up on its own in
Settings › Notifications › To your phone (Add channel) or with `agentmeister notify <channel>`, and each has its own
mode. The modes are off, when you're away from the Mac, and always.

You count as away when the screen is locked or the mouse and keyboard sat idle for `agentmeister notify away <sec>`
(2 minutes by default). All channels share this setting. If you're looking at Claude's tab but have walked away, the
notification only goes to the phone.

If you leave right after the notification, it still reaches the phone once you count as away. A question or a
permission request waits for that for up to 30 minutes, as long as Claude still needs the answer. A finished turn goes
out only if you left within a minute of it, since later you have seen it on the Mac.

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

There's no channel that pushes through Firebase or APNs directly. A device token there belongs to one app, and sending
needs that app's server key (a Firebase service account or an Apple .p8 key), which only the app's author has. Bark and
ntfy hold such keys on their servers, and Tossling's server sends through its own Firebase project.

### Text of a push

A push has the project and the session name in the title, for example `agentmeister: Fix the picker`, and the message
in the text. That is `Permission needed. Bash` for a question or a permission request, and the agent's last answer
when it is done. Telegram gets the same two lines. The [webhook](#webhook) keeps its own fields. Where the service has
priorities, questions and permission requests go with a higher one than "done".

"Title" in the table means only the project and what happened are sent, without the session name, the question or the
command. On a server that isn't yours the text can hold a command the agent asks to allow.
`<channel> body full | title` switches it on every channel except Telegram.

### Tokens and send errors

Tokens and keys live in the macOS Keychain under `agentmeister.notify`, never in the config. Both the settings window
and the CLI pass them through stdin, and they reach `security` through stdin too, so they don't show up in `ps`. A
failed send is logged to `~/.cache/agentmeister/notify/errors.log` and shown on the channel's card until the next
successful send or `<channel> test`.

A message goes to all channels at the same time, from a separate process. A channel that doesn't answer holds up neither
the others nor the notification on the Mac.

agentmeister doesn't follow redirects. If a server at `http://` sends you to `https://`, the message doesn't arrive and
the error names the new address, so set that one. A webhook may answer 302 or 303 after it took the request, as Google
Apps Script does, and that counts as sent.

## Telegram

`agentmeister notify telegram` connects a bot. Create it with @BotFather and enter the token (or copy it and run the
command outside a terminal, and agentmeister takes the token from the clipboard and clears it), then press Start in the
chat with the bot.

The token is kept in the Keychain under the account `telegram`. Before 1.28.1 the service was `mnrh-telegram`, which is
copied over and kept for older versions until `telegram off`.

The chat id and the button switch are in `~/.config/agentmeister/proxy/switches`, which a proxied session can't change,
so a program in it can't send your requests to someone else's chat. They move there from `config` by themselves, and
nothing has to be connected again. From a proxied session `telegram setup`, `telegram off` and `telegram approve` say so
and change nothing: use a regular terminal or Settings.

`telegram test` sends a test message, `telegram always` sends every time, and `telegram off` disconnects and deletes
the token. `telegram away <sec>` does the same as `agentmeister notify away <sec>`.

### Answering permission requests

Permission requests can also be answered from Telegram. `agentmeister notify telegram approve on` turns it on (off by
default) and adds a blocking `PermissionRequest` hook to `~/.claude/settings.json` (`agentmeister setup` installs it
too, with a 600-second timeout). `agentmeister notify telegram approve off` turns it off.

When Claude asks for permission and you're away from the Mac, the bot sends the project, session title, tool and
command or path with "Allow" and "Deny" buttons, and Claude gets your answer. The regular "permission needed" message
isn't sent there a second time. While you're at the Mac, nothing goes to Telegram. If you walk away and Claude is still
asking, the request goes there then. If you come back to the Mac, nobody answers within 9.5 minutes, or Telegram can't
be reached, the hook exits without a decision and Claude asks in the terminal as usual. The message then says so and
loses its buttons.

Questions (`AskUserQuestion`) and plan approval don't go to Telegram. Only presses from the chat that pressed Start
during setup count, and each message's buttons carry a random id that is valid for that one request.

### With the Agentmeister phone app

Without the phone app, the hook only waits for you to leave the Mac or to answer there. With the [Agentmeister phone
app](remote.md) paired, the hook also waits for an answer from the phone, whether you're at the Mac or not, and that
includes questions and plans. Claude Code shows its own prompt in the terminal at the same time, and the first
answer counts. When you come back to the Mac, only Telegram drops out and the phone can still answer.

### Codex requests

Codex CLI gets the same hook in `~/.codex/hooks.json` (`agentmeister --harness codex setup`, then trust it in
`/hooks`). Codex runs it before showing its own dialog and waits for it, so Codex requests go to Telegram and to the
[Agentmeister phone app](remote.md) only while you're away from the Mac. The moment you're back, the hook exits
without a decision and Codex asks in the terminal as usual. While it waits, Codex shows "Agentmeister approvals".

### Who else can allow a command

Anyone who can open your Telegram (an unlocked phone, a logged-in Telegram Desktop or web session) can allow a command
on your Mac, and so can anyone holding the bot token, which sits in the Keychain. Turn it on only if your Telegram
account has a password and two-step verification.

The message shows at most 600 characters of the command and hides values that look like passwords and tokens (`•••`),
so a long or masked command can't be fully read from the phone. Paths like `~/...` and `$(...)` stay visible. For a file edit it
shows the path without the text, which only the [Agentmeister phone app](remote.md) gets. Whenever something is hidden
or cut, the request in Telegram and in the phone app says that it isn't shown in full, and then it's safer to deny or
wait.
If you turned on Claude Code's own sandbox, a command that asks to run outside it comes with a warning.
An "allow" from Telegram doesn't bypass your `deny` rules in Claude Code settings. A request that
[guard](modes.md#guarding-secrets-and-destructive-commands) held because it touches keys comes with guard's warning,
but the button allows it just like the terminal prompt would.

## Tossling

[Tossling](https://github.com/Tossling/tossling-server) sends through your own Tossling server. If Tossling is
installed on the Mac and connected to that server ([install](https://tossling.github.io/docs/install/)), agentmeister
takes the server and token from `tossling config`. Subscribe to `agentmeister` in Tossling's notification settings.
The icon is the round one from `docs/icon-round.png`. Questions and permission requests use high priority. While the
[Agentmeister phone app](remote.md) gets its own push, Tossling stays silent so the same events don't arrive twice. The
phone app doesn't report CI checks, so those still come through Tossling.

`agentmeister notify tossling away` sends when you're away from the Mac, `tossling always` every time, `tossling off`
turns it off, `tossling test` sends a test (`notify phone ...` is the old name and still works). `tossling body title`
sends only the title and the project, and `tossling body full` brings the text back.

### Without the Tossling app

Without the Tossling app on the Mac, set the server by hand and give a [project publisher
token](https://tossling.github.io/docs/server/projects/) for the `agentmeister` channel. The token is read from the
prompt or from stdin and kept in the Keychain (account `tossling`). A token saved before 1.30 under
`agentmeister.tossling` is still read.

```sh
agentmeister notify tossling server https://tossling.example.com
agentmeister notify tossling token
agentmeister notify tossling away
```

`tossling server auto` goes back to the settings of the Tossling app.

## ntfy

[ntfy](https://github.com/binwiederhier/ntfy) works through ntfy.sh or your own server, with the ntfy app for
[Android](https://github.com/binwiederhier/ntfy-android) or [iPhone](https://github.com/binwiederhier/ntfy-ios).
`agentmeister notify ntfy setup` picks a random topic like `agentmeister-` plus 20 letters and digits, turns the
channel on for when you're away and prints the topic to subscribe to.

On ntfy.sh anyone who knows the topic name can read it, so keep it private. `ntfy topic new` makes a new one. For the
same reason on ntfy.sh only the title and the project are sent by default (`ntfy body full` sends everything).

For your own server use `ntfy setup --server https://ntfy.example.com`. If it requires login, `ntfy token` takes a
token (`tk_...`) or `user:password` from the prompt or stdin into the Keychain (account `ntfy`). For instant push on
iPhone your server needs `upstream-base-url: "https://ntfy.sh"`.

The other commands are `ntfy away | always | off | test`, `ntfy token off` and `ntfy forget`, which removes the
settings and the token.

## Bark

[Bark](https://github.com/Finb/Bark) sends to an iPhone through APNs without building your own app. Apple's key stays
on the Bark server, the public api.day.app or your own [bark-server](https://github.com/Finb/bark-server).

`agentmeister notify bark setup` asks for the device key or the whole URL from the Bark main screen
(`https://api.day.app/<key>/...`), keeps the key in the Keychain (account `bark`) and turns the channel on for when
you're away. Through api.day.app only the title and the project go by default.

`bark encrypt on` encrypts the title and the text with AES-256-CBC with a random IV in every push and prints the key
to enter in the app (Push Encryption, AES256, CBC, pkcs7). Then the full text goes and the server sees only the device
key. Questions and permission requests arrive as Time Sensitive.

The other commands are `bark away | always | off | test`, `bark body full | title`, `bark server <url> | auto` and
`bark forget`.

## Gotify

[Gotify](https://github.com/gotify/server) runs on your own server, with the [Android
app](https://github.com/gotify/android) (Gotify has no iPhone app).
`agentmeister notify gotify setup https://gotify.example.com` asks for an application token (Apps in the Gotify web
UI, not a client token) or reads it from stdin, keeps it in the Keychain (account `gotify`) and turns the channel on
for when you're away.

The Android app picks the notification by priority. 0 shows none, 1-3 an icon only, 4-7 come with sound, 8-10 with
sound and vibration. Questions and permission requests go with 8, "done" with 4, and
`gotify priority <questions> <done>` changes that.

The other commands are `gotify away | always | off | test`, `gotify body full | title` and `gotify forget`.

## Webhook

A webhook is a POST with JSON to any URL, for Home Assistant, n8n or your own script.
`agentmeister notify webhook setup` reads the URL from the prompt or stdin and keeps it whole in the Keychain (account
`webhook`), since a URL often carries a token. `webhook auth` adds an `Authorization` header the same way (for example
`Bearer <token>`).

The body has `agent`, `title` (the agent and what happened), `message`, `project`, `session`, `urgent`, plus `text`
and `content` with the title and the message in one string. With `webhook body title` the session name and the text
stay out.

The other commands are `webhook away | always | off | test` and `webhook forget`.

## Pushover

[Pushover](https://pushover.net/api) is a paid service that needs no server of your own.
`agentmeister notify pushover setup` asks for the User Key and the application API Token, or reads them from stdin as
two lines, and keeps both in the Keychain (accounts `pushover-user` and `pushover`). Questions and permission requests
use priority 1, which gets through quiet hours. Only the title and the project go by default (`pushover body full`
sends everything).

The other commands are `pushover away | always | off | test` and `pushover forget`.

## Apprise

[Apprise](https://github.com/caronc/apprise) passes notifications to any of its services. agentmeister doesn't keep the
service URLs. It runs `apprise` without URLs, so apprise takes them from its own
[config](https://github.com/caronc/apprise/wiki/config) (`~/.config/apprise/apprise.yml` and the other paths it reads),
and the text goes to apprise through stdin.

`agentmeister notify apprise away` turns it on once `apprise` is installed (`brew install apprise`) and the config
exists. `apprise tag <tag>` limits it to services with that tag. Only the title and the project go by default
(`apprise body full` sends everything). `apprise forget` turns it off and leaves the apprise config alone.

## Pushes from the Claude app

With Remote Control, Claude Code pushes to the Claude app on your phone itself. If the session is connected
(`/remote-control`, `--remote-control` or "Enable Remote Control for all sessions") and "Push when actions required"
is on in `/config` (`inputNeededNotifEnabled`), agentmeister doesn't send permission requests and questions to phone
channels for that session, so they don't arrive twice. The Mac notification stays.

agentmeister sees the connection through `CLAUDE_CODE_BRIDGE_SESSION_ID`, which Claude Code v2.1.199 and later sets in
hook commands while Remote Control is connected. "Done" and "waiting for you" still go out as before, because Claude
sends its own push for those only when it decides to. If `/config` shows "No mobile registered", open the Claude app
on the phone, or turn the toggle off to get these through agentmeister again.

### Remote Control and your region

The phone opens claude.ai from its own address under the same account. If the tab goes through the proxy, Anthropic
sees both the proxy exit and your real region. The QR popover of a proxied tab and the Remote Control chip's tooltip
say so. Open the session on the phone while it's on a VPN with the same exit. With the [Agentmeister phone
app](remote.md) only the Mac talks to Anthropic.
