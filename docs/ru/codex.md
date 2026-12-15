# Codex и Antigravity

[English](../codex.md)

Как запускать Codex CLI через agentmeister, какие хуки он получает и чем отличается Antigravity CLI. Ori Code описан
в [proxy.md](proxy.md#ori-code).

## Запуск Codex

Если установлены обе CLI, пункт "Открыть проект" предложит выбрать агента. Меню покажет сохраненные сессии в
выбранной папке до запуска Codex. Из терминала можно запустить `agentmeister --harness codex <проект>`. Если знаешь
ID сессии, допиши после проекта `-- resume <id>`.

## Хуки, навык и MCP

`agentmeister --harness codex setup` подключает хуки humanize, translate, guard, notify и buildlog, устанавливает
навык `$agentmeister` и регистрирует инструменты MCP для бэклога и заметок к релизу. С promptsill 0.8.0 и новее
setup также настраивает строку Codex с лимитами и контекстом. Новые хуки подтверди через `/hooks` в Codex.
`agentmeister --harness codex setup --remove` убирает навык, хуки и регистрацию MCP.

Команда `agentmeister humanize` показывает состояние режима и хуков Codex, а `agentmeister humanize on` и `off`
меняют настройку для обоих агентов. Если режим включен, Codex получает правила через хуки. После ответа хук `Stop`
проверяет текст и передает найденные замечания в следующий ход.

С `agentmeister notify on` Codex CLI присылает уведомления о запросах разрешения и долгих ответах. Каналы и порог
длительности общие с Claude Code. Если хук определил вкладку терминала, нажатие на уведомление на Mac может вернуть
в нее. `agentmeister doctor` показывает, подтверждены ли хуки уведомлений. Как отвечать на запросы Codex с телефона,
написано в [notifications.md](notifications.md#ответы-на-запросы-из-telegram).

guard проверяет команды оболочки и пути файлов в патчах. После подтверждения в чате агент может повторить команду.
Если подтверждения ждут несколько команд, guard укажет текст ответа для каждой.

buildlog сокращает вывод команд сборки вроде `swift test` и `cd app && make test`, сохраняя код завершения.
Интерактивные запуски, конвейеры и перенаправление вывода работают как обычно.

## Навык agentmeister

Введи `$agentmeister` в поле ввода Codex или выбери навык в `/skills` ([документация навыков
Codex](https://learn.chatgpt.com/docs/build-skills)).

```text
$agentmeister humanize status
$agentmeister todo list
$agentmeister where
$agentmeister release-notes с v1.13.0
```

## Перезапуск и обновление Codex

Чтобы переоткрыть ту же сессию, выбери "Restart Codex" в `/presets` или введи `$agentmeister restart`, а затем
`/quit` по подсказке. Пункт "Update and restart Codex" после `/quit` запускает `agentmeister agent-update codex` и
затем открывает ту же сессию. То же делает `$agentmeister restart --update`.

`agent-update` обновляет агента тем способом, каким он установлен. Из Homebrew это `brew upgrade` (с `--cask` для
cask), после официального установщика, npm и других способов `claude update` или `codex update`.

Из терминала доступна команда `agentmeister --harness codex restart <id>`. Если Agentmeister определил вкладку и в
zsh подключен хук перезапуска, сессия откроется в той же вкладке.

В Codex `/new` открывает новую сессию, `/delete` спрашивает подтверждение на удаление текущей, а `/compact` сжимает
текущий контекст. Команда `/slim` в Claude Code делает другое, она уменьшает размер файла переписки
([sessions.md](sessions.md#сжатие-старых-сессий)).

## Строка состояния Codex

`agentmeister --harness codex statusline` вызывает `promptsill codex`, если команда есть в установленной версии
promptsill, и выводит результат в терминал. Поля под строкой ввода меняются через `/statusline` в Codex.

## Переписка Codex в Claude Code

В Claude Code команда `/import-codex` показывает сессии Codex в текущей папке. Выбери сессию или передай ее UUID.
Claude прочитает переписку, план, ветку Git и записанные изменения файлов. Можно также прочитать текущие инструкции
проекта и выбранные заметки памяти Codex. Прочитанный текст попадает в разговор с Claude. После обновления запусти
`agentmeister setup`, чтобы добавить команду.

В терминале список открывает `agentmeister codex-context sessions`, выбранную сессию читает
`agentmeister codex-context read <UUID>`. Для инструкций укажи `instructions`, для списка заметок `memories`, для
чтения заметки `memory <имя>`.

## Antigravity

`agentmeister --harness agy setup` добавляет хуки humanize, translate, guard и notify в
`~/.gemini/config/hooks.json`, MCP-сервер agentmeister в `~/.gemini/config/mcp_config.json` и promptsill как строку
состояния agy. `--remove` убирает все это и не трогает чужие хуки и серверы. buildlog к agy пока не подключен.

У agy свой протокол хуков, поэтому каждый хук идет через `agentmeister agy-hook <хук>`. Он перекладывает вход agy в
формат Claude Code, запускает тот же хук и переводит ответ обратно. Хук без решения ничего не печатает, потому что
`{}` agy считает запретом. guard спрашивает через окно самого agy (`decision: ask`) и никогда не отвечает allow, так
проверки agy остаются на месте.

Запуск agy через proxy описан в [proxy.md](proxy.md#antigravity).
