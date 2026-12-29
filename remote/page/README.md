# remote.monoroh.com

The page a pairing QR link opens when the Agentmeister app isn't on the phone, plus Android App Links
(`.well-known/assetlinks.json`) and iPhone Universal Links (`.well-known/apple-app-site-association`, nginx serves it as
`application/json`). Static, no scripts: English at `/`, Russian at `/ru/`.

The phone screenshots in `img/` are WebP copies of `docs/screenshots/{,ru/}phone-tabs-*.png` and `iphone-approval-*.png`:
`cwebp -q 82 -resize 560 0 <png> -o remote/page/img/<tabs|approval>-<en|ru>-<dark|light>.webp`. On a narrow screen the QR
steps go above them, because phones land here from the code.

`/access/` (and `/ru/access/`) is the form that asks for a key to the shared relay. It posts straight to the relay
(`POST /v1/request`, `relay.py --requests-page https://remote.monoroh.com`), which answers with a redirect to
`/access/sent/` or `/access/error/`. nginx has to allow it: `form-action 'self' https://relay.monoroh.com` in the
Content-Security-Policy.

Colors, the Onest font, buttons, cards and fields come from `kit/`, a copy of `kitmeister-web` from the tag in
`kit/VERSION`. Don't edit it, `style.css` has only the layout of this site. nginx has to allow the fonts: `font-src 'self'`.
To take a newer tag:

```sh
git -C ~/Developer/kitmeister archive v0.16.0 kitmeister-web/kit.css kitmeister-web/fonts | tar -x --strip-components=1 -C remote/page/kit && echo v0.16.0 > remote/page/kit/VERSION
```

It is served by nginx in the relay container, from `/var/www/phone`. To update:

```sh
COPYFILE_DISABLE=1 tar --no-xattrs -C remote/page --exclude=./README.md -cf - . | ssh <host> 'cat > /tmp/phone.tar && pct push <id> /tmp/phone.tar /tmp/phone.tar'
ssh <host> 'pct exec <id> -- sh -c "cp -a /var/www/phone /var/www/phone.bak-$(date +%F) && tar --no-same-owner -C /var/www/phone -xf /tmp/phone.tar"'
```
