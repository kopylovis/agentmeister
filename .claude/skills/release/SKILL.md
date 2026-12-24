---
name: release
description: Выпустить новую версию Agentmeister. Подъем VERSION, подписанный тег, DMG с нотаризацией, релиз на GitHub с appcast для Sparkle и формула в kopylovis/homebrew-tap. Используй, когда просят выпустить релиз, новую версию, собрать DMG или обновить формулу Homebrew.
---

# Релиз Agentmeister

Релиз собирается в отдельном ворктри `~/Developer/agentmeister-release`, отсоединенном на теге версии. Основную
папку `~/Developer/agentmeister` не трогать, в ней параллельно работают другие сессии и меняют ветку.

## Порядок

1. Все нужные PR уже в main. Номер версии по коммитам после прошлого тега (`git log v<прошлая>..origin/main`). Новые
   возможности поднимают минорную версию (1.39.0 → 1.40.0), одни исправления поднимают патч.
2. Ворктри. Если `~/Developer/agentmeister-release` нет, `git worktree add --detach ~/Developer/agentmeister-release origin/main`.
3. Изменения версии. Первой записью в `share/agentmeister/whats-new.json` добавить новую версию: день выпуска в `date`
   (2026-12-24), разделы и строки на русском и английском в формате ниже. Этот файл показывает окно "Что нового" после
   обновления, из него же берутся заметки к релизу. "История изменений" читает его с GitHub из main, так что запись
   видна всем сразу после слияния: сливать ее вместе с выпуском, а не заранее. Отдельный PR или вместе с подъемом версии, но до сборки DMG.
   Затем подъем версии отдельным PR. В ворктри `git checkout -b version/<версия> origin/main`, в `VERSION` только номер,
   коммит `version: <версия>`, push, `gh pr create`, `gh pr merge --merge` (в main есть merge-коммиты). CI в
   репозитории нет. Потом `git checkout --detach origin/main` после `git fetch`, ветку удалить локально и на origin.
4. Тег подписанный, с сообщением, на merge-коммите PR версии, до сборки: из этого же тега потом берут код и DMG, и
   Homebrew. Коммит дает `gh pr view <номер> --json mergeCommit --jq .mergeCommit.oid`, а не верх `origin/main`: туда
   уже могли влить другой PR. `git tag -m v<версия> v<версия> <sha>`, `git push origin v<версия>`, затем в ворктри
   `git checkout --detach v<версия>`. Без `-m` git откажется (стоит `tag.forceSignAnnotated`). `gh release create --target`
   с коротким хешем не работает, поэтому тег ставится до релиза. Запушенный тег не двигать: если сборку не пускает
   ошибка в коде, исправление выходит следующей патч-версией.
5. DMG. `agentmeister host-run agentmeister-release-wt` запускает `app/release.sh` в ворктри вне песочницы (нужны
   связка ключей и прямая сеть). Запускать в фоне, нотаризация приложения и DMG идет минут 5–10. Если команды
   в `agentmeister host-run list` нет, добавить ее, предупредив пользователя:
   `agentmeister host-run add agentmeister-release-wt --cwd ~/Developer/agentmeister-release/app --run ./release.sh`.
   Скрипт откажется, если ворктри не на теге v<версия>, есть незакоммиченные изменения, первая запись
   `whats-new.json` про другую версию или мак заблокирован (профиль notarytool не читается).
   Результат в `app/build/release/Agentmeister-<версия>.dmg` и `app/build/release/appcast.xml`, последней строкой
   скрипт пишет коммит, из которого собрал.
6. Релиз. `gh release create v<версия> --verify-tag --title "Agentmeister <версия>" --notes-file <файл> <dmg> <appcast>`.
   Оба файла обязательны, Sparkle читает `appcast.xml` из latest release. Текст на английском:
   `python3 .claude/skills/release/notes.py <версия>` дает разделы и строки, строку о главном и ссылку дописать.
7. Homebrew. В `kopylovis/homebrew-tap` (клон в scratchpad) в `Formula/agentmeister.rb` заменить `tag` и
   `revision` (коммит из последней строки `release.sh`, он же `git rev-parse v<версия>^{commit}`). Ветка
   `agentmeister/<версия>`, коммит `agentmeister: <версия>`, PR и `gh pr merge --rebase --delete-branch` (в tap нет
   merge-коммитов, CI нет).
8. Проверка. `gh release view --json tagName,assets` показывает новый тег с DMG и appcast, формула в tap
   смотрит на новый тег.

## Список изменений

Короткие строки по порядку, каждая начинается с "Now", в русском тексте с «Теперь»:

- `Now guard asks before deleting a remote branch.` «Теперь guard спрашивает перед удалением ветки на GitHub.»

Правила:

1. Одна строка на одно изменение, одно предложение, глазами пользователя. Без имен файлов, номеров PR и внутренних слов.
2. Строки собраны в группы с короткими заголовками (Window, Sessions, Protection, Phones). Самое заметное первым.
3. Если что-то убрано или переехало, та же строка говорит, где это теперь. «Ряда чипов нет» читается как «чипы удалили».
4. Мелкие исправления, которых пользователь не заметит, не перечислять.
5. Язык по месту: GitHub, Firebase и TestFlight на английском, ответ пользователю в чате на русском, тем же списком.
6. В релизе GitHub над списком одна строка о главном. После списка, что обновить вместе с этой версией, и ссылка
   `[All changes since <прошлая>](https://github.com/kopylovis/agentmeister/compare/v<прошлая>...v<версия>)`.

Установленное приложение подхватит версию через Sparkle в течение суток или сразу через пункт обновления в меню.
