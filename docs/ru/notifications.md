# Уведомления

[English](../notifications.md)

Как agentmeister сообщает, что агент ждет тебя, на Mac и на телефон, и как отвечать на запросы разрешения из
Telegram.

## Уведомления на Mac

`agentmeister setup` ставит хуки `UserPromptSubmit`, `Stop` и `Notification` (асинхронные, Claude их не ждет).
Уведомление macOS приходит в трех случаях.

- Claude просит разрешение на инструмент или задает вопрос (в том числе от MCP-сервера).
- Он закончил ход, который шел дольше 20 секунд (порог меняет `agentmeister notify after <сек>`).
- Он минуту ждет ответа, а уведомления о готовом ответе не было.

В заголовке проект и что случилось, ниже название сессии и начало ответа. Если ты и так смотришь на эту вкладку
(Terminal или iTerm2 впереди и выбрана именно она) или на окно IDE, где идет Claude, уведомления нет. Нажатие
открывает нужную вкладку в Terminal и iTerm2 (по tty, как `/restart`), а в Android Studio, VS Code и т. п. окно
приложения. Новое уведомление той же сессии заменяет старое, а после твоего следующего запроса оно убирается из
Центра уведомлений.

`agentmeister notify test` показывает пробное уведомление, `notify off` и `on` выключают и включают уведомления.
Команда `notify sound off` отключает звук Prompt. Десктопное приложение еще играет короткий звук, выше и тише
Prompt, когда у сессии заканчивается фоновый агент или команда в фоне. Он включается отдельно в Настройки ›
Уведомления › Звук конца подзадачи.

### Приложение Notify

<img src="../icon.png" width="48" alt="agentmeister Notify">

Уведомления показывает маленькое приложение `~/Library/Application Support/agentmeister/agentmeister Notify.app`
(собирается из `share/agentmeister/notify/main.swift`). В первый раз macOS спросит, можно ли ему показывать
уведомления, а при первом нажатии, можно ли ему управлять Terminal или iTerm2.

При сборке Notify преобразует непрозрачный PNG размером 1024×1024 из `share/agentmeister/icon.png` в `AppIcon.icns`.
Углы скругляет macOS. Когда PNG меняется, Notify пересобирает приложение. Центр уведомлений может показывать прежнюю
иконку до выхода из системы или перезагрузки.

## Каналы на телефон

Те же уведомления можно получать на телефон через один или несколько каналов. Каждый канал подключается отдельно, в
Настройки › Уведомления › На телефон › Добавить канал или командой `agentmeister notify <канал>`.

У каждого канала свой режим. Команда `<канал> away` шлет, когда тебя нет за Mac, `always` всегда, `off` выключает,
`test` присылает пробное сообщение. Считается, что тебя нет, если экран заблокирован или мышь и клавиатуру не
трогали `agentmeister notify away <сек>` (по умолчанию 2 минуты). Порог общий для всех каналов. Если у сервиса есть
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

Канала, который шлет push напрямую через Firebase или APNs, нет. Токен устройства там принадлежит одному приложению,
а для отправки нужен серверный ключ этого приложения (сервисный аккаунт Firebase или ключ .p8 Apple), он есть только
у автора приложения. У Bark и ntfy такие ключи лежат на их серверах, а сервер Tossling шлет через свой проект
Firebase.

### Что уходит в пуше

