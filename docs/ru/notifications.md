# Уведомления

[English](../notifications.md)

`agentmeister setup` ставит хуки `UserPromptSubmit`, `Stop` и `Notification` (асинхронные,
Claude их не ждёт). Уведомление macOS приходит, когда Claude:

- просит разрешение на инструмент или задаёт вопрос (в том числе от MCP-сервера);
- закончил ход, который шёл дольше 20 секунд (`agentmeister notify after <сек>`);
- минуту ждёт ответа, а уведомления о готовом ответе не было.

Заголовок — проект и что случилось, ниже название сессии и начало ответа. Если ты и так
смотришь на эту вкладку (Terminal или iTerm2 впереди и выбрана именно она) или на окно IDE,
где идёт Claude, уведомления нет. Нажатие на уведомление открывает нужную вкладку в
Terminal и iTerm2 (по tty, как `/restart`), а в Android Studio, VS Code и т. п. — окно
приложения. Новое уведомление той же сессии заменяет старое, а после твоего следующего
запроса оно убирается из Центра уведомлений.

Показывает их маленькое приложение `~/Library/Application Support/agentmeister/agentmeister Notify.app`
(собирается из `share/agentmeister/notify/main.swift`). В первый раз macOS спросит, можно ли ему
показывать уведомления, а при первом нажатии — можно ли ему управлять Terminal или iTerm2.
`agentmeister notify test` — пробное уведомление, `notify off` / `on` — выключить и
включить. Команда `notify sound off` отключает звук Prompt.

Десктопное приложение еще играет короткий звук, выше и тише Prompt, когда у сессии заканчивается фоновый
агент или команда в фоне. Он включается отдельно, в Настройках, раздел Уведомления, пункт "Звук конца подзадачи".

### Каналы на телефон

Те же уведомления можно получать на телефон через один или несколько каналов. Каждый канал подключается отдельно,
в Настройках (Уведомления, На телефон, Добавить канал) или командой `agentmeister notify <канал>`, и у каждого свой
режим: выключен, когда тебя нет за Mac, или всегда. "Нет за Mac" общее для всех каналов: экран заблокирован или мышь
и клавиатура не трогались `agentmeister notify away <сек>` (по умолчанию 2 минуты). Если у сервиса есть
приоритеты, вопросы и запросы разрешений уходят с более высоким, чем "готово".

