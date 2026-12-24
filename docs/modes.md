# Modes

[Русский](ru/modes.md)

Switches that work in every session. This page covers humanize, translate, guard and buildlog, plus editing the input
line in the app. Notifications have [their own page](notifications.md), and the lid mode is in
[cli.md](cli.md#closed-lid).

## Writing rules

`agentmeister humanize` is off by default. With `agentmeister humanize on` (or `/humanize`), the `SessionStart` hook
gives Claude the writing rules from `share/agentmeister/humanize.md` at the start of a session and after `/compact`,
and `UserPromptSubmit` reminds it of them with every message. The `Stop` hook checks the reply and passes what it
found into the next turn. The same setting turns the rules on for [Codex](codex.md#hooks-skill-and-mcp).

`agentmeister humanize rules` prints the rules, `humanize check <file>` (`-` reads stdin) finds obvious AI markers in a
text, and `humanize log` shows the results of the reply checks.

`agentmeister humanize typography on` adds a stricter typography section from
`share/agentmeister/humanize-typography.md` (straight quotes only, no letter `ё`, no colons mid-sentence), and the
checks start flagging those too. It's off by default, and the same switch is in Settings › Modes › humanize.

## Prompt translation

`agentmeister translate` is off by default. With `agentmeister translate on` (or `/translate`, or the switch in the
app), the `UserPromptSubmit` hook sends your message to OpenRouter (`google/gemini-3.1-flash-lite` by default, change
it with `translate model <id>`) and adds the English translation next to the original. The agent works from the
translation, keeps your wording when the two differ, and replies in your language. The idea comes from
[translate-hooks](https://github.com/AndrewK404/translate-hooks).

Save the key with `agentmeister translate key` (`--clipboard` takes it from the clipboard). It goes to
`~/.config/agentmeister` with mode 600 and picks the provider by its shape. `translate check [text]` translates a
sample and shows the latency.

Google AI Studio works too (`translate provider google`, model `gemini-3.1-flash-lite`). It is free within its limits,
but on the free tier Google may use requests to improve its models. Where the Gemini API isn't available (Russia, for
example) it answers only through the proxy, and it sometimes takes 7-15 seconds. When an OpenRouter key is also saved
and Google hasn't answered within 3 seconds, the message also goes to OpenRouter, and the first translation to arrive
is used.

### What leaves the Mac

Only messages with non-Latin letters leave the Mac. Slash commands, texts over 4000 characters and anything that looks
like a secret (API keys, tokens, private keys, JWT, proxy subscription links, URLs with a password or a token) are not
sent. The log in `~/Library/Logs/mnrh-translate.log` keeps the time, length and result, not the text.

A translation takes the same route as the session the text is for. In a session the hook and ⌘⇧T go the way the session
goes, the ⌘E window takes the route of its tab, and the first-prompt field takes the route chosen for the new session.
Text sent for translation from the phone takes the default route of Claude Code. In a terminal the same is
`agentmeister translate text --route vps`, or `vps:<subscription>`. If the proxy doesn't start, the text isn't sent.

### Translating the input line

A hook can't replace the message, so the agent sees both the original and the translation, which costs a few more
tokens. To send English only, press ⌘⇧T in a Claude Code or Codex tab of the Agentmeister app (the key can be changed
in Settings). The input line is translated in place. Check the translation and press Enter, the hook leaves it alone.

The agent hands the input line to `EDITOR` through Ctrl+G (Codex through its `open_external_editor` key, if it is a
ctrl-letter), and for app tabs that is `libexec/agentmeister/editor/agentmeister`. While it runs, the tab shows a
snapshot of the screen with a card, and Esc cancels. `[Image #N]` labels stay, and a request to reply in your language
is added at the end. A plain Ctrl+G opens your own editor as before.

Without a translator key, ⌘⇧T shows a field for it in the tab, and the key's shape picks the provider. In Settings the
hook itself is called "Add a translation to messages sent without ⌘⇧T". The first-prompt field on the project screen
and in the new session and parallel task sheets has a Translate button at the top right, and ⌘⇧T works there too.

## Editing the input line in the app

The input line in the tab works like a text field. A click puts the cursor at the nearest character boundary. A drag,
⌘A and Shift with arrows highlight text (⇧←→ by characters, ⌥⇧ or ⌃⇧ by words, ⌘⇧←→ to the row edges, ⌘⇧↑↓ to the
input edges), and Delete erases the highlight, even when it also caught the prompt mark or the rule over the input. ⌘A
and Delete clear a Claude Code input in one quick Ctrl+G round.

### Editor window

⌘E in a Claude Code or Codex tab (the key can be changed in Settings) opens the input line in a plain macOS text editor
instead of vim, with the mouse, ⌘A, ⌘Z and ⌘F. Done (⌘↩) puts the text back into the input, unless the input changed
meanwhile (then the window asks). Cancel (Esc) keeps it as it was. If you edited the text, closing the window, quitting
the app or restarting it from the menu asks before throwing the edit away. "Use Selection for Find" moved to ⌥⌘E.

Claude Code waits for its editor doing nothing else, so the window does not hold it. The text is taken and given back
in two quick Ctrl+G rounds, and the agent keeps working while the window is open. Claude Code expands
`[Pasted text #N]` pastes in the file it gives the editor and folds them back afterwards, so a long paste can be read
and edited in full there. It folds back only pastes it finds unchanged, so a formatted paste returns to the input as
text rather than `[Pasted text #N]`.

Translate at the top of the window (or ⌘⇧T while it is in front) translates the selection, or the whole text without
one, and ⌘Z undoes it. The bottom line counts lines, characters and tokens (an estimate of about two characters per
token for Cyrillic, four for Latin).

### Formatting and highlighting

Format formats JSON or XML (⇧⌘F), puts JSON on one line (⌥⇧⌘F) or wraps text in a ` ``` ` block with its language
(⇧⌘K). It works on the selection, or on the block at the cursor without one. JSON keeps its key order and numbers, and
XML fragments from a manifest or layout work without their `xmlns`.

The text is highlighted, with JSON keys, strings and values, XML tags, `@files`, `[Image #N]`, `/commands`, ` ``` `
lines and `code`. The highlighting menu picks the text's language from Auto, Plain text, Markdown, JSON, XML, YAML or
SQL. The numbered-list button next to Format shows line numbers, and the window remembers the choice. Preview shows
the Markdown rendered next to the text, and JSON and XML pasted without ` ``` ` show there as highlighted code blocks.

An `[Image #N]` pasted into the tab through the app (⌘V or a drag) shows as a thumbnail in the text. A click opens it
in Quick Look, and Delete drops it from the message. The agent, Translate, Format and ⌘C get `[Image #N]` back as
text.

## Guarding secrets and destructive commands

`agentmeister guard` is a `PreToolUse` hook that watches four things.

| Rule | What |
|---|---|
| `secrets-read` | reading or editing `.env*` (except `.example` and similar), `*.p8`, `*.p12`, `*.pfx`, `*.pem`, `*.key`, `*.jks`, `*.keystore`, `*.mobileprovision`, private SSH keys, `*service-account*.json`, `*credentials*.json`, `keystore.properties`, `signing.properties`, `.netrc`, `.npmrc`, `.pypirc`; `security find-*-password -w`; and passing such a file to any other command (`jq . .env`, `tar`, `curl -T`), except harmless ones: `ls`, `chmod`, `mv`, `git add`, `ssh -i`, signing and uploading tools |
| `secrets-delete` | `rm`, `rmdir`, `unlink`, `shred`, `trash` on a key file or a folder that holds keys (`~/.ssh`, `~/.gnupg`, `~/.aws`, `~/.config/gh`, the keychain, `fastlane/` with `.p8` and JSON…); `security delete-*` |
| `destructive` | `git reset --hard`; `git push --force`, `-f`, `--force-with-lease` or a `+branch` refspec to any remote; deleting a branch on the server (`git push origin :main`, `--delete`, `--mirror`, `--prune`); `git stash clear` and `drop`; `git clean -f` with `-d` or `-x`; `git checkout -- .`, `git checkout -f`, `git restore .` (not `--staged` alone); `git branch -D`; `rm -r` of a path outside the project, of the project root itself or of `~` (temp folders, `~/.cache`, `~/Library/Caches` and DerivedData are fine); `find … -delete` or `-exec rm` in the same places (files of the project picked by name are fine); `curl`/`wget … \| sh`, `bash`, `zsh` or `python` reading the script from stdin, and `bash -c "$(curl …)"`; `dd of=/dev/disk…`; `diskutil erase*`; `mkfs`; `chmod`/`chown -R` of `/`, `~` or system folders |
| `protection` | turning protection off: `agentmeister guard off`, `guard skip`, `guard secret remove`, `agentmeister proxy strict off`, `proxy check-url` and `probe-url`, any edit of the file with these settings and putting files into its folder (`cp`, `mv`, `rsync`) |

The project is the git root above Claude's working folder (or the folder itself outside git). A session started in `~`
has no project, so any `rm -r` outside temp folders asks. Commands are found inside `bash -c`, `sh -c`, `zsh -c` and
`eval` too, and behind `sudo`, `env`, `xargs`, `nohup`, `time`. `git push origin main`, `rm -rf build` inside the
project and `curl … | python3 -m json.tool` go through. Searching for a word (`rg credentials src`,
`grep -rn .env src`) isn't reading a file, and `cp .env.example .env` doesn't ask while there is no `.env` yet: it would
wipe an existing file with keys. Running with `--env-file .env` goes through too. Everything else (`rm` on ordinary
files in the project, fastlane uploads, SQL, commands on a server) is left to Claude Code's normal permissions.

### Confirming a held call

guard asks rather than refuses. In the default mode Claude Code shows its own "allow?" prompt with an explanation. In
`auto` mode and with `--dangerously-skip-permissions` Claude Code can't do that (its "ask" turns into "deny" or
"allow"), so guard holds the call and Claude asks you in the chat why it needs it. Answer "yes" (or "ok", "да",
"давай") and the same call goes through. The answer is tied to that call and to your message after the question, so
the model can't answer for you.

### Rules and your own secrets

`agentmeister guard skip destructive` turns a rule off, `guard test '<command>'` shows the decision, and `guard log`
shows recent hits. The built-in secrets lean toward mobile work (keystores, .p8, fastlane).
`agentmeister guard secret add '*.tfvars'` or `guard secret add ~/.kube/config` adds your own, and a trailing `/`
covers a whole folder.

These settings and strict mode live in `~/.config/agentmeister/proxy/switches`, not in `config`: the sandbox of a
proxied session can't write to that folder, so a session can't turn protection off for the next one. From such a
session `guard off` and the like say so and change nothing. Use a regular terminal or Settings. Values from `config`
move there by themselves with the first proxied session; the lines in `config` stay only for older agentmeister
versions. The [Telegram](notifications.md#telegram) chat and the switch for its buttons live in the same file.

How guard works in Codex and Antigravity is in [codex.md](codex.md), and in Ori Code in
[proxy.md](proxy.md#guard-in-ori-tabs).

## Long build output

An xcodebuild or Gradle run easily prints thousands of lines, and all of them land in Claude's context.
`agentmeister buildlog` is a `PostToolUse` hook for Bash that replaces long output with a digest. `buildlog off` turns
it off, `on` turns it back on, and `buildlog test <file>` shows what Claude would see for a saved log.

It looks at commands that run `./gradlew` or `gradle`, `xcodebuild`, `swift build` or `swift test`, `npm`/`pnpm`/`yarn`/`bun`
`test` or `build`, `pytest` or `make`. When the output is longer than 200 lines or 20 KB, Claude sees

- errors with a few lines around them, and failed tasks and tests,
- warnings, one line per distinct warning with a count of repeats,
- blocks like Gradle's "What went wrong" and xcodebuild's "The following build commands failed",
- summary lines (`BUILD SUCCESSFUL`, `** TEST FAILED **`, `Executed 120 tests`) and the last lines.

The first line of the digest names the full log in `~/.cache/agentmeister/logs/<session>/<time>.log`, so Claude can
grep it when the digest isn't enough. Logs are kept for 7 days and are deleted together with the session by `/forget`. `agentmeister buildlog lines|kb|days <N>` changes these limits.

### Failed builds and the exit code

The output is replaced through `updatedToolOutput`, which Claude Code only accepts from `PostToolUse`, and that event
fires only when the command exits with 0. So a `PreToolUse` hook appends
`|| echo "[agentmeister buildlog: exit code was not 0]"` to the build command. A failed build prints that marker and
exits with 0, and `PostToolUse` removes the marker and says in the digest's first line that the command failed. Short
output from a failed build stays whole with the same note added. The cost is that the exit code is lost and Claude
Code shows the failed call as successful.

The tail has no expansions such as `$?`, because Claude Code treats such an `echo` as safe and doesn't ask for
permission, and rules like `Bash(xcodebuild:*)` keep matching. Multi-line commands, heredocs, comments and commands
ending in `&` are left alone, and their failed output reaches Claude as before.

### Build name in the iTerm2 tab

In iTerm2 3.7.7 and later, a build that runs longer than a second and a half is named in the tab next to Claude's
status, for example `swift build` or `xcodebuild test`. It is set with `it2 session set-status --detail`. The iTerm2
hook clears that text on every Claude Code event, so agentmeister sets it after a short delay, and the same iTerm2
hook clears it when the build ends. It works inside tmux too. `buildlog off` turns it off along with the digest.
