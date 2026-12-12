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

Работает ли пересылка, видно в Agentmeister на Mac: после ввода адреса и токена он подключает почтовый ящик.