| Канал | Телефоны | Сервер | Текст по умолчанию | Исходники |
| --- | --- | --- | --- | --- |
| Telegram | любые | Telegram | полный | [Bot API](https://core.telegram.org/bots/api) |
| Tossling | Android, iPhone | свой | полный | [tossling-server](https://github.com/Tossling/tossling-server) |
| ntfy | Android, iPhone | ntfy.sh или свой | заголовок на ntfy.sh | [ntfy](https://github.com/binwiederhier/ntfy) |
| Bark | iPhone | api.day.app или свой | заголовок, с шифрованием полный | [Bark](https://github.com/Finb/Bark) |
| Gotify | Android | свой | полный | [gotify/server](https://github.com/gotify/server) |
| Вебхук | любые | свой адрес | полный | |
| Pushover | Android, iPhone | Pushover | заголовок | [API](https://pushover.net/api) |
| Apprise | любые | по config apprise | заголовок | [apprise](https://github.com/caronc/apprise) |

В заголовке пуша агент и проект, например `Claude Code: agentmeister`, в тексте название сессии и сообщение.
На вопрос или просьбу о разрешении приходит `Починить выбор темы: Нужно разрешение. Bash`, когда агент закончил,
`Починить выбор темы: <последний ответ>`. В Telegram уходят те же две строки, у webhook свои поля, о них ниже.

"Заголовок" значит, что уходят только агент, проект и что случилось, без названия сессии, вопроса и команды: на чужом
сервере в тексте может оказаться команда, которую агент просит разрешить. Переключает `<канал> body full | title`.
Токены и ключи лежат в Связке ключей macOS под `agentmeister.notify`, в config их нет. Окно настроек и CLI передают их
через stdin, и в `security` они тоже идут через stdin, поэтому в `ps` их не видно. Неудачная отправка пишется в
`~/.cache/agentmeister/notify/errors.log` и видна на карточке канала до следующей удачной отправки или `<канал> test`.

Канала, который шлет push напрямую через Firebase или APNs, нет. Токен устройства там принадлежит одному приложению,
а для отправки нужен серверный ключ этого приложения (сервисный аккаунт Firebase или ключ .p8 Apple), он есть только
у автора приложения. У Bark и ntfy такие ключи лежат на их серверах, а сервер Tossling шлет через свой проект Firebase.

Те же уведомления могут приходить в Telegram, когда тебя нет за Mac: экран заблокирован или
2 минуты никто не трогал мышь и клавиатуру. `agentmeister notify telegram` подключает бота:
создаёшь его у @BotFather, вводишь токен (или копируешь его и запускаешь команду не из
терминала — agentmeister возьмёт токен из буфера обмена и очистит буфер), нажимаешь Start в чате с
ботом. Токен лежит в Связке ключей (сервис `agentmeister.notify`, аккаунт `telegram`; до 1.28.1 это был
`mnrh-telegram`, он копируется в новое место и остается для старых версий до `telegram off`), в конфиге — только
номер чата.
`telegram test` — пробное сообщение, `agentmeister notify away <сек>` — через сколько секунд без
ввода считать, что тебя нет, порог общий для всех каналов на телефон (`telegram away <сек>` делает то же),
`telegram always` — присылать всегда, `telegram off` — отключить и
удалить токен. Если ты смотришь на вкладку Claude, но отошёл, уведомление придёт только в
Telegram. Ошибки отправки пишутся в `~/.cache/agentmeister/notify/errors.log`.

На запросы разрешения можно отвечать из Telegram. `agentmeister notify telegram approve on`
включает это (по умолчанию выключено) и ставит в `~/.claude/settings.json` блокирующий хук
`PermissionRequest` (его ставит и `agentmeister setup`, с таймаутом 600 секунд). Когда Claude
просит разрешение, а тебя нет за Mac, бот присылает проект, название сессии, инструмент и команду
или путь с кнопками «Разрешить» и «Отклонить», и Claude получает твой ответ. Если ты вернулся к
Mac, за 9,5 минуты никто не ответил или Telegram недоступен, хук выходит без решения, и Claude
спрашивает в терминале как обычно; сообщение в Telegram пишет об этом и теряет кнопки. Пока ты за
Mac, хук сразу выходит и ничего не меняет. Вопросы (`AskUserQuestion`) и одобрение плана остаются на
Mac. Нажатия принимаются только из чата, где при подключении нажали Start, а кнопки каждого
сообщения несут случайный номер, который годится только для этого запроса. Если запрос уже пришёл
в Telegram с кнопками, обычное сообщение «нужно разрешение» туда второй раз не идёт.
`agentmeister notify telegram approve off` — выключить.

Codex CLI получает тот же хук в `~/.codex/hooks.json` (`agentmeister --harness codex setup`, потом
подтвердить его в `/hooks`). Codex запускает его до своего диалога и ждёт, поэтому запросы Codex идут
в Telegram и в приложение Agentmeister на телефоне, только пока тебя нет за Mac. Как только ты
вернулся, хук выходит без решения, и Codex спрашивает в терминале как обычно. Пока хук ждёт, Codex
показывает «Agentmeister approvals».

Цена удобства: разрешить команду на твоём Mac может любой, кто откроет твой Telegram (телефон без
блокировки, Telegram Desktop или веб-версия, где ты вошёл), и любой, у кого есть токен бота, а он
лежит в Связке ключей. В сообщении не больше 600 символов команды, а похожее на пароли и токены
скрыто, поэтому длинную или замаскированную команду с телефона целиком не прочитать; сообщение
об этом предупреждает, и тогда надёжнее отклонить или дождаться Mac. «Разрешить» из Telegram не
обходит правила `deny` в настройках Claude Code. Запрос, который guard придержал из-за ключей,
приходит с его предупреждением, но кнопка разрешает его так же, как ответ в терминале. Включай,
только если у аккаунта Telegram есть пароль и двухэтапная проверка.

Или в [Tossling](https://github.com/Tossling/tossling-server) на телефоне, через свой сервер Tossling. Если на Mac
стоит Tossling, подключенный к этому серверу ([установка](https://tossling.github.io/docs/install/)), agentmeister
берет сервер и токен у `tossling config`. `agentmeister notify tossling away` присылает, когда тебя нет за Mac,
`tossling always` всегда, `tossling off` выключает, `tossling test` шлет пробное (`notify phone ...` это старое имя,
оно работает). В настройках уведомлений Tossling подпишись на канал `agentmeister`. Заголовок начинается с Claude Code
или Codex, иконка круглая, из `docs/icon-round.png`. Вопросы и просьбы о разрешении приходят с высоким приоритетом. `tossling body title` шлет только заголовок
и проект, без названия сессии, вопроса и команды, `tossling body full` возвращает текст.

Без приложения Tossling на Mac задай сервер вручную и дай
[токен публикации проекта](https://tossling.github.io/docs/server/projects/) для канала `agentmeister`. Токен
читается из ввода или stdin и лежит в Связке ключей (`agentmeister.notify`, аккаунт `tossling`). Токен, сохраненный
до 1.30 под `agentmeister.tossling`, тоже читается.

```sh
agentmeister notify tossling server https://tossling.example.com
agentmeister notify tossling token
agentmeister notify tossling away
```

`tossling server auto` возвращает настройки из приложения Tossling.

Или в [ntfy](https://github.com/binwiederhier/ntfy), на ntfy.sh или свой сервер, с приложением ntfy для
[Android](https://github.com/binwiederhier/ntfy-android) или [iPhone](https://github.com/binwiederhier/ntfy-ios).
`agentmeister notify ntfy setup` выбирает случайный канал вида `agentmeister-` и 20 букв и цифр, включает отправку,
когда тебя нет за Mac, и пишет, на какой канал подписаться. На ntfy.sh канал читает любой, кто знает его имя, поэтому
не показывай его никому, новое имя дает `ntfy topic new`. По той же причине на ntfy.sh по умолчанию уходят только
заголовок и проект (`ntfy body full` шлет все). Свой сервер: `ntfy setup --server https://ntfy.example.com`. Если он
требует вход, `ntfy token` берет токен (`tk_...`) или `логин:пароль` из ввода или stdin в Связку ключей
(`agentmeister.notify`, аккаунт `ntfy`). Чтобы push на iPhone приходил сразу, своему серверу нужен
`upstream-base-url: "https://ntfy.sh"`. Еще есть `ntfy away | always | off | test`, `ntfy token off` и `ntfy forget`,
он удаляет настройки и токен.

Или в [Bark](https://github.com/Finb/Bark) на iPhone: push через APNs без своего приложения. Ключ Apple лежит на
сервере Bark, публичном api.day.app или своем [bark-server](https://github.com/Finb/bark-server).
`agentmeister notify bark setup` спрашивает ключ устройства или весь адрес с главного экрана Bark
(`https://api.day.app/<ключ>/...`), кладет ключ в Связку ключей (`agentmeister.notify`, аккаунт `bark`) и включает
отправку, когда тебя нет за Mac. Через api.day.app по умолчанию уходят только заголовок и проект. `bark encrypt on`
шифрует заголовок и текст AES-256-CBC со случайным IV в каждом push и показывает ключ, который надо ввести в
приложении (Push Encryption, AES256, CBC, pkcs7). Тогда уходит полный текст, а сервер видит только ключ устройства.
Вопросы и запросы разрешений приходят как Time Sensitive. Еще есть `bark away | always | off | test`,
`bark body full | title`, `bark server <url> | auto` и `bark forget`.

Или в [Gotify](https://github.com/gotify/server) на своем сервере, с [приложением для
Android](https://github.com/gotify/android) (для iPhone у Gotify приложения нет).
`agentmeister notify gotify setup https://gotify.example.com` спрашивает токен приложения (Apps в веб-панели Gotify,
не токен клиента) или берет его из stdin, кладет в Связку ключей (`agentmeister.notify`, аккаунт `gotify`) и включает
отправку, когда тебя нет за Mac. Приложение для Android выбирает вид уведомления по приоритету: 0 без уведомления, 1-3
только значок, 4-7 со звуком, 8-10 со звуком и вибрацией. Вопросы и запросы разрешений уходят с 8, "готово" с 4,
поменять можно командой `gotify priority <вопросы> <готово>`. Еще есть `gotify away | always | off | test`,
`gotify body full | title` и `gotify forget`.

Или на вебхук, POST с JSON на любой адрес, для Home Assistant, n8n или своего скрипта.
`agentmeister notify webhook setup` берет адрес из ввода или stdin и хранит его целиком в Связке ключей
(`agentmeister.notify`, аккаунт `webhook`): в адресе часто сидит токен. `webhook auth` так же добавляет заголовок
`Authorization` (например `Bearer <токен>`). В теле есть `agent`, `title` (агент и что случилось), `message`,
`project`, `session`, `urgent`, а еще `text` и `content` с заголовком и текстом одной строкой. С `webhook body title`
название сессии и текст не уходят. Еще есть `webhook away | always | off | test` и `webhook forget`.

Или в [Pushover](https://pushover.net/api), платный сервис, свой сервер не нужен. `agentmeister notify pushover setup`
спрашивает User Key и API Token приложения или берет их из stdin двумя строками и кладет оба в Связку ключей
(`agentmeister.notify`, аккаунты `pushover-user` и `pushover`). Вопросы и запросы разрешений уходят с приоритетом 1,
он пробивает тихие часы. По умолчанию уходят только заголовок и проект (`pushover body full` шлет все). Еще есть
`pushover away | always | off | test` и `pushover forget`.

Или через [Apprise](https://github.com/caronc/apprise) в любой из его сервисов. Адреса сервисов agentmeister не
хранит. Он запускает `apprise` без адресов, и apprise берет их из своего [config](https://github.com/caronc/apprise/wiki/config)
(`~/.config/apprise/apprise.yml` и другие пути, которые он читает), а текст получает через stdin.
`agentmeister notify apprise away` включает канал, когда `apprise` установлен (`brew install apprise`) и config есть.
`apprise tag <тег>` оставляет только сервисы с этим тегом. По умолчанию уходят только заголовок и проект
(`apprise body full` шлет все). `apprise forget` выключает канал, config apprise не трогает.

С Remote Control Claude Code сам присылает push в приложение Claude на телефоне. Если сессия
подключена (`/remote-control`, `--remote-control` или «Enable Remote Control for all sessions») и в
`/config` включено **Push when actions required** (`inputNeededNotifEnabled`), agentmeister не шлёт
запросы разрешения и вопросы этой сессии в каналы на телефон, чтобы они не приходили дважды;
уведомление на Mac остаётся. Подключение agentmeister видит по `CLAUDE_CODE_BRIDGE_SESSION_ID`:
Claude Code v2.1.199 и новее задаёт его в командах хуков, пока Remote Control подключён. «Готово» и
«ждёт тебя» уходят как раньше: о них Claude присылает push, только если сам решит. Если в `/config`
написано «No mobile registered», открой приложение Claude на телефоне или выключи переключатель,
и эти уведомления снова пойдут через agentmeister.

Remote Control и регион: телефон открывает claude.ai со своего адреса под тем же аккаунтом. Если вкладка идет
через proxy, Anthropic видит и выход proxy, и твой настоящий регион. Об этом предупреждают окно QR-кода у вкладки
через proxy и подсказка кнопки Remote Control. Открывай сессию на телефоне, когда на нем VPN с тем же выходом.