В заголовке пуша проект и название сессии, например `agentmeister: Починить выбор темы`, в тексте сообщение. На
вопрос или просьбу о разрешении приходит `Нужно разрешение. Bash`, а когда агент закончил, его последний ответ. В
Telegram уходят те же две строки, у [вебхука](#вебхук) свои поля.

"Заголовок" в таблице значит, что уходят только проект и что случилось, без названия сессии, вопроса и команды. На
чужом сервере в тексте может оказаться команда, которую агент просит разрешить. Переключает это
`<канал> body full | title` у всех каналов, кроме Telegram.

### Ключи и ошибки

Токены и ключи лежат в Связке ключей macOS под `agentmeister.notify`, в config их нет. Окно настроек и CLI передают
их через stdin, и в `security` они тоже идут через stdin, поэтому в `ps` их не видно. Настройки и ключ ntfy, Bark,
Gotify, вебхука и Pushover удаляет `<канал> forget`, у Telegram это делает `telegram off`.

Неудачная отправка пишется в `~/.cache/agentmeister/notify/errors.log` и видна на карточке канала до следующей
удачной отправки или `<канал> test`.

## Telegram

`agentmeister notify telegram` подключает бота. Создай его у @BotFather, введи токен и нажми Start в чате с ботом.
Вместо ввода токен можно скопировать и запустить команду не из терминала, agentmeister возьмет его из буфера обмена
и очистит буфер.

Токен лежит под аккаунтом `telegram`, в конфиге только номер чата. До 1.28.1 сервис в Связке ключей назывался
`mnrh-telegram`, токен копируется в новое место и остается для старых версий до `telegram off`. `telegram off`
отключает канал и удаляет токен. `telegram away <сек>` меняет тот же общий порог, что и
`agentmeister notify away <сек>`.

Если ты смотришь на вкладку Claude, но отошел, уведомление придет только в Telegram.

### Ответы на запросы из Telegram

`agentmeister notify telegram approve on` разрешает отвечать на запросы разрешения из Telegram. По умолчанию это
выключено. Включай, только если у аккаунта Telegram есть пароль и двухэтапная проверка.
`agentmeister notify telegram approve off` выключает.

Команда ставит в `~/.claude/settings.json` блокирующий хук `PermissionRequest` (его ставит и `agentmeister setup`, с
таймаутом 600 секунд). Когда Claude просит разрешение, а тебя нет за Mac, бот присылает проект, название сессии,
инструмент и команду или путь с кнопками "Разрешить" и "Отклонить", и Claude получает твой ответ. Обычное сообщение
"нужно разрешение" об этом запросе туда второй раз не идет.

Если ты вернулся к Mac, за 9,5 минуты никто не ответил или Telegram недоступен, хук выходит без решения, и Claude
спрашивает в терминале как обычно. Сообщение в Telegram пишет об этом и теряет кнопки. Пока ты за Mac, в Telegram
ничего не уходит. Вопросы (`AskUserQuestion`) и одобрение плана туда тоже не идут.

Нажатия принимаются только из чата, где при подключении нажали Start, а кнопки каждого сообщения несут случайный
номер, который годится только для этого запроса.

### С приложением Agentmeister на телефоне

Без приложения хук, пока ты за Mac, сразу выходит и ничего не меняет. Если [приложение Agentmeister](remote.md)
сопряжено, хук ждет ответа и с телефона, за Mac ты или нет, в том числе на вопросы и планы. Claude Code в это время
показывает свой запрос в терминале, засчитывается первый ответ. Когда ты вернулся к Mac, выбывает только Telegram,
а с телефона ответить еще можно.

### Риск ответов из Telegram

Разрешить команду на твоем Mac может любой, кто откроет твой Telegram (телефон без блокировки, Telegram Desktop или
веб-версия, где ты вошел), и любой, у кого есть токен бота, а он лежит в Связке ключей.

В сообщении не больше 600 символов команды, а похожее на пароли и токены скрыто (`•••`), поэтому длинную или
замаскированную команду с телефона целиком не прочитать. Пути вида `~/...` и `$(...)` остаются на виду. У правки файла виден путь без
самого текста, текст получает только [приложение Agentmeister на телефоне](remote.md). Если что-то скрыто или обрезано,
запрос в Telegram и в приложении пишет, что показан не целиком, и тогда надежнее отклонить или дождаться Mac.

"Разрешить" из Telegram не обходит правила `deny` в настройках Claude Code. Запрос, который guard придержал из-за
ключей, приходит с его предупреждением, но кнопка разрешает его так же, как ответ в терминале.

### Запросы Codex

Codex CLI получает тот же хук в `~/.codex/hooks.json`. Его ставит `agentmeister --harness codex setup`, потом его
нужно подтвердить в `/hooks`. Codex запускает его до своего диалога и ждет, поэтому запросы Codex идут в Telegram и
в приложение Agentmeister на телефоне, только пока тебя нет за Mac. Как только ты вернулся, хук выходит без решения,
и Codex спрашивает в терминале как обычно. Пока хук ждет, Codex показывает "Agentmeister approvals".

## Tossling

[Tossling](https://github.com/Tossling/tossling-server) шлет на телефон через твой сервер Tossling. Если на Mac
стоит Tossling, подключенный к этому серверу ([установка](https://tossling.github.io/docs/install/)), agentmeister
берет сервер и токен у `tossling config`. Включает канал `agentmeister notify tossling away` или `tossling always`
(старое имя `notify phone ...` тоже работает). В настройках уведомлений Tossling подпишись на канал `agentmeister`.

Иконка круглая, из `docs/icon-round.png`. Вопросы и просьбы о разрешении приходят с высоким приоритетом. Пока
[приложение Agentmeister](remote.md) на телефоне получает свои push, Tossling молчит, чтобы одно и то же не приходило
дважды.
`tossling body title` убирает текст, `tossling body full` возвращает.

Без приложения Tossling на Mac задай сервер вручную и дай [токен публикации
проекта](https://tossling.github.io/docs/server/projects/) для канала `agentmeister`. Токен читается из ввода или
stdin и лежит под аккаунтом `tossling`. Токен, сохраненный до 1.30 под `agentmeister.tossling`, тоже читается.

```sh
agentmeister notify tossling server https://tossling.example.com
agentmeister notify tossling token
agentmeister notify tossling away
```

`tossling server auto` возвращает настройки из приложения Tossling.

## ntfy

[ntfy](https://github.com/binwiederhier/ntfy) работает через ntfy.sh или свой сервер, с приложением для
[Android](https://github.com/binwiederhier/ntfy-android) или [iPhone](https://github.com/binwiederhier/ntfy-ios).
`agentmeister notify ntfy setup` выбирает случайный канал вида `agentmeister-` и 20 букв и цифр, включает отправку,
когда тебя нет за Mac, и пишет, на какой канал подписаться.

На ntfy.sh канал читает любой, кто знает его имя, поэтому не показывай его никому, новое имя дает `ntfy topic new`.
По той же причине на ntfy.sh по умолчанию уходят только заголовок и проект (`ntfy body full` шлет все).

Свой сервер задает `ntfy setup --server https://ntfy.example.com`. Если он требует вход, `ntfy token` берет токен
(`tk_...`) или `логин:пароль` из ввода или stdin и кладет под аккаунт `ntfy`, `ntfy token off` удаляет. Чтобы push
на iPhone приходил сразу, своему серверу нужен `upstream-base-url: "https://ntfy.sh"`.

## Bark

[Bark](https://github.com/Finb/Bark) шлет push на iPhone через APNs без своего приложения. Ключ Apple лежит на
сервере Bark, публичном api.day.app или своем [bark-server](https://github.com/Finb/bark-server), сервер меняет
`bark server <url> | auto`. `agentmeister notify bark setup` спрашивает ключ устройства или весь адрес с главного
экрана Bark (`https://api.day.app/<ключ>/...`), кладет ключ под аккаунт `bark` и включает отправку, когда тебя нет
за Mac. Вопросы и запросы разрешений приходят как Time Sensitive.

Через api.day.app по умолчанию уходят только заголовок и проект. `bark encrypt on` шифрует заголовок и текст
AES-256-CBC со случайным IV в каждом push и показывает ключ, который надо ввести в приложении (Push Encryption,
AES256, CBC, pkcs7). Тогда уходит полный текст, а сервер видит только ключ устройства.

## Gotify

[Gotify](https://github.com/gotify/server) работает на своем сервере, с [приложением для
Android](https://github.com/gotify/android) (для iPhone у Gotify приложения нет).
`agentmeister notify gotify setup https://gotify.example.com` спрашивает токен приложения (Apps в веб-панели Gotify,
не токен клиента) или берет его из stdin, кладет под аккаунт `gotify` и включает отправку, когда тебя нет за Mac.

Приложение для Android выбирает вид уведомления по приоритету. С 0 уведомления нет, с 1-3 только значок, с 4-7 есть
звук, с 8-10 звук и вибрация. Вопросы и запросы разрешений уходят с 8, "готово" с 4, поменять можно командой
`gotify priority <вопросы> <готово>`.

## Вебхук

Вебхук шлет POST с JSON на любой адрес, для Home Assistant, n8n или своего скрипта.
`agentmeister notify webhook setup` берет адрес из ввода или stdin и хранит его целиком в Связке ключей под
аккаунтом `webhook`, потому что в адресе часто сидит токен. `webhook auth` так же добавляет заголовок
`Authorization` (например `Bearer <токен>`).

В теле есть `agent`, `title` (агент и что случилось), `message`, `project`, `session`, `urgent`, а еще `text` и
`content` с заголовком и текстом одной строкой. С `webhook body title` название сессии и текст не уходят.

## Pushover

[Pushover](https://pushover.net/api) платный, свой сервер не нужен. `agentmeister notify pushover setup` спрашивает
User Key и API Token приложения или берет их из stdin двумя строками и кладет под аккаунты `pushover-user` и
`pushover`. Вопросы и запросы разрешений уходят с приоритетом 1, он пробивает тихие часы. По умолчанию уходят только
заголовок и проект (`pushover body full` шлет все).

## Apprise

[Apprise](https://github.com/caronc/apprise) доставляет в любой из своих сервисов. Адреса сервисов agentmeister не
хранит. Он запускает `apprise` без адресов, и apprise берет их из своего
[config](https://github.com/caronc/apprise/wiki/config) (`~/.config/apprise/apprise.yml` и другие пути, которые он
читает), а текст получает через stdin.

`agentmeister notify apprise away` включает канал, когда `apprise` установлен (`brew install apprise`) и config
есть. `apprise tag <тег>` оставляет только сервисы с этим тегом. По умолчанию уходят только заголовок и проект
(`apprise body full` шлет все). `apprise forget` выключает канал, config apprise не трогает.

## Remote Control от Claude Code

С Remote Control Claude Code сам присылает push в приложение Claude на телефоне. Если сессия подключена
(`/remote-control`, `--remote-control` или "Enable Remote Control for all sessions") и в `/config` включено "Push
when actions required" (`inputNeededNotifEnabled`), agentmeister не шлет запросы разрешения и вопросы этой сессии в
каналы на телефон, чтобы они не приходили дважды. Уведомление на Mac остается.

Подключение agentmeister видит по `CLAUDE_CODE_BRIDGE_SESSION_ID`. Claude Code v2.1.199 и новее задает его в
командах хуков, пока Remote Control подключен. "Готово" и "ждет тебя" уходят как раньше, о них Claude присылает
push, только если сам решит. Если в `/config` написано "No mobile registered", открой приложение Claude на телефоне
или выключи переключатель, и эти уведомления снова пойдут через agentmeister.

### Регион телефона

Телефон открывает claude.ai со своего адреса под тем же аккаунтом. Если вкладка идет через proxy, Anthropic видит и
выход proxy, и твой настоящий регион. Об этом предупреждают окно QR-кода у вкладки через proxy и подсказка кнопки
Remote Control. Открывай сессию на телефоне, когда на нем VPN с тем же выходом.
