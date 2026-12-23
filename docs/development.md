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

1. Bump `VERSION` in a PR.
2. Tag the commit in `main` with `git tag v$(cat VERSION) -m v$(cat VERSION)` and push the tag. With
   `tag.gpgSign` on in git config the tag is signed without `-s`. Push it before you create the GitHub release,
   otherwise `gh release create` makes an unsigned tag on GitHub by itself.
3. Check the tag out (`git checkout --detach v<version>`) and run `make dmg` from a normal terminal, not from a proxied
   session. `app/release.sh` builds only the commit of the signed tag, so the app and the Homebrew command never differ
   under one version. It builds the app for Apple Silicon and Intel, signs it with Developer ID, notarizes the app and
   the DMG and writes `app/build/release/Agentmeister-<version>.dmg` with `appcast.xml` next to it.
4. Attach both files to the GitHub release of the tag. Installed apps find the update through `appcast.xml` of the
   latest release.
5. In `kopylovis/homebrew-tap`, update `tag:` and `revision:` in `Formula/agentmeister.rb`. `release.sh` prints the
   commit for `revision:` at the end.
