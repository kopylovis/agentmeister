# Agentmeister phone remote access protocol

English · [Русский](PROTOCOL.ru.md)

Version `agentmeister-remote/1`. Sections 1–6 (keys, pairing, handshake, channel) are mandatory for implementations.
Section 8 describes the application messages, permission requests included.

## 1. Participants and what they trust

- The Mac runs the Agentmeister app. It holds the tabs, answers the handshake and decides what the phone is allowed to
  do. It opens no incoming ports and connects to the relay itself.
- The phone runs the native Agentmeister app (the `kopylovis/agentmeister-mobile` repository, Android first, then
  iOS). It starts the handshake and knows the Mac's key in advance.
- Another Mac can take the phone's place and control this one (`RemoteMac*.swift`). The role, messages and rights are
  the same, and the receiving Mac doesn't tell them apart, so everything said about the phone below also holds for it. It is controlled from the main window, with the Mac switcher above the projects.
- The relay is a server that joins two WebSockets and forwards bytes, your own or the shared one (`relay.monoroh.com`). We don't trust it.
  It sees addresses, timing, volume, the mailbox id and the push token with the kind of event. Each phone logs in with its
  own permanent token, so the relay can tell the phones of a mailbox apart and knows when each one is connected. It
  doesn't see their names, keys or the content.
  It can drop and delay messages, so important commands are confirmed at the application level.
- The link address in the QR code (`page`) is separate from the relay. Through it the phone's camera opens the app
  (App Links on Android, Universal Links on iOS), and without the app it shows the install page. There is no
  encryption code there, it is in the app. The relay serves no pages.
- The first client was meant to be a PWA page. It was dropped before release because iOS cuts the WebSocket in the
  background, push works only from the Home Screen, and Safari storage can erase the key. `remote/web/noise.js`
  remained as the third reference implementation for the vectors.

The phone never contacts Anthropic, OpenAI or Google. Only the Mac talks to the agents, over its own route.

## 2. Cryptography

- Noise, revision 34. The patterns are `Noise_IKpsk1_P256_AESGCM_SHA256` (pairing) and `Noise_IK_P256_AESGCM_SHA256`
  (regular session).
- DH is on P-256. Noise revision 34 has no such function, only 25519 and 448. P-256 is therefore defined here, and there
  is no compatibility with other implementations.
  - The public key is an uncompressed SEC1 point, 65 bytes, with `04` as the first byte.
  - The DH result is the x coordinate of the shared point, 32 bytes.
  - The library checks the point on import (CryptoKit, WebCrypto or `cryptography`). A key of the wrong length or
    without the `04` prefix is rejected before import.
  - The cofactor of P-256 is 1, and the point at infinity can't be written in 65 bytes. There are no small subgroup or
    zero point attacks.
- The cipher is AES-256-GCM. The nonce is 4 zero bytes and an 8-byte counter (big-endian), the tag is 16 bytes. The hash is
  SHA-256, and HKDF is as in Noise (HMAC-SHA256).
- The prologue is `"agentmeister-remote/1" || 0x00 || mailbox id` in UTF-8. A handshake can't be carried over to someone
  else's mailbox.
- The initiator is always the phone, the responder is always the Mac. The pre-message is `<- s`. The phone knows the Mac's
  key in advance, from the pairing code or from the saved record.
