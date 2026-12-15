# remote.monoroh.com

The page a pairing QR link opens when the Agentmeister app isn't on the phone, plus Android App Links
(`.well-known/assetlinks.json`). Static, no scripts: English at `/`, Russian at `/ru/`.

`/access/` (and `/ru/access/`) is the form that asks for a key to the shared relay. It posts straight to the relay
(`POST /v1/request`, `relay.py --requests-page https://remote.monoroh.com`), which answers with a redirect to
`/access/sent/` or `/access/error/`. nginx has to allow it: `form-action 'self' https://relay.monoroh.com` in the
Content-Security-Policy.

It is served by nginx in the relay container (CT 120, `/var/www/phone`, config in the homelab repo). To update:

```sh
COPYFILE_DISABLE=1 tar --no-xattrs -C remote/page --exclude=./README.md -cf - . | ssh proxmox 'cat > /tmp/phone.tar && pct push 120 /tmp/phone.tar /tmp/phone.tar'
ssh proxmox 'pct exec 120 -- sh -c "cp -a /var/www/phone /var/www/phone.bak-$(date +%F) && tar --no-same-owner -C /var/www/phone -xf /tmp/phone.tar"'
```
