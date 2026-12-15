# A proxy for each session

[Русский](ru/proxy.md)

For Claude Code, choose the proxy in the network menu or run `agentmeister <project> -x`.
Claude sends Anthropic API requests through local mihomo, including away from home when the
configured upstream is reachable. Requests fail if the proxy goes down. macOS blocks direct
connections to external ports 80 and 443, including HTTPS over TCP and QUIC over UDP. Other
HTTPS clients in the session, such as `gh`, also use mihomo. SSH on its usual port, local
servers and Unix sockets are available. Browser sign-in uses the browser's network settings.

Codex with `-x` and `agentmeister proxy run [--via <name>] -- <command>` use the strict profile. Network access
is limited to the local mihomo TCP port. Git can sign through the Unix socket named by
`SSH_AUTH_SOCK` if it belongs to the current user. In either profile, commands that apply a
second macOS sandbox can fail with `sandbox_apply: Operation not permitted`.

Antigravity CLI (`agentmeister --harness agy -x`, experimental) runs without agentmeister's sandbox: it has its own
terminal sandbox, and macOS doesn't allow one inside another. The proxy variables send agy and the commands it
runs through mihomo. Its sandboxed commands write only to the project, temporary folders and build caches and
have no network. A command agy runs outside its sandbox reaches mihomo only if it reads the proxy variables,
so a program that ignores them, or `curl --noproxy '*'`, goes out directly.

Ori Code (`agentmeister --harness ori -x`, experimental) runs in the strict profile like Codex. Ori Code is a client and a
server: the server makes the model calls and runs the tools, and it outlives the tab. Each route therefore gets its
own session store and server in `~/.ori/agent/am/<route>/`, started inside that route's proxy and sandbox, and the
strict profile opens Unix sockets only in that folder. The tab sets the session id itself (`--session`), so a
restart continues the same session. Ori Code has no hooks, so the app asks the route's server for that session every
2 seconds: the tab's status dot, the question sound and the Dock count work as with Claude Code, and a question the
agent asks (`ask_user`) shows as waiting. The tab's bar shows the session's model and what it has cost so far, and
Settings → Agents → Ori Code shows what the key spent today, this week and this month. The route server reports both,
so the app never needs the key. Notifications work too: while the tab's TUI runs, a small watcher turns the
session's status changes into the same events the Codex hooks send, so the Mac banner and the phone channels get
"Answer needed" with the question and its options, and "Done in …" with the last reply when a turn took longer than
the notify threshold. Continuing a session on another route moves it into that route's store. "Continue the last one" in the New session
sheet finds the newest Ori session of the project across the route stores.
Sessions of `ori code` started in a plain terminal (`~/.ori/agent/state.db`) are never read or changed. Without a model Ori uses
`openrouter/auto`, where OpenRouter picks a model for every request, so the app never opens an Ori tab that way. The
New session sheet has a Model row: search the 300-odd OpenRouter models that can call tools, with the price per
million tokens, the context and an estimate for one Ori turn (about 11K prompt tokens). The pick becomes the default
model in Settings → Agents → Ori Code, which one-click launches use; a launch with no model opens the sheet instead,
and `--model` in the launch flags wins over both. Every `ori`
call agentmeister makes sets `ORI_TELEMETRY=0`. The OpenRouter key that `ori login` saves
(`~/.ori/credentials.json`, `~/.ori/auth`, with its decryption key in a plain file next to it) and the Ori Code
sockets in `~/.ori/agent` are closed to Claude Code, Codex and terminal tabs that go through the proxy: such a tab
can't read the key or drive an Ori Code server, which runs commands without a password. Direct and Antigravity
tabs run without the sandbox, so this doesn't apply to them; a spending limit on the key in OpenRouter covers
the rest.

