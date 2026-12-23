# Development

[Русский](ru/development.md)

Running agentmeister from a checkout, and the steps of a release.

## Running from source

```bash
git clone https://github.com/kopylovis/agentmeister ~/Developer/agentmeister
cd ~/Developer/agentmeister
make install
agentmeister setup
```

`make install` puts a symlink to the checkout into `~/.local/bin`, so edits take effect without reinstalling.
It adds `am` next to it unless `~/.local/bin/am` already belongs to another program.
`make uninstall` removes it, and `make test` runs the checks.

## Releasing

The full steps with commands are in the [release skill](../.claude/skills/release/SKILL.md), in Russian. In short, in this
order:

1. In a PR, add the version as the first entry of `share/agentmeister/whats-new.json`, in both languages, and bump
   `VERSION`. The What's new window after an update and the notes of the GitHub release come from that file, and
   `release.sh` won't build a version without its entry.
2. Put a signed tag `v<version>` on the merge commit of that PR and push it.
3. Check the tag out (`git checkout --detach v<version>`) and run `make dmg` from a normal terminal, not from a proxied
   session. `app/release.sh` builds only the commit of the signed tag, so the app and the Homebrew command never differ
   under one version. It signs the app with Developer ID, notarizes it and the DMG and writes
   `app/build/release/Agentmeister-<version>.dmg` with `appcast.xml` next to it.
4. Create the GitHub release of the tag with both files. Installed apps find the update through `appcast.xml` of the
   latest release.
5. Update `tag:` and `revision:` in `Formula/agentmeister.rb` of `kopylovis/homebrew-tap`. It goes last: if notarization
   fails, Homebrew doesn't get a version the app doesn't have. `release.sh` prints the commit for `revision:`.
