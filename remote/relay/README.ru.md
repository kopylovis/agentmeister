# Ретранслятор удаленного доступа

[English](README.md) · Русский

`relay.py` сводит WebSocket Mac и телефонов одного почтового ящика и пересылает между ними зашифрованные сообщения
Noise. Ключей у него нет, и содержимого он не видит. Протокол описан в разделе 7 файла
[PROTOCOL.ru.md](../PROTOCOL.ru.md).

Нужен только Python 3.9 или новее, без пакетов. Ретранслятор слушает локальный порт и стоит за обратным proxy с TLS,
например Nginx Proxy Manager.

## Установка в контейнер или VM (Debian, systemd)

```sh
# пользователь без входа и папки
useradd --system --home /nonexistent --shell /usr/sbin/nologin amrelay
install -d -m 755 /opt/agentmeister-relay
install -m 644 relay.py letter-icon.png ../../VERSION /opt/agentmeister-relay/
install -d -m 700 -o amrelay /etc/agentmeister-relay

# токен администратора, его один раз вставляют в Agentmeister на Mac
( umask 077; python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > /etc/agentmeister-relay/admin-token )
chown amrelay /etc/agentmeister-relay/admin-token

install -m 644 agentmeister-relay.service /etc/systemd/system/
# в юните поправить --origin (адрес страницы телефона) и --trusted-proxy (адрес обратного proxy)
systemctl daemon-reload
systemctl enable --now agentmeister-relay
curl -fsS http://127.0.0.1:8790/healthz
```

Если ретранслятор слушает адрес в локальной сети вместо `127.0.0.1`, например обратный proxy стоит на другой машине,
закрой порт файрволом для всех, кроме обратного proxy.

Юнит поднимает предел открытых файлов (`LimitNOFILE`): каждое соединение занимает один. Если твой юнит старше,
перенеси в него эту строку и строки `SystemCallFilter`, `ProtectProc` и `UMask`. Соединений, которые еще не вошли, сам
ретранслятор держит не больше 200, а дальше закрывает самое старое у того адреса, у которого их больше всех.

## Docker

```sh
install -d -m 700 /etc/agentmeister-relay
( umask 077; python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > /etc/agentmeister-relay/admin-token )
chown 1000 /etc/agentmeister-relay/admin-token   # пользователь amrelay в образе
docker build -t agentmeister-relay remote/relay
docker run -d --restart unless-stopped --name agentmeister-relay -p 127.0.0.1:8790:8790 \
  -v /etc/agentmeister-relay:/etc/agentmeister-relay:ro agentmeister-relay --origin https://relay.example
```

## Обновление

`make relay-deploy` копирует `relay.py`, `letter-icon.png` и `VERSION` из этого репозитория на сервер, перезапускает
юнит и проверяет, что он отвечает. Не поднялся за 15 секунд, прежние файлы возвращаются. Юнит, ключи и настройки
команда не трогает, изменения юнита перенеси сам. Mac и телефоны через несколько секунд подключаются снова.

```sh
git config agentmeister.relay "ssh root@relay.example"             # один раз: как зайти от root
git config agentmeister.relay "ssh <host> pct exec <id> --"        # или в контейнер Proxmox
make relay-deploy
```

Другую папку и юнит задают `RELAY_DIR` и `RELAY_UNIT`. В Docker пересобери образ с
`--build-arg VERSION="$(cat VERSION)"`. Версия, время работы, подключения и не ушедшие push, письма и уведомления видны
в Настройки › Удаленный доступ › Ключи к ретранслятору и в `agentmeister remote keys`.

## Свой или общий

Без `--open` ретранслятор только твой. Mac входит токеном администратора, его вставляют в Настройки › Удаленный
доступ › Ретранслятор › Ключ ретранслятора или передают в `agentmeister remote token` через stdin.

С `--open` Mac без токена администратора занимает ящик секретом, который Agentmeister создает сам
(`~/.config/agentmeister/remote/mailboxes.json`, на каждом ретрансляторе свой). Кто пришел к ящику первым, тот его хозяин. Подними `--max-mailboxes`
(по умолчанию 8) и при необходимости `--max-mailboxes-per-ip` (4).

Общий ретранслятор Agentmeister, `https://relay.monoroh.com`, открыт и требует ключ, как описано в следующем разделе.
На Mac он выбирается кнопкой "Общий" или `agentmeister remote relay default`.

## Ключи доступа

Чтобы ретранслятором пользовались только те, кому ты разрешишь, запусти его с `--open --require-key` и файлом ключей.
Телефонам ключ не нужен, его вставляют один раз на Mac.

```sh
--open --keys-file /var/lib/agentmeister-relay/keys.json --require-key --max-mailboxes 100 --max-rate 2000000
```

В юнит добавь `StateDirectory=agentmeister-relay` и `StateDirectoryMode=0700`, потому что остальной диск ретранслятору
закрыт на запись. В Docker подключи папку `/var/lib/agentmeister-relay` томом с владельцем 1000.

Ключи бывают двух видов.

- Ключ администратора (`ama_…`) нужен для своих Mac. Пределов у него нет, и с ним можно выдавать и отзывать любые
  ключи. Их может быть сколько угодно, удобно завести по одному на каждый Mac.
