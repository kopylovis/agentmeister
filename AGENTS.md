# Working in this repository

Rules for coding agents. `CLAUDE.md` is a link to this file. User documentation is in `docs/`, the phone protocol in
`remote/PROTOCOL.md`.

## Layout

- `bin/agentmeister`, `libexec/agentmeister`: the CLI, bash and Python with the standard library only.
- `app`: the Mac app, SwiftUI and SwiftTerm, a Swift package. It gets its state from `agentmeister app-state`.
- `remote`: the relay (`relay/relay.py`, standard library only), its page, the protocol and the test vectors. The phone apps are in
  a separate repository.
- `tests`: Python tests of the CLI. `app/Tests`: Swift tests.

The CLI runs from the checkout through a symlink, so an edit in the main folder is live at once for every open session. Work in
a separate worktree and leave the main folder on `main`.

## Build and test

- `make test` checks the CLI, `swift test` in `app` checks the app. Run what your change touches, and both before merging a
  change in the proxy or in the sandbox profile.
- SwiftPM and the nested sandbox tests do not work inside a proxied session. Run them outside it with `agentmeister host-run`
  (see `agentmeister host-run list`). A quick in-sandbox build: `swift build --disable-sandbox -Xswiftc -disable-sandbox`;
  tests with a local relay or WebKit still fail there.
- Check the look of the app in demo mode, not in the running app: `docs/screenshots/shoot.py --out <folder> <scene>`. Demo data is
  made by `docs/screenshots/make_demo.py`. Never start a release build with `--demo`: only debug builds know it.
- There is no CI on pull requests, so a green local run is the only check.

## What to keep in mind

- Everything the user sees exists in Russian and English: `l.t("…", "…")` in the app, the same pair of files in `docs/` and
  `docs/ru/`. Comments in the code are in Russian, commit titles in English: `<area>: <what changed>`.
- A new feature is visible in the app too, not only in the CLI.
- Build the interface from what exists in `Design.swift`: `Ink` colors, `Chip`, `ChipStyle`, `PillButton`, `CapsuleButton`,
  `SectionCaption`, `HoverStyle`. No `List` in the main window: it crashed on macOS 26.
- Files a sandboxed session can write (`~/.cache/agentmeister`, transcripts, repositories) are untrusted input. Nothing read from
  them may weaken the route, the sandbox or the permissions of a session. State that decides this lives in the closed proxy
  folder.
- Git in someone else's repository runs with its programs turned off (`GitChanges`), and a child process has a time limit
  (`Subprocess`).
- A change in the phone protocol goes to `remote/PROTOCOL.md` first, must work with older apps on the other side, and is announced in
  `hello`.
- This repository is public: no addresses, keys, names of private projects or tokens in code, tests, docs or commits.

Project skills: `.claude/skills/release` and `.claude/skills/readme-screenshots`.
