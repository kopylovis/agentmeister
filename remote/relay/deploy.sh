#!/bin/bash
# Обновить ретранслятор на сервере: make relay-deploy RELAY="ssh root@relay.example"
# Копирует relay.py, letter-icon.png и VERSION, перезапускает юнит и проверяет его. Не поднялся, прежние файлы
# возвращаются. Юнит, ключи и настройки не трогает. Связь Mac и телефонов при перезапуске прерывается на секунды.
set -euo pipefail
cd "$(dirname "$0")"

RELAY="${RELAY:-$(git config --get agentmeister.relay || true)}"
RELAY_DIR="${RELAY_DIR:-/opt/agentmeister-relay}"
RELAY_UNIT="${RELAY_UNIT:-agentmeister-relay}"
RELAY_PAUSE="${RELAY_PAUSE:-1}"	# секунд между проверками после перезапуска
if [ -z "$RELAY" ]; then
	echo 'не задано, как зайти на сервер от root. Один раз:' >&2
	echo '  git config agentmeister.relay "ssh root@relay.example"' >&2
	echo 'или контейнер Proxmox: git config agentmeister.relay "ssh proxmox pct exec <номер> --"' >&2
	exit 2
fi
case "$RELAY_DIR$RELAY_UNIT$RELAY_PAUSE" in *[!A-Za-z0-9/._-]*) echo "странные RELAY_DIR, RELAY_UNIT или RELAY_PAUSE" >&2; exit 2 ;; esac
[ -z "$(git status --porcelain -- . ../../VERSION 2>/dev/null)" ] || echo "⚠ в remote/relay или VERSION есть правки не из коммита" >&2

send() { printf '\tbase64 -d > "$new/%s" <<"END"\n' "$1"; base64 < "$2"; printf 'END\n'; }

# весь сценарий уходит одним текстом в stdin и начинается, только когда прочитан до конца: обрыв ssh на полпути
# ничего не меняет, а обрыв позже не оставляет сервер без ретранслятора (HUP)
remote() {
	printf 'dir=%s unit=%s pause=%s\n' "$RELAY_DIR" "$RELAY_UNIT" "$RELAY_PAUSE"
	echo 'receive() {'
	send relay.py relay.py
	send letter-icon.png letter-icon.png
	send VERSION ../../VERSION
	echo '}'
	cat <<'REMOTE'
alive() {
	python3 -I - "$listen" <<'PY'
import http.client, sys
host, _, port = sys.argv[1].rpartition(":")
c = http.client.HTTPConnection({"0.0.0.0": "127.0.0.1", "[::]": "::1"}.get(host, host.strip("[]")), int(port), timeout=3)
try:
    c.request("GET", "/healthz")
    sys.exit(c.getresponse().status != 200)
except OSError:
    sys.exit(1)
PY
}
# три ответа подряд: упавший при запуске юнит systemd поднимает снова и снова, и между падениями он тоже "active"
healthy() {
	good=0 n=0
	while [ $n -lt 15 ]; do
		sleep "$pause"
		n=$((n + 1))
		if systemctl is-active --quiet "$unit" && alive; then good=$((good + 1)); else good=0; fi
		[ $good -lt 3 ] || return 0
	done
	return 1
}
rollback() {
	for f in relay.py letter-icon.png VERSION; do
		if [ -e "$old/$f" ]; then cp -p "$old/$f" "$dir/.back" && mv -f "$dir/.back" "$dir/$f"; else rm -f "$dir/$f"; fi
	done
	systemctl restart "$unit"
}
main() {
	set -eu
	umask 022
	trap '' HUP PIPE
	new=$dir/.new old=$dir/.old
	[ -f "$dir/relay.py" ] || { echo "в $dir нет relay.py: сначала поставь ретранслятор по README" >&2; exit 1; }
	systemctl is-active --quiet "$unit" || { echo "юнит $unit не работает: сначала почини его" >&2; exit 1; }
	listen=$(systemctl show -p ExecStart --value "$unit" | sed -n 's/.*--listen[ =]\([^ ;]*\).*/\1/p' | head -n 1)
	listen=${listen:-127.0.0.1:8790}
	rm -rf "$new"
	mkdir "$new"
	receive
	version=$(python3 -I "$new/relay.py" --version) || { rm -rf "$new"; echo "новый relay.py здесь не запускается" >&2; exit 1; }
	if cmp -s "$new/relay.py" "$dir/relay.py" && cmp -s "$new/VERSION" "$dir/VERSION" && cmp -s "$new/letter-icon.png" "$dir/letter-icon.png"; then
		rm -rf "$new"
		echo "уже стоит $version"
		exit 0
	fi
	rm -rf "$old"
	mkdir "$old"
	for f in relay.py letter-icon.png VERSION; do
		[ ! -e "$dir/$f" ] || cp -p "$dir/$f" "$old/$f"
	done
	for f in relay.py letter-icon.png VERSION; do mv -f "$new/$f" "$dir/$f"; done
	rm -rf "$new"
	if systemctl restart "$unit" && healthy; then
		echo "✓ ретранслятор обновлен: $version. Прежние файлы в $old"
		exit 0
	fi
	echo "новая версия не поднялась, возвращаю прежнюю" >&2
	journalctl -u "$unit" -n 15 --no-pager >&2 2>/dev/null || true
	if rollback && healthy; then echo "✗ прежняя версия снова работает" >&2; else echo "✗ и прежняя не отвечает, смотри journalctl -u $unit" >&2; fi
	exit 1
}
main </dev/null
REMOTE
}

# RELAY это команда с аргументами, поэтому без кавычек
# shellcheck disable=SC2086
remote | $RELAY sh -s