guard works in Ori tabs only for shell commands. Ori Code has no hooks, but it runs commands through
`zsh -l -c`, and zsh reads `$ZDOTDIR/.zshenv` first. The route server gets `ZDOTDIR` pointing at
`share/agentmeister/ori-zdot`, whose `.zshenv` hands the command to the guard rules. A risky command (git push
--force, rm -r outside the project, curl | sh…) stops before it runs, and the model is told to ask you. A "yes", in
the chat or as the `ask_user` answer, lets exactly that command through once. Your own `ZDOTDIR` and `.zshenv` still
load. Ori's own `read`, `edit` and `write` tools don't go through the shell, so guard doesn't see them: the
secrets rules (`.env`, keys) barely apply to Ori, and the model can read such a file and send it to the model
provider. Keep secrets out of projects where Ori works. Through the proxy, an Ori
tab can't read the agents' sign-ins (`~/.claude/.credentials.json`, `~/.codex/auth.json`), `~/.aws`, `~/.gnupg`,
`~/.config/gh`, or signing keys in your home folder (`*.p8`, `*.p12`, `*.pfx`, `*.mobileprovision`). The sandbox
closes them for the whole tab, builds included, so the list stays narrow: `.env`, Android keystores and SSH keys
stay readable because dev servers, debug builds and git over ssh need them. Sign in with `ori login` or the Sign in button in Settings →
Agents, which opens it in a direct terminal tab: the login waits for the browser on 127.0.0.1.

The restriction takes effect at launch. To apply it to an open session, exit and resume through
the proxy. Other Mac applications keep their own network settings. Use `-d` for a direct session.

Claude runs commands that break in the sandbox, such as xcodebuild with Swift packages or firebase-tools,
through `agentmeister host-run <name> [args]`. A runner starts with the proxied session before the sandbox
applies and runs only the commands listed in `~/.config/agentmeister/host-run/commands.json`. A listed command runs
as it would in a normal terminal, with a direct network. Its output and exit code come back to the session,
and Ctrl+C stops it. A proxied session can't write the list, but it can ask for a change:

```sh
agentmeister host-run add myapp-beta --cwd ~/Developer/myapp --run bundle exec fastlane ios_beta
agentmeister host-run remove myapp-beta
```

The runner shows a window on the Mac with the name, the folder and the full command. The entry is written
only after you click "Разрешить" (Allow) with a mouse or trackpad. The keyboard, a synthetic click from the
session and Accessibility can't press that button, and the window is built from Swift in the runner's own
folder, which the session can't write to (the first request needs `swiftc`). Deny, closing the window or two
minutes without an answer end with exit code 1 and leave the file as it was. An existing name is kept unless
you pass `--replace`, and then the window shows the old and the new command. `--args` lets the session append
arguments. The runner rewrites the whole file through a temporary file and keeps the other entries. You can
also edit the list by hand in a normal terminal:

```json
{
  "commands": {
    "myapp-beta": {"cwd": "~/Developer/myapp", "run": ["bundle", "exec", "fastlane", "ios_beta"]},
    "myapp-firebase": {"cwd": "~/Developer/myapp", "run": ["bundle", "exec", "fastlane", "upload"],
                          "args": true}
  }
}
```

`"args": true` lets the session append arguments. `agentmeister host-run list` shows the list and `status`
checks the runner. The list guards against accidental direct traffic, not against edits to the project
itself: the command runs whatever Fastfile or script is in the folder.

The sandbox also keeps the session from renaming or replacing the folders above the list and the socket, and
the runner reads the list only if it belongs to you, nobody else can write to it, and the path to it doesn't
go through your own symlinks. If `~/.config` is a symlink, set `XDG_CONFIG_HOME` to the real folder.

The sandbox limits the network and protects agentmeister's own control files. Those include the mihomo
config and subscription in `~/.config/agentmeister/proxy/` and mihomo's control socket, because through the socket
mihomo would load any config. The session also can't change anything in `~/.local/state/agentmeister/proxy/` (the
records of running sessions, mihomo's pid, the watcher's log) or hard-link files out of these folders, and it
can't even open the lock there. The session launcher records the session under its own pid before the sandbox
starts. So inside a proxied session `agentmeister proxy` shows the server picked when
mihomo started instead of the current one, `agentmeister proxy test` and a nested `agentmeister proxy run` use
the mihomo this session already holds (the nested command stays in the session's sandbox, macOS doesn't nest
them), and `restart`, `setup` and `remove` ask you to run them in a normal terminal. The sandbox is not a boundary for code: a proxied session can still write `~/.zshrc`, git hooks, Claude settings and other files that run
later outside it.

