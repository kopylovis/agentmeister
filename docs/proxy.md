# A proxy for each session

[Русский](ru/proxy.md)

Setting up the proxy, what the sandbox closes for each agent, several subscriptions and their countries, and the
programs that need to run outside the sandbox.

## Starting a session through the proxy

For Claude Code, choose the proxy in the network menu or run `agentmeister <project> -x`. Use `-d` for a direct
session.

The restriction takes effect at launch. To apply it to an open session, exit and resume through the proxy. Restarts,
`/fresh`, `agentmeister restore` and new windows from a session keep its subscription, so `/restart` and the windows
that `open_claude` and `/parallel` open from such a session also go through the server. Other Mac applications keep
their own network settings.

A restart or a restore asked for from inside the sandbox can't loosen it. Without a receipt that only a session outside
the sandbox can write, the session comes back through the proxy, at least as strict as its tab was launched, and flags
like `--dangerously-skip-permissions` or `--settings` stay only if the tab was launched with them. A restart that the
tab's own session didn't ask for is strict and drops such flags, and the tab says why.

### Claude Code

Claude sends Anthropic API requests through local mihomo, including away from home when the configured upstream is
reachable. Requests fail if the proxy goes down. macOS blocks direct connections to external ports 80 and 443,
including HTTPS over TCP and QUIC over UDP. Other HTTPS clients in the session, such as `gh`, also use mihomo. SSH on
its usual port, local servers and Unix sockets are available. Browser sign-in uses the browser's network settings.

