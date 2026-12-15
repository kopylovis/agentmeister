# Команда agentmeister

[English](../cli.md)

## Командная строка

Все, что умеет приложение, работает и из терминала. Меню и команды говорят на языке macOS, русском или английском.
`agentmeister lang ru` или `agentmeister lang en` закрепляет язык.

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
agentmeister --harness codex kcalm        выбрать сессию проекта
agentmeister --harness codex install     установить Codex CLI через Homebrew
agentmeister --harness codex setup       установить хуки, навык и MCP
agentmeister --harness codex statusline  вывести снимок promptsill

# Claude Code из терминала
agentmeister --harness claude install    установить Claude Code с сайта Anthropic
agentmeister kcalm          сразу в проекте (достаточно начала имени)
agentmeister root           в домашней папке
agentmeister ... -x         эта сессия через proxy
agentmeister ... -x home    только через подписку home (agentmeister proxy add)
agentmeister ... -i         без истории запросов Claude Code
agentmeister sessions       сохраненные сессии: продолжить, перенести, удалить, поиск, сжатие
agentmeister ps             запущенные сессии и кто ждет ответа; перейти во вкладку
agentmeister restore        вернуть сессии после перезагрузки или сбоя
agentmeister usage          токены и активное время по проектам и моделям
agentmeister headsup        заметки Heads up от Claude Code, и случайно закрытые

# Изнутри Claude Code, они же /restart, /forget, /fresh, /slim
agentmeister restart        закрыть, обновить Claude Code, открыть эту же сессию
agentmeister forget         удалить эту сессию и открыть чистую
agentmeister fresh          новая сессия, эта остается в /resume
agentmeister slim           сжать эту сессию и открыть снова
agentmeister agent-update claude|codex  обновить агента тем способом, каким он установлен

# Режимы: on, off
agentmeister humanize       правила письма для Claude Code и Codex
agentmeister translate      перевод промптов на английский через OpenRouter; key, check
agentmeister guard          вопрос перед чтением ключей и опасными командами
agentmeister buildlog       Claude получает выжимку длинного вывода сборок
agentmeister notify         уведомления, когда Claude ждет; telegram, phone
agentmeister lid            не засыпать с закрытой крышкой; setup, remove

# Прокси для сессий
agentmeister proxy          состояние; setup, add, list, test, update, restart, remove, run
agentmeister host-run <имя>  команда из белого списка вне песочницы proxy

# Инструменты проекта
agentmeister brief          где мы остановились: git, прошлая сессия, бэклог
agentmeister todo           бэклог проекта между сессиями
agentmeister parallel       задача в своем worktree, во втором окне Claude
agentmeister ask            спросить отдельный Claude про другой проект
agentmeister release-notes  материал для "Что нового" к релизу
agentmeister shot [прил.]   снимок окна приложения

