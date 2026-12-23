<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/agentmeister-logo-dark.png">
    <img src="docs/agentmeister-logo.png" width="480" alt="agentmeister">
  </picture>
</h1>

<p align="center"><a href="README.md">English</a> · Русский</p>

Agentmeister запускает на Mac ИИ-агентов, которые пишут код. Claude Code, Codex и Antigravity работают во вкладках по
проектам. Вкладка ходит в сеть напрямую или через твой proxy, и во втором случае песочница закрывает ей все остальные
выходы.

Приложение хранит сессии, заметки, статистику, лимиты и бэклог каждого проекта. Когда агент ждет ответа, оно сообщит об
этом на Mac или на телефон. Antigravity и Ori Code пока подключены экспериментально.

<p align="center">
  <img src="docs/screenshots/ru/subtasks-dark.png#gh-dark-mode-only" width="900" alt="Agentmeister с вкладками Claude Code, Codex и терминала, каждая через свою подписку proxy"><img src="docs/screenshots/ru/subtasks-light.png#gh-light-mode-only" width="900" alt="Agentmeister с вкладками Claude Code, Codex и терминала, каждая через свою подписку proxy">
</p>

## Установка

Скачай DMG из [последнего релиза](https://github.com/kopylovis/agentmeister/releases/latest) и перетащи Agentmeister в Программы. Приложение подписано и нотаризовано,
работает на macOS 26 с Apple Silicon или Intel и обновляется само. Еще нужны Xcode Command Line Tools
(`xcode-select --install`).

Команда `agentmeister` ставится вместе с приложением. Если терминал ее не находит, приложение предложит строку для
`~/.zshrc`. Отдельно ее можно поставить через Homebrew.

```bash
brew install kopylovis/tap/agentmeister
agentmeister setup
```

`agentmeister setup` добавляет в Claude Code хуки, команды и MCP-сервер, а `agentmeister doctor` проверяет, что все
встало. Каждый шаг и то, как его отменить, описаны на странице [про установку и обновление](docs/ru/install.md).

## Проекты и сессии

В боковой панели лежат проекты из твоих папок с их сессиями, а ⌘K находит любую сессию, действие или инструмент. Если
сессии ждут ответа, заголовок окна говорит сколько, а ⌘J переходит от одной к другой. Справа видно маршрут вкладки,
изменения в git и бэклог. Оттуда же можно перезапустить агента в той же сессии, сжать ее или
начать с пустым контекстом. Замечания к строкам диффа попадают в строку ввода агента одним запросом.

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/ru/new-session-dark.png#gh-dark-mode-only" alt="Окно новой сессии с агентом, маршрутом и подпиской"><img src="docs/screenshots/ru/new-session-light.png#gh-light-mode-only" alt="Окно новой сессии с агентом, маршрутом и подпиской"></td>
    <td width="50%"><img src="docs/screenshots/ru/project-dark.png#gh-dark-mode-only" alt="Экран проекта с сессиями, инструментами, бэклогом и параллельной задачей"><img src="docs/screenshots/ru/project-light.png#gh-light-mode-only" alt="Экран проекта с сессиями, инструментами, бэклогом и параллельной задачей"></td>
  </tr>
</table>

## Proxy

Трафик вкладки несет mihomo, а sandbox-exec закрывает прямую сеть с самого запуска агента. Агент видит часовой пояс и
язык той страны, где находится выход. Подписок можно добавить несколько, пустить их по очереди или выбрать для одной
вкладки другую. Ссылки из вкладки открываются во встроенном браузере с тем же выходом. [Подробнее о
proxy](docs/ru/proxy.md).

Сами по себе Claude Desktop, claude.ai в обычном браузере и прямые сессии через этот proxy не идут. Для них в
Настройках есть переключатель "Блокировать Claude без VPN и proxy". Он только блокирует и никуда трафик не направляет.
Системный фильтр отклоняет прямые подключения к опубликованным адресам Claude, и при обрыве VPN они напрямую не уйдут.
По умолчанию он выключен, для включения нужен пароль администратора. [Как устроен щит](docs/ru/proxy.md#щит-claude-для-всего-mac).

При включенном щите Agentmeister может открыть через proxy и Claude Desktop, с часовым поясом, языком и регионом страны
выхода. [Claude Desktop через proxy](docs/ru/proxy.md#claude-desktop-через-proxy).

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/ru/settings-dark.png#gh-dark-mode-only" alt="Настройки proxy с выходом, маршрутом по умолчанию и тремя подписками"><img src="docs/screenshots/ru/settings-light.png#gh-light-mode-only" alt="Настройки proxy с выходом, маршрутом по умолчанию и тремя подписками"></td>
    <td width="50%"><img src="docs/screenshots/ru/browser-start-dark.png#gh-dark-mode-only" alt="Встроенный браузер через proxy показывает выход в сеть"><img src="docs/screenshots/ru/browser-start-light.png#gh-light-mode-only" alt="Встроенный браузер через proxy показывает выход в сеть"></td>
  </tr>
</table>

## Телефон и другой Mac

В приложении на телефоне видно вкладки Mac, можно отвечать на запросы разрешений, отправлять агентам сообщения и файлы и
начинать сессии. Там же проекты с диффами, параллельные задачи и поиск по перепискам. К сервисам ИИ ходит только Mac, поэтому телефон не выдает твой регион. С одного Mac можно управлять и
другим Mac в том же окне.

Устройства встречаются на ретрансляторе, который не может прочитать их сообщения. К общему ретранслятору нужен ключ, его
можно [попросить на сайте](https://remote.monoroh.com/ru/access/). Свой ретранслятор состоит из одного файла на Python.
[Как подключить телефон или Mac](docs/ru/remote.md).

Приложение для iPhone ставится [из TestFlight](https://testflight.apple.com/join/vsGDyrRV). Для Android скачай
[APK](https://github.com/kopylovis/agentmeister-mobile-releases/releases/latest/download/agentmeister.apk), все версии лежат в [agentmeister-mobile-releases](https://github.com/kopylovis/agentmeister-mobile-releases).

<table>
  <tr>
    <td width="25%"><img src="docs/screenshots/ru/phone-tabs-dark.png#gh-dark-mode-only" alt="Вкладки на телефоне"><img src="docs/screenshots/ru/phone-tabs-light.png#gh-light-mode-only" alt="Вкладки на телефоне"></td>
    <td width="25%"><img src="docs/screenshots/ru/phone-approval-dark.png#gh-dark-mode-only" alt="Вкладка с запросом разрешения"><img src="docs/screenshots/ru/phone-approval-light.png#gh-light-mode-only" alt="Вкладка с запросом разрешения"></td>
    <td width="25%"><img src="docs/screenshots/ru/phone-choice-dark.png#gh-dark-mode-only" alt="Вопрос Claude с вариантами ответа"><img src="docs/screenshots/ru/phone-choice-light.png#gh-light-mode-only" alt="Вопрос Claude с вариантами ответа"></td>
    <td width="25%"><img src="docs/screenshots/ru/phone-browser-dark.png#gh-dark-mode-only" alt="Браузер через proxy Mac"><img src="docs/screenshots/ru/phone-browser-light.png#gh-light-mode-only" alt="Браузер через proxy Mac"></td>
  </tr>
</table>

## В терминале

`agentmeister` без аргументов открывает меню. Чаще всего нужны эти команды.

```
agentmeister orbit          открыть Claude Code в проекте, хватит начала имени
agentmeister orbit -x       то же через proxy
agentmeister sessions       вернуться к сессии, найти, перенести или удалить ее
agentmeister ps             открытые сессии и те, что ждут ответа
agentmeister restore        открыть сессии заново после перезагрузки
agentmeister usage          токены и активное время по проектам и моделям
agentmeister proxy          состояние proxy и подписки
agentmeister notify         уведомления на Mac и телефон
```

## Документация

- [Установка, обновление и настройка Claude Code](docs/ru/install.md)
- [Все команды и меню](docs/ru/cli.md)
- [Слэш-команды, бэклог, параллельные задачи и заметки к релизу в Claude Code](docs/ru/claude-code.md)
- [Codex и Antigravity](docs/ru/codex.md)
- [Сохраненные сессии, поиск, сжатие и расход](docs/ru/sessions.md)
- [Proxy, подписки и песочница](docs/ru/proxy.md)
- [Правила письма, перевод запросов, guard и логи сборок](docs/ru/modes.md)
- [Уведомления на Mac, в Telegram, ntfy и других каналах](docs/ru/notifications.md)
- [Телефон, другой Mac и ретранслятор](docs/ru/remote.md)
- [Сборка из исходников и выпуск версий](docs/ru/development.md)

## Связь

Вопросы, ошибки и ключи к ретранслятору: [support@monoroh.com](mailto:support@monoroh.com). Можно открыть
[issue](https://github.com/kopylovis/agentmeister/issues).

На скриншотах выдуманные проекты из демо-режима. Как устроено и собирается приложение, описано в
[app/README.ru.md](app/README.ru.md).