- Requirements for an implementation
  - The nonce counter is reserved atomically. The cipher of one direction never runs two operations at once. JS uses a
    queue for this, Swift a lock. The sending order must match the nonce order. In JS the queue keeps it.
    In Swift each direction is encrypted and sent from one serial context (the channel's actor), otherwise the
    receiver cuts the channel.
  - The handshake hash, and with it the verification code, is available only from a completed handshake.
  - After any error the handshake is unusable, and the peer's keys from it are not used. In IK a stranger can encrypt
    any key in `s`, for example the key of a paired phone. `s` decrypts, and the forgery shows up only at the
    payload.
  - A forged transport message doesn't advance the counter, but the channel is closed after it anyway.

Keys

| Key | Where it lives | Lifetime |
|---|---|---|
| The Mac's permanent key | Secure Enclave (`EnclaveNoiseKey`), one per Mac. If the Secure Enclave is unavailable, a software key (`SoftwareNoiseKey`). The key's record is in `remote/mac-key` with permissions 600, and for a software key it holds the key itself | until the `remote/mac-key` file is deleted, the app has no button for it |
| The phone's permanent key | Android Keystore (StrongBox if there is one), Secure Enclave on iOS, not exportable. Works only while the phone is unlocked. The app's lock asks for a fingerprint, face or PIN at launch and when the app is opened from a notification, the key itself doesn't require this check | while the phone is paired |
| The key of a Mac that controls another one | Secure Enclave, a separate one for each pairing, recorded in `macs.json`. Works only after Touch ID or the password. The check holds until the screen is locked, control returns to this Mac or the app quits, and a dropped connection doesn't reset it. There is no software key as a fallback | until the record is deleted |
| The pairing secret (psk) | only in the pairing code and in the Mac's memory | 2 minutes, once |

## 3. Pairing code

`amr1:` + base64url (without `=`) of this JSON

```json
{"v": 1, "r": "https://relay.example", "m": "<mailbox id>", "k": "<Mac key, base64url of 65 bytes>",
 "p": "<psk, base64url of 32 bytes>", "t": "<one-time relay token>", "x": 1765500120}
```

`t` is a one-time relay token, with which the phone enters the mailbox once. `x` is the expiry time
(Unix time). The QR code holds the link `https://<link address>/#amr1:...`. The scanner inside the app takes the code from
the part after `#`, and the phone's camera opens the app by the same link. If the app isn't installed, the browser doesn't
send the part after `#` to the server, but it stays in the browser history. That is acceptable because the code is
one-time and lives 2 minutes. The same code can be pasted into the app by hand. The Mac accepts the code once and only
until `x`. A new QR code, closing the window with the QR code or locking the Mac makes the previous code invalid.

## 4. Pairing

1. The phone creates its permanent key and runs `IKpsk1` with the Mac key `k` and the secret `p`. The payload of the
   phone's first message is
   `{"ts": <Unix time>, "device": "<model>"}`. The Mac also understands an optional `name` field, but neither the phone nor another Mac sends it.
2. The Mac accepts the first message only if `ts` differs from its clock by no more than 120 seconds and the same
   ephemeral key hasn't been seen in the last 5 minutes. This protects against replay of the first message. The
   ephemeral key enters the cache only after a successful read. The payload of the first message isn't protected from
   replay and has no forward secrecy (only `es` and `ss` are in it), so it contains nothing besides `ts` and `device`,
   and the Mac does nothing based on it.
3. Both sides compute the verification code as
   `SHA-256("agentmeister-remote/1 sas" || handshake hash)`, the first 4 bytes as a big-endian uint32, modulo
   10^6, six digits.
4. The phone shows the verification code. The Mac asks for these six digits to be typed from the phone's screen, not
   compared by eye, because a person in a hurry would click "Connect" for a stranger's code too. Next to it the Mac shows
   the model from `device` (or `name`, if it arrived), marked "it calls itself that", since the phone itself sent it and it is unverified. The string
   is cut to 40 characters and control characters are removed. Until the code is entered correctly, the channel passes
   nothing but waiting. If the code is entered incorrectly three times, "Cancel" is clicked or 2 minutes run out, the
   channel is closed and the phone's key is forgotten.
5. The phone's first transport message is `{"t": "hello"}`. Only after it does the Mac ask for the code. Another Mac
   adds `"kind": "mac"` to every `hello`, here and in sessions, and the Mac stores that in `phones.json`. The
   computer's name alone doesn't tell a Mac from a phone. A Mac that doesn't send `kind` is recognized by its
   notification key (`alertPub`). A phone adds its app to `hello` the same way, `"app": {"platform": "android" | "ios",
   "version": "0.1.1", "build": 76}`, and another Mac sends `"platform": "mac"`. The Mac keeps it in `phones.json` and shows
   the version on the device's row. `version` is up to 32 characters of letters, digits, `.`, `+` and `-`. If the first
   `hello` of a session has no `app`, the app is older than this field, and the Mac asks to update it.
6. After confirmation the Mac saves the phone's key, the model and the date, and removes the one-time token from
   the relay. Over the channel it gives the phone a permanent relay token,
   `{"t": "paired", "id", "token", "relay", "mailbox", "name"}`, where `name` is the Mac's name. Only the token's hash stays on the relay (section 7).
   The phone saves `r`, `m`, `k`, `id` and the token.

Whoever saw the QR code knows the psk and can run the handshake themselves, ahead of the real phone. The Mac then expects
the code from the stranger's phone, your phone shows an error, and you can't enter the right code. That is
why only a person at the Mac completes the pairing, by typing the code from their own phone. Cage doesn't have this step.

## 5. A regular session

The Mac doesn't know in advance which pattern the phone uses. It tries `IK` with the keys of paired phones, and if that
fails and pairing is in progress, `IKpsk1` with its secret. A failed attempt changes nothing, and the second one starts
from scratch.

The phone runs `IK` with the saved Mac key. The phone's key travels encrypted in the handshake, so the relay sees neither the
key nor the device name, though it can tell the phones apart by their tokens (section 7). The Mac looks the key up among the paired ones and drops the connection if the key isn't there or
has been revoked. The first message carries `{"ts": ...}` with the same check as in pairing. The Mac's answer in the
handshake carries `{"v": 1}`. A session counts as live once the phone's first transport message has arrived, since only
that confirms that the peer holds the ephemeral key from the first message. Until then the Mac sends the phone nothing.

Properties of IK that we accept

- Whoever gets hold of the Mac's key can impersonate any paired phone to the Mac (KCI). A Mac key in the
  Secure Enclave never leaves it. A software key is protected only by the file's permissions and by the `remote` folder being closed to the proxy sandbox.
- The phone's key in the first message is covered only by `es`. If the Mac's key ever leaks, old recordings
  can show which phone connected. The channel's content is not revealed by that.

## 6. Channel

- One binary WebSocket message contains one Noise transport message, no larger than 65535 bytes. That is
  65519 bytes of encrypted text plus the tag. Application text has a stricter limit, 65280 bytes (below).
- Messages go strictly in order. A decryption error, a repeat or a gap cuts the channel, and the next session
  starts with a new handshake.
- The plaintext is non-empty JSON in UTF-8, padded with spaces to a multiple of 256 (`seal`), no longer than 65280 bytes.
  Spaces at the end of JSON are allowed. The receiver (`open`) rejects text whose length isn't a multiple of 256, since it
  means the sender forgot the padding. The application level splits anything longer than 65280 into parts. The size
  reveals the 256-byte bucket, and the timing reveals pauses, for example pauses in typing. We accept this.
- A session must live no longer than 24 hours and carry no more than 2^32 messages in one direction. Then comes a new handshake,
  there is no separate rekey. Only a Mac that controls another one or listens for its notifications enforces the 24 hours. It
  closes the channel itself and connects again. The Mac being connected to (`RemoteHost`) and the phone app don't check the
  session's age. Nobody checks the 2^32 limit, and the ciphers stop only when the 64-bit nonce counter runs out.

## 7. Relay

`remote/relay/relay.py` runs on the Python standard library, and only push (`--fcm-key-file`) needs the `cryptography` package. It sits behind a reverse proxy with TLS and listens on a local port.
Mailboxes, their owners, tokens and queues are kept in memory. The only file the relay writes to disk is `--keys-file`, with permissions 600. It holds
the access keys (SHA-256 hash, name and limits), the key requests and the owners of mailboxes that came with a key. After the relay restarts, the Mac connects again and resends the phones' tokens.
The relay doesn't serve the phone's page (section 1). Its log gets the startup line and failures with the type of
the error, without addresses, tokens or mailboxes (`keys not saved`, `request not saved`, `push failed`, `notify failed`). A query string (`?`) is
forbidden, because tokens in it would end up in the reverse proxy's logs.

A mailbox has an id of 22–64 characters from `[A-Za-z0-9_-]`. The Mac makes it from the mailbox secret,
`base64url(SHA-256("agentmeister-mailbox/1" || 0x00 || secret)[0..24])`; Macs set up earlier keep their random id. A mailbox lives while its Mac is connected.

The Mac uses `GET /v1/mailbox/{id}/host`, a WebSocket without an `Origin` header.

1. In its first message the Mac sends `{"admin": "<admin token>"}` (your own relay) or, if the
   relay is open (`--open`), `{"claim": "<mailbox secret, base64url of 32 bytes>"}`. The admin token
   is in a file on the relay (`--admin-token-file`, permissions 600), and on the Mac in `remote/admin-token`. The Mac creates
   the mailbox secret itself, its own for every relay address (`remote/mailboxes.json`, `remote/mailbox-secret` on Macs that haven't changed the address since). The first `claim` of a mailbox makes the sender its owner, and from
   then on the relay lets in only the same secret (or the admin token). Owners are forgotten after 30 days without
   connections. Owners that came with an access key are also in `--keys-file` (SHA-256 of the secret) and survive a relay
   restart, the others live in memory. If the id is made from the secret (above), the mailbox always goes to the Mac with
   that secret, and a stranger who took it first is disconnected with 4401.
   Only the Mac and its phones know the mailbox id. An address can have no more than `--max-mailboxes-per-ip` mailboxes.
   A user key from the relay's owner goes in the same place, `{"claim": "…", "key": "amr_…"}`. An admin key takes the
   token's place, `{"admin": "ama_…"}`. With `--require-key`, coming without a valid key or
   token gets a 4403 close. On the Mac the user key is in `remote/access-key` and the admin key in
   `remote/admin-token` or, encrypted by the Secure Enclave and opened with Touch ID, in `remote/admin-sealed.json` (`admin-sealed-<hash of the address>.json` for a relay the Mac has moved away from); then the Mac logs in with its own user key. On the relay there is only their SHA-256. With an admin token or key the Mac sends the mailbox
   secret too, `{"admin": "…", "claim": "…"}`. The relay then remembers the owner, and anyone else who took the mailbox
   while the Mac was away is disconnected with 4401.
2. The answer is a binary frame `00` (READY) with a flags byte. Bit 0 means that the relay sends push, bit 1 that it understands PUSH_BOX (push with encrypted text), bit 2 that it understands PROBE. Without bit 1 the Mac sends only PUSH. If the mailbox is already held by another connection, the answer is a
   4409 close.
3. After that all frames are binary, a type (1 byte) followed by the data.

| Type | Sent by | Data |
|---|---|---|
| `00` READY | relay | flags (1 byte, the bits are described above) |
| `01` DATA | both | stream number (4 bytes, big-endian) and one Noise message |
| `02` OPEN | relay | stream number, a phone connected |
| `03` CLOSE | both | stream number, the phone disconnected or the Mac is disconnecting it |
| `10` TOKEN_ADD | Mac | SHA-256 of the token (32 bytes), flags (1 byte, bit 0 is one-time), expiry (8 bytes, Unix time, 0 for no expiry) |
| `11` TOKEN_DEL | Mac | SHA-256 of the token |
| `12` TOKENS_CLEAR | Mac | none |
| `13` PUSH | Mac | event kind (1 approval, 2 waiting, 3 done) and the phone's FCM token in ASCII |
| `14` PUSH_BOX | Mac | event kind, token length (2 bytes), FCM token in ASCII and `box` in ASCII (up to 2048 bytes), a push with encrypted text |
| `15` PROBE | Mac | stream number. The relay pings the phone and, if there is no answer within 3 seconds, closes the stream (CLOSE). Only for a relay that set bit 2 in READY |

The relay knows only the hashes of tokens, while the tokens themselves live on the Mac and the phones. For pairing the Mac
adds a one-time token that expires in 2 minutes and puts it in the pairing code. After confirmation the Mac gives the
phone a permanent token over the channel. A mailbox has no more than 64 tokens: past that, expired ones are dropped, and a TOKEN_ADD that still does not fit is ignored, the mailbox stays open.

The one-time token is removed on entry to the mailbox. If the channel closed before the handshake and the window with the
QR code is still open on the Mac, the Mac adds the same token again with the same expiry. Otherwise the QR code on the
screen would look valid but let no one in. Without the psk from the same code such an entry gives nothing. A 4429 refusal
doesn't use up the one-time token.

The phone uses `GET /v1/mailbox/{id}/client`, a WebSocket.

- `Origin` must be the address of the phone's page (`--origin`). We let connections without `Origin` in, because that is how
  the native client connects. A browser doesn't pass the `Authorization` header to a WebSocket, so the token goes in the first
  message, `{"token": "<token, base64url of 32 bytes>"}`.
- The answer is a text frame `ready`. After it only binary frames go in both directions, one Noise message
  per frame.
- An unknown mailbox, a Mac that is offline and a foreign or revoked token all give the same 4404 close, after
  half a second. This way the phone can't learn what exactly is wrong, and guessing goes slower.

Close codes

| Code | Meaning |
|---|---|
| 4401 | wrong admin token, someone else's mailbox secret or a first message that isn't JSON |
| 4403 | the relay needs an access key, and it is missing, foreign or revoked |
| 4404 | no access (see above) |
| 4408 | the first message didn't arrive in 10 seconds |
| 4409 | the mailbox is already held by another Mac |
| 4429 | the limit on mailboxes, Macs per key or phones per mailbox |
| 1009 | a frame longer than 65599 bytes or fragmented |
| 1008 | the phone can't keep up with reading (a queue of 64 frames, or the shared memory for queues ran out) |

Limits

- 8 mailboxes (`--max-mailboxes`);
- the queues of all phones together take no more than 32 MB, beyond that the one furthest behind is disconnected;
- a user key has its own limits for Macs online, phones across all its Macs together and speed in bytes per second
  for the whole key, where 0 means no limit. For a mailbox without a key `--max-rate` limits the speed. The excess waits in the
  sender's socket and isn't lost;
- on an open relay the admin token and admin keys are exempt from the limits on mailboxes, phones, speed and the number of
  pushes;
- 4 phones per mailbox (`--max-clients`);
- 32 connections from one address. The address is taken from `X-Forwarded-For` only if the connection came from a
  `--trusted-proxy` network.

With `--keys-file` the relay's owner manages access keys through `POST /v1/admin` with the header
`Authorization: Bearer <admin token or key>` and a JSON body of up to 8192 bytes. A request with `Origin` or with a wrong token
gets 401 after half a second.

| Body | Answer |
|---|---|
| `{"op": "keys"}` | `{"required": true, "defaults": {"macs", "phones", "rate"}, "keys": [{"id", "name", "role", "macs", "phones", "rate", "added", "seen", "online", "onlinePhones"}], "requests": [{"id", "email", "about", "lang", "at"}], "mail": true, "open": true, "status": {…}}`, `mail` tells whether the relay can email keys (`--mail-file`), `open` whether it runs with `--open` and so lets user keys in. A key issued with `own` has `own: true` |
| `{"op": "add", "name": "…", "role": "user", "macs": 3, "phones": 4, "rate": 2000000, "request": "…"}` | `{"id", "name", "role", "key"}`, and the key itself is visible only here. The `admin` role accepts no limits, for `user` the missing ones come from `defaults`. With `request`, the request the key was issued for is deleted. With `"mail": true` as well, the relay emails a `user` key to the address in the request and adds `"mailed"`: `true` if the mail server took the letter, `false` if not. The key is issued either way. With `"own": true` a `user` key is for the relay owner's own Mac. It has a seat on a full relay and no limits, like an admin key, but `/v1/admin` doesn't accept it. Setting limits on it later makes it an ordinary key |
| `{"op": "dismiss", "id": "…"}` | `{"ok": true}`, the request is deleted without a key |
| `{"op": "set", "id": "…", "name": "…", "macs": 1, "phones": 2, "rate": 0}` | `{"ok": true}`, only the fields sent are changed, the speed takes effect at once |
| `{"op": "revoke", "id": "…"}` | `{"ok": true}`, all Macs with this key are disconnected at once with code 4403 |

`status` tells how the relay itself is doing. An older relay doesn't send it. `{"version": "1.84.1", "build": "…",
"uptime": 518400, "macs": 3, "phones": 5, "waiting": 0, "push": {"sent": 214, "failed": 2, "error": "HTTPError 404",
"at": 1765500000}, "mail": {…}, "notify": {…}}`. `build` is the start of the SHA-256 of `relay.py`, `uptime` is in
seconds, `waiting` counts connections that haven't logged in yet. `push`, `mail` and `notify` (messages about requests)
cover the last 24 hours, are there only if set up, and `error` with its time is there only if something failed.

With `--requests-page https://phone.example` a key can be requested through a form, `POST /v1/request`, with the fields
`email`, `about` (up to 500 characters), `lang` and `website` (a trap for bots, a person doesn't see it). The form is answered with a 303
to `/access/sent/` or `/access/error/` on that site, or to the same pages under `/ru` when `lang` is `ru`. A request other than `POST` gets 405, one without `Content-Length` 400, one with a body over 8192 bytes 413. The limits are 3 requests a day from one address, 50 from all and 200
undecided.

The relay sends a ping every 20 seconds and closes a connection after 50 seconds of silence. When a Mac comes to an occupied
mailbox or there is no room for a phone, the relay first pings the existing connections and, if there is no answer within
3 seconds, gives their place away. This way a Mac returns right after sleep or a network change, without waiting for its
old connection to expire.

## 8. Application messages

`{"t": type, "id": request number, ...}`. The phone sends requests, the Mac answers with the same `id`. The Mac sends events
without `id`. A refusal is `{"t": "error", "id": ..., "error": code}`. The codes are `no-tab`, `read-only`, `exited`, `bad-text`,
`bad-key`, `no-project`, `bad-agent`, `route`, `bad-request`, `bad-file`, `no-icon`, `gone`, `live`, `no-key`, `draft`,
`no-model`, `no-git`, `failed`, `busy`, `running`, `waiting`, `web-off`, `no-proxy`, `proxy-starting`, `proxy-down`, `not-allowed`, `unsupported`, `too-big`.
`too-big` means the answer doesn't fit in one message (65,280 bytes).

**Device access.** On the Mac each device has a level, and `hello` names it in `access`. The Mac checks it on every
request, whatever the app shows.

- `all`: everything below. It is also the level of a device whose `phones.json` entry has no `access`.
- `answer`: look, answer and write to open tabs. That is every request that only reads, plus `approval`, `send`,
  `file` with `tab`, `translate`, `choice-key`, `card-key` and `key` with the `mark` of the question on the screen.
- `alerts`: only `hello`, `push`, `alerts`, `rekey` and `unpair`, so the device gets notifications and nothing else.

Everything else, and any type the Mac doesn't know, is refused with `not-allowed`. At a level below `all` the Mac also
leaves out of `hello` the fields of what is closed (`restart`, `direct`, `parallel` and so on), so an app that doesn't
know `access` hides those buttons too. When the level changes, the Mac closes the device's channels, and the app learns
the new one from the next `hello`. A level the Mac doesn't know counts as `alerts`.

| Request | Answer | What it does |
|---|---|---|
| `hello {app?, kind?}` | `hello {v, name?, translate?, restart?, status?, load?, queueEdit?, notesRead?, subtaskStop?, changes?, parallel?, search?, screenEvents?, alerts?, at?, keys?, agents?, oriModel?, direct?, newFiles?, moveToClaude?, models?, efforts?, openReq?, queueReq?, keyMark?, screenHash?, flows?, turnFailed?, turnWaits?, starting?, tabResume?, tabMove?, tabRename?, unpair?, access?}` | checks the channel; `name` is the Mac's name, which the phone uses in place of the default one; `translate: true` if the Mac has a translation key (below); `restart: true` if the Mac understands `app-restart`; `status: true` if it understands `status`, `mode-set` and `update`; `load: true` if it understands `load`; `queueEdit: true` if the Mac understands `queue-edit`; `tabResume: true` if it understands `tab-resume`; `tabMove: true` if it understands `tab-move`; `tabRename: true` if it understands `tab-rename`; `unpair: true` if it understands `unpair`; `notesRead: true` if it understands `notes-read`; `subtaskStop: true` if it understands `subtask-stop`; `changes: true` if it understands `project`, `changes` and `diff`; `parallel: true` if it understands `parallel-…`; `search: true` if it understands `search` and `read`; `screenEvents: true` if it understands `screen-watch`; `alerts: true` if it understands `alerts`, and then `at` is the Mac's time in Unix seconds; `keys` are the keys it understands beyond the first versions; `agents` are the agents installed on the Mac (`claude`, `codex`, `agy`, `ori`), and the phone offers a new session only with them, while a missing field means a Mac older than Ori Code; `oriModel` is the default Ori Code model on the Mac; `direct: true` if it opens sessions with `direct: true`; `newFiles: true` if `file` takes `project`; `moveToClaude: true` if it understands `move-to-claude`; `models: true` if it understands `models` and `model-set`; `efforts: true` if it understands `effort-set` and sends `efforts` in `models`; `openReq: true` if it recognizes a repeated `req` when opening tabs (below); `queueReq: true` if it does so in `queue-edit`; `keyMark: true` if `key` compares `mark` with the question on the screen; `screenHash: true` if `screen` answers `have` with `same`; `flows: true` if `subtasks` has the agents of workflows (the phone may go by the fields themselves); `turnFailed: true` if tabs carry `failed`; `turnWaits: true` if they carry `waits`; `starting: true` if they carry `starting` |
| `tabs` | `tabs {tabs}` | the list of tabs; after it the Mac sends `tabs` without `id` on its own when the list changes |
| `screen {tab, from?, to?, have?}` | `screen {tab, hash?, same?, lines, runs, suggestion?, draft?, meter?, first?, oldest?, rows?, cols?, card?, fills?, prompts?, choice?, subtasks?, model?}` | the tab's visible screen as lines, cut at the top if it doesn't fit into 48,000 bytes; with `from` and `to`, a piece of the history above the screen |
| `send {tab, text, req, now?, answerMark?}` | `sent {req, repeat?}` | a prompt to an agent tab, with Enter as a separate write after 0.25–1 s, otherwise Claude Code takes it for a line break in the paste. With `now: true` Claude Code gets "send now" instead of Enter (Ctrl+Enter, the chord Ctrl+X Ctrl+S), so a busy agent gets the prompt now and not in the queue. While a permission request, question or plan is open in place of the input, the Mac refuses with `waiting`: the text would answer it |
| `card-key {tab, key, headline}` | `ok` | a button of a note card, only while the card is on the screen (`gone`) |
| `key {tab, key, mark?}` | `ok` | a key, one of `esc`, `ctrl-c`, `up`, `down`, `enter`, `tab`, `y`, `n`, `0`–`5`, and those the Mac lists in `keys` of its `hello`: `ctrl-o` opens and closes Claude Code's full transcript, `ctrl-e` shows all of it, `send-now` sends what is already in the Claude Code prompt without waiting for the turn to end (`bad-key` for other agents). With a question on the screen the key goes through only with its `mark`, otherwise `waiting` (below) |
| `projects` | `projects {projects, routes?}` | projects for a new session, with `id` (a hash of the path), `name` and `icon?` (the icon id, as for tabs), without the path; `routes` are the routes to choose from (below) |
| `new {project, agent, text?, via?, direct?, model?, req?}` | `opened {tab}` | a new `claude`, `codex`, `agy` or `ori` tab, over the default route without `via`, over the cascade with `via: ""`, otherwise through this subscription; `model` is the Ori Code model (an OpenRouter id), without it the default model on the Mac |
| `sessions {project, agent?}` | `sessions {project, items}` | the project's latest saved sessions for "Resume" in the new session sheet, as in the Mac's sidebar (below) |
| `new {project, agent, resume, via?, direct?, req?}` | `opened {tab}` | resume a saved session from `sessions`; the route is as for a new one, and a session already open in a tab answers with that tab without a second launch. A sleeping tab (its agent was stopped to free memory, `status` is `exited`) wakes up on its own route |
| `app-restart` | `ok` | restart Agentmeister, like "Restart…" in the app menu; tabs and sessions come back, agents in the middle of an answer stop (the phone asks before this). The answer arrives before the restart, then the channel closes, and the phone reconnects when the Mac is back |
| `status` | `status {modes, update?}` | the agentmeister modes on the Mac (`humanize`, `translate`, `guard`, `notify`, `buildlog`, `lid`) as `{name: on}`, and the app update: `version` installed, `state` (`idle`, `checking`, `current`, `found`, `failed`), `found` the new version, `ready` the one downloaded and waiting for a restart, `auto: false` if it has to be installed on the Mac itself. Without `update` this build doesn't update itself. After the first request the Mac sends the event `status` whenever any of it changes |
| `load` | `load {cpu?, ram?, ssd?, battery?, power?}` | the battery and the load of the Mac, whole percent 0–100: `cpu` on average over the last 15 seconds, `ram` the memory in use as Activity Monitor counts it, `ssd` the used part of the disk with the home folder (space macOS frees by itself counts as free), `battery` the charge. `power: true` means a Mac with a battery runs on mains power. A field that is missing isn't known: a desktop Mac has no `battery` and no `power`, and `cpu` and `ssd` may come a few seconds later. After the first request the Mac sends the event `load` with all the fields whenever they change, at most once every 6 seconds once `cpu` and `ssd` are known, and doesn't send a change of `cpu` below 3 on its own. Only with `load` in `hello` |
| `mode-set {mode, on}` | `ok` | switch a mode; the answer comes when it is switched. `bad-request` for a mode the Mac doesn't have, `failed` if it didn't switch |
| `update {install?}` | `ok` | check for an update without windows on the Mac, the result comes in `status`. With `install: true` install the `ready` one: the answer arrives before the restart, as with `app-restart`, and the one asking warns about agents in the middle of an answer. `gone` if nothing is downloaded, `unsupported` if this build doesn't update itself |
| `translate {text}` | `translated {text?, reason?}` | translate a prompt into English with the Mac's key, like ⌘⇧T in the input line on the Mac (below) |
| `queue-edit {tab, req?}` | `queue-text {text, repeat?}` | take messages out of the Claude Code queue for editing, like ↑ in an empty field on the Mac (below) |
| `models {tab}` | `models {tab, items, efforts?}` | models a Claude Code or Codex tab can switch to, as `{id, name, on?}`, `on: true` for the current one, and the effort levels of the current one (below) |
| `model-set {tab, model}` | `ok` | switch the tab to the model with this `id` (below) |
| `effort-set {tab, effort}` | `ok` | change the effort of the tab's current model to this level from `efforts` (below) |
| `close {tab}` | `ok` | close an agent's tab, the process ends |
| `tab-resume {tab}` | `ok` | start the agent again in a tab whose `status` is `exited`: the same session on the tab's own route, as Restart does on the Mac. A tab that is already running or starting answers `ok` and nothing happens, so the request is safe to repeat. `live` if the session is running somewhere else, `read-only` for a terminal. Only with `tabResume` in `hello` |
| `tab-move {tab, after?, before?}` | `ok` | put the tab right after the tab `after` or right before the tab `before`, exactly one of them, otherwise `bad-request`. The order is the one of `tabs`, the same as in the Mac's window, and tabs the phone doesn't see keep their places. The place is named by a neighbour, so the request is safe to repeat. `no-tab` if either of the two is gone. Right after the answer the Mac sends `tabs` if the order changed. Only with `tabMove` in `hello` |
| `tab-rename {tab, title}` | `ok` | give the tab's session a new title, as Rename in the tab's menu on the Mac and `/rename` in Claude Code. Only for a tab with `canRename`, otherwise `bad-agent`, or `read-only` for a terminal. Runs of whitespace become one space; a title that is empty, longer than 200 characters or has control characters gives `bad-text`. The answer comes when the title is saved, `failed` if it couldn't be, and `tabs` with the new title come on their own. Only with `tabRename` in `hello` |
| `tab-set {tab, awake?, strict?}` | `ok` | "Stay awake" and the tab's strict mode, as in its menu on the Mac. Strict mode exists only for Claude Code through proxy (`canStrict` in the list of tabs), otherwise `route`; changing it restarts the same session. Right after the answer the Mac sends `tabs` if the list changed |
| `history {tab}` | `history {tab, items}` | past prompts for ↑ and ↓ in the phone's input line, newest first; for Claude Code the project's prompts without those from hidden tabs, for Codex those of this session, up to 50 of 2000 characters each |
| `commands {tab}` | `commands {tab, items}` | `/` commands for the phone's input line as `{name, description, source}`, where `source` is `builtin`, `user` or `project`. Claude Code has the built-in commands, including those that open a menu (arrow keys go to it through `key`), commands and skills from `~/.claude`, the claude.ai account, enabled plugins (`plugin:name`) and the project's `.claude` (the project's ones hide others with the same name), Codex has the built-in ones and `prompts:<name>` from `~/.codex/prompts`, Ori Code has the built-in ones and skills from the `skills` folders in `.ori`, `.agents` and `.claude` of the project and the home folder. Up to 300 |
| `notes` | `notes {items}` | Heads up and You should know notes from Claude Code, newest first; after it the Mac sends `notes` without `id` on its own when they change |
| `notes-read {ids}` | `ok` | these notes were read here, so on the Mac and on the other devices they are no longer new (up to 200 ids; unknown ones are skipped) |
| `project {project}` | `project {project, name, icon?, git, branch?, dirty, commits, todos, parallel}` | the project screen with the latest commits `{sha, at, subject}`, the backlog `{text, done}` and parallel tasks `{branch, task, ahead, dirty, running, tab?}`. `git: false` if the folder isn't in git. It takes seconds to collect; if that fails, `failed` |
| `changes {project}` or `changes {tab}` | `changes {branch?, files, total}` | uncommitted changes of the project or of the tab's folder (below) |
| `diff {project or tab, path, from?}` | `diff {key, text, next?, cut?}` | the diff of a file from these changes (below) |
| `parallel-new {project, text, via?, tab?, fork?, req?}` | `opened {tab}` or `opened {reason}` | a parallel task, Claude Code in a new branch and worktree (below) |
| `parallel-open {project, branch, agent, text?, via?, direct?, model?, req?}` | `opened {tab}` or `opened {reason}` | an agent in the task's worktree, the fields are as for `new`; a tab already open answers with itself. If the branch doesn't exist, `gone`; if the agent is running in another window, `live` |
| `parallel-finish {project, branch, action, force?}` | `ok` | finish the task with `pr` (push, wait for CI, merge), `merge` (merge locally) or `drop` (throw away). The answer comes right away, the progress is in `parallel-runs` |
| `parallel-runs {project}` | `parallel-runs {items}` | the project's task finishes as `{branch, action, phase, text}`, where `phase` is `running`, `done` or `failed` |
| `search {text}` | `found {items, exact}` | search across all Claude Code and Codex conversations (below) |
| `read {session}` | `transcript {title, total, messages}` | the session's latest messages `{n, role, at?, text}` by its full id, `total` is how many there are in all. If there is no such session, `gone` |
| `screen-watch {tab?}` | `ok` | report changes of this tab's screen with the `screen-changed` event (below). A channel has one such tab, and without `tab` there are no more reports |
| `icon {icon}` | `icon {icon, png}` | the project icon by its id from the list of tabs, a square 96 px PNG (64 px for a noisy one) in base64, up to 40 KB; if there is none, `no-icon` |
| `preview {tab, link, offset}` | `preview {name, offset, size, data}` | Base64 chunk of a Codex file preview. Byte offsets start at zero and advance by 32768. |
| `file {tab, req, name, size, part, parts, data}` | `file-part {req, part}`, for the last part `file {req, path}` | a file for the agent in parts, the phone inserts the path into the prompt |
| `file {project, req, …}` | as above | the same for the first prompt of a new session, which has no tab yet; with both `tab` and `project`, `bad-request` |
| `move-to-claude {tab, direct, req?}` | `opened {tab}` | a new Claude Code tab with this Codex tab's context, in the same folder and over the same route. `direct` is the route the person saw when confirming. If the tab runs over another one by now, has no saved session or isn't Codex, `gone` |

A tab in `tabs` has `id`, `title`, `project` (the name, without the path), `agent` (`claude`, `codex`, `agy`, `ori`, `terminal`),
`status` (`waiting`, `busy`, `idle`, `exited`, `unknown`; Antigravity has no status, Ori Code's comes from its server, and a Codex tab's from the turns in its rollout and the question on its screen, a collapsed one too; an older Mac sends `unknown` for Codex), `direct`, `sub`
and `exit` (the subscription and the exit country; for a session on the cascade it is the subscription the cascade is on now, and `cascade: true`), `strict`, `readOnly`, `parent` (the parent tab's id for a parallel task), `awake` ("Stay awake", always sent, `false` too; without the field the Mac is older than 1.64 and doesn't understand `tab-set`), `canStrict` (strict mode can be switched), `canRename` (`tab-rename` works: a Claude Code session that already has an id), `working` (subtasks in progress, meaning background agents and agents of workflows that haven't finished yet, running background commands and busy tabs of parallel tasks; no field means there are none), `ring` (subtasks for the ring around the dot, as on a tab on the Mac, `{id, state}` with `running`, `done` or `failed`, in order, up to 40; the phone puts together the batch and the 10 seconds after its end itself, like SubtaskBatch on the Mac), `icon` (the id of the project icon if there is one, a hash of the PNG that stays the same until the icon changes; the phone asks for the picture with `icon` and stores it), `failed` (the last turn ended with an error or a limit instead of an answer, `{at, kind, text, resets?}`: `at` is the time in Unix seconds, `kind` is `limit`, `login`, `server` or `other`, `text` is the reason in the Mac's language, up to 120 characters, plain text to show and nothing else, `resets` is when the limit resets; `status` of such a tab is `idle`, so an older phone shows it as free, and the field goes away once the agent works again or the person closes the notice on the Mac), `waits` (the turn is over, but the session still waits for something and will go on by itself, `{text, next?}`: `text` says for what in the Mac's language, up to 120 characters, for example "waits for 1 command, wakes up at 14:30", `next` is the nearest scheduled run in Unix seconds; `status` of such a tab is `idle`, and the field is there only while it is), `starting` (the tab is being started and the agent hasn't drawn its input yet, so `screen` is empty or holds the previous
session, `{kind, step, at}`: `kind` is `new`, `resume` or `restart`, `step` is `stop` (the previous process is still exiting), `launch` (the route is checked and the agent is opened)
or `agent` (the agent's process is running, only for Claude Code), `at` is when it began in Unix seconds; the field wins over `status`, which is `exited` between two processes, and it goes away
when the input appears, the agent asks something, the process exits or after 90 s. The phone shows the progress in place of the empty screen, and ignores a `kind` or `step` it doesn't know).

- `runs` holds, for each line, spans `[start, length, color, flags]`. The start and the length are in UTF-16 units, the color is
  `a<0-255>` (the terminal palette, the phone adapts it to its theme), `#rrggbb` or an empty string, and the flags are 1
  bold, 2 dim, 4 italic. The fifth element, only when there is one, is the address of a named link (OSC 8), `http` or
  `https`, up to 2048 bytes. The phone and the other Mac open it on tap in the browser through this tab's proxy, and they find
  addresses visible in the text themselves. Lines that the terminal wrapped itself arrive joined. The Mac doesn't send the agent's
  input field and the status line under it (for Claude Code and Ori Code a rule, `❯`, a rule and the status line, for Codex
  the `›` line and hints), because the phone has its own input line. A permission dialog sits in the place of the input field. If there is a request for it in `approvals` (the phone shows its own sheet), the Claude Code dialog is cut off from its top rule, otherwise it arrives whole.
- A Codex span can instead carry `am-preview:` followed by 32 hex digits. The client sends this token in
  `preview`. The Mac checks it against Markdown links in the current session's Codex replies. Only regular project
  files of supported types qualify. Hidden paths and symlinks are excluded. The response holds a JPEG up to 2048 px
  on the long side or a 32 KiB text excerpt. The total limit is 2 MiB.
- `hash` (16 hex) covers everything in the answer except `id` and `hash` itself. It is there only for the live screen, without
  `from` and `to`. The phone keeps the last screen and sends its `hash` as `have`. If the screen is still the same, the
  answer is `{"t": "screen", "tab": …, "hash": …, "same": true}` without the rest, and the phone keeps showing what it has.
  The phone doesn't compute the hash itself, it only returns it. An older Mac ignores `have` and sends the screen whole.
- `suggestion` is Claude Code's hint in the empty input field (dim text that the agent offers to send
  next). The phone shows it as a placeholder in its input line and as an insert button. No hint, no field.
- `draft` is text already in the Claude Code input field on the Mac, typed there or put there by Chat in main session
  from a note. The field's lines are joined with `\n`, without `❯` and the continuation indent. The phone shows it above its input
  line. The Mac then appends a `send` prompt after it as a new paragraph, and they go together. The draft can be removed
  with the `ctrl-c` key while the agent isn't busy. There is no field when the input field is empty or has a hint in it.
- `from`, `to`, `first`, `oldest` are terminal line numbers, and they don't change while the line is in the history. `first` is the line
  that `lines` starts with, `oldest` is the oldest one that can be requested (no further than 3000 lines above the screen).
  `screen {tab, from, to}` sends only the history lines `[from, to)` above the screen, without cutting off the input field. The phone
  fetches a piece once and stores it, and keeps asking for the visible screen as usual. While you read above, the phone holds the
  history up to the screen's `first` and fetches only the lines that left the screen. `from` without `to` sends the history together
  with the screen (old phones). Full-screen programs (the alternate buffer) have no history.
- `rows` is the number of the terminal line that each line of `lines` starts with (the same count as `first`). Lines
  that the terminal wrapped itself arrive joined, so `first` + index is wrong after such a line. With `rows`
  the phone keeps the line under the finger when history is added at the top.
- `fills` is the full-width background of each line of `lines`, in the same form as the color in `runs`, `""` for no background. It is the
  background of the line's last cell, such as the diff shading or the gray shading of a user prompt. The phone paints the whole
  paragraph and doesn't join lines with different backgrounds. If no line has a background, there is no field.
- `prompts` are the user's prompts in the tab's whole scrollback, `[[row, text]]`, the last 100, text up to 80 characters (they count toward the screen's 48,000 byte limit).
  `row` is in the same count as `rows` and `first`. These are the same prompts as in the pinned strip above the terminal on the Mac.
  From them the phone shows a pinned header with the prompt's number even when it doesn't have the lines of the prompt itself,
  and jumping to a prompt above loads the history from its line. Only for Claude Code and Codex; no prompts, no field.
- `cols` is the width of the terminal on the Mac in columns. Claude Code and Codex wrap long lines at this width themselves and
  indent the continuation. From `cols` the phone recognizes such wraps, joins the line back into a paragraph and
  wraps it to its own width with the same hanging indent.
- `card` is the note card of the you-should-know plugin (`Heads up · …` above the Claude Code input field, up to 2.1.345
  with a `✦` sign in front) that Claude
  Code is showing now, `{tag, headline, detail?, options}`. `detail` is the explanation, if the card was expanded (Learn
  more), and `options` are the buttons from its bottom line as they are, `[{key, label}]` (`1: Learn more`, and on an expanded one
  `1: Understood`, `2: Chat in main session` and so on). It is cut out of `lines`.
- `choice` is a Claude Code question with options, `{kind, title?, question, options, mark}`. With `kind` `dialog` it is a dialog in the
  place of the input field (a permission that didn't arrive as a sheet through the hook, or a choice), `title` is its heading ("Bash command"),
  and `options` are the items `1. …` as they are. `survey` is the session rating "How is Claude doing this session? (optional)" with
  the options `1: Bad … 0: Dismiss`, or a question about a closed note, with `question` `Dismissed.` and the options `1: That was
  helpful … 0: Dismiss`. No such question, no field. The Mac sends the dialog only if no permission request from the hook
  arrived within 1.5 seconds, otherwise its buttons would flash before the sheet.
- A `choice` with `kind: "codex"` keeps the dialog in the screen text and can have a single button.
  Keys `1`…`9`, `shift-left`, `shift-right` and `ctrl-]` work through `choice-key` for the current question.
  When `acceptsText: true`, the client echoes `mark` as `answerMark` in `send`. The Mac checks the question before
  pasting the answer and pressing Enter. A stale answer receives `gone`.
- `choice-key {tab, key, question, mark?}`, answered with `ok`, answers with an option. The Mac presses the key only if the same question with
  this option is still on the screen, otherwise `gone`. `mark` comes back as it was in `choice`. It covers the whole text of the dialog, because
  "Do you want to proceed?" is the same for every command. Without it the Mac compares with the last question it sent on this channel.
  A Claude Code dialog whose options have no numbers (the folder trust question: "❯ No, exit", "Yes, I trust this
  folder", "Enter to confirm") still arrives as `kind: "dialog"` with keys `1`, `2`, … in screen order. For such a dialog
  the Mac doesn't type the digit: it moves the selection with arrow keys from where it is now and presses Enter.
- `mark` in `key` is the `mark` of the `choice` the phone is showing now, if there is one. The question could have opened while
  the phone was still showing the earlier screen, and `enter`, `y` or a digit would answer something the person hasn't
  seen. So with a question on the screen the Mac takes these keys only with its `mark`. With another one or without it the
  answer is `waiting`, and the phone fetches the screen. A permission the phone shows as a sheet has no `mark`, so it isn't
  answered with keys at all. `esc`, `ctrl-c`, `up`, `down`, `ctrl-o` and `ctrl-e` always go through, `survey` guards only
  digits, and menus the Mac doesn't recognize as a question (`/model`, `/config`) take every key. Antigravity's dialogs
  aren't recognized. The Mac's `hello` has `keyMark: true`.
- `card-key {tab, key, headline}`, answered with `ok`, presses a card button. The Mac presses it only if the card with this
  headline and this button is still on the screen, otherwise `gone`, because a bare digit would land in the input field or in a permission dialog.
- `meter` is the session's context and the subscription limits, for Claude Code and Codex. `context {used, size?}` gives the tokens in the
  context and the window size. In `limits [{kind, used, resets?}]`, `kind` is `five_hour`, `seven_day` or `seven_day_fable`, `used` is the
  window's percentage 0–100, `resets` is the reset time (Unix seconds). The limits are shared across the agent's account. Claude Code reports them
  only to the status line. promptsill 0.13 and newer puts them in `~/.cache/promptsill/limits.json`, and without it the Mac
  takes the last `/usage` from `~/.claude.json`. Codex writes them to the thread's rollout. A window that has already reset, while
  Claude Code hasn't reported the new one yet, arrives empty, with `used` 0 and no `resets` (the phone writes "new window"); a window
  missing from the fresh source is taken by the Mac from the other one. The Mac recalculates `meter` no more than once every 10 seconds per tab. If nothing is known, there is no field.
- `model {name, effort?}` in a tab's `screen` answer is the model of a Claude Code or Codex tab. For Claude Code the Mac takes it from the
  transcript (the last answer or the output of `/model` and `/effort`), for Codex from the line under its input field, or else from the rollout. If it is unknown, there is no field.
- `models` and `model-set` work only for Claude Code and Codex (otherwise `bad-agent`) and only if `hello` has `models: true`. `model-set`
  types `/model` into the agent's field: Claude Code also keeps the choice for new sessions, Codex changes only this one, with the
  effort (if the model has it) and speed the tab had. The answer comes when the command is typed, the new model arrives in `screen`. A model
  not on the list gives `no-model`, text in the field `draft`, an open dialog `waiting`.
- `efforts` in the `models` answer lists the effort levels of the model the tab is on now, from the lowest to the highest, as the agent names them
  (`low`, `high`, `max`). The set depends on the model, so after `model-set` an app asks for `models` again and shows any name it is sent. The current
  level is `effort` of `model` in `screen`. There is no field if the model has no levels, if a Codex tab's model is unknown, or if the Mac is older; an app then doesn't
  offer the effort. `effort-set` types `/effort` into Claude Code, which keeps the level for new sessions with this model, except `max`, which is for this session
  only. In Codex it types `/model` with the model and speed the tab has, for this session only. A level that isn't in `efforts` gives `no-effort`, the
  other refusals are those of `model-set`. Claude Code may ask to confirm the change, and that dialog comes in `screen` like any other.
- `subtasks` in a tab's `screen` answer (absent if there are no subtasks) has `tabs`, the parallel tasks `{id, title, branch?, running,
  status}`, `agents`, the session's background agents `{id, text, type, done, at}`, and `shells`, the background commands `{id, text, command,
  state, code?, at}`, where `state` is `running`, `ok` or `failed`, and `at` is seconds since 1970. Running ones first, up to 30 of each kind.
- An agent started by a workflow (Claude Code's Workflow tool) is an ordinary entry of `agents`: `text` is its label and `type` the name of the
  workflow, so an app that knows nothing about workflows shows both. It also has `flow`, the id of the run, and `phase`, if there is one. `flows`
  is the list of those runs, `{id, name, done, total, at, state}`, absent if there are none. `state` is `running`, `done`, `failed` or
  `stopped`, an app takes any other for `running`, and `at` is the start of a running one and the end of a finished one, in seconds since 1970. Running
  ones go first in the order they started, then the finished ones, the newest first, up to 20. `total` counts the agents started so far, not a plan for the
  whole run, and `done` those that have ended. Both are true counts even when `agents` is cut. With the agents of workflows `agents` holds up to 60 and
  about 12 KB: all the running ones that fit, then the newest of the finished ones. The agents of workflows come after the ordinary ones, run by run in the
  order of `flows`. Within a run they go by phase, in the order the phases started, and within a phase in the order the agents started, whether they have
  ended or not. An app keeps this order, so a row stays in its place when its agent ends.
- `subtask {tab, kind, item}`, answered with `subtask {tab, kind, id, …}`, gives a subtask's details. `agent` has the task `prompt`, the final
  report `report` (or the agent's last text), `calls`, `tokens`, `model?`, `seconds?`, `done`; `shell` has `command`,
  `state`, `code?` and the tail of the output `output` of up to 16 KB. If the subtask is gone, `gone`. For an agent of a workflow `agent` also has `flow` and `phase?`.
- `stopped: true` on an agent or a command in `subtasks` and `subtask` means it was stopped and didn't finish on its own. For such a command `state`
  is `failed`, and there is no `code`. An agent of a workflow that failed is sent with `stopped` as well.
- `subtask-stop {tab, kind, item}`, answered with `ok {asked}`, stops a running subtask. The Mac stops a command (`shell`) itself,
  `asked: false`. A background agent (`agent`) lives inside Claude Code, and the Mac writes a request to stop it into the session,
  `asked: true`. The agent ends when the session gets to that request, and a repeat within two minutes doesn't write it a second time. The refusals are `gone`
  (no longer running), and for an agent also `waiting` (the session is waiting for an answer to a question or a permission) and `draft` (there is text in its field).
  An agent of a workflow can't be stopped on its own, only watched: the refusal is `read-only`, and nothing is written into the session. Apps don't offer it for an agent with `flow`.
  A parallel task is closed by a regular `close` of its tab.
- `file` is a file of up to 100 MB (video from the phone; a Mac on an earlier version accepts up to 20 MB and answers `bad-file`) in parts of 32 KB (`data` in base64, the last part is shorter), in order. The next part doesn't have to wait
  for `file-part`. Up to 8 parts go ahead without an answer, and the answers come in the same order. After a dropped connection the
  sender goes on with the first unconfirmed part, with the same `req`. `parts` = size / 32 KB rounded up, and `req` is made up by the phone (up to 64 characters from
  `[A-Za-z0-9_-]`). A repeat of a part already accepted is confirmed again. The Mac forgets an incomplete file after 2 minutes
  without new parts. A completed one stays in `~/.cache/agentmeister/remote/uploads/<time>-<req>/<name>` for a week (the folder name takes the first 8 characters of `req`), and
  the path arrives in the last answer. The errors are `bad-file` (size, order, name), `no-tab`, `read-only`, `exited`.
- `notes` are the notes that the built-in you-should-know plugin shows as a card in a Claude Code session
  (agentmeister keeps their history). A note has `id` (a hash of the time and the headline), `tag` (`Heads up` or `You should know`),
  `headline`, `project`, `tab` (the session's tab, if it is open), `at` (Unix seconds), `detail` (the Learn
  more explanation in markdown, if it was opened), `read` (it was read, meaning it was answered on the card, the notes sheet was opened on the Mac or `notes-read` was sent), `times`. Up to 60 notes and 44,000 bytes;
  the explanations of old ones are lost first, then the old ones themselves. The phone can answer a note with a regular `send` to its tab.
- In `changes` a file is `{path, code, added?, removed?, key}`, `path` is from the repository root, `code` is the two letters of
  `git status --porcelain`, `key` changes together with the file. The answer has up to 400 files and 48,000 bytes, `total` is how many there
  are in all. With `tab` this is the tab's working copy, and a parallel task has its own worktree. If the folder isn't in git, `no-git`.
- `diff` returns the lines of `git diff` against HEAD starting from number `from`, as many as fit into 48,000 bytes; `next` is the line to ask from next.
  A different `key` in the next piece means the file has changed in the meantime, so start over. No more than 4000 lines per file
  (`cut: true` if there are more), a file larger than 4 MB arrives with an empty `text` and `cut: true`, and a very long line
  is cut. A path that isn't in the list of changes gives `gone`, so arbitrary files can't be read this way.
- In `parallel-new`, `via` is as for `new`. `tab` is the tab the task was started from; the new one becomes its subtask if the project
  is the same, and with `fork: true` gets a copy of its conversation. `reason` instead of `tab` is agentmeister's own words on why there is no branch.
- `parallel-finish` gives `running` while an agent is working in the branch and `busy` while the previous finish is in progress. `drop` without `force`
  doesn't touch a branch with anything uncommitted or unmerged, the reason arrives in `parallel-runs`. `text` there is the last line of the output, and
  for `failed` its end.
- `screen-changed {tab}` is an event without `id`, sent when the tab printed something. It comes no more than four times a second, and the next one comes
  only after the client has fetched this tab's `screen`, so events don't clog a slow connection. Limits and
  subtasks change without output, and the client asks for `screen` now and then to follow them. A new channel has to ask again.
- `search` takes up to 200 characters without line breaks. A session is `{id, title, agent, folder, project?, at, count, hits, tab?,
  elsewhere?}`, where `hits` has up to three places `{role, text}`. With `project` it can be resumed through `new` with `resume`, `tab` and
  `elsewhere` are as in `sessions`. `exact: false` if only something similar was found. A new `search` cancels the previous one, which
  answers `failed`. Sessions of hidden tabs, closed ones included, appear neither in `search` nor in `read`, and their prompts aren't in `history`. Both answers are up to 48,000 bytes.
  One way stays open: with full access the phone can press `up` in a visible Claude Code tab, and Claude Code itself
  shows the project's past prompts on the screen, those of a hidden tab too.
- The answers to `project`, `changes`, `diff`, `parallel-new`, `parallel-open`, `search`, `read` and `subtask-stop` are prepared in the background and may arrive out of order. The Mac doesn't take more than 32 such requests at once from
  one channel and answers `busy`.
- Terminal and utility tabs are read-only, so `send`, `key`, `file` and `close` get `read-only`.
- `routes` in the `projects` answer (absent if proxy isn't configured) has `subs`, the subscriptions to choose from `{name, exit?}` (empty if there is
  one subscription, since then there is only the cascade), `cascadeExit`, the cascade's exit country, and `defaults`, the default routes
  on the Mac for `claude`, `codex`, `agy`, `ori` and `browser`, `{mode, via?}`, where `mode` is `proxy` (`via` is the subscription, without it
  the cascade; `browser` always has it when there is more than one subscription, since pages don't use the cascade, with `direct` and `ask` too and even when the watcher closed that subscription and `subs` doesn't have it: then the browser shows that it's closed and doesn't move to another one by itself), `direct` or `ask`. The phone puts this default in the picker and lets the user change it.
- `req` in `new`, `parallel-new`, `parallel-open` and `move-to-claude` is the phone's own number for the action, up to 64
  characters, as in `send`. A repeat with the same `req` gets the earlier answer with `repeat: true` and doesn't open a
  second tab; while a parallel task is still being created, the repeat waits for the same one. A refusal and `opened {reason}`
  aren't remembered, so the action can be tried again. The Mac keeps the last 64 answers until it quits, and if the tab
  from the answer is already closed, a repeat opens a new one. The
  phone keeps `req` together with the draft until an answer arrives, for `send` too, so pressing the button again after a
  lost connection repeats the same action. Once the draft is edited or cleared, what is typed next gets a new `req`, even
  with the same words. The phone repeats on its own only if the Mac has `openReq: true`. An older one ignores
  the field and would open a second tab.
- `new` never weakens the route on its own. A direct session opens only with `direct: true`, which the client sends after the person picked
  it; `direct` with `via`, or any value but `true`, gives `bad-request`. Without `via` the session takes the agent's
  default route through proxy, and if the agent's default is "direct" or "ask", or proxy isn't configured, the Mac
  answers `route`. With `via` (a choice on the phone) the session goes through the cascade (`""`) or through that subscription, whatever the
  default is; if there is no such subscription or no proxy, `route`. The refusals are `no-project`, `bad-agent`, `bad-text` (also for an invalid
  `model`). `ori` without `model` takes the default model on the Mac, and if there is none, `no-model`, because without a model Ori Code would take
  openrouter/auto, where OpenRouter picks the model for each request.
- `sessions` returns up to 20 sessions, newest first. A session has `id`, `title` (the first prompt or the session name, on one line, up to
  200 characters, can be empty), `agent` (`claude`, `codex` or `ori`), `at` (Unix seconds of the last write), `branch?`
  (the git branch), `tab?` (the tab the session is open in, if the phone can see it), `elsewhere: true` (the session is running in
  another window or in a terminal and can't be resumed). Sessions of tabs hidden from the phone aren't in the list even after the tab is
  closed, and `resume` of such a session answers `gone`. Without `agent`, sessions of all agents;
  `agy` has no saved sessions, so the list is empty. An Ori session from another route moves to the new tab's route when
  resumed. The refusals are `no-project`, `bad-agent`. A Mac that doesn't know `sessions` answers
  `unsupported`, and it doesn't know `resume` in `new` either, so the phone shows resuming only if `sessions` answered.
- `new` with `resume` (an id from `sessions`) resumes the session in its folder. A prompt isn't passed along with it. `text` or
  an empty `resume` gives `bad-request`, and the phone sends the text afterwards with a regular `send`. If this agent has no such session in the
  project, `gone`; if it is running outside the tabs visible to the phone, `live`; the route is as for a new session, otherwise `route`.
- `translate` makes the Mac translate text the same way as `agentmeister translate text` (⌘⇧T). Secrets, slash commands, text
  without non-Latin letters and text longer than 4000 characters don't leave the Mac, and `reason` arrives instead of a translation. The translation is in `text`, with a request at the end to answer in the
  original language. If there is no translation, `reason` is a short reason for a person. The text takes the default route of Claude Code
  on the Mac, and if the proxy doesn't start, it isn't sent anywhere and `reason` says why. It answers within seconds (up to 14 s at the provider, and a few more if the proxy has to start first). If there is no
  key on the Mac, `no-key`; if the text is empty, longer than 20,000 characters or longer than 16,000 bytes in UTF-8, `bad-text`. The phone puts the translation in its input line,
  and a person sends it.
- `queue-edit` is only for Claude Code (otherwise `bad-agent`). The Mac presses ↑ in its empty input field, and if Claude Code
  selected a message and asks for Enter, then Enter too. The Mac takes the text that appeared in the field and erases it
  line by line (Ctrl+E, Ctrl+U, Ctrl+K, the agent isn't interrupted) until the field is empty. The answer comes in a second or two. If the field on
  the Mac already has text or it wasn't erased in 4 s, `draft`; if there is no queue on the
  screen or the message didn't appear in the field in 2.5 s, `gone`. The phone recognizes a queued message itself by the line
  `⎿  Queued · … to send now` under the prompt and puts the text from the answer in its input line.
  By then the Mac no longer has the text, so `req` (as in `send`) guards against a lost answer: a repeat with the same `req`
  gets the same text with `repeat: true`, and one that arrives while the text is still being taken gets the answer instead
  of the first request. The Mac remembers the last 16. If the channel closed before the answer, or after it
  but without a single message from the phone since, the Mac waits 20 s for a repeat and then puts the text back in the tab's
  field without Enter; for a request without `req` it does so at once. The phone repeats on its own only if the Mac has
  `queueReq: true`; an older one would answer `gone`.
- Codex and Antigravity have no permission hook, so the phone sees their dialogs on the tab's screen and answers with the keys
  `y`, `n` and digits. Ori Code has no hook either, but the Mac takes its question (`ask_user`, including guard's question before a dangerous
  command) from the Ori server and returns it in `choice` (`kind: "dialog"`, `title` from the question's heading or
  "Ori Code", options with the keys `1`…`9`). `choice-key` on an Ori tab doesn't press a key but answers the Ori server.
  A question with several parts arrives one part at a time, and the answer goes out when all are answered.
- The Mac strips control characters other than line breaks from `text`. Otherwise the phone could write ESC and get around
  the list of keys. Multiline text goes as a paste (bracketed paste) so that the agent gets it whole.
- `req` is made up by the phone, up to 64 characters. A repeat with the same `req` (after a dropped connection) answers
  `repeat: true` and doesn't go to the agent a second time. The Mac remembers the last 256.

### Browser through proxy

The browser in the phone app goes online through the Mac's proxy, like proxy browser. The WebView points at a local proxy on the
phone (`127.0.0.1`), which carries each of its connections as a stream over the channel to the mihomo HTTP port on the Mac. mihomo itself
parses CONNECT and regular requests, the Mac only moves bytes. It is off until "Browser through this Mac's proxy" is turned on
on the Mac (Settings › Remote access). Another Mac opens links from tabs, reports, plans, notes and found conversations, or a
browser without a tab, the same way, through its own port on `127.0.0.1` and a window with its own cookies. The local proxy asks
for a random password that only its own browser window has and answers the rest with 407. It removes `Proxy-Authorization` from
the first request of a connection and passes the bytes after it as they are. The window opens every connection with `CONNECT`,
plain `http` too, so what follows already belongs to the site. `localhost` doesn't open from there, because WebKit reaches it
bypassing the proxy.

mihomo sends private IPv4 addresses (10/8, 172.16/12, 192.168/16, 169.254/16) straight to the Mac's home network. The Mac can't tell from the bytes
which page asks for them, so the side with the browser guards them. Such an address opens only if the person typed it, or from a page that
is on a private address itself. On a page from the internet, images, requests, frames and WebSocket to these addresses are blocked, and so
are navigations and redirects there. Only addresses matter. A name goes to the proxy server, where it can't reach the home network.
The Mac's window also has no shared or service workers, since they run apart from the page these rules are set on.

- `web-open {via?, window?}`, answered with `web {sid, zone?, language?, exit?, window?}`, opens a new stream to the route's port. `via` is the subscription (of the tab
  it was opened from, or the choice in the "New" sheet), and without it, with `""` or with an unknown one the Mac takes the browser's subscription: the one set for it, otherwise the first. Pages don't use the cascade, and with one subscription there is nothing to choose. Macs before 1.98 took the cascade for `""`. `zone` and `language` are those of the exit country, and the phone
  substitutes the time zone in pages, like the built-in browser window on the Mac. The refusals are `web-off`, `no-proxy`, `busy` (more
  than 48 streams per phone). Without a proxied session the Mac first starts mihomo and checks the exit, then answers. If that takes
  more than 12 s, the refusal is `proxy-starting` and the stream is to be asked for again, and `proxy-down` means it didn't start. The Mac
  lets mihomo go five minutes after the last stream of the route.
- `web-data {sid, data}` has no answer and carries bytes in base64, no more than 24 KB at a time. The Mac sends its bytes back the same way, with the event
  `web-data {sid, data}`.
- `web-ack {sid, bytes}` has no answer and goes both ways. It says that this many bytes have been passed on. With `window` in `web-open` the Mac
  stops reading from mihomo while that many bytes of the stream are unacknowledged (64 KB to 4 MB), answers with its own `window` and acknowledges the phone's bytes.
  Without `window` there are no acknowledgements. The Mac pauses all streams while more than 2 MB wait in its own socket.
- `web-close {sid}` has no answer and closes the stream. When mihomo closes the connection, the event is `web-closed {sid}`. When the channel
  closes, the Mac closes all of this phone's streams.

### Changing the phone's key

`rekey {pub}`, answered with `ok`, sends the phone's new permanent key, P-256 in uncompressed SEC1 form, 65 bytes in base64url without `=`.
The Mac remembers it in `phones.json` next to the old one (`next`) and accepts both. When the phone first enters with the new
key, that key becomes the main one and the old one is no longer accepted. This way the phone changes its key without a new pairing, and
a failure halfway doesn't leave it without a connection, since the old key works until the first entry with the new one. Another phone's key or
an invalid curve point gives `bad-request`.

The reason is that the first Android builds stored a key that Keystore opens only for 60 seconds after a fingerprint, and every
reconnection after the background asked for the fingerprint again. The new key works while the phone is unlocked, and the app
lock asks for the fingerprint at launch and when entering from a push.

### Push

`push {token, key?}`, answered with `ok`, is how the phone reports its FCM token, and an empty string turns push off. `key` is this phone's push
key, 32 random bytes in base64url without `=`. The Mac keeps the token and the key in `phones.json` with this phone.

If the phone isn't looking at tabs and requests right now, the Mac wakes it through Firebase Cloud Messaging. If the
phone is connected, the Mac asks the relay to check its channel (PROBE) and sends the push if the channel closes within
90 seconds and the phone has sent nothing since the event. Usually the
relay does this. Only it has the Firebase service account key (`relay.py --fcm-key-file`), the Mac
sends it a PUSH or PUSH_BOX frame, and the relay keeps the pause and the limit (60 pushes per mailbox per hour, 240 for all mailboxes of one access key). If your own
relay has no push, the Mac can send it itself, with the key from `remote/fcm.json` (`agentmeister remote push <file>`).

The FCM message has `data: {kind, box?}`. For iPhone the same message has an `apns` block with an alert with the localization key `push.<kind>`
(general text in the phone's language) and `mutable-content`, by which the app's notification extension decrypts
`box` and substitutes the real text. Android doesn't get the `apns` block, iPhone doesn't get the `android` block. This is how the relay builds the message. When the Mac sends push itself, the message has no `apns` block, only `data` and `android`. `kind` is `approval` (a new permission request, question or plan),
`waiting` (the agent is waiting for an answer) or `done` (the agent finished its turn). `box` is there if the phone sent `key`. It is
base64url without `=` of `nonce (12 bytes) || AES-256-GCM(key, nonce, text, aad)`, where aad = UTF-8
`agentmeister-push/1` + a 0 byte + `kind`. The text is the JSON
`{tab?, title, project, agent, ask?, rid?, text, at}`:

- `tab` is the tab id, and tapping the push opens it; `title` (up to 120 characters) and `project` (up to 60) are the tab's
  title and the project; `agent` is `claude`, `codex`, `agy` or `ori`; for `waiting` and `done` of an Ori tab, `text` comes from its
  server, the question with its options while it waits for an answer, and the last answer after a turn;
- `ask` for `approval` is `permission`, `question` or `plan`; `text` (up to 500 characters) is the tool and the command or an explanation
  for a permission, the question itself for a question, and empty otherwise;
- `rid` (16 hex) for `approval` is the request's id from `approvals`: tapping the push can open that very request, and the
  phone can remove its own notification once `approval-gone` comes. An older Mac doesn't send it;
- `at` is the time of the event in Unix seconds.

A turn cut off by an error or a limit comes as `waiting` with the reason in `text` ("Turn cut off: limit until 15:45"), and there is no
`done` for it. `done` leaves the Mac about two seconds after the turn ends, once it is clear how it ended. If the session still
waits for background work or for its own schedule, the `text` of `done` starts with that: "Turn finished, waits for 1 command. …".

Google and the relay see the time, the kind of event and the phone's token, but not the text. The push key doesn't require
unlocking, unlike the channel key, so the phone decrypts the text and shows it in the notification even
when it is locked. Without `key` the push arrives without `box`, as before. The Mac sends one kind for one tab no
more than once a minute per phone, and for `approval` the pause is counted for each request separately; the relay keeps a pause of one kind per token per minute for PUSH, and 10 seconds for PUSH_BOX.

### Notifications to another Mac

Another Mac doesn't need push. It listens for events over the channel while its window isn't controlling this Mac, and even when its screen is locked.
The regular channel's key doesn't suit this, as it requires Touch ID, so notifications have their own key.

`alerts {pub}`, answered with `ok` over the regular channel, sends the public notification key (P-256, 65 bytes in base64url). An empty string
removes it, and a key that is foreign or already taken gives `bad-request`. The Mac stores it in `phones.json` (`alertPub`). That the Mac can do this
is visible from `alerts: true` in the `hello` answer, which also has `at`, the Mac's time in Unix seconds.

A session with the notification key opens like a regular one (IK, the same relay token), but in it the Mac answers only
`hello`, and refuses everything else with `not-allowed`. This key gives no tabs, no screens and no answers to the agent. Any program
on that Mac that can see the remote access folder can read the text of events with it; direct tabs and Antigravity can
see the folder, the proxy sandbox can't. For that reason turning notifications off erases the key and sends `alerts` with an empty string. A new
channel of this kind closes the previous one of the same Mac. It isn't counted as "online".

The event is `alert {kind, tab?, title, project, agent, ask?, text, at, took?, waits?}`, with the same fields as inside the push `box`, `at`
with fractions of a second, and `took` for `done`, how many seconds the turn took. If that Mac is controlling this one right now, the event goes over its
regular channel. One kind for one tab comes no more than once a minute, for `approval` counted for each request separately.

`hello {since}` sends what was missed, the events newer than `since` (the `at` of the last one received), no older than an hour and only
those that still hold. A request must still be waiting for an answer, a tab must be waiting, idle or still cut off, and for each tab the latest event is taken.

### Claude Code permission requests

| Request | Answer | What it does |
|---|---|---|
| `approvals` | `approvals {approvals}` | the waiting requests; after that the Mac sends `approval-needed {approval}` and `approval-gone {rid}` on its own |
| `approval {rid, decision, answers?, message?}` | `ok` | `decision` is `allow` or `deny`; `gone` if the request is no longer waiting; `bad-request` |

A request has `rid` (16 hex), `kind` (`permission`, `question`, `plan`), `tab` (if the session is open in a tab), `tool`, `text` (the command or the path, anything that looks like
a secret is hidden as `•••`), `note`, `cut` (not shown in full: too long or something is hidden), `warning` (why guard held it, or that the command runs outside Claude Code's own sandbox), `project`,
`title`, `agent` (the subagent), `at`.

The path of a request on the Mac

1. The `PermissionRequest` hook (`agentmeister approve-hook`, the same one Telegram uses) puts the request in
   `~/.cache/agentmeister/remote/requests/<rid>.json` and keeps it in memory together with the hash
   `SHA-256("agentmeister-approval/1" \0 rid \0 sid \0 tool \0 text \0 note \0 warning \0 project)` and the second one, which
   also covers whether the text was cut, the session title and the subagent:
   `SHA-256("agentmeister-approval/2" \0 rid \0 sid \0 tool \0 text \0 note \0 warning \0 project \0 cut \0 title \0 agent)`, with
   `cut` as `1` or `0`.
2. The app reads the file once and shows the phone exactly that.
3. The app writes the phone's answer to `~/.config/agentmeister/remote-answers/<rid>.json` together with both hashes
   of what was shown, `hash` and `hash2`. Sessions in the proxy sandbox can't write to this folder.
4. The hook takes the answer only if `hash2` matches its own, or `hash` if the app is older and didn't write `hash2`. An agent in the sandbox can rewrite the request
   file, but then the phone sees something other than what the hook expects, and the answer doesn't count. It can't write an answer itself.
5. When the hook has left (answered in the terminal, in Telegram, or time ran out), the request file disappears and the Mac sends `approval-gone`.

The Mac window has a third answer, "yes, and don't ask again". The request file then also has
`offer {rules, destinations}`, the rules Claude Code itself suggested (`permission_suggestions`), written as in its
settings (`Bash(swift build *)`), and where they can go, `session` or `localSettings`. The hook leaves `offer` out if
`warning` isn't empty, if `cut` is set, if the text has invisible characters, for questions and plans, and for Codex.
With this answer the app also writes `hash3`,
`SHA-256("agentmeister-approval/3" \0 the same fields as in the second hash \0 destination \0 rule \0 rule …)`. The hook
compares it with the ones it counted for its own rules and gives Claude Code its own copy of the rule in
`updatedPermissions`. An answer with a `hash3` that doesn't match doesn't count at all, not even as a plain yes. An
older app ignores `offer`, and an older hook never writes it, so both keep the plain yes and no. The phone doesn't get
`offer`, and its `approval` is always a plain `allow` or `deny`.

For a question (`AskUserQuestion`) `text` is the JSON of the questions, and the Mac also sends them parsed in `questions`
(`question`, `header`, `options[].label/description`, `multiSelect`). The phone answers with `allow` and `answers`, which map
a question to an option's label or the user's own text, with several options separated by commas. The hook gives Claude Code
`updatedInput` with these `answers`. For a plan (`ExitPlanMode`) `text` is the plan (up to 12,000 characters, `cut` if
longer), `allow` accepts it, and `deny` with `message` returns an explanation to the agent. Both paths were tested on a live
Claude Code session. Questions and plans don't go to Telegram.

The hook asks the phone only if `remote-answers/state.json` is fresh (the app rewrites it every
10 seconds), the bridge is on and at least one phone is paired. Questions and plans (`AskUserQuestion`, `ExitPlanMode`)
go to the phone (stage 2), not to Telegram. Direct tabs and Antigravity run without the sandbox and can write an answer themselves.

A new host-run command (`agentmeister host-run add` and `remove`) arrives as the same kind of request, with `tool` `host-run`, an empty `sid`,
`text` with the command's record (name, folder, what is run), `note` with what happens if it is allowed, and `title` with the window's title.
The host-run executor outside the sandbox puts it in `~/.local/state/agentmeister/host-run/phone`, and the Mac writes the answer to the same
`remote-answers`. Sessions can't write to either folder, and the answer carries the hash of what was shown. The window on the Mac stays open in parallel,
and the first answer decides, so an answer from the phone closes the window. To the phone this is a regular permission, `allow` or `deny`.

## 9. Revoking access

- Deleting a phone in the Mac's settings erases its key and revokes its token on the relay.
- The main switch (Settings › Remote access or `agentmeister remote off`) cuts all channels and closes the mailbox.
- A new Mac key, made after `remote/mac-key` is deleted, requires pairing all phones again.
- Disconnecting the Mac on the phone (or "Forget…" for another Mac) first sends `unpair`, then erases the record and the key there. The
  Mac answers `ok` and removes exactly the device this channel belongs to, the same way as its own settings do. Only with
  `unpair` in `hello`, which is there at every access level. To an older Mac a phone sends `push` with an empty token instead.
- Without `unpair` in `hello`, or if the Mac can't be reached, the record and the key are erased all the same. The Mac
  doesn't learn about it, so the device stays in its list until it is revoked there, and the app says so.

## 10. Verification

- `remote/vectors/noise_ref.py` is the Python reference. It also generates `remote/vectors/noise.json` with
  `/usr/bin/python3 remote/vectors/noise_ref.py --write`.
- `tests/test_remote_noise.py`
  - compares the reference with the official Noise vectors (`cacophony_ik.json`, the same patterns on X25519);
  - checks that `noise.json` matches the reference's output;
  - checks refusals for a foreign psk, a foreign Mac key, a foreign mailbox, changed bytes, a point off the curve, replay and order.
- `remote/web/noise.test.mjs` (`node --test`, run by the test above) and
  `app/Tests/AgentmeisterTests/RemoteNoiseTests.swift` reproduce the same vectors byte for byte. They also
  check
  - concurrent `encrypt` calls with different nonces;
  - a point off the curve in an encrypted `s`;
  - the state after an error;
  - a forgery that doesn't advance the counter;
  - `seal` and `open`.
- The Kotlin implementation in `agentmeister-mobile` (the shared protocol module) reproduces `noise.json` byte for byte
  on the JVM and in Android Keystore. CI there compares its copy of the vectors with this repository.
- `remote/vectors/wycheproof_ecdh_p256.json` has 355 ECDH P-256 checks from Wycheproof (C2SP, Apache-2.0),
  reduced to the needed fields. The Python reference and Swift on the Mac reject points that are off the curve, on another curve, in
  the wrong encoding or compressed, and for the rest they give the same shared secret. The Kotlin implementation runs them in its
  own repository (`WycheproofTest.kt`).
