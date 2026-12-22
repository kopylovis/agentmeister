# Remote access relay

English · [Русский](README.ru.md)

`relay.py` joins the WebSocket connections of a Mac and its phones that share a mailbox and passes encrypted Noise
messages between them. It doesn't have the keys and can't see the content. Section 7 of
[PROTOCOL.md](../PROTOCOL.md) describes the protocol.

It needs Python 3.9 or newer and no packages. Run it on a local port behind a reverse proxy with TLS, such as Nginx
Proxy Manager.

## Installing in a container or VM (Debian, systemd)

```sh
# a user that can't log in, and the folders
useradd --system --home /nonexistent --shell /usr/sbin/nologin amrelay
install -d -m 755 /opt/agentmeister-relay
install -m 644 relay.py letter-icon.png ../../VERSION /opt/agentmeister-relay/
install -d -m 700 -o amrelay /etc/agentmeister-relay

# the admin token, you paste it into Agentmeister on the Mac once
( umask 077; python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > /etc/agentmeister-relay/admin-token )
chown amrelay /etc/agentmeister-relay/admin-token

install -m 644 agentmeister-relay.service /etc/systemd/system/
# in the unit, set --origin (the phone page address) and --trusted-proxy (the reverse proxy address)
systemctl daemon-reload
systemctl enable --now agentmeister-relay
curl -fsS http://127.0.0.1:8790/healthz
```

If the relay listens on a LAN address instead of `127.0.0.1`, for example because the reverse proxy is on another
machine, close the port in the firewall for everyone except the reverse proxy.

The unit raises the limit of open files (`LimitNOFILE`), because every connection takes one. If your unit is older, copy
that line and the `SystemCallFilter`, `ProtectProc` and `UMask` lines into it. The relay itself keeps at most 200
connections that haven't logged in yet, and past that closes the oldest one of the address that has the most.

## Docker

```sh
install -d -m 700 /etc/agentmeister-relay
( umask 077; python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > /etc/agentmeister-relay/admin-token )
chown 1000 /etc/agentmeister-relay/admin-token   # the amrelay user in the image
docker build -t agentmeister-relay remote/relay
docker run -d --restart unless-stopped --name agentmeister-relay -p 127.0.0.1:8790:8790 \
  -v /etc/agentmeister-relay:/etc/agentmeister-relay:ro agentmeister-relay --origin https://relay.example
```

## Updating

`make relay-deploy` copies `relay.py`, `letter-icon.png` and `VERSION` from this repository to the server, restarts the
unit and checks that it answers. If it doesn't come up within 15 seconds, the previous files go back. The unit, the keys
and the settings aren't touched, copy changes to the unit yourself. Macs and phones reconnect on their own in a few
seconds.

```sh
git config agentmeister.relay "ssh root@relay.example"             # once: how to get in as root
git config agentmeister.relay "ssh <host> pct exec <id> --"        # or into a Proxmox container
make relay-deploy
```

`RELAY_DIR` and `RELAY_UNIT` set another folder and unit. In Docker, rebuild the image with
`--build-arg VERSION="$(cat VERSION)"`. The version, uptime, connections and failed push, emails and notifications are
in Settings › Remote access › Relay keys and in `agentmeister remote keys`.

## Private or shared

Without `--open` the relay is only yours. The Mac logs in with the admin token, which goes into Settings › Remote
access › Relay › Relay key, or into `agentmeister remote token` through stdin.

With `--open` a Mac without the admin token takes a mailbox with a secret that Agentmeister creates itself
(`~/.config/agentmeister/remote/mailboxes.json`, a separate one for each relay). Whoever comes to a mailbox first owns it. Raise `--max-mailboxes`
(8 by default) and, if needed, `--max-mailboxes-per-ip` (4).

The shared Agentmeister relay, `https://relay.monoroh.com`, is open and requires a key, as the next section describes.
To choose it on the Mac, press Shared or run `agentmeister remote relay default`.

## Access keys

To let in only the people you choose, run the relay with `--open --require-key` and a key file. Phones don't need a
key, you paste it once on the Mac.

```sh
--open --keys-file /var/lib/agentmeister-relay/keys.json --require-key --max-mailboxes 100 --max-rate 2000000
```

Add `StateDirectory=agentmeister-relay` and `StateDirectoryMode=0700` to the unit, because the rest of the disk is
read-only for the relay. In Docker, mount `/var/lib/agentmeister-relay` as a volume owned by 1000.

There are two kinds of keys.