It runs on [mihomo](https://wiki.metacubex.one) (`brew install mihomo`), which speaks VLESS (including XHTTP)
and Hysteria2 and uses the first live server from the subscription. One-time setup:

```bash
agentmeister proxy setup 'https://…/sub/…' --country DE   # Clash, mihomo or v2ray subscription link
agentmeister proxy setup --upstream socks5://127.0.0.1:1080  # or your own HTTP/SOCKS5 proxy instead
agentmeister proxy test                                    # exit IP and country, direct and through the server
```

`--country` protects the account: if the server exits in another country, the proxied session refuses to
start instead of showing up from an unexpected place. When the network watcher or `agentmeister proxy restart`
restarts mihomo under running sessions, a wrong exit is only reported (the watcher writes it to
`~/.local/state/agentmeister/proxy/watch.log`) and mihomo keeps running, so those sessions don't lose the network.
`--only <pattern>` keeps only the servers whose names
match. Encrypted `happ://crypt…` links can only be read by Happ, so use the plain `https://` one.

`--upstream` takes your own proxy instead of a subscription: a corporate HTTP proxy, a Clash or Shadowsocks client
already running on this Mac, an SSH `-D` tunnel. `socks5://`, `http://` and `https://` addresses need a port; a
login and password go in the address (`http://user:pass@proxy.corp:3128`). mihomo reaches it the way the system
does, through lo0 for localhost and through the route's own interface otherwise (so a proxy behind a corporate
VPN works), and `proxy add <name> --upstream …` adds one as another subscription.

`--upstream ssh://user@host[:port]` goes through your own server over SSH, no tunnel to keep running. mihomo uses
the `~/.ssh/id_*` key, another one with `?key=~/.ssh/name`, or a password in the address. The key isn't copied:
mihomo gets read access (`SAFE_PATHS`) only to the folder of the keys named in `ssh://` subscriptions. The server's
host key is taken from `~/.ssh/known_hosts` and pinned. Without it mihomo would accept any, so log in once with plain
ssh first.

The exit check asks `https://1.1.1.1/cdn-cgi/trace` and mihomo checks servers with
`https://www.gstatic.com/generate_204`. Where either is blocked, `agentmeister proxy check-url <url>` (any Cloudflare
`/cdn-cgi/trace`) and `agentmeister proxy probe-url <url>` (answers 204 or 200) replace them; the probe URL applies
after `agentmeister proxy restart`.

A proxied session gets the time zone of its exit country in `TZ`: through Kazakhstan the agent sees Almaty time, not
the Mac's. The zone is set at launch, so a cascade that moves to another country mid-session doesn't change it.
`agentmeister proxy timezone off` keeps the Mac's zone, `agentmeister proxy timezone Asia/Almaty` sets your own, and
`auto` goes back to the default. Direct sessions and host-run commands drop this `TZ`. Git commits from such a session
carry the exit country's offset.

The language works the same way: `LANG` and `LC_ALL` get the exit country's locale (`de_DE.UTF-8` through Germany,
`en_US.UTF-8` where macOS has no locale for the country, such as Georgia). Some programs then answer in that language.
`agentmeister proxy locale off` keeps the Mac's, `agentmeister proxy locale en_GB.UTF-8` sets your own. Direct sessions
and host-run commands get the Mac's `LANG` and `LC_ALL` back.

Browser windows through the proxy follow the same settings. The proxied Chrome profile gets both the zone (`TZ` of
its process) and the language (`--accept-lang`, for both the header and `navigator.language`). The built-in window gets only the zone: a script at the
start of every page and frame makes `Date` and `Intl` use it (not in Web Workers). Its language stays the Mac's,
since WebKit always sets `Accept-Language` from the system and a different `navigator.language` would stand out.
Like `--proxy-server`, Chrome flags apply to a new profile process. If the profile is already running with another
proxy, zone or language (or was started by an older version), the app asks whether to restart it before opening the
link.

