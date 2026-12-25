# Команда agentmeister

[English](../cli.md)

Здесь собраны подкоманды `agentmeister`, его меню в терминале, выбор проекта и режима сессии. В конце написано, как
не дать Mac уснуть, пока агент работает.

## Список команд

Все, что умеет приложение, работает и из терминала.

```
# Меню для Claude Code и Codex
agentmeister                меню: сессии, переключатели режимов, прокси, установка

# Codex из терминала
agentmeister --harness agy . -d          запустить Antigravity CLI в текущей папке (экспериментально)
agentmeister --harness agy install      установить Antigravity CLI через Homebrew
agentmeister --harness agy setup        установить хуки, MCP и строку состояния в agy
agentmeister --harness ori . -x          запустить Ori Code (агент OpenRouter) в текущей папке (экспериментально)
agentmeister --harness ori install      установить ori установщиком OpenRouter
agentmeister --harness ori setup        добавить MCP agentmeister в Ori Code
agentmeister --harness ori logout       выйти из OpenRouter (ori logout вне песочницы proxy)
agentmeister --harness ori usage        расход ключа Ori в OpenRouter за день, неделю и месяц (JSON)
agentmeister --harness ori models       модели OpenRouter, на которых работает Ori Code, с ценами (JSON, кеш на сутки)
agentmeister --harness codex orbit        выбрать сессию проекта
agentmeister --harness codex install     установить Codex CLI через Homebrew
agentmeister --harness codex setup       установить хуки, навык и MCP
agentmeister --harness codex statusline  вывести снимок promptsill

# Claude Code из терминала
agentmeister --harness claude install    установить Claude Code с сайта Anthropic
agentmeister orbit          сразу в проекте (достаточно начала имени)
agentmeister root           в домашней папке
agentmeister ... -x         эта сессия через proxy
agentmeister ... -x home    только через подписку home (agentmeister proxy add)
agentmeister ... -i         без истории запросов Claude Code
agentmeister sessions       сохраненные сессии: продолжить, перенести, удалить, поиск, сжатие
agentmeister ps             запущенные и спящие сессии, кто ждет ответа, память; перейти во вкладку
agentmeister restore        вернуть сессии после перезагрузки или сбоя
agentmeister usage          токены и активное время по проектам и моделям
agentmeister headsup        заметки Heads up от Claude Code, и случайно закрытые

# Изнутри Claude Code, они же /restart, /forget, /fresh, /slim
agentmeister restart        закрыть, обновить Claude Code, открыть эту же сессию
agentmeister forget         удалить эту сессию и открыть чистую
agentmeister fresh          новая сессия, эта остается в /resume
agentmeister slim           сжать эту сессию и открыть снова
agentmeister agent-update claude|codex|agy|ori  обновить агента тем способом, каким он установлен

# Режимы: on, off
agentmeister humanize       правила письма для Claude Code и Codex
agentmeister translate      перевод промптов на английский через OpenRouter; key, check
agentmeister guard          вопрос перед чтением ключей и опасными командами
agentmeister buildlog       Claude получает выжимку длинного вывода сборок
agentmeister notify         уведомления, когда Claude ждет; telegram, phone
agentmeister lid            не засыпать с закрытой крышкой; setup, remove

# Прокси для сессий
agentmeister proxy          состояние; setup, add, list, test, update, restart, remove, run
agentmeister host-run <имя>  команда из белого списка вне песочницы proxy; log [имя] покажет запуски, stop <имя> остановит
agentmeister browse [адрес]  браузер Agentmeister через proxy, --via <подписка>, --chrome (browse -h)
agentmeister browser-check   проверить, что Chrome принял флаги proxy, WebRTC и языка

# Телефон
agentmeister remote         удаленный доступ с телефона: relay, token, on|off, rename, forget

# Инструменты проекта
agentmeister brief          где мы остановились: git, прошлая сессия, бэклог
agentmeister todo           бэклог проекта между сессиями; start <N> начнет задачу в новой сессии
agentmeister parallel       задача в своем worktree, во втором окне Claude; list --all покажет все рабочие копии
agentmeister pr [проект]    открытые PR на GitHub и их проверки CI
agentmeister ask            спросить отдельный Claude про другой проект
agentmeister review         второй агент проверит незакоммиченные изменения; --agent codex, --size (review -h)
agentmeister release-notes  материал для "Что нового" к релизу
agentmeister shot [прил.]   снимок окна приложения
agentmeister codex-context  читать сессии, инструкции и память Codex (codex-context -h)
agentmeister claude-context  сессии Claude Code и выжимка одной для другого агента (claude-context -h)

# Установка
agentmeister setup          команды, хуки, MCP-сервер, хук zsh, promptsill; --path проверит новый терминал
agentmeister doctor         проверить установку
agentmeister skills         скиллы Claude Code и Codex: что разошлось, сломанные ссылки; link, unlink
agentmeister projects-dir   папки с проектами; add, remove
agentmeister lang           язык интерфейса: ru, en, auto
agentmeister defaults       режим и Remote Control сессий от agentmeister, обновление при /restart, модель /ask
agentmeister alias          короткое имя am; on, off
```

## Язык

Меню и команды говорят на языке macOS, русском или английском. `agentmeister lang en` или `ru` закрепляет язык
строкой `lang=en` или `lang=ru` в `~/.config/agentmeister/config`, а `lang auto` ее убирает.

