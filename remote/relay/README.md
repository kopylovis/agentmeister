# Ретранслятор удаленного доступа

`relay.py` сводит WebSocket Mac и телефонов одного почтового ящика и пересылает зашифрованные сообщения
Noise. Ключей он не знает и содержимого не видит. Протокол описан в `remote/PROTOCOL.md`, раздел 7.

Нужен только Python 3.9 или новее, без пакетов. Ретранслятор стоит за обратным proxy с TLS, например Nginx
Proxy Manager, и слушает локальный порт.

## Установка в контейнер или VM (Debian, systemd)

```sh
# пользователь без входа и папки
useradd --system --home /nonexistent --shell /usr/sbin/nologin amrelay
install -d -m 755 /opt/agentmeister-relay
install -m 644 relay.py /opt/agentmeister-relay/relay.py
install -d -m 700 -o amrelay /etc/agentmeister-relay

# токен администратора: его же один раз вписать в Agentmeister на Mac
( umask 077; python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > /etc/agentmeister-relay/admin-token )
chown amrelay /etc/agentmeister-relay/admin-token

install -m 644 agentmeister-relay.service /etc/systemd/system/
# в юните поправить --origin (адрес страницы телефона) и --trusted-proxy (адрес обратного proxy)
systemctl daemon-reload
systemctl enable --now agentmeister-relay
curl -fsS http://127.0.0.1:8790/healthz
```

Если ретранслятор слушает не только `127.0.0.1`, а адрес в локальной сети (обратный proxy на другой машине),
закрой порт файрволом для всех, кроме обратного proxy.

## В Docker

```sh
install -d -m 700 /etc/agentmeister-relay
( umask 077; python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > /etc/agentmeister-relay/admin-token )
chown 1000 /etc/agentmeister-relay/admin-token   # пользователь amrelay в образе
docker build -t agentmeister-relay remote/relay
docker run -d --restart unless-stopped --name agentmeister-relay -p 127.0.0.1:8790:8790 \
  -v /etc/agentmeister-relay:/etc/agentmeister-relay:ro agentmeister-relay --origin https://relay.example
```

## Свой или общий

- **Свой ретранслятор для себя.** Без `--open`: Mac входит токеном администратора (Настройки › Удаленный
  доступ › Токен ретранслятора или `… | agentmeister remote token`).
- **Общий для многих.** С `--open`: Mac без токена администратора занимает свой ящик секретом, который
  Agentmeister создает сам (`~/.config/agentmeister/remote/mailbox-secret`). Первый пришедший с ящиком
  становится его хозяином. Подними `--max-mailboxes` (по умолчанию 8) и при необходимости
  `--max-mailboxes-per-ip` (4). Общий ретранслятор Agentmeister, `https://relay.monoroh.com`, работает так.
  На Mac он выбирается кнопкой «Общий» или `agentmeister remote relay default`.

## Ключи доступа

Чтобы твоим ретранслятором пользовались только те, кому ты разрешишь, запусти его с `--open --require-key` и
файлом ключей. Телефонам ключ не нужен, его вставляют один раз на Mac.

```sh
--open --keys-file /var/lib/agentmeister-relay/keys.json --require-key --max-mailboxes 100 --max-rate 2000000
```

В юнит добавь `StateDirectory=agentmeister-relay` и `StateDirectoryMode=0700`: остальной диск ретранслятору закрыт
на запись. В Docker подключи папку `/var/lib/agentmeister-relay` томом с владельцем 1000.

Ключи бывают двух видов:

- **Администратор** (`ama_…`) для своих Mac. Без пределов, и с него можно выдавать и отзывать любые ключи. Таких
  ключей сколько угодно, удобно завести по одному на каждый Mac.
- **Пользователь** (`amr_…`) для других людей. У каждого ключа свои пределы: сколько Mac на связи, сколько к ним
  подключено телефонов и других Mac, скорость на весь ключ. `0` значит без предела.

Токен из файла `admin-token` остается главным: он работает, даже если отозвать все ключи. Выдать ключ, поменять
пределы и отозвать можно на Mac с этим токеном или с ключом администратора: Настройки › Удаленный доступ › Ключи
к ретранслятору, или в терминале.

```sh
agentmeister remote keys                 # кому выданы и кто на связи
agentmeister remote keys add "Мой MacBook" --admin
agentmeister remote keys add "Анна" --macs 1 --phones 2 --speed 1     # МБ/с; ключ показывается один раз
agentmeister remote keys set <id> --speed 5
agentmeister remote keys revoke <id>     # Mac с этим ключом отключатся сразу
```

Ключ вставляется в строку «Ключ ретранслятора» или в `agentmeister remote token`. Если пределы не указать, ключ
пользователя получит `--max-mailboxes-per-key` Mac (3), `--max-clients` телефонов (4) и скорость `--max-rate`
(байт в секунду, без предела, если не задана). В файле лежат имена, пределы и хеши, самих ключей там нет.

### Заявки с сайта

С `--requests-page https://phone.example` люди могут попросить ключ сами. Форма лежит на этом сайте в `/access/`
(пример в `remote/page/access`, адрес ретранслятора в ней свой), заявка приходит на `POST /v1/request`. Заявки видны
там же, где ключи: в настройках или в `agentmeister remote keys`. Выдать ключ можно кнопкой или командой
`keys approve <id>`, удалить заявку `keys dismiss <id>`.

Чтобы узнавать о новых заявках, добавь сервер ntfy или Tossling. В уведомлении только число заявок, без почты.

```sh
--notify-url https://ntfy.example --notify-topic agentmeister-relay --notify-token-file /etc/agentmeister-relay/notify-token
```

### Как закрыть открытый ретранслятор

Закрываешь уже открытый ретранслятор: сначала запусти его с `--keys-file` без `--require-key`, раздай ключи, и
только потом добавь `--require-key`. Mac без ключа в этот момент отключатся.

## Push

С `--fcm-key-file /etc/agentmeister-relay/fcm.json` ретранслятор отправляет телефонам push через Firebase
Cloud Messaging. Открыто в нем только вид события. Название сессии и что хочет агент Mac шифрует ключом
телефона (кадр PUSH_BOX, PROTOCOL.md), ретранслятор передает этот текст как есть и прочитать его не может. Нужен ключ сервисного аккаунта того проекта Firebase, в
котором собрано приложение на телефоне, и пакет `cryptography` (`apt install python3-cryptography`), сам
ретранслятор без него работает. Ключ с правами 600 и владельцем `amrelay`. Mac узнает о push из READY и свой
ключ не держит.

## Обратный proxy

- Домен, например `relay.example`, с сертификатом Let's Encrypt.
- Проксировать на `http://<адрес ретранслятора>:8790` с поддержкой WebSocket. В Nginx Proxy Manager это
  переключатель Websockets Support.
- Журнал доступа выключить или не писать в него пути: в пути есть id почтового ящика.
- Заголовок `Authorization` передавать как есть: с ним приходят запросы о ключах.
- Наружу нужен только 443.

## Проверка

```sh
curl -fsS https://relay.example/healthz   # ok
```

Работает ли пересылка, видно в Agentmeister на Mac: после ввода адреса (и токена для своего ретранслятора без `--open`) он подключает почтовый ящик.
