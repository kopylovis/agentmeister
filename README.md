<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/agentmeister-logo-dark.png">
    <img src="docs/agentmeister-logo.png" width="480" alt="agentmeister">
  </picture>
</h1>

<p align="center">English · <a href="README.ru.md">Русский</a></p>

Agentmeister is a macOS app for AI coding agents. Claude Code, Codex and Antigravity run in tabs grouped by project.
Each tab goes online directly or through your proxy, and a proxied tab is closed in a sandbox with no other way out.

The app keeps saved sessions, notes, usage and limits, and a backlog for each project. When an agent waits for an
answer, it tells you on the Mac or on your phone. Antigravity and Ori Code support is experimental.

<p align="center">
  <img src="docs/screenshots/subtasks-dark.png#gh-dark-mode-only" width="900" alt="Agentmeister with Claude Code, Codex and terminal tabs, each through its own proxy subscription"><img src="docs/screenshots/subtasks-light.png#gh-light-mode-only" width="900" alt="Agentmeister with Claude Code, Codex and terminal tabs, each through its own proxy subscription">
</p>

## Install

Download the DMG from the [latest release](https://github.com/kopylovis/agentmeister/releases/latest) and drag Agentmeister to Applications. It is signed and notarized,
runs on macOS 26 with Apple Silicon or Intel and updates itself. You also need the Xcode Command Line Tools
(`xcode-select --install`).

The `agentmeister` command comes with the app. If your terminal can't find it, the app offers the line for `~/.zshrc`.
To get only the command, use Homebrew.

```bash
brew install kopylovis/tap/agentmeister
agentmeister setup
```

`agentmeister setup` adds hooks, commands and an MCP server to Claude Code, and `agentmeister doctor` checks the result.
[Installing and updating](docs/install.md) describes every step and how to undo it.

## Projects and sessions

The sidebar lists the projects from your folders with their saved sessions, and ⌘K finds any session, action or tool.
When sessions wait for an answer, the header says how many, and ⌘J goes from one to the next.
The panel on the right shows the tab's route, git changes and the backlog. From there you can restart the agent in the
same session, slim the session down or start with an empty context. Notes you leave on the lines of a diff go into the
agent's input as one prompt.

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/new-session-dark.png#gh-dark-mode-only" alt="New session sheet with agent, route and subscription"><img src="docs/screenshots/new-session-light.png#gh-light-mode-only" alt="New session sheet with agent, route and subscription"></td>
    <td width="50%"><img src="docs/screenshots/project-dark.png#gh-dark-mode-only" alt="Project screen with sessions, tools, backlog and a parallel task"><img src="docs/screenshots/project-light.png#gh-light-mode-only" alt="Project screen with sessions, tools, backlog and a parallel task"></td>
  </tr>
</table>

## Proxy

mihomo carries the traffic of a proxied tab, and sandbox-exec closes the direct network from the moment the agent starts.
The agent sees the time zone and language of the exit country. You can add several subscriptions, use them in order and
pick another one for a single tab. Links from the tab open in a built-in browser with the same exit. [More about the
proxy](docs/proxy.md).

On their own, Claude Desktop, claude.ai in a regular browser and direct sessions don't go through this proxy. For them
there is a switch in Settings, "Block Claude without a VPN or proxy". It only blocks and doesn't route anything. A system
filter refuses direct connections to Claude's published addresses, so nothing slips out when the VPN drops. It's off by
default and needs the administrator password. [How the shield works](docs/proxy.md#claude-shield-for-the-whole-mac).

With the shield on, Agentmeister can also open Claude Desktop through the proxy, with the time zone, language and region
of the exit country. [Claude Desktop through the proxy](docs/proxy.md#claude-desktop-through-the-proxy).

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/settings-dark.png#gh-dark-mode-only" alt="Proxy settings with the exit, the default route and three subscriptions"><img src="docs/screenshots/settings-light.png#gh-light-mode-only" alt="Proxy settings with the exit, the default route and three subscriptions"></td>
    <td width="50%"><img src="docs/screenshots/browser-start-dark.png#gh-dark-mode-only" alt="Built-in proxy browser showing the network exit"><img src="docs/screenshots/browser-start-light.png#gh-light-mode-only" alt="Built-in proxy browser showing the network exit"></td>
  </tr>
</table>

## Phone and another Mac

The phone app shows the Mac's tabs and lets you answer permission requests, send prompts and files and start sessions.
It also has the projects with their diffs, parallel tasks and search across conversations.
Only the Mac talks to the AI services, so the phone doesn't reveal your region. The same window on one Mac can also
control another.

The devices meet on a relay that can't read their messages. The shared relay needs a key, which you can
[ask for on the site](https://remote.monoroh.com/access/), and your own relay is one Python file.
[How to connect a phone or a Mac](docs/remote.md).

Install the iPhone app [from TestFlight](https://testflight.apple.com/join/vsGDyrRV). For Android, download
[the APK](https://github.com/kopylovis/agentmeister-mobile-releases/releases/latest/download/agentmeister.apk), and all its versions are in [agentmeister-mobile-releases](https://github.com/kopylovis/agentmeister-mobile-releases).

<table>
  <tr>
    <td width="25%"><img src="docs/screenshots/phone-tabs-dark.png#gh-dark-mode-only" alt="Tabs on the phone"><img src="docs/screenshots/phone-tabs-light.png#gh-light-mode-only" alt="Tabs on the phone"></td>
    <td width="25%"><img src="docs/screenshots/phone-approval-dark.png#gh-dark-mode-only" alt="A tab with a permission request"><img src="docs/screenshots/phone-approval-light.png#gh-light-mode-only" alt="A tab with a permission request"></td>
    <td width="25%"><img src="docs/screenshots/phone-choice-dark.png#gh-dark-mode-only" alt="Claude's question with options"><img src="docs/screenshots/phone-choice-light.png#gh-light-mode-only" alt="Claude's question with options"></td>
    <td width="25%"><img src="docs/screenshots/phone-browser-dark.png#gh-dark-mode-only" alt="Browser through the Mac's proxy"><img src="docs/screenshots/phone-browser-light.png#gh-light-mode-only" alt="Browser through the Mac's proxy"></td>
  </tr>
</table>

## In the terminal

Run `agentmeister` without arguments to get a menu. These commands are used most often.

```
agentmeister orbit          open Claude Code in a project, the start of its name is enough
agentmeister orbit -x       the same through the proxy
agentmeister sessions       resume, search, move or delete saved sessions
agentmeister ps             running sessions and the ones waiting for you
agentmeister restore        reopen sessions after a reboot
agentmeister usage          tokens and active time by project and model
agentmeister proxy          proxy status and subscriptions
agentmeister notify         notifications on the Mac and the phone
```

## Documentation

- [Installing, updating and setting up Claude Code](docs/install.md)
- [All commands and the menu](docs/cli.md)
- [Slash commands, backlog, parallel tasks and release notes in Claude Code](docs/claude-code.md)
- [Codex and Antigravity](docs/codex.md)
- [Saved sessions, search, slimming and usage](docs/sessions.md)
- [Proxy, subscriptions and the sandbox](docs/proxy.md)
- [Writing rules, prompt translation, guard and build logs](docs/modes.md)
- [Notifications on the Mac, in Telegram, ntfy and other channels](docs/notifications.md)
- [The phone app, another Mac and the relay](docs/remote.md)
- [Building from source and releasing](docs/development.md)

## Contact

Questions, bugs and relay keys: [support@monoroh.com](mailto:support@monoroh.com). You can also open an
[issue](https://github.com/kopylovis/agentmeister/issues).

The screenshots show made-up projects from the app's demo mode. [app/README.md](app/README.md) explains how
the app is built.