- Ключ пользователя (`amr_…`) нужен другим людям. У каждого свои пределы на число Mac на связи, на число подключенных к
  ним телефонов и других Mac и на скорость всего ключа. `0` значит без предела.

Токен из файла `admin-token` работает всегда, даже если отозвать все ключи. На Mac с этим токеном или с ключом
администратора можно выдавать ключи, менять пределы и отзывать ключи в Настройки › Удаленный доступ › Ключи к
ретранслятору или в терминале.

Входить каждый день ключом, который управляет остальными, не обязательно. В Настройки › Удаленный доступ ›
Ретранслятор нажми "Убрать" в строке "Ключ администратора под Touch ID". Mac получит свой ключ без пределов и без прав, а
ключ администратора останется зашифрованным Secure Enclave этого Mac. Дальше настройки показывают ключи после Touch ID, а
`agentmeister remote keys` в терминале не работает. Если ретранслятор не пустит Mac с новым ключом, все вернется как было.
Зашифрованная копия открывается только на этом Mac, поэтому храни ключ администратора или файл `admin-token` и в другом
месте.

```sh
agentmeister remote keys                 # кому выданы и кто на связи
agentmeister remote keys add "Мой MacBook" --admin
agentmeister remote keys add "Анна" --macs 1 --phones 2 --speed 1     # МБ/с; ключ показывается один раз
agentmeister remote keys set <id> --speed 5
agentmeister remote keys revoke <id>     # Mac с этим ключом отключатся сразу
```

Ключ вставляют в строку "Ключ ретранслятора" или передают в `agentmeister remote token`. Если пределы не указать, ключ
пользователя получит `--max-mailboxes-per-key` Mac (3), `--max-clients` телефонов (4) и скорость `--max-rate` в байтах
в секунду, без предела, если она не задана. В файле лежат имена, пределы и хеши, самих ключей там нет.

### Заявки с сайта

С `--requests-page https://phone.example` люди могут попросить ключ сами. Форма лежит на этом сайте в `/access/`
(пример в `remote/page/access`, впиши в нее адрес своего ретранслятора), заявки приходят на `POST /v1/request`. Они
видны там же, где ключи, в настройках или в `agentmeister remote keys`. Ключ выдает кнопка или команда
`keys approve <id>`, заявку удаляет `keys dismiss <id>`.

Чтобы узнавать о новых заявках, добавь сервер ntfy или Tossling. В уведомлении только число заявок, без почты.

```sh
--notify-url https://ntfy.example --notify-topic agentmeister-relay --notify-token-file /etc/agentmeister-relay/notify-token
```

Ретранслятор может и сам отправить ключ письмом. Добавь `--mail-file /etc/agentmeister-relay/mail.json` (права 600,
владелец `amrelay`). Порт 465 сразу с TLS, остальные через STARTTLS.

```json
{"host": "mail.example", "port": 465, "user": "noreply@example.com", "password": "…",
 "from": "Agentmeister <noreply@example.com>", "reply_to": "support@example.com", "relay": "https://relay.example"}
```

Письмо уходит, когда ты выдаешь ключ пользователя по заявке, на языке формы. Файл
`letter-icon.png` держи рядом с `relay.py`, иконка уходит внутри письма. `keys approve <id> --no-mail` выдает ключ без
письма. Если почтовый сервер письмо не принял, ключ все равно у тебя, и его можно отправить самому.
Принятое письмо тоже может потом вернуться, и ретранслятор этого не увидит. Сохрани ключ, пока человек не подтвердит,
что письмо дошло.

### Закрытие открытого ретранслятора

Сначала запусти его с `--keys-file` без `--require-key`, раздай ключи, а потом добавь `--require-key`. Mac без ключа в
этот момент отключатся.

## Push

С `--fcm-key-file /etc/agentmeister-relay/fcm.json` ретранслятор отправляет телефонам push через Firebase Cloud
Messaging. Открыто в нем только вид события. Название сессии и то, чего хочет агент, Mac шифрует ключом телефона (кадр
PUSH_BOX в PROTOCOL.ru.md), ретранслятор передает этот текст как есть и прочитать его не может.

Нужен ключ сервисного аккаунта того проекта Firebase, в котором собрано приложение на телефоне, и пакет `cryptography`
(`apt install python3-cryptography`). Сам ретранслятор работает и без пакета. У файла ключа должны быть права 600 и
владелец `amrelay`. Mac узнает о push из READY и свой ключ не держит.

## Обратный proxy

- Нужен домен, например `relay.example`, с сертификатом Let's Encrypt.
- Проксируй на `http://<адрес ретранслятора>:8790` с поддержкой WebSocket. В Nginx Proxy Manager это переключатель
  Websockets Support.
- Журнал доступа выключи или не пиши в него пути, потому что в них есть id почтового ящика.
- Заголовок `Authorization` передавай как есть, с ним приходят запросы о ключах.
- Наружу нужен только порт 443.

## Проверка

```sh
curl -fsS https://relay.example/healthz   # ok
```

Чтобы увидеть, проходят ли сообщения, введи адрес в Agentmeister на Mac, а для ретранслятора без `--open` еще и токен.
Приложение подключит почтовый ящик и покажет ретранслятор на связи.