## Меню

`agentmeister` без аргументов в терминале открывает меню действий на весь экран. Слева список, справа описание
выбранного пункта, команда, которая сделает то же самое, и текущее состояние (версии, включенные режимы, прокси). У
проекта справа видны ветка и три последних коммита, у сессии последние сообщения, у режима сессии и сети пояснение к
варианту. Tab прячет описание, в узком окне оно скрывается само.

Выбранное запускается, а полная команда печатается, чтобы в следующий раз набрать ее сразу. Команды из меню тоже
выполняются в рамке, вывод с цветами, их списки и вопросы остаются на том же экране. Когда команда закончит, Enter
возвращает в меню, а `q` выходит и оставляет вывод в обычном терминале. Снаружи запускается только сам Claude Code.
Подменю открываются на том же экране и выглядят так же. Esc возвращает на шаг назад, Ctrl+C выходит совсем.

Режимы humanize, guard, buildlog, уведомления и крышка показаны как `[вкл]` или `[выкл]`. Enter переключает их на
месте, меню остается открытым.

В разделе "Агенты" собраны статус и настройка Claude Code и Codex. То же в терминале показывают
`agentmeister --harness claude status` (версия и открытые сессии) и `agentmeister --harness codex statusline`
(сохраненные лимиты и контекст через promptsill).

В iTerm2 и WezTerm у пунктов свои иконки, в Terminal.app и остальных терминалах emoji. Строка `icons=emoji` или
`icons=images` в `~/.config/agentmeister/config` (или `MNRH_ICONS`) выбирает явно. iTerm2 3.7 при первом показе
спросит, разрешить ли картинки, нужно ответить Yes и отметить "Remember my choice". Иконки рисует `tools/icons.py`,
готовые PNG лежат в `share/agentmeister/icons`.

`AGENTMEISTER_PLAIN_MENU=1` возвращает простые списки в строку, `AGENTMEISTER_NO_MENU=1` пропускает меню и сразу
открывает выбор проекта.

## Выбор проекта и сессии

`agentmeister open` показывает каталоги папки проектов с текущей веткой и датой последнего коммита. По умолчанию это
`~/Developer`, другую задает строка `projects=<путь>` в `~/.config/agentmeister/config` или `AGENTMEISTER_PROJECTS`.
Как добавить несколько папок, написано в [install.md](install.md#папки-с-проектами).

Выбирают стрелками и Enter. Цифра сразу ставит курсор на пункт (`0` это домашний каталог, а `1` и `0` подряд десятый
пункт), буквы фильтруют список по имени, Esc сбрасывает фильтр или выходит.

Если у проекта есть сохраненные сессии, дальше можно продолжить одну из них или начать новую (Enter выбирает новую).
Свежие стоят сверху, у каждой видны время, размер, число сообщений и название. Пустые (только `/clear` и т. п.) не
показываются. Открытые в других окнах тоже, чтобы две копии Claude не писали в один файл. Этого шага нет с `--new` и
когда после `--` уже есть `--continue`, `--resume`, `--session-id` или `--print`. `open_claude` передает `--new`.

## Режим caffeinate

Затем так же выбирается режим. Enter берет caffeinate. Сессия идет под `caffeinate -is`, и Mac не засыпает ни от
простоя, ни на питании от сети, пока она открыта. Экран гаснуть может. Этот режим нужен для долгих задач и для
Remote Control с телефона, потому что уснувший Mac обрывает сессию. Обычный режим запускает просто `claude`.

`-k` (caffeinate) и `-n` (обычный) выбирают режим без вопроса, а все после `--` передается claude, например
`agentmeister orbit -k -- --continue`.

Сессии, которые открывают `open_claude`, `/parallel` и меню, стартуют без caffeinate и без Remote Control, пока это
не поменять командами `agentmeister defaults mode caffeinate` и `agentmeister defaults remote-control on`.
`agentmeister defaults restart-update off` отключает `claude update` при `/restart` (`agentmeister restart --update`
все равно обновит), `agentmeister defaults ask-model opus` выбирает модель для `/ask`.

## Закрытая крышка

Закрытую крышку на батарее caffeinate не перебивает, Mac без зарядки все равно уснет. Это обходит
`agentmeister lid setup`. Он спрашивает пароль sudo и ставит `/etc/sudoers.d/mnrh-pmset`, правило без пароля ровно
на `pmset -a disablesleep 1` и `pmset -a disablesleep 0`. В приложении то же делает плитка lid внизу боковой панели, а
пароль спрашивает окно macOS.

Дальше каждая caffeinate-сессия запускает сторожа. Он включает `disablesleep`, пока жива хоть одна такая сессия, и
снимает его через две минуты после последней, этого хватает на перезапуск с `claude update`. Еще он снимает запрет,
когда батарея садится до 15% (другой порог задает `agentmeister lid battery <%>`), и присылает уведомление. В закрытой сумке Mac греется, так что следи за этим сам.

`agentmeister lid` показывает, держит ли сторож крышку сейчас. `off` выключает режим, правило при этом остается, и
`on` возвращает режим без пароля. `release` отпускает крышку до следующей caffeinate-сессии, `remove` выключает
режим и убирает правило. Журнал сторожа лежит в `~/.local/state/mnrh/lid.log`.
