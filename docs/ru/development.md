# Разработка

[English](../development.md)

Как поставить agentmeister из исходников и как выпустить новую версию. Сборка десктопного приложения описана в
[app/README.ru.md](../../app/README.ru.md).

## Установка из исходников

```bash
git clone https://github.com/kopylovis/agentmeister ~/Developer/agentmeister
cd ~/Developer/agentmeister
make install
agentmeister setup
```

`make install` кладет в `~/.local/bin` символическую ссылку на проект, поэтому правки работают без переустановки.
Рядом появляется `am`, если `~/.local/bin/am` не занят другой программой. Для удаления есть `make uninstall`, для
проверки `make test`.

## Выпуск новой версии

1. Поднять номер в `VERSION`, через PR.
2. Поставить тег на коммит в `main` командой `git tag v$(cat VERSION) -m v$(cat VERSION)` и запушить его. Если в
   настройках git включен `tag.gpgSign`, тег подписывается и без `-s`. Пушить его нужно до создания релиза на
   GitHub, иначе `gh release create` сам поставит там тег без подписи.
3. Перейти на тег (`git checkout --detach v<версия>`) и запустить `make dmg` из обычного терминала, не из сессии через
   proxy. `app/release.sh` собирает только тот коммит, на котором стоит подписанный тег, поэтому код приложения и
   команды из Homebrew под одним номером не расходится. Скрипт собирает приложение для Apple Silicon и Intel,
   подписывает его Developer ID, нотаризует приложение и DMG и кладет
   `app/build/release/Agentmeister-<версия>.dmg`, а рядом `appcast.xml`.
4. Приложить оба файла к релизу этого тега на GitHub. Установленные приложения находят обновление по `appcast.xml`
   последнего релиза.
5. В `kopylovis/homebrew-tap` в `Formula/agentmeister.rb` обновить `tag:` и `revision:`. Коммит для `revision:`
   `release.sh` пишет последней строкой.
