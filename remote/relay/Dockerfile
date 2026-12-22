# Ретранслятор удаленного доступа Agentmeister в контейнере. Без пакетов, только Python.
#   docker build -t agentmeister-relay remote/relay
#   docker run -d --name agentmeister-relay -p 127.0.0.1:8790:8790 \
#     -v /etc/agentmeister-relay:/etc/agentmeister-relay:ro agentmeister-relay --open --origin https://relay.example
FROM python:3.12-alpine
RUN adduser -D -H -s /sbin/nologin amrelay
COPY relay.py letter-icon.png /opt/agentmeister-relay/
# docker build --build-arg VERSION="$(cat VERSION)": эту версию ретранслятор покажет в настройках
ARG VERSION=
RUN printf %s "$VERSION" > /opt/agentmeister-relay/VERSION
USER amrelay
EXPOSE 8790
HEALTHCHECK --interval=60s --timeout=5s CMD wget -qO- http://127.0.0.1:8790/healthz || exit 1
ENTRYPOINT ["python3", "/opt/agentmeister-relay/relay.py", "--listen", "0.0.0.0:8790", \
            "--admin-token-file", "/etc/agentmeister-relay/admin-token"]