`agentmeister <project> -x --strict` (or `-x <sub> --strict`) gives Claude Code no direct network at all. Plain `-x`
only closes outside ports 80 and 443. In strict mode the sandbox allows only localhost and the session's own mihomo
port, and closes the system DNS, so the proxy server resolves names. `ssh`, `scp`, `sftp`, and git and rsync over ssh
go through mihomo's SOCKS (wrappers in `libexec/agentmeister/strict-bin`). Addresses in private networks (10/8,
172.16/12, 192.168/16, 169.254/16) leave mihomo directly, so the router and home machines stay reachable by IP,
but not by `.local` names or through Tailscale. Tools that ignore `HTTPS_PROXY` (psql, Gradle without proxy
settings), `ping` and `mosh` don't work. `dig` and `nslookup` from `strict-bin` ask DNS through the session's own
subscription: each mihomo port has a DNS tunnel to 1.1.1.1 on the port 50 above it (`MNRH_PROXY_DNS`). `agentmeister proxy strict on` makes every proxied Claude
Code session strict, including app tabs and restarts, and `off` turns that back off. A strict session opens strict
windows (`open_claude`) and restarts strict.

mihomo's fallback takes the first live server of a subscription, so the exit IP can change between sessions.
`agentmeister proxy pin [<sub>] <server>` keeps the exit on one server while it answers and exits in the right country.
If it goes down, sessions move to the other servers and come back once it's alive. `proxy servers [<sub>]` lists the
servers with their latency, `proxy pin <sub> -` unpins. The cascade (plain `-x`) takes the pinned server of the first
subscription in its queue. In the app the server is picked in the subscription row of Settings → Proxy.

`agentmeister proxy chain <sub> <via>` makes an extra subscription go out through the servers of another one (mihomo's
`dialer-proxy`). For example, a residential proxy added with `proxy add res --upstream http://user:pass@host:port`,
chained through the VPS of `main`, so the outside sees the residential IP and the residential provider sees the VPS.
A chain has one link, `proxy chain <sub> -` removes it, `proxy chain` lists them. mihomo restarts and the exit is
checked, a failed check rolls the change back. In the app it's the "direct / via …" menu in the subscription row, and
the tab's route shows the middle hop.

`agentmeister proxy test --strict` (the "Check" button next to the strict switch in Settings) runs checks from inside a
real strict sandbox: direct TCP and DNS are closed, localhost resolves, the exit via proxy and ssh via mihomo's SOCKS
work. It has to run outside a proxied session, macOS doesn't allow a nested sandbox.
The sandbox part of these checks (direct TCP and UDP, system DNS, localhost, about 60 ms) also runs before every
strict session starts: if something gets out past the proxy, the session doesn't start. Settings show the last result.

Instead of an `https://` link, `proxy setup` and `proxy add` take a subscription file (a path or `file://`, Clash or
mihomo YAML, base64 or links, reread on every update), the `vless://`, `hysteria2://`, `trojan://`… links themselves
(several can come through stdin), or a profile of Clash Verge, Mihomo Party, FlClash or ClashX Meta on this Mac:
`agentmeister proxy import` lists them as `client:<id>`. If the client keeps the profile's link, that link is used and
stays updated. In the app the subscription sheets have "File…" and "From a client" buttons under the link field.

More subscriptions can be added next to the main one. Each gets its own name and port:

```bash
agentmeister proxy add home 'https://…/sub/…' --country KZ   # same --country and --only as setup
agentmeister proxy list                                       # names, ports and -x flags
agentmeister kcalm -x home                                    # only through home, no switching
agentmeister kcalm -x                                         # through all of them in order
```

