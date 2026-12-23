# Функция для bundle.sh и release.sh: файл закрепленной версии из сети.
#
#   pinned <файл в кеше> <sha256> <адрес> <куда положить>
#
# Сверяется при каждой сборке и уже скопированным: папка build не в git, и файл в кеше мог поменяться после
# скачивания, а в приложение он уходит подписанным. Не сошелся, качается заново.
pinned() {
  local cached=$1 sha=$2 url=$3 to=$4
  if [[ -f $cached ]] && cp "$cached" "$to"; then
    [[ $(shasum -a 256 "$to" | cut -d' ' -f1) == "$sha" ]] && return 0
    echo "$cached не сошелся по sha256, качаю заново" >&2
  fi
  rm -f "$to"
  curl -fsSL "$url" -o "$to" || { echo "не скачал $url" >&2; return 1; }
  [[ $(shasum -a 256 "$to" | cut -d' ' -f1) == "$sha" ]] || { rm -f "$to"; echo "$url не сошелся по sha256" >&2; return 1; }
  mkdir -p "$(dirname "$cached")" && rm -f "$cached.part" && cp "$to" "$cached.part" && mv -f "$cached.part" "$cached"
}