- An admin key (`ama_…`) is for your own Macs. It has no limits and can issue and revoke any key. You can have as many
  as you like, and one per Mac is convenient.
- A user key (`amr_…`) is for other people. Each has its own limits on the Macs online, on the phones and other Macs
  connected to them, and on the speed of the whole key. `0` means no limit.

The token in the `admin-token` file always works, even after every key is revoked. A Mac with this token or with an
admin key can issue keys, change limits and revoke keys in Settings › Remote access › Relay keys or in the terminal.

Logging in every day with a key that manages all the others isn't necessary. In Settings › Remote access › Relay press
Protect in the "Admin key under Touch ID" row. The Mac gets its own key with no limits and no rights, and the admin
key stays encrypted by this Mac's Secure Enclave. After that Settings ask for Touch ID to show the keys, and
`agentmeister remote keys` in the terminal stops working. If the relay doesn't let the Mac in with the new key,
everything goes back to how it was. The encrypted copy opens only on this Mac, so keep the admin key or the
`admin-token` file somewhere else too.

```sh
agentmeister remote keys                 # who has a key and who is online
agentmeister remote keys add "My MacBook" --admin
agentmeister remote keys add "Anna" --macs 1 --phones 2 --speed 1     # MB/s; the key is shown once
agentmeister remote keys set <id> --speed 5
agentmeister remote keys revoke <id>     # Macs with this key disconnect at once
```

Paste the key in the Relay key row or pass it to `agentmeister remote token`. If you don't set limits, a user key gets
`--max-mailboxes-per-key` Macs (3), `--max-clients` phones (4) and the `--max-rate` speed in bytes per second, which is
unlimited unless set. The file holds names, limits and hashes, not the keys themselves.

### Requests from a site

With `--requests-page https://phone.example` people can ask for a key themselves. The form is on that site at
`/access/` (there is an example in `remote/page/access`, put your relay's address in it), and requests come to
`POST /v1/request`. You see them next to the keys, in Settings or in `agentmeister remote keys`. Issue a key with the
button or with `keys approve <id>`, and remove a request with `keys dismiss <id>`.

To hear about new requests, add an ntfy or Tossling server. The notification has only the number of requests, without
emails.

```sh
--notify-url https://ntfy.example --notify-topic agentmeister-relay --notify-token-file /etc/agentmeister-relay/notify-token
```

The relay can also email the key itself. Add `--mail-file /etc/agentmeister-relay/mail.json` (mode 600, owned by
`amrelay`). Port 465 uses TLS from the start, any other port uses STARTTLS.

```json
{"host": "mail.example", "port": 465, "user": "noreply@example.com", "password": "…",
 "from": "Agentmeister <noreply@example.com>", "reply_to": "support@example.com", "relay": "https://relay.example"}
```

The letter goes out when you issue a user key for a request, in the language of the form. Keep `letter-icon.png`
next to `relay.py`, the letter carries it inside. `keys approve <id> --no-mail` issues the key
without it. If the mail server doesn't take the letter, you still get the key and can send it yourself. Even an accepted
letter can bounce later, and the relay doesn't see that. Keep the key until the person confirms the letter arrived.

### Closing an open relay

Run it with `--keys-file` but without `--require-key` first, hand out the keys, and add `--require-key` after that.
Macs without a key disconnect at that moment.

## Push

With `--fcm-key-file /etc/agentmeister-relay/fcm.json` the relay sends push to phones through Firebase Cloud Messaging.
Only the kind of event is in the clear. The Mac encrypts the session title and what the agent wants with the phone's
key (the PUSH_BOX frame in PROTOCOL.md), and the relay passes that text on without being able to read it.

This needs a service account key of the Firebase project the phone app is built with and the `cryptography` package
(`apt install python3-cryptography`). The relay itself works without the package. The key file must have mode 600 and
belong to `amrelay`. The Mac learns about push from READY and keeps no key of its own.

## Reverse proxy

- Use a domain such as `relay.example` with a Let's Encrypt certificate.
- Proxy to `http://<relay address>:8790` with WebSocket support. In Nginx Proxy Manager that is the Websockets Support
  switch.
- Turn the access log off or keep paths out of it, because they contain the mailbox id.
- Pass the `Authorization` header as is, requests about keys carry it.
- Only port 443 has to be open to the internet.

## Checking

```sh
curl -fsS https://relay.example/healthz   # ok
```

To see whether messages go through, enter the address in Agentmeister on the Mac, and the token too if your relay runs
without `--open`. The app then connects the mailbox and shows the relay as online.
