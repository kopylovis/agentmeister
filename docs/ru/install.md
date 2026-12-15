# Установка и обновление

[English](../install.md)

## Десктопное приложение

Скачай `Agentmeister-<версия>.dmg` из [последнего релиза](https://github.com/kopylovis/agentmeister/releases/latest),
открой его и перетащи Agentmeister в "Программы". Приложение подписано Developer ID и нотаризовано. Нужны macOS 26
на Apple Silicon или Intel и Command Line Tools от Xcode (`xcode-select --install`). CLI `agentmeister` и promptsill
лежат внутри приложения. Если приложение запущено из "Программ", оно ставит ссылки `~/.local/bin/agentmeister` и
`~/.local/bin/promptsill` на них, когда этих команд еще нет, так что Homebrew не обязателен. Если в PATH есть CLI
новее или git-копия этого репозитория той же версии, приложение берет его.

Приложение обновляется через Sparkle. Раз в день оно читает `appcast.xml` из последнего релиза на GitHub, скачивает
новую версию и ставит ее при выходе, чтобы не остановить агентов в открытых вкладках. Пункт "Перезапустить и
обновить до <версия>" в меню Agentmeister ставит скачанное обновление сразу и открывает вкладки снова. Если
agentmeister или promptsill стоят из Homebrew, после обновления приложение в фоне запускает для них `brew update` и
`brew upgrade`, чтобы терминал и строка состояния тоже перешли на новую версию. Лог лежит в
`~/Library/Logs/Agentmeister/brew-upgrade.log`. Что умеет
приложение и как его собрать, описано в [app/README.md](../../app/README.md).

Вкладки терминала по умолчанию берут цвета окна. В Настройках, Терминал, Цветовая тема режим Как у окна дает
светлому и темному окну по своей теме, а Одна тема оставляет одну. В сетке есть Agentmeister Dark и Light,
Catppuccin Mocha и Latte, Tokyo Night, Nord, One Dark, Rosé Pine и Rosé Pine Dawn, Kanagawa, Everforest Dark,
GitHub Dark и Light, Gruvbox Dark и Light, Solarized Dark и Light, Tomorrow Night и Dracula. Импорт темы читает
файл `.itermcolors` из iTerm2 или тему Ghostty (строки `background`, `foreground` и `palette = N=#rrggbb`), свою
тему удаляет правый клик по ней. Свои темы лежат в
`~/.config/agentmeister/terminal-themes/`.

## Только командная строка

```bash
brew install kopylovis/tap/agentmeister
agentmeister
```

`am` открывает то же меню.

## Claude Code

Для настройки Claude Code запусти `agentmeister setup`.

В Claude Code команда `/import-codex` показывает сессии Codex в текущей папке. Выбери сессию или передай ее
UUID. Claude прочитает переписку, план, ветку Git и записанные изменения файлов. Можно также прочитать текущие
инструкции проекта и выбранные заметки памяти Codex. Прочитанный текст попадает в разговор с Claude. После
обновления запусти `agentmeister setup`, чтобы добавить команду.

В терминале список открывает `agentmeister codex-context sessions`, выбранную сессию читает
`agentmeister codex-context read <UUID>`. Для инструкций укажи `instructions`, для списка заметок `memories`,
для чтения заметки `memory <имя>`.

Формула ставит и `am`, короткое имя для `agentmeister`. `am kcalm`, `am ps`, `am proxy` работают так же.
Если `am` нет, его ставит `agentmeister alias on` или пункт "Короткое имя am" в меню. Чужой `am` они не
трогают, `agentmeister alias off` убирает только свой.

Homebrew ставит заодно mihomo для `agentmeister -x`. `agentmeister setup` кладёт команды `/restart`,
`/forget`, `/slim` и другие в `~/.claude/commands` (свою команду с тем же именем не трогает), хуки в `~/.claude/settings.json`, хук zsh в `~/.zshrc`
и регистрирует MCP-сервер `agentmeister`. Если прокси еще не настроен, setup спрашивает, настроить
ли его сейчас (`--country KZ` сразу задает страну выхода). Если нет строки состояния
[promptsill](https://github.com/kopylovis/promptsill), предлагает поставить ее через Homebrew.

Claude Code удаляет переписки старше `cleanupPeriodDays`, по умолчанию через 30 дней, и вместе с ними пропадает
все, что могли найти `session_search` и `/resume`. setup ставит 365, если у тебя нет своего значения.

Какие шаги сделаны, setup записывает в `~/.config/agentmeister/claude-setup.json`. Если `agentmeister` запустить
до setup или после обновления, в котором в setup появился новый шаг, он перечислит ненастроенное и предложит
настроить. "Не предлагать" больше не спрашивает про эти шаги, `agentmeister setup` все равно настроит их.

Каждый старт сессии записывается в `~/.cache/agentmeister/open/`: папка, вкладка терминала, caffeinate, прокси
и флаги запуска, а обычный выход запись убирает. `agentmeister ps` показывает открытые сессии с состоянием
(ждет тебя, работает, свободна) и переходит во вкладку выбранной в Terminal или iTerm2. После перезагрузки,
обновления macOS или падения `agentmeister restore` открывает сессии, чьи записи остались, каждую в своем
окне с `--resume`, тем же режимом, прокси и флагами. Сессии, запущенные с `-i`, не записываются.

`agentmeister doctor` проверяет все это разом: Claude Code в PATH, команды и совпадают ли они с этой версией,
хуки, срок хранения переписок, строку состояния, ответ MCP-сервера на `tools/list`, хук zsh, приложение
уведомлений, прокси, режим крышки и какие режимы включены. Если в хуках есть интеграция iTerm2 со старым `cc-status`, предупреждает, что с iTerm2 3.7.7
ее стоит переустановить на `it2 handle-agent-hook`. Если что-то сломано, выходит с кодом 1 и пишет, что это
исправит.
В Codex диагностика проверяет версию CLI, ответ MCP, навык `$agentmeister` и поля строки состояния.
Для каждого включенного режима она проверяет доверие к хукам нужных событий. Выключенные режимы видны
отдельно. Проверка крышки находится в разделе Mac.

В Codex guard проверяет команды оболочки и пути файлов в патчах. После подтверждения в чате агент может
повторить команду. Если подтверждения ждут несколько команд, guard укажет текст ответа для каждой.
Buildlog сокращает вывод команд сборки вроде `swift test` и `cd app && make test`, сохраняя код завершения.
Интерактивные запуски, конвейеры и перенаправление вывода работают как обычно.

Обновление: `brew upgrade agentmeister`. Открытые сессии подхватят новую версию сами: перед каждым
запросом MCP-сервер проверяет, не сменился ли его код (`brew upgrade` или `git pull` в папке проекта), и если
сменился, заменяет себя новым на том же соединении, не теряя запрос. `agentmeister setup --steps hooks,commands` ставит только перечисленные шаги (commands, hooks, zsh, mcp,
notify-app, proxy, promptsill), остальные не трогает. Тот же список с галочками есть в Настройках, Агенты, Хуки и MCP.
Убрать из Claude Code: `agentmeister setup --remove`.
Удаление: `brew uninstall agentmeister`.

Переменные, которые задаешь сам, называются `AGENTMEISTER_*` (`AGENTMEISTER_PROJECTS`, `AGENTMEISTER_NO_MENU`,
`AGENTMEISTER_PLAIN_MENU`), старые имена `MNRH_*` тоже работают. Настройки, кеш и состояние лежат в `~/.config/agentmeister`, `~/.cache/agentmeister` и
`~/.local/state/agentmeister`. Старые установки держали их в папках `mnrh` и работают с ними, пока не
выполнить `agentmeister migrate` в обычном терминале, закрыв proxy-сессии, исполнитель host-run и приложение
(`--dry-run` покажет, что переедет). Пока используются старые папки, об этом напоминает `agentmeister doctor`.

Проекты лежат в папках с проектами, по умолчанию это `~/Developer`, проектом считается каждая подпапка.
Еще одну папку добавляет `agentmeister projects-dir add <папка>`, убирает `remove`, список показывает `projects-dir`.
Он же хранится в `~/.config/agentmeister/config` строкой `projects=<папка>[:<папка>...]`, `AGENTMEISTER_PROJECTS` его перекрывает.
Одноименные проекты из разных папок видны оба, с папкой в имени, например `backend · Work`. Десктопное
приложение спрашивает папки при первом запуске. Читающие MCP-инструменты (`session_search`, `session_read`, `usage_report`
и другие) setup разрешает сразу в `permissions.allow` в `~/.claude/settings.json`.

## Требования

macOS, bash и `/usr/bin/python3` из Xcode Command Line Tools (`xcode-select --install`). Для уведомлений
нужен `swiftc` оттуда же, для `agentmeister -x` нужен mihomo.
