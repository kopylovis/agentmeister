# Установка и обновление

[English](../install.md)

Как поставить приложение или только командную строку, что `agentmeister setup` меняет на Mac, как проверить,
обновить и удалить установку.

## Требования

Нужны macOS, bash и `/usr/bin/python3` из Xcode Command Line Tools (`xcode-select --install`, мастер первого запуска в
десктопном приложении сам предложит их поставить). Для уведомлений нужен `swiftc` оттуда же, для `agentmeister -x` нужен
mihomo. Десктопному приложению нужна macOS 26 на Apple Silicon или Intel.

## Десктопное приложение

Скачай `Agentmeister-<версия>.dmg` из [последнего
релиза](https://github.com/kopylovis/agentmeister/releases/latest), открой его и перетащи Agentmeister в
"Программы". Приложение подписано Developer ID и нотаризовано. Что оно умеет и как его собрать, описано в
[app/README.ru.md](../../app/README.ru.md).

CLI `agentmeister` и promptsill лежат внутри приложения. Если приложение запущено из "Программ", оно ставит ссылки
`~/.local/bin/agentmeister` и `~/.local/bin/promptsill` на них, когда этих команд еще нет, так что Homebrew не
обязателен. Если в PATH есть CLI новее или git-копия этого репозитория той же версии, приложение берет его.

На чистом Mac папки `~/.local/bin` в PATH нет, поэтому Terminal или iTerm2 отвечает
`command not found: agentmeister`, хотя приложение работает. Первый запуск на шаге режимов и Настройки › Диагностика
это замечают, показывают строку и дописывают ее, когда ты согласишься. Можно и самому добавить ее в `~/.zshrc` и
открыть новое окно терминала:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

Ту же проверку запускает `agentmeister setup --path` во вкладке приложения, перед правкой файла он спросит.

### Обновление приложения

Приложение обновляется через Sparkle. При запуске и потом раз в день оно читает `appcast.xml` из последнего релиза на
GitHub, скачивает новую версию и ставит ее при выходе, чтобы не остановить агентов в открытых вкладках. Если, пока
скачанная версия ждет выхода, вышел релиз новее, следующая проверка (или "Проверить обновления…") отменяет старую
загрузку и качает последнюю, так что версии не приходится проходить по одной. Пункт "Перезапустить и обновить до
<версия>" в меню Agentmeister ставит скачанное обновление сразу и открывает вкладки снова.

После обновления один раз открывается окно "Что нового" с изменениями всех версий, которые ты пропустил, начиная с 1.85.0.
Восстановление вкладок, обновления агентов и другие листы ждут, пока ты его закроешь. Открыть его снова можно из меню
"Справка".

Если agentmeister или promptsill стоят из Homebrew, после обновления приложение в фоне запускает для них
`brew update` и `brew upgrade`, чтобы терминал и строка состояния тоже перешли на новую версию. Лог лежит в
`~/Library/Logs/Agentmeister/brew-upgrade.log`.

### Цвета терминала

Вкладки терминала по умолчанию берут цвета окна. В Настройки › Терминал › Цветовая тема режим "Как у окна" дает
светлому и темному окну по своей теме, а "Одна тема" оставляет одну. В сетке есть Agentmeister Dark и Light,
Catppuccin Mocha и Latte, Tokyo Night, Nord, One Dark, Rosé Pine и Rosé Pine Dawn, Kanagawa, Everforest Dark, GitHub
Dark и Light, Gruvbox Dark и Light, Solarized Dark и Light, Tomorrow Night и Dracula.

Импорт темы читает файл `.itermcolors` из iTerm2 или тему Ghostty (строки `background`, `foreground` и
`palette = N=#rrggbb`), свою тему удаляет правый клик по ней. Тему, которая уже есть, импорт не заменяет: с теми же
цветами выбирается она сама, а другие цвета под тем же именем получают номер. Свои темы лежат в
`~/.config/agentmeister/terminal-themes/`.

## Только командная строка

```bash
brew install kopylovis/tap/agentmeister
agentmeister
```

Формула ставит заодно mihomo для `agentmeister -x` и `am`, короткое имя для `agentmeister`. `am` без аргументов
открывает то же меню, `am orbit`, `am ps`, `am proxy` работают так же. Если `am` нет, его ставит
`agentmeister alias on` или пункт "Короткое имя am" в меню. Чужой `am` они не трогают, `agentmeister alias off`
убирает только свой.

## Настройка через setup

Запусти `agentmeister setup`. Он кладет команды `/restart`, `/forget`, `/slim` и другие в `~/.claude/commands` (свою
команду с тем же именем не трогает), хуки в `~/.claude/settings.json`, хук zsh в `~/.zshrc` и регистрирует
MCP-сервер `agentmeister`. Читающие MCP-инструменты (`session_search`, `session_read`, `usage_report` и другие) он
разрешает сразу в `permissions.allow` в `~/.claude/settings.json`. Если прокси еще не настроен, setup спрашивает,
настроить ли его сейчас (`--country KZ` сразу задает страну выхода). Если нет строки состояния
[promptsill](https://github.com/kopylovis/promptsill), предлагает поставить ее через Homebrew. Что делают команды,
описано в [claude-code.md](claude-code.md).

<img src="../screenshots/ru/settings-agents-dark.png#gh-dark-mode-only" width="900" alt="Агенты в настройках с хуками и обновлениями"><img src="../screenshots/ru/settings-agents-light.png#gh-light-mode-only" width="900" alt="Агенты в настройках с хуками и обновлениями">

Claude Code удаляет переписки старше `cleanupPeriodDays`, по умолчанию через 30 дней, и вместе с ними пропадает все,
что могли найти `session_search` и `/resume`. setup ставит 365, если у тебя нет своего значения.

Какие шаги сделаны, setup записывает в `~/.config/agentmeister/claude-setup.json`. Если `agentmeister` запустить до
setup или после обновления, в котором в setup появился новый шаг, он перечислит ненастроенное и предложит настроить.
После "Не предлагать" он больше не спрашивает про эти шаги, но `agentmeister setup` все равно их настроит.

`agentmeister setup --steps hooks,commands` ставит только перечисленные шаги (commands, hooks, zsh, mcp, notify-app,
proxy, promptsill), остальные не трогает. Тот же список с галочками есть в Настройки › Агенты › Хуки и MCP.

Настройка Codex и Antigravity описана в [codex.md](codex.md).

## Проверка установки

`agentmeister doctor` проверяет Claude Code в PATH, команды и совпадают ли они с этой версией, хуки, срок хранения
переписок, строку состояния, ответ MCP-сервера на `tools/list`, хук zsh, приложение уведомлений, прокси, режим
крышки и какие режимы включены. Если в хуках есть интеграция iTerm2 со старым `cc-status`, предупреждает, что с
iTerm2 3.7.7 ее стоит переустановить на `it2 handle-agent-hook`. Если что-то сломано, выходит с кодом 1 и пишет, что
это исправит. Если ты работаешь только с Codex, Antigravity или Ori Code, одна строка скажет, что Claude Code не
установлен, а его проверки пропускаются. В Настройки › Диагностика кнопка "Исправить" запускает команду для этой
строки, а где команды нет, нет и кнопки.

Для Codex диагностика проверяет версию CLI, ответ MCP, навык `$agentmeister` и поля строки состояния, а для каждого
включенного режима доверие к хукам нужных событий. Выключенные режимы видны отдельно. Проверка крышки находится в
разделе Mac.

## Обновление и удаление

Из Homebrew обновляет `brew upgrade agentmeister`. Открытые сессии подхватят новую версию сами. Перед каждым
запросом MCP-сервер проверяет, не сменился ли его код (`brew upgrade` или `git pull` в папке проекта), и если
сменился, заменяет себя новым на том же соединении, не теряя запрос.

### Удаление

Сначала убери agentmeister из агентов, потом удаляй программу. Их хуки вызывают команду `agentmeister`, и без нее
каждый хук заканчивается ошибкой.

1. Если блокировка Claude или режим крышки включены, выключи их командами `agentmeister proxy shield off` и
   `agentmeister lid remove`. Обе спросят пароль администратора.
2. В Настройки › Агенты нажми "Убрать" в строке "Хуки и MCP" у каждого агента. В терминале для Claude Code это
   `agentmeister setup --remove`, для Codex `agentmeister --harness codex setup --remove` (для остальных `agy` и
   `ori`). Твои настройки, вход и переписки останутся. Останется и `cleanupPeriodDays` в `~/.claude/settings.json`:
   без него Claude Code при следующем запуске удалил бы все переписки старше 30 дней.
3. Если ставил короткое имя `am`, выполни `agentmeister alias off`.
4. Закрой приложение и перенеси его в Корзину, потом удали ссылки, которые оно поставило: `~/.local/bin/agentmeister`
   и `~/.local/bin/promptsill`. Установку из Homebrew удаляет `brew uninstall agentmeister`, а promptsill оттуда же
   `brew uninstall promptsill`.

Если терминал не находит `agentmeister`, вызывай его по полному пути
`/Applications/Agentmeister.app/Contents/Resources/agentmeister/bin/agentmeister`. Если приложение уже удалено и
агенты сообщают об ошибках хуков, верни его в "Программы", открой один раз и пройди эти шаги.

Настройки, кеш и приложение уведомлений остаются в `~/.config/agentmeister`, `~/.cache/agentmeister`,
`~/.local/state/agentmeister` и `~/Library/Application Support/agentmeister`. Удали их, если возвращаться не
собираешься. Подписки proxy лежат в первой папке.

## Папки с проектами

Проекты лежат в папках с проектами, по умолчанию это `~/Developer`. Проектом считается каждая подпапка. Еще одну
папку добавляет `agentmeister projects-dir add <папка>`, убирает `remove`, список показывает `projects-dir`. Он же
хранится в `~/.config/agentmeister/config` строкой `projects=<папка>[:<папка>...]`, `AGENTMEISTER_PROJECTS` его
перекрывает. Одноименные проекты из разных папок видны оба, с папкой в имени, например `backend · Work`. Десктопное
приложение спрашивает папки при первом запуске.

## Переменные и папки настроек

Переменные, которые задаешь сам, называются `AGENTMEISTER_*` (`AGENTMEISTER_PROJECTS`, `AGENTMEISTER_NO_MENU`,
`AGENTMEISTER_PLAIN_MENU`), старые имена `MNRH_*` тоже работают.

Настройки, кеш и состояние лежат в `~/.config/agentmeister`, `~/.cache/agentmeister` и
`~/.local/state/agentmeister`. Старые установки держали их в папках `mnrh` и работают с ними, пока не выполнить
`agentmeister migrate` в обычном терминале, закрыв proxy-сессии, исполнитель host-run и приложение (`--dry-run`
покажет, что переедет). Пока используются старые папки, об этом напоминает `agentmeister doctor`.
