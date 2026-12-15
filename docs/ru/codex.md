# Codex и Antigravity

[English](../codex.md)

Если установлены обе CLI, пункт "Открыть проект" предложит выбрать агента. Меню покажет сохраненные сессии
в выбранной папке до запуска Codex. Из терминала можно запустить `agentmeister --harness codex <проект>`.
Если знаешь ID сессии, допиши после проекта `-- resume <id>`.

`agentmeister --harness codex setup` подключает хуки humanize, translate, guard, notify и buildlog, устанавливает навык
`$agentmeister` и регистрирует инструменты MCP для бэклога и заметок к релизу.

Подтверди новые хуки через `/hooks` в Codex. Команда `agentmeister humanize` показывает состояние режима
и хуков Codex. Команды `agentmeister humanize on` и `off` меняют настройку для обоих агентов. Если режим включен,
Codex получает правила через хуки. После ответа хук `Stop` проверяет текст и передает найденные замечания
в следующий ход.

С `agentmeister notify on` Codex CLI присылает уведомления о запросах разрешения и долгих ответах. Каналы и
порог длительности общие с Claude Code. Если хук определил вкладку терминала, нажатие на уведомление на Mac
может вернуть в нее. `agentmeister doctor` показывает, подтверждены ли хуки уведомлений.

Введи `$agentmeister` в поле ввода Codex или выбери навык в `/skills`. [Навыки Codex](https://learn.chatgpt.com/docs/build-skills)

```text
$agentmeister humanize status
$agentmeister todo list
$agentmeister where
$agentmeister release-notes с v1.13.0
```

Чтобы переоткрыть ту же сессию Codex, выбери "Restart Codex" в `/presets` или введи
`$agentmeister restart`. Затем введи `/quit` по подсказке.
Пункт "Update and restart Codex" после `/quit` запускает `agentmeister agent-update codex` и затем открывает
ту же сессию. `agent-update` обновляет агента тем способом, каким он установлен: из Homebrew через `brew upgrade`
(с `--cask` для cask), после официального установщика, npm и других способов через `claude update` или
`codex update`. Можно также ввести `$agentmeister restart --update`. Из терминала доступна команда
`agentmeister --harness codex restart <id>`. Если Agentmeister определил вкладку и в zsh подключен хук
перезапуска, сессия откроется в той же вкладке.

В Codex `/new` открывает новую сессию, `/delete` спрашивает подтверждение на удаление текущей, а
`/compact` сжимает текущий контекст. Команда `/slim` в Claude Code уменьшает размер файла переписки.

С promptsill 0.8.0 и новее setup также настраивает строку Codex с лимитами и контекстом.
`agentmeister --harness codex setup --remove` убирает установленный навык, хуки и регистрацию MCP.

`agentmeister --harness agy setup` добавляет хуки humanize, translate, guard и notify в `~/.gemini/config/hooks.json`, MCP-сервер agentmeister в `~/.gemini/config/mcp_config.json` и promptsill как строку состояния agy. У agy свой протокол хуков, поэтому каждый хук идет через `agentmeister agy-hook <хук>`. Он перекладывает вход agy в формат Claude Code, запускает тот же хук и переводит ответ обратно. Хук без решения ничего не печатает, потому что `{}` agy считает запретом. guard спрашивает через окно самого agy (`decision: ask`) и никогда не отвечает allow, так проверки agy остаются на месте. buildlog к agy пока не подключен. `--remove` убирает все это и не трогает чужие хуки и серверы.

`agentmeister --harness codex statusline` вызывает `promptsill codex`, если команда есть в установленной версии
promptsill. Результат выводится в терминал. Поля под строкой ввода меняются через `/statusline` в Codex.