# Установка
agentmeister setup          команды, хуки, MCP-сервер, хук zsh, promptsill
agentmeister doctor         проверить установку
agentmeister projects-dir   папки с проектами; add, remove
agentmeister lang           язык интерфейса: ru, en, auto
agentmeister defaults       режим и Remote Control сессий от agentmeister, обновление при /restart, модель /ask
agentmeister alias          короткое имя am; on, off
```

## Как работает `agentmeister`

`agentmeister` без аргументов в терминале открывает меню действий. В разделе "Агенты" собраны статус и настройка
Claude Code и Codex. В терминале `agentmeister --harness claude status` показывает версию и открытые сессии,
а `agentmeister --harness codex statusline` выводит сохраненные лимиты и контекст через promptsill.
Выбранное запускается, а полная команда печатается, чтобы в следующий раз набрать ее сразу. После действия
можно вернуться в меню. Режимы humanize, guard, buildlog, уведомления и крышка показаны как `[вкл]` или
`[выкл]`, и Enter переключает их на месте, меню остается открытым. Меню занимает весь экран: слева список,
справа описание выбранного пункта, команда, которая сделает то же самое, и текущее состояние (версии,
включенные режимы, прокси). Tab прячет описание, в узком окне оно скрывается само. В iTerm2 и WezTerm у пунктов свои иконки, в Terminal.app и
остальных терминалах emoji. Строка `icons=emoji` или `icons=images` в `~/.config/agentmeister/config` (или `MNRH_ICONS`)
выбирает явно. iTerm2 3.7 при первом показе спросит, разрешить ли картинки, нужно ответить Yes и отметить
"Remember my choice". Иконки рисует `tools/icons.py`, готовые PNG лежат в `share/agentmeister/icons`. Так же выглядят подменю. У проекта справа видны
ветка и три последних коммита, у сессии последние сообщения, у режима сессии и сети пояснение к варианту.
Подменю открываются на том же экране. Команды из меню тоже выполняются в рамке: вывод с цветами, их
собственные списки и вопросы на том же экране, после конца Enter возвращает в меню, а `q` выходит и оставляет
вывод в обычном терминале. Снаружи запускается только сам Claude Code. Esc возвращает на шаг
назад, Ctrl+C выходит совсем. `AGENTMEISTER_PLAIN_MENU=1`
возвращает простые списки в строку. Меню говорит на языке macOS, русском или английском. Строка `lang=en` или
`lang=ru` в `~/.config/agentmeister/config` выбирает язык явно. `agentmeister lang en` или `ru` записывает эту строку,
а `lang auto` убирает. `AGENTMEISTER_NO_MENU=1` пропускает меню и сразу открывает
выбор проекта.
`agentmeister open` показывает каталоги папки проектов (по умолчанию `~/Developer`, другую задает строка `projects=<путь>` в `~/.config/agentmeister/config` или `AGENTMEISTER_PROJECTS`) с текущей веткой и датой последнего коммита.
Выбор стрелками ↑↓ и Enter. Цифра сразу ставит курсор на пункт (`0` — домашний
каталог, `1` и `0` подряд — десятый), буквы фильтруют список по имени, Esc
сбрасывает фильтр или выходит.

Сессии, которые открывают `open_claude`, `/parallel` и меню, стартуют без caffeinate и без Remote Control, пока
это не поменять: `agentmeister defaults mode caffeinate`, `agentmeister defaults remote-control on`.
`agentmeister defaults restart-update off` отключает `claude update` при `/restart` (`agentmeister restart
--update` все равно обновит), `agentmeister defaults ask-model opus` выбирает модель для `/ask`.

Если у проекта есть сохранённые сессии, дальше предлагается продолжить одну из них или
начать новую (Enter — новая). Сессии свежие сверху: когда, размер, число сообщений и
название. Пустые (только `/clear` и т. п.) не показываются, открытые в других окнах тоже,
чтобы две копии Claude не писали в один файл. Шага нет с `--new` и когда после `--` уже
есть `--continue`, `--resume`, `--session-id` или `--print`; `open_claude` передаёт `--new`.

Затем так же выбирается режим:

- **caffeinate** (Enter) — `caffeinate -is`: Mac не засыпает ни от простоя, ни на
  питании от сети, пока идёт сессия. Экран гаснуть может. Нужно для долгих задач
  и для Remote Control с телефона — уснувший Mac обрывает сессию.
- **обычная** — просто `claude`.

`-k` и `-n` выбирают режим без вопроса, всё после `--` передаётся claude:
`agentmeister kcalm -k -- --continue`. Закрытую крышку на батарее caffeinate не
перебивает: Mac с закрытой крышкой без зарядки все равно уснет.

Это обходит `agentmeister lid setup`. Он спрашивает пароль sudo и ставит
`/etc/sudoers.d/mnrh-pmset`, правило без пароля ровно на `pmset -a disablesleep 1` и
`pmset -a disablesleep 0`. Дальше каждая caffeinate-сессия запускает сторожа. Он включает
`disablesleep`, пока жива хоть одна такая сессия, и снимает его через две минуты после
последней, этого хватает на перезапуск с `claude update`. Еще он снимает запрет, когда батарея садится до
15%, и присылает уведомление. В закрытой сумке Mac греется, так что следи за этим сам.
`agentmeister lid` показывает, держит ли сторож крышку сейчас. `off` выключает режим, правило при этом
остается, и `on` возвращает режим без пароля. `release` отпускает крышку до следующей caffeinate-сессии,
`remove` выключает режим и убирает правило. Журнал сторожа лежит в `~/.local/state/mnrh/lid.log`. Правило и
сторож общие с `mnrh sleep lid`: если ты настроил его в mnrh, agentmeister подхватит его сам.