Plain `-x` uses the subscriptions in order: the main one first, and the next one only when no server of the
previous one answers. If the main subscription has `--country`, only subscriptions with the same country join
that order, so a session can't move to another country halfway through. Without a country on the main one,
every subscription joins the order. `agentmeister proxy country GE` sets it without a new link, checks that the
main exit is there and restarts mihomo, and `proxy country -` clears it. Settings → Proxy shows a "Set country"
button in the main row when it's missing. `agentmeister proxy edit <name> [--country XX|-] [--only RE|-]
[--link -]` changes a subscription without removing it, and the Edit button in Settings → Proxy does the same. The others are used only through `-x <name>`. `-x main` goes only through the main subscription. Codex takes the same flags. Settings → Proxy → New sessions picks the route of new sessions in the app: in order, one subscription, or "Ask every time" (`agentmeister proxy remember ask`). Route per agent below it gives Claude Code, Codex, Antigravity, the terminal or the browser a route of its own, for example Codex always through `kz` and the browser asking each time (`agentmeister proxy remember vps:kz --agent codex`, `default` brings it back to New sessions). The browser window keeps its sheet and starts on that route, or with none picked when it asks. With "Ask every time" the "+" menu shows every agent with a submenu of routes, other one-click launches open the ⌘T sheet, and the sheets start with no route picked. Restarts,
`/fresh`, `agentmeister restore` and new windows from a session keep its subscription.
`agentmeister proxy remove home` removes one subscription, and plain `agentmeister proxy remove` removes the
whole setup. Adding or removing a subscription restarts mihomo, and sessions through other subscriptions
keep running. If a project has the same name as a subscription, put the project before `-x`. A name is
lowercase Latin letters, digits and hyphens, up to 20 characters, starting with a letter; `main`, `vps`,
`direct`, `reject` and `all` are reserved. `proxy add` with a name that already exists replaces that
subscription's link and settings. With `--country`, `proxy add` checks the exit and keeps nothing if it is in
another country. `proxy setup` refuses while proxied sessions are running.

The exit country is checked on every proxied launch, not only when mihomo starts: a session that would go out
through the wrong country doesn't start. For plain `-x` that covers the cascade exit and every subscription in
the order that has its own port. A Claude Code session reaches only its own mihomo port: the sandbox closes the
other subscriptions' ports and the whole 17890-17939 range mihomo takes ports from, so local servers on those
ports aren't reachable from proxied Claude Code sessions. A subscription that no longer exists (removed, or a
typo in `--proxy=`) stops the launch instead of falling back to the cascade. While sessions run only through
`main` and it has no port of its own yet, `proxy add` refuses and asks you to close them first.
Sessions can't read subscription links or the downloaded server lists, and agentmeister passes the link to
curl on stdin, so it doesn't show up in `ps`. A Claude Code session can't listen on mihomo's ports either, so it
can't take a port over while mihomo restarts, and a launch checks that the ports it needs belong to mihomo.
Pages the agent opens and links clicked in a tab go through that tab's subscription, each subscription in its
own browser window and Chrome profile. The profiles keep their sign-ins in
`~/Library/Application Support/Agentmeister/Browser`, out of `~/.cache` that cleaners empty. Instead of Chrome the separate profile can be Brave, Edge, Vivaldi,
Chromium or Yandex Browser: with more than one installed, Settings → Proxy → Proxy browser lets you pick.
The browser also opens without a link: ⇧⌘B, the "+" menu in the tab bar or the menu bar icon. The ⇧⌘B sheet
picks the Agentmeister window or the Chrome profile and the route (the cascade, one subscription, or direct for
Chrome only), and an empty address opens a page with the window's exit. The route badge in the browser window
reopens the page through another subscription. From a session, sandboxed one included, `agentmeister browse [url]
[--via <sub>|cascade] [--chrome]` opens it, by default on the session's own route, and Claude has the same as the
`open_browser` MCP tool. Neither of them opens around the proxy.

The network watcher also keeps the exit country during a session. Every 2 seconds it looks at the server
mihomo picked for each subscription in use. When mihomo moves to another server (inside the same
subscription, or to the next one in the order), the watcher closes that subscription right away, checks the new
server's exit through a separate probe port that sessions can't reach, and opens it again only if the country is
right. Otherwise it pins a live server of the right country from the same subscription, or, if there is none,
keeps the subscription closed: requests are refused as if the servers were down, and the watcher looks again
every 5 minutes. A closed subscription shows up in `agentmeister proxy`, as "closed" under the tab and as a
warning in the app, and new sessions through it don't start. Requests sent in the up to 2 seconds before the
watcher notices a switch still go through the new server. `--only` with the country's server names avoids such
switches altogether.

`agentmeister proxy` shows the mihomo version and suggests `agentmeister proxy update` when Homebrew has a
newer one. That command runs `brew upgrade mihomo`. If mihomo is running with no proxied sessions, it stops it
and the new version starts with the next session. If sessions are running, it asks whether to restart mihomo
now. Requests in flight at that moment break and Claude Code retries them. Without a restart the new version
takes over after the last session.

While mihomo runs, a network watcher runs next to it. Every 2 seconds it looks at the default route and the
group of each subscription in use. When the network comes back on another interface (Wi-Fi instead of Ethernet,
a hotspot), it writes the new interface into the config and reloads mihomo. A subscription left without a live
server gets its servers checked right away instead of waiting for mihomo's five-minute check. When every
subscription in use stays without a live server for 30 seconds while the network is up, it restarts mihomo,
at most once every five minutes. If mihomo itself exits while proxied sessions run, the watcher starts it
again, at most once every 30 seconds. Its log is `~/.local/state/agentmeister/proxy/watch.log`.
`agentmeister proxy restart` restarts mihomo by hand and keeps the proxied sessions open.

mihomo listens on `127.0.0.1:17890` (or the next free port when 17890 was taken at setup), starts with the
first proxied session and stops after the last. Each added subscription gets its own port from the same
17890-17939 range. The session gets `HTTPS_PROXY`, `HTTP_PROXY` and `ALL_PROXY` pointing to its port.
`/restart` and the windows that `open_claude` and `/parallel` open from such a session also go through the server.

mihomo reaches the server over Wi-Fi or Ethernet, bypassing the TUN tunnel of Happ and other VPNs, so you can
turn Happ on and off during a session without the session noticing. This matters when Happ is connected to the
same server, since the server can't reach itself through its own tunnel. agentmeister downloads the
subscription the same way each time mihomo starts and falls back to the previous copy if that fails. An answer
without a single server (a Wi-Fi login page, an error with code 200) doesn't replace the previous copy. If no
server in the subscription is alive, connections are refused instead of going direct. agentmeister resolves the
subscription's server names through the system DNS and writes them into the `hosts` section of the mihomo
config, so mihomo never does DNS itself. Without this, a corporate VPN whose DNS server is only reachable
through the tunnel would leave mihomo unable to find the server, because its query goes out over Wi-Fi.

Settings, the link and the subscription live in `~/.config/agentmeister/proxy/`, readable only by you. agentmeister
checks the exit country every time mihomo starts and passes it to the session in `PROMPTSILL_PROXY_LABEL`, which
promptsill shows as `proxy KZ` in the status line. It also asks mihomo over the unix socket
`~/.local/state/agentmeister/proxy/mihomo.sock` which server from the subscription is selected and with which protocol,
and passes the protocol and IP in `PROMPTSILL_PROXY_DETAIL`. In macOS Terminal the status line shows
`proxy KZ vless 203.0.113.7`. In iTerm2, Ghostty and other terminals with link support it stays `proxy KZ`, and
Cmd-click opens a page with the details (`exit.html` in the same folder). With more than one subscription, a
session through one of them also shows its name, `proxy home KZ`, and a plain `-x` session shows the
subscription next to the protocol and IP. These variables are set when the session starts. The session also
gets `PROMPTSILL_PROXY_FILE`, the exit file of its subscription in the same folder, which the watcher rewrites
on every server switch. A promptsill that reads this file redraws the label from it, so a plain `-x` session
shows the subscription it is on now (`proxy backup KZ`) and a closed subscription shows as closed.
`agentmeister proxy` shows the current server too. If mihomo is missing, `setup` offers to install it
with brew; the agentmeister formula installs it anyway.
