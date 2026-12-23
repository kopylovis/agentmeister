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

Все шаги с командами лежат в [скилле release](../../.claude/skills/release/SKILL.md). Коротко, по порядку:

1. В PR первой записью в `share/agentmeister/whats-new.json` добавить новую версию на двух языках и поднять номер в
   `VERSION`. Из этого файла берутся окно "Что нового" после обновления и заметки к релизу на GitHub, без записи о версии
   `release.sh` ее не соберет.
2. Поставить подписанный тег `v<версия>` на merge-коммит этого PR и запушить его.
3. Перейти на тег (`git checkout --detach v<версия>`) и запустить `make dmg` из обычного терминала, не из сессии через
   proxy. `app/release.sh` собирает только тот коммит, на котором стоит подписанный тег, поэтому код приложения и
   команды из Homebrew под одним номером не расходится. Скрипт подписывает приложение Developer ID, нотаризует его и DMG
   и кладет `app/build/release/Agentmeister-<версия>.dmg`, а рядом `appcast.xml`.
4. Создать релиз этого тега на GitHub с обоими файлами. Установленные приложения находят обновление по `appcast.xml`
   последнего релиза.
5. В `kopylovis/homebrew-tap` в `Formula/agentmeister.rb` обновить `tag:` и `revision:`. Это последний шаг: если
   нотаризация не пройдет, в Homebrew не окажется версии, которой нет у приложения. Коммит для `revision:` пишет
   `release.sh`.
