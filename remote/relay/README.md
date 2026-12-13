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
- Наружу нужен только 443.

## Проверка

```sh
curl -fsS https://relay.example/healthz   # ok
```

Работает ли пересылка, видно в Agentmeister на Mac: после ввода адреса (и токена для своего ретранслятора без `--open`) он подключает почтовый ящик.
