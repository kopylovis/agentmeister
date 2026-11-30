---
name: release
description: Выпустить новую версию Agentmeister. Подъем VERSION, подписанный тег, DMG с нотаризацией, релиз на GitHub с appcast для Sparkle и формула в kopylovis/homebrew-tap. Используй, когда просят выпустить релиз, новую версию, собрать DMG или обновить формулу Homebrew.
---

# Релиз Agentmeister

Релиз собирается в отдельном ворктри `~/Developer/agentmeister-release`, отсоединенном на `origin/main`. Основную
папку `~/Developer/agentmeister` не трогать, в ней параллельно работают другие сессии и меняют ветку.

## Порядок

1. Все нужные PR уже в main. Номер версии по коммитам после прошлого тега (`git log v<прошлая>..origin/main`). Новые
   возможности поднимают минорную версию (1.39.0 → 1.40.0), одни исправления поднимают патч.
2. Ворктри. Если `~/Developer/agentmeister-release` нет, `git worktree add --detach ~/Developer/agentmeister-release origin/main`.
3. Подъем версии отдельным PR. В ворктри `git checkout -b version/<версия> origin/main`, в `VERSION` только номер,
   коммит `version: <версия>`, push, `gh pr create`, `gh pr merge --merge` (в main есть merge-коммиты). CI в
   репозитории нет. Потом `git checkout --detach origin/main` после `git fetch`, ветку удалить локально и на origin.
4. DMG. `agentmeister host-run agentmeister-release-wt` запускает `app/release.sh` в ворктри вне песочницы (нужны
   связка ключей и прямая сеть). Запускать в фоне, нотаризация приложения и DMG идет минут 5–10. Если команды
   в `agentmeister host-run list` нет, добавить ее, предупредив пользователя:
   `agentmeister host-run add agentmeister-release-wt --cwd ~/Developer/agentmeister-release/app --run ./release.sh`.
   Скрипт откажется при незакоммиченных изменениях и при заблокированном маке (профиль notarytool не читается).
   Результат в `app/build/release/Agentmeister-<версия>.dmg` и `app/build/release/appcast.xml`.
5. Тег подписанный, с сообщением, на merge-коммите PR версии: `git tag -m v<версия> v<версия> <sha>`, затем
   `git push origin v<версия>`. Без `-m` git откажется (стоит `tag.forceSignAnnotated`). `gh release create --target`
   с коротким хешем не работает, поэтому тег ставится до релиза.
6. Релиз. `gh release create v<версия> --verify-tag --title "Agentmeister <версия>" --notes-file <файл> <dmg> <appcast>`.
   Оба файла обязательны, Sparkle читает `appcast.xml` из latest release. Текст на английском, как в прошлых
   релизах (`gh release view v<прошлая>`): строка о главном, список изменений для пользователя, в конце ссылка
   `[All changes since <прошлая>](https://github.com/kopylovis/agentmeister/compare/v<прошлая>...v<версия>)`.
7. Homebrew. В `kopylovis/homebrew-tap` (клон в scratchpad) в `Formula/agentmeister.rb` заменить `tag` и
   `revision` (полный sha merge-коммита из шага 5). Ветка `agentmeister/<версия>`, коммит `agentmeister: <версия>`,
   PR и `gh pr merge --rebase --delete-branch` (в tap нет merge-коммитов, CI нет).
8. Проверка. `gh release view --json tagName,assets` показывает новый тег с DMG и appcast, формула в tap
   смотрит на новый тег.

Установленное приложение подхватит версию через Sparkle в течение суток или сразу через пункт обновления в меню.