[Strict mode](#strict-mode) closes the rest of the direct network.

### Codex and proxy run

Codex with `-x` and `agentmeister proxy run [--via <name>] -- <command>` use the strict profile. Network access is
limited to the local mihomo TCP port. Git can sign through the Unix socket named by `SSH_AUTH_SOCK` if it belongs to
the current user. Codex takes the same `-x` flags as Claude Code.

Here and in Claude Code, commands that apply a second macOS sandbox can fail with
`sandbox_apply: Operation not permitted`. Run them [outside the sandbox](#commands-outside-the-sandbox).

[Antigravity](#antigravity) and [Ori Code](#ori-code) have their own sections.

## Setting up

The proxy runs on [mihomo](https://wiki.metacubex.one) (`brew install mihomo`), which speaks VLESS (including XHTTP)
and Hysteria2 and uses the first live server from the subscription. If mihomo is missing, `setup` offers to install it
with brew, and the agentmeister formula installs it anyway. One-time setup:

```bash
agentmeister proxy setup 'https://…/sub/…' --country DE   # Clash, mihomo or v2ray subscription link
agentmeister proxy setup --upstream socks5://127.0.0.1:1080  # or your own HTTP/SOCKS5 proxy instead
agentmeister proxy test                                    # exit IP and country, direct and through the server
```

`--country` protects the account. If the server exits in another country, the proxied session refuses to start instead
of showing up from an unexpected place (see [Exit country](#exit-country)). `--only <pattern>` keeps only the servers
whose names match. `proxy setup` refuses while proxied sessions are running.

Settings, the link and the subscription live in `~/.config/agentmeister/proxy/`, readable only by you.

### Files, links and client profiles

Instead of an `https://` link, `proxy setup` and `proxy add` take

- a subscription file (a path or `file://`, Clash or mihomo YAML, base64 or links, reread on every update),
- the `vless://`, `hysteria2://`, `trojan://`… links themselves (several can come through stdin),
- a profile of Clash Verge, Mihomo Party, FlClash or ClashX Meta on this Mac, which `agentmeister proxy import` shows
  as `client:<id>`. If the client keeps the profile's link, that link is used and stays updated.

In the app the subscription sheets have "File…" and "From a client" buttons under the link field. Encrypted
`happ://crypt…` links can only be read by Happ, so use the plain `https://` one.

### Your own proxy or SSH server

`--upstream` takes your own proxy instead of a subscription, such as a corporate HTTP proxy, a Clash or Shadowsocks
client already running on this Mac, or an SSH `-D` tunnel. `socks5://`, `http://` and `https://` addresses need a
port, and a login and password go in the address (`http://user:pass@proxy.corp:3128`). mihomo reaches it the way the
system does, through lo0 for localhost and through the route's own interface otherwise (so a proxy behind a corporate
VPN works). `proxy add <name> --upstream …` adds one as another subscription.

`--upstream ssh://user@host[:port]` goes through your own server over SSH, no tunnel to keep running. mihomo uses the
`~/.ssh/id_*` key, another one with `?key=~/.ssh/name`, or a password in the address. The key isn't copied. mihomo
gets read access (`SAFE_PATHS`) only to the folder of the keys named in `ssh://` subscriptions. The server's host key
is taken from `~/.ssh/known_hosts` and pinned. Without it mihomo would accept any, so log in once with plain ssh
first.

## Several subscriptions

More subscriptions can be added next to the main one. Each gets its own name and port.

```bash
agentmeister proxy add home 'https://…/sub/…' --country KZ   # same --country and --only as setup
agentmeister proxy list                                       # names, ports and -x flags
agentmeister orbit -x home                                    # only through home, no switching
agentmeister orbit -x                                         # through all of them in order
```

Plain `-x` uses the subscriptions in order (the cascade). The main one goes first, and the next one only when no
server of the previous one answers. If the main subscription has `--country`, only subscriptions with the same country
join that order, so a session can't move to another country halfway through. Without a country on the main one, every
subscription joins the order. The others are used only through `-x <name>`, and `-x main` goes only through the main
subscription.

### Changing subscriptions

A name is lowercase Latin letters, digits and hyphens, up to 20 characters, starting with a letter. `main`, `vps`,
`direct`, `reject` and `all` are reserved. If a project has the same name as a subscription, put the project before
`-x`.

`proxy add` with a name that already exists replaces that subscription's link and settings. With `--country` it checks
the exit and keeps nothing if it is in another country. Adding or removing a subscription restarts mihomo, and
sessions through other subscriptions keep running. While sessions run only through `main` and it has no port of its
own yet, `proxy add` refuses and asks you to close them first.

`agentmeister proxy edit <name> [--country XX|-] [--only RE|-] [--link -]` changes a subscription without removing it,
and the Edit button in Settings › Proxy and host-run does the same. `agentmeister proxy country GE` sets the main
subscription's country without a new link, checks that the main exit is there and restarts mihomo, and
`proxy country -` clears it. Settings › Proxy and host-run shows a "Set country" button in the main row when it's
missing.

`agentmeister proxy remove home` removes one subscription, and plain `agentmeister proxy remove` removes the whole
setup.

### Routes of new sessions in the app

Settings › Proxy and host-run › New sessions picks the route of new sessions in the app. It can be all subscriptions
in order, one subscription, or "Ask every time" (`agentmeister proxy remember ask`). With "Ask every time" the "+"
menu shows every agent with a submenu of routes, other one-click launches open the ⌘T sheet, and the sheets start with
no route picked.

Route per agent below it gives Claude Code, Codex, Antigravity, Ori Code, the terminal or the browser a route of its
own, for example Codex always through `kz` and the browser asking each time
(`agentmeister proxy remember vps:kz --agent codex`, and `default` brings it back to New sessions). The browser window
keeps its sheet and starts on that route, or with none picked when it asks.

Update route in Settings › General, in Settings › Agents and on the update sheet picks how the agents themselves are
checked and downloaded. It can be all subscriptions in order, one subscription or direct
(`agentmeister proxy remember direct --agent updates`). On Auto they go through the proxy in order, and an update
before a tab restarts takes that tab's route. The agent keeps working while it downloads, and the tab restarts once the
agent is free. `agentmeister agent-update` in a terminal follows the picked route too. The Install buttons in Settings ›
Agents and in the first-run setup use the same route.
`/restart` inside a proxied Claude session updates from its sandbox, so it always uses the session's route. ⌘R in the
app follows the setting.

The app remembers the route each session last ran on. Resuming it from the sidebar, the library, ⌘K, usage or a
notification keeps that route, its subscription and strict mode, whatever the defaults are now. "Resume on another
route…" in a session's menu picks a different one. If the session ran through the proxy and the proxy is no longer set
up, the app asks instead of going direct on its own. A session the app has no record of takes its agent's default
route.

### Keeping one server

mihomo's fallback takes the first live server of a subscription, so the exit IP can change between sessions.
`agentmeister proxy pin [<sub>] <server>` keeps the exit on one server while it answers and exits in the right
country. If it goes down, sessions move to the other servers and come back once it's alive. `proxy servers [<sub>]`
shows the servers with their latency, and `proxy pin <sub> -` unpins. While the pinned server isn't in use,
`proxy pin` says why, and so does the server chip in the app.

The cascade takes the pinned server of the first subscription in its queue. In the app the server is picked in the
subscription row of Settings › Proxy and host-run.

### Chaining two subscriptions

`agentmeister proxy chain <sub> <via>` makes an extra subscription go out through the servers of another one (mihomo's
`dialer-proxy`). For example, a residential proxy added with `proxy add res --upstream http://user:pass@host:port` can
be chained through the VPS of `main`. The outside then sees the residential IP, and the residential provider sees the
VPS.

A chain has one link, `proxy chain <sub> -` removes it, and `proxy chain` shows them all. mihomo restarts and the exit
is checked, and a failed check rolls the change back. In the app it's the "direct / via …" menu in the subscription
row, and the tab's route shows the middle hop.

## Exit country

The exit country is checked every time mihomo starts and on every proxied launch. A session that would go out through
the wrong country doesn't start. For plain `-x` that covers the cascade exit and every subscription in the order that
has its own port. A subscription that no longer exists (removed, or a typo in `--proxy=`) stops the launch instead of
falling back to the cascade.

### Server changes during a session

The [network watcher](#network-watcher) keeps the exit country during a session too. Every 2 seconds it looks at the
server mihomo picked for each subscription in use. When mihomo moves to another server (inside the same subscription,
or to the next one in the order), the watcher closes that subscription right away, checks the new server's exit
through a separate probe port that sessions can't reach, and opens it again only if the country is right.

Otherwise it pins a live server of the right country from the same subscription. If there is none, it keeps the
subscription closed and looks again every 5 minutes, or after 30 seconds and then less and less often if a server's
country couldn't be found out (say, the network blinked). Requests are refused as if the servers were down, and new
sessions through it don't start. A closed subscription shows up in `agentmeister proxy`, as "closed" on the tab and in the
window header and as a warning in the app.

Requests sent in the up to 2 seconds before the watcher notices a switch still go through the new server. `--only` with
the country's server names avoids such switches altogether.

When the watcher or `agentmeister proxy restart` restarts mihomo under running sessions, a wrong exit is only reported
(the watcher writes it to `~/.local/state/agentmeister/proxy/watch.log`) and mihomo keeps running, so those sessions
don't lose the network.

### Check addresses

The exit check asks `https://1.1.1.1/cdn-cgi/trace` and mihomo checks servers with
`https://www.gstatic.com/generate_204`. Where either is blocked, `agentmeister proxy check-url <url>` (any Cloudflare
`/cdn-cgi/trace`) and `agentmeister proxy probe-url <url>` (answers 204 or 200) replace them. The probe URL applies
after `agentmeister proxy restart`.

### Time zone and language

A proxied session gets the time zone of its exit country in `TZ`, so through Kazakhstan the agent sees Almaty time,
not the Mac's. The zone is set at launch, and a cascade that moves to another country mid-session doesn't change it.
`agentmeister proxy timezone off` keeps the Mac's zone, `agentmeister proxy timezone Asia/Almaty` sets your own, and
`auto` goes back to the default. Git commits from such a session carry the exit country's offset.

The language works the same way. `LANG` and `LC_ALL` get the exit country's locale (`de_DE.UTF-8` through Germany,
`en_US.UTF-8` where macOS has no locale for the country, such as Georgia). Some programs then answer in that language.
`agentmeister proxy locale off` keeps the Mac's, `agentmeister proxy locale en_GB.UTF-8` sets your own.

Direct sessions and host-run commands drop this `TZ` and get the Mac's `LANG` and `LC_ALL` back.

## Strict mode

`agentmeister <project> -x --strict` (or `-x <sub> --strict`) gives Claude Code no direct network at all. The sandbox
allows only localhost and the session's own mihomo port, and closes the system DNS, so the proxy server resolves
names. `agentmeister proxy strict on` makes every proxied Claude Code session strict, including app tabs and restarts,
and `off` turns that back off. A strict session opens strict windows (`open_claude`) and restarts strict. A proxied
session can't change this setting, only a regular terminal and the app can.

`ssh`, `scp`, `sftp`, and git and rsync over ssh go through mihomo's SOCKS (wrappers in
`libexec/agentmeister/strict-bin`). `dig` and `nslookup` from `strict-bin` ask DNS through the session's own
subscription. Each mihomo port has a DNS tunnel to 1.1.1.1 on the port 50 above it (`MNRH_PROXY_DNS`). Tools that
ignore `HTTPS_PROXY` (psql, Gradle without proxy settings), `ping` and `mosh` don't work.

Addresses in private networks (10/8, 172.16/12, 192.168/16, 169.254/16) leave mihomo directly, so the router and home
machines stay reachable by IP, but not by `.local` names or through Tailscale.

A strict session may show `Not watching Artifact (could not connect)`. Claude Code looks up the live connection's server
through the system DNS, which strict mode closes, so new comments on the artifact don't arrive on their own. Creating,
updating and reading artifacts still works. Ask Claude to read the comments, or open a tab without strict mode. Only
Claude Code itself can fix this, so report it with `/feedback`.

### Checking strict mode

`agentmeister proxy test --strict` (the "Check" button next to the strict switch in Settings) runs checks from inside
a real strict sandbox. Direct TCP and DNS must be closed, and localhost, the exit via proxy and ssh via mihomo's SOCKS
must work. Run it outside a proxied session, because macOS doesn't allow a nested sandbox. Settings show the last
result.

The sandbox part of these checks (direct TCP and UDP, system DNS, localhost, about 60 ms) also runs before every strict
session starts. If something gets out past the proxy, the session doesn't start.

## Claude shield for the whole Mac

The sandbox covers agentmeister's proxied sessions. Claude Desktop, claude.ai in a regular browser and `claude` from a
plain terminal go around it. `agentmeister proxy shield on` (the "Block Claude without a VPN or proxy" switch in
Settings, Proxy) closes their direct path. A PF filter lets packets to Claude addresses out only on a tunnel interface
(`utun`, `ipsec`, `ppp`, `tun`) and refuses the rest. The shield is off by default.

The shield only blocks, it doesn't send anything through the proxy. With it on, the browser, direct sessions and a Claude
Desktop opened from the Dock reach Claude only while a VPN is on in TUN mode. Claude Desktop opened [with the
button](#claude-desktop-through-the-proxy) goes through mihomo and needs no VPN.
Proxied sessions work as before, because mihomo connects to its own server. The shield doesn't check that VPN's
country or IP.

It covers [Anthropic's inbound networks](https://platform.claude.com/docs/en/api/ip-addresses): `160.79.104.0/23`,
`153.61.224.0/22` and `2607:6bc0::/48`. The Claude API, Console and claude.ai are there. Hosts on other addresses, such
as `downloads.claude.ai` in Google Cloud, and Claude through AWS or Google Cloud stay open.

Turning it on or off asks for the administrator password and can't be done from a proxied session. The shield installs
the script `/Library/PrivilegedHelperTools/com.agentmeister.shield` and a launchd job with the same name. Once a minute
the script loads the rules, turns PF back on if another program turned it off, and checks the block. For the check it
connects around the tunnel to `192.0.2.1` (a documentation address, RFC 5737) and looks at whether the kernel's block
counter went up. The check sends nothing to Anthropic's servers. `/etc/pf.conf` isn't changed.

`agentmeister proxy shield` shows the state, and problems appear in Settings and `agentmeister doctor`. Run
`agentmeister proxy shield off` before removing Agentmeister, or the launchd job stays behind. After the Mac boots, the
shield takes effect once launchd starts the job.

### Claude Desktop through the proxy

The "Open" button in the "Claude Desktop through the proxy" row (Settings, Proxy, or the command palette) starts Claude
Desktop through mihomo on the same route as Claude sessions. The app gets the exit country's time zone, language and
region, and Claude Code inside it gets the proxy address in its environment. `proxy timezone` and `proxy locale` apply
here too. An interface language that Claude Desktop already remembers doesn't change.

Without the shield the button doesn't open Claude Desktop. Its updater ignores the proxy and connects to
`api.anthropic.com` directly, and the shield refuses those connections. So Claude Desktop updates only while a VPN is on
in TUN mode.

mihomo runs while both Claude Desktop and Agentmeister are open. If you quit Agentmeister, Claude Desktop loses its
network. From the Dock it starts without the proxy, and the button offers to restart it. The sign-in page opens in the
default browser, which goes around the proxy, so with the shield on you can sign in only while a VPN is on.

## Commands outside the sandbox

Claude runs commands that break in the sandbox, such as xcodebuild with Swift packages or firebase-tools, through
`agentmeister host-run <name> [args]`. A runner starts with the proxied session before the sandbox applies and runs
only the commands listed in `~/.config/agentmeister/host-run/commands.json`. A listed command runs as it would in a
normal terminal, with a direct network. Its output and exit code come back to the session, and Ctrl+C stops it.
`agentmeister host-run list` shows the list and `status` checks the runner.

The list guards against accidental direct traffic, not against edits to the project itself. The command runs whatever
Fastfile or script is in the folder.

### Running a command yourself

The right panel and the project screen list the commands whose folder is in this project, with the result of the last run.
The play button runs a command without arguments and starts the runner first if needed. A click on the row opens the
output, also of a command an agent has started, and there you can stop it. "Give the end of the log to the agent" pastes
the last lines into the prompt of the tab that ran the command or of another agent of this project, and you send them
yourself. ⌘K finds the commands too and opens the same sheet. Only a click in this window runs a command: not a phone,
not a link and not a request from a session.

`agentmeister host-run log` prints the recent runs in a regular terminal, `log <name>` the output of the last one, and
`stop <name>` stops a running command.

The runner keeps the output for three days in `~/.local/state/agentmeister/host-run/runs`, five runs per command and up to
the last megabyte of each. The output may hold secrets, so a proxied session can't read this folder.

### Changing the list from a session

A proxied session can't write the list, but it can ask for a change.

```sh
agentmeister host-run add myapp-beta --cwd ~/Developer/myapp --run bundle exec fastlane ios_beta
agentmeister host-run remove myapp-beta
```

The runner shows a window on the Mac with the name, the folder and the full command. The entry is written only after
you click "Allow" there with a mouse or trackpad or [allow it from your phone](remote.md#answers). If remote access is on
and a phone is connected, the request goes to both, and the first answer decides. The keyboard, a synthetic click from
the session and Accessibility can't press the button in the window, and the window is built from Swift in the runner's
own folder, which the session can't write to (the first request needs `swiftc`). While another program's window lies on
top, the button is off and the window names the program, because such a window could show a different command. Programs
that dim the screen do this too. Deny, closing the window or two minutes without an answer end with exit code 1 and leave
the file as it was.

An existing name is kept unless you pass `--replace`, and then the window shows the old and the new command. `--args`
lets the session append arguments. The runner rewrites the whole file through a temporary file and keeps the other
entries.

### Editing the list by hand

You can also edit the list in a normal terminal. `"args": true` does the same as `--args`.

```json
{
  "commands": {
    "myapp-beta": {"cwd": "~/Developer/myapp", "run": ["bundle", "exec", "fastlane", "ios_beta"]},
    "myapp-firebase": {"cwd": "~/Developer/myapp", "run": ["bundle", "exec", "fastlane", "upload"],
                          "args": true}
  }
}
```

The sandbox also keeps the session from renaming or replacing the folders above the list and the socket. The runner
reads the list only if it belongs to you, nobody else can write to it, and the path to it doesn't go through your own
symlinks. If `~/.config` is a symlink, set `XDG_CONFIG_HOME` to the real folder.

## What the sandbox protects

The sandbox limits the network and protects agentmeister's own control files. Those include the mihomo config and
subscription in `~/.config/agentmeister/proxy/` and mihomo's control socket, because through the socket mihomo would
load any config. The session also can't change anything in `~/.local/state/agentmeister/proxy/` (the records of
running sessions, the app's saved tabs and their routes, mihomo's pid, the watcher's log) or hard-link files out of these folders, and it can't even open the
lock there. The session launcher records the session under its own pid before the sandbox starts. The one folder open to
the session there is that of its own launch in `launches/`: it signs its restart requests and its record for
`agentmeister restore` in it.

Sessions can't read subscription links or the downloaded server lists, and agentmeister passes the link to curl on
stdin, so it doesn't show up in `ps`.

The sandbox is not a boundary for code. A proxied session can still write `~/.zshrc`, git hooks in your projects,
`~/.claude/settings.json` and other files that run later outside it.

### Shared rules and skills

Every later session reads the shared rules, so a proxied session can't change them: `~/.claude/CLAUDE.md`, `skills`,
`agents`, `commands`, `rules` and `output-styles` in `~/.claude`, `~/.codex/AGENTS.md`, `skills`, `agents` and
`prompts` in `~/.codex`, and `~/.agents/skills`.

If these are links, the place they lead to is closed too. The git repository that `CLAUDE.md` or `AGENTS.md` links to
is closed whole, together with `.git`, also for a session opened in it. Let the agent make the change in a separate
clone and open a PR, then run `git pull` in the main folder yourself, in a regular terminal. A worktree won't do,
because it writes to the main folder's `.git`. A skill that links into another project is closed on its own, and
sessions in that project can edit it.

What Claude Code writes itself stays open: `settings.json` (`/config`, `/model`, theme, auto memory), plugins,
workflows and the skills it syncs from claude.ai (`skills/synced`). For Codex these are `config.toml`, `hooks.json` and
its own skills in `skills/.system`, but `$skill-installer` can't add a new skill from a proxied session: do it in a
regular terminal. `agentmeister setup` updates the commands only from there too. Links are read when the session starts.

### Ports

A Claude Code session reaches only its own mihomo port. The sandbox closes the other subscriptions' ports and the whole
17890-17939 range mihomo takes ports from, so local servers on those ports aren't reachable from proxied Claude Code
sessions. A session can't listen on mihomo's ports either, so it can't take a port over while mihomo restarts, and a
launch checks that the ports it needs belong to mihomo.

### The proxy command inside a session

Inside a proxied session `agentmeister proxy` shows the server picked when mihomo started instead of the current one.
`agentmeister proxy test` and a nested `agentmeister proxy run` use the mihomo this session already holds, and the
nested command stays in the session's sandbox. `restart`, `setup` and `remove` ask you to run them in a normal
terminal.

## Browser through the proxy

Pages the agent opens and links clicked in a tab go through that tab's subscription, each subscription in its own
browser window and Chrome profile. The profiles keep their sign-ins in
`~/Library/Application Support/Agentmeister/Browser`, out of `~/.cache` that cleaners empty. Instead of Chrome the
separate profile can be Brave, Edge, Vivaldi, Chromium or Yandex Browser. With more than one installed, Settings ›
Browser lets you pick. The other browser options are there too: where the agent's pages open, where links you click in a
tab open, and the route of a window opened without a link. The two places are independent. The agent's pages open in the
Agentmeister window, in the separate profile or in the default browser outside the proxy; a clicked link can also ask.
Rules for sites say where links to a site and its subdomains open, for example github.com always in the default browser.
A rule is added there or in the question ("Remember for github.com") and works only for links you click.

The What a site sees section at the top compares the Agentmeister window and the separate profile: IP, WebRTC, time zone
and language. An amber dot marks what stays as on this Mac. The table is worked out from how the app starts both; the IP
and WebRTC tests open browserleaks.com and show the real answer.

The Profiles and sign-ins section lists what is stored: the Agentmeister window and the separate profile of every route,
with the size on disk. Clear erases sign-ins and cookies there, an open profile is closed first. Folders left by earlier
versions can be deleted there too.

Signing in to Claude Code or Codex from Settings opens in the same profile. You pick the route in the dialog, and if
you're already signed in to Google or claude.ai there, you don't have to do it again. To use another account, tick
"Without saved sign-ins". The Agentmeister window without the proxy keeps no sign-ins.

### Opening a browser

The browser also opens without a link with ⇧⌘B, from the "+" menu in the tab bar or from the menu bar icon. The ⇧⌘B
sheet picks the Agentmeister window or the Chrome profile and the route (one subscription, or direct for Chrome
only), and an empty address opens a page with the window's exit. Its IP and WebRTC buttons open browserleaks.com
to check what sites see. The route badge in the browser window reopens the page through another subscription.

The browser doesn't use the cascade: it could move to another country in the middle of a sign-in. Pages opened from a
session on `-x` and windows opened without a link take the browser's subscription from Settings › Browser, or the first
one if none is set there. If its servers don't answer, the page shows an error, and you pick another subscription in the
route badge yourself. Sign-ins made through the cascade by earlier versions stay in Settings › Browser, where you can
clear them, and the tabs of that window move to the browser's subscription.

The address bar works like the one in Chrome. A domain, an IP or a full link opens, anything else goes to
the search engine picked in Settings › Browser: Google, DuckDuckGo, Yandex or Bing.
A leading `?` always searches. The address field of the ⇧⌘B sheet follows the same rules.

The window has tabs. ⌘T opens one, ⌘W closes it, ⌃Tab goes to the next, and ⌘-click opens a link in the background.
Pages a site opens in a new window become tabs too. Closing the window stops its pages along with their sound. The
tabs come back the next time it opens, and each loads when you get to it.

From a session, sandboxed one included, `agentmeister browse [url] [--via <sub>] [--chrome]` opens it, by
default on the session's own subscription, and Claude has the same as the `open_browser` MCP tool. Neither of them opens
around the proxy. A strict session can't call `open` at all, so there the request goes to the app as a
file: the app checks that the address is http or https and that the subscription exists. The app has to be
running with its main window open. Sign-in pages Claude Code opens itself reach the app the same way from app tabs.

### Zone and language in the browser

Browser windows follow the [time zone and language](#time-zone-and-language) settings. The proxied Chrome profile gets
both the zone (`TZ` of its process) and the language (`--accept-lang`, for both the header and `navigator.language`).

The built-in window gets only the zone. A script at the start of every page and frame makes `Date` and `Intl` use it
(not in Web Workers). Its language stays the Mac's, since WebKit always sets `Accept-Language` from the system and a
different `navigator.language` would stand out.

Like `--proxy-server`, Chrome flags apply to a new profile process. If the profile is already running with another
proxy, zone or language (or was started by an older version), the app asks whether to restart it before opening the
link.

### Checking the Chrome flags

Chrome silently skips a flag it doesn't know, and a browser update can rename one. That happened to the flag that keeps
WebRTC behind the proxy, and sites saw another IP. So before the first launch of the proxied profile on each new browser
version the app checks the flags. It starts the browser invisibly for a second with an empty temporary profile and reads
from `chrome://prefs-internals` whether the proxy, the WebRTC block and the language took effect.

If one didn't, the app says which and offers the Agentmeister window on the same route. Without a working proxy flag the
profile doesn't open at all. If the check itself fails, the app says so and asks too, and checks again the next time the
profile starts.
The result is in Settings › Browser and `agentmeister doctor`, and `agentmeister browser-check` repeats it.

The WebRTC block is also written into the settings of the profile itself, so it doesn't depend on the flag's name. The
check shows what the browser turned on, not what it does on a page. For that open the WebRTC test on browserleaks.com.

## Antigravity

Antigravity CLI (`agentmeister --harness agy -x`, experimental) runs without agentmeister's sandbox. It has its own
terminal sandbox, and macOS doesn't allow one inside another. The proxy variables send agy and the commands it runs
through mihomo. Its sandboxed commands write only to the project, temporary folders and build caches and have no
network. A command agy runs outside its sandbox reaches mihomo only if it reads the proxy variables, so a program that
ignores them, or `curl --noproxy '*'`, goes out directly.

## Ori Code

Ori Code (`agentmeister --harness ori -x`, experimental) runs in the strict profile like Codex. Every `ori` call
agentmeister makes sets `ORI_TELEMETRY=0`.

Sign in with `ori login` or the Sign in button in Settings › Agents, which opens it in a direct terminal tab, because
the login waits for the browser on 127.0.0.1.

### Ori sessions

Ori Code is a client and a server. The server makes the model calls and runs the tools, and it outlives the tab. Each
route therefore gets its own session store and server in `~/.ori/agent/am/<route>/`, started inside that route's proxy
and sandbox, and the strict profile opens Unix sockets only in that folder.

The tab sets the session id itself (`--session`), so a restart continues the same session. Continuing a session on
another route moves it into that route's store. "Continue the last one" in the New session sheet finds the newest Ori
session of the project across the route stores. Sessions of `ori code` started in a plain terminal
(`~/.ori/agent/state.db`) are never read or changed.

### Status and notifications of Ori tabs

Ori Code has no hooks, so the app asks the route's server for that session every 2 seconds. The tab's status dot, the
question sound and the Dock count work as with Claude Code, and a question the agent asks (`ask_user`) shows as
waiting.

Notifications work too. While the tab's TUI runs, a small watcher turns the session's status changes into the same
events the Codex hooks send. The Mac banner and the phone channels get "Answer needed" with the question and its
options, and "Done in …" with the last reply when a turn took longer than the notify threshold.

### Models and cost

Without a model Ori uses `openrouter/auto`, where OpenRouter picks a model for every request, so the app never opens
an Ori tab that way. The New session sheet has a Model row where you search the 300-odd OpenRouter models that can
call tools, with the price per million tokens, the context and an estimate for one Ori turn (about 11K prompt tokens).

The pick becomes the default model in Settings › Agents › Ori Code, which one-click launches use. A launch with no
model opens the sheet instead, and `--model` in the launch flags wins over both.

The tab's bar shows the session's model and what it has cost so far, and Settings › Agents › Ori Code shows what the
key spent today, this week and this month. The route server reports both, so the app never needs the key.

### Guard in Ori tabs

[guard](modes.md#guarding-secrets-and-destructive-commands) works in Ori tabs only for shell commands. Ori Code runs
commands through `zsh -l -c`, and zsh reads `$ZDOTDIR/.zshenv` first. The route server gets `ZDOTDIR` pointing at
`share/agentmeister/ori-zdot`, whose `.zshenv` hands the command to the guard rules. Your own `ZDOTDIR` and `.zshenv`
still load.

A risky command (git push --force, rm -r outside the project, curl | sh…) stops before it runs, and the model is told
to ask you. A "yes", in the chat or as the `ask_user` answer, lets exactly that command through once.

Ori's own `read`, `edit` and `write` tools don't go through the shell, so guard doesn't see them. The secrets rules
(`.env`, keys) barely apply to Ori, and the model can read such a file and send it to the model provider. Keep secrets
out of projects where Ori works.

### Files closed to Ori and from Ori

Through the proxy, an Ori tab can't read the agents' sign-ins (`~/.claude/.credentials.json`, `~/.codex/auth.json`),
`~/.aws`, `~/.gnupg`, `~/.config/gh`, or signing keys in your home folder (`*.p8`, `*.p12`, `*.pfx`,
`*.mobileprovision`). The sandbox closes them for the whole tab, builds included, so the list stays narrow. `.env`,
Android keystores and SSH keys stay readable because dev servers, debug builds and git over ssh need them.

The OpenRouter key that `ori login` saves (`~/.ori/credentials.json`, `~/.ori/auth`, with its decryption key in a plain
file next to it) and the Ori Code sockets in `~/.ori/agent` are closed to Claude Code, Codex and terminal tabs that go
through the proxy. Such a tab can't read the key, drive an Ori Code server, which runs commands without a password, or
put a socket of its own among them. Direct and Antigravity tabs run without the sandbox, so this doesn't apply to them.
A spending limit on the key in OpenRouter covers the rest.

## mihomo

mihomo listens on `127.0.0.1:17890` (or the next free port when 17890 was taken at setup), starts with the first
proxied session and stops after the last. Each added subscription gets its own port from the same 17890-17939 range.
The session gets `HTTPS_PROXY`, `HTTP_PROXY` and `ALL_PROXY` pointing to its port.

agentmeister downloads the subscription each time mihomo starts and falls back to the previous copy if that fails. An
answer without a single server (a Wi-Fi login page, an error with code 200) doesn't replace the previous copy. If no
server in the subscription is alive, connections are refused instead of going direct.

### Happ and other VPNs

mihomo reaches the server over Wi-Fi or Ethernet, bypassing the TUN tunnel of Happ and other VPNs, so you can turn
Happ on and off during a session without the session noticing. The bypass is needed when Happ is connected to the same
server, since the server can't reach itself through its own tunnel. The subscription is downloaded the same way.

agentmeister resolves the subscription's server names through the system DNS and writes them into the `hosts` section
of the mihomo config, so mihomo never does DNS itself. Without this, a corporate VPN whose DNS server is only
reachable through the tunnel would leave mihomo unable to find the server, because its query goes out over Wi-Fi.

### Network watcher

While mihomo runs, a network watcher runs next to it. Every 2 seconds it looks at the default route and the group of
each subscription in use. When the network comes back on another interface (Wi-Fi instead of Ethernet, a hotspot), it
writes the new interface into the config and reloads mihomo. A subscription left without a live server gets its
servers checked right away instead of waiting for mihomo's five-minute check.

When every subscription in use stays without a live server for 30 seconds while the network is up, it restarts mihomo,
at most once every five minutes. If mihomo itself exits while proxied sessions run, the watcher starts it again, at
most once every 30 seconds. Its log is `~/.local/state/agentmeister/proxy/watch.log`.

### Updating and restarting mihomo

`agentmeister proxy` shows the mihomo version and suggests `agentmeister proxy update` when Homebrew has a newer one.
That command runs `brew upgrade mihomo`. If mihomo is running with no proxied sessions, it stops it and the new
version starts with the next session. If sessions are running, it asks whether to restart mihomo now. Requests in
flight at that moment break and Claude Code retries them. Without a restart the new version takes over after the last
session.

`agentmeister proxy restart` restarts mihomo by hand and keeps the proxied sessions open.

### Proxy in the status line

agentmeister passes the exit country to the session in `PROMPTSILL_PROXY_LABEL`, which promptsill shows as `proxy KZ`
in the status line. It also asks mihomo over the unix socket `~/.local/state/agentmeister/proxy/mihomo.sock` which
server from the subscription is selected and with which protocol, and passes the protocol and IP in
`PROMPTSILL_PROXY_DETAIL`.

In macOS Terminal the status line shows `proxy KZ vless 203.0.113.7`. In iTerm2, Ghostty and other terminals with link
support it stays `proxy KZ`, and Cmd-click opens a page with the details (`exit.html` in the same folder). With more
than one subscription, a session through one of them also shows its name, `proxy home KZ`, and a plain `-x` session
shows the subscription next to the protocol and IP.

These variables are set when the session starts. The session also gets `PROMPTSILL_PROXY_FILE`, the exit file of its
subscription in the same folder, which the watcher rewrites on every server switch. A promptsill that reads this file
redraws the label from it, so a plain `-x` session shows the subscription it is on now (`proxy backup KZ`) and a closed
subscription shows as closed. `agentmeister proxy` shows the current server too.
