"""Данные демо для скриншотов README: выдуманные проекты, сессии, подписки proxy и текст во вкладках.
Пишет docs/screenshots/demo/*.json и *.txt на английском и docs/screenshots/demo/ru/ на русском. Приложение читает
их в отладочной сборке с --demo, русские с --demo-lang ru (Demo.swift)."""
import importlib.machinery
import importlib.util
import json
import os
import shutil
import tempfile
import time

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "demo")
H = "/Users/demo"
D = H + "/Developer"
NOW = time.time()
# белый список host-run: имя, папка, команда
HOST_RUN = [("ledger-api-deploy", D + "/ledger-api", "fly deploy --config fly.toml"),
            ("ledger-api-e2e", D + "/ledger-api", "npm run test:e2e"),
            ("ledger-api-image", D + "/ledger-api", "docker build -t ledger-api ."),
            ("orbit-ios-build", D + "/orbit-ios", "xcodebuild -scheme Orbit build")]

E = "\x1b["
R, B, DIM = E + "0m", E + "1m", E + "2m"
LANG = "en"
W = 104  # столько колонок у терминала во вкладке демо: длиннее терминал перенес бы строку, короче линия не дойдет до края


def t(en, ru):
    """Текст демо на языке LANG: README на английском и README.ru.md снимаются каждый на своем."""
    return ru if LANG == "ru" else en


def bg(rgb):
    return E + "48;2;%d;%d;%dm" % rgb


# Цвета Claude Code в темной и светлой теме терминала. Вкладка в светлом окне печатает вариант *-light.txt
PALETTES = {
    "dark": {"OR": "173", "GR": "114", "RD": "174", "CY": "117", "GY": "245", "WH": "252", "OK": "114",
             "user": (55, 55, 55), "del": (72, 9, 2), "add": (15, 50, 4), "rule": "240"},
    "light": {"OR": "166", "GR": "28", "RD": "124", "CY": "25", "GY": "243", "WH": "235", "OK": "28",
              "user": (236, 236, 236), "del": (255, 218, 222), "add": (214, 242, 218), "rule": "250"},
}


def use(theme):
    """Цвета для текста вкладок в теме theme: глобальные OR, GR и т. п. берут функции ниже."""
    global OR, GR, RD, CY, GY, WH, OK, USER, DEL, ADD, RULE, DOT, TOOL
    p = PALETTES[theme]
    OR, GR, RD, CY, GY, WH, OK, RULE = (E + "38;5;" + p[k] + "m" for k in ("OR", "GR", "RD", "CY", "GY", "WH", "OK", "rule"))
    USER, DEL, ADD = bg(p["user"]), bg(p["del"]), bg(p["add"])
    # у ответа точка цвета текста, у вызова инструмента зеленая, как у Claude Code после удачного вызова
    DOT, TOOL = "⏺", OK + "⏺" + R


def stamp(t, fmt="%Y-%m-%d %H:%M:%S"):
    """Время строки журнала в демо, местное, как пишут сами журналы."""
    return time.strftime(fmt, time.localtime(t))


def title(text):
    return f"\x1b]0;{text}\x07"


def tool(name, arg, out):
    return f"{TOOL} {B}{name}{R}({arg})\n  {GY}⎿  {out}{R}\n\n"


def ask(text):
    """Запрос пользователя в переписке: "❯ текст" на подложке во всю ширину. По этой строке приложение
    находит запросы и показывает закрепленную полосу над терминалом."""
    return f"{USER}{GY}❯{R}{USER} {WH}{text}{' ' * (W - 2 - len(text))}{R}\n\n"


def diff(rows):
    """Строки правки: номер, знак и код на красной или зеленой подложке во всю ширину."""
    out = ""
    for n, sign, code in rows:
        line = f"{n:>4} {sign} {code}"
        out += f"   {DEL if sign == '-' else ADD}{line}{' ' * (W - 3 - len(line))}{R}\n"
    return out + "\n"


def box(hint):
    """Поле ввода Claude Code: линии сверху и снизу, между ними "❯" и подсказка."""
    line = f"{RULE}{'─' * W}{R}\n"
    return line + f"{GY}❯{R} {GY}{hint}{R}\n" + line


def load_promptsill():
    """Настоящий promptsill: строка состояния на скриншотах та же, что в Claude Code. Путь можно задать в
    PROMPTSILL_SRC, иначе берется соседний репозиторий ~/Developer/promptsill или promptsill из PATH."""
    path = next(p for p in (os.environ.get("PROMPTSILL_SRC"), os.path.expanduser("~/Developer/promptsill/promptsill"),
                            shutil.which("promptsill")) if p and os.path.isfile(p))
    loader = importlib.machinery.SourceFileLoader("promptsill", path)
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader("promptsill", loader))
    loader.exec_module(module)
    return module


PS = load_promptsill()
PS_NOW = 1_791_381_600


def sill(project, branch, model, ctx, five_hour, week, proxy, detail="vless 203.0.113.24", changed=0, ahead=0,
         tokens=None):
    """Две строки promptsill для вкладки, как это делает docs/preview.py в репозитории promptsill: данные Claude Code
    выдуманы, сеть, git, память и бейджи подменены, чтобы снимок не зависел от этого мака."""
    root = f"{D}/{project}"
    demo = {"project": {"root": root, "kinds": [], "ports": [], "node_dir": None,
                        "repo": f"https://github.com/example/{project}"},
            "git": {"branch": branch, "ahead": ahead, "behind": 0, "upstream": True, "changed": changed},
            "listeners": [], "node": None, "disk": 210 * PS.GB, "power": {}, "size": 0, "proxy": True,
            "machine": {"total": 32 * PS.GB, "used": 17.8 * PS.GB, "swap": 0, "gradle": 0, "kotlin": 0,
                        "daemon_mem": 0, "sims": 0, "emulator": False},
            "sessions": [{"sessionId": "demo", "status": "busy"}]}
    data = {"session_id": "demo", "model": {"display_name": model}, "effort": {"level": "high"},
            "workspace": {"current_dir": root},
            "context_window": {"used_percentage": ctx, "total_input_tokens": tokens or ctx * 2000,
                               "context_window_size": 200000},
            "rate_limits": {"five_hour": {"used_percentage": five_hour, "resets_at": PS_NOW + 3 * 3600 + 1200},
                            "seven_day": {"used_percentage": week, "resets_at": PS_NOW + 4 * 86400}},
            "prompt_cache": {"caching_observed": True, "warm": True, "ttl": "5m", "expires_at": PS_NOW + 212,
                             "requests": 14}}
    PS.OPTS.update({"lang": LANG, "ascii": False, "color": True, "links": False})
    PS.cached = lambda name, ttl, fn, background=False: demo[name.split("-")[0]]
    PS.git_op = lambda git_dir: None
    PS.badges = lambda d, cwd, now=None: []
    PS.transcript_activity = lambda path: {}
    PS.peek = lambda name, ttl: None
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
        json.dump({"label": proxy, "detail": detail, "closed": False}, f)
    keep = {k: os.environ.pop(k, None) for k in ("HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy",
                                                 "PROMPTSILL_PROXY_LABEL", "PROMPTSILL_PROXY_DETAIL",
                                                 "PROMPTSILL_PROXY_URL", "PROMPTSILL_PROXY_FILE")}
    os.environ.update(HTTPS_PROXY="http://127.0.0.1:17892", PROMPTSILL_PROXY_FILE=f.name)
    real = PS.time.time
    PS.time.time = lambda: PS_NOW
    try:
        lines = [PS.fit(PS.claude_line(data, PS_NOW), W), PS.fit(PS.work_line(data), W)]
    finally:
        PS.time.time = real
        os.remove(f.name)
        for k in ("HTTPS_PROXY", "PROMPTSILL_PROXY_FILE"):
            os.environ.pop(k, None)
        os.environ.update({k: v for k, v in keep.items() if v is not None})
    # Claude Code сдвигает строку состояния на две колонки от края
    return "".join("  " + line + "\n" for line in lines if line)


def status(*parts, proxy):
    """Нижняя строка Codex: его собственный footer, promptsill в Codex не рисует."""
    return "  " + f" {GY}·{R} ".join([f"{CY}{parts[0]}{R}"] + [f"{GY}{p}{R}" for p in parts[1:]]) + f" {GY}·{R} {GR}{proxy}{R}\n"


def long_answer():
    """Вывод длиннее экрана для сцен pinned-*: вкладку в них прокручивают вверх."""
    steps = [("Read", "src/webhooks/payments.ts", "Read 142 lines"), ("Grep", '"withRetry", path: "src"', "Found 6 files"),
             ("Read", "src/webhooks/retry.ts", "Read 58 lines"), ("Read", "src/queue/worker.ts", "Read 203 lines"),
             ("Read", "src/queue/schema.sql", "Read 47 lines"), ("Read", "src/queue/enqueue.ts", "Read 66 lines"),
             ("Grep", '"dead_letter", path: "src"', "Found 2 files"), ("Read", "src/queue/dead-letter.ts", "Read 39 lines"),
             ("Update", "src/webhooks/retry.ts", "Updated with 14 additions and 3 removals"),
             ("Write", "migrations/0042_retry_columns.sql", "Wrote 12 lines to migrations/0042_retry_columns.sql"),
             ("Update", "src/webhooks/payments.ts", "Updated with 6 additions and 11 removals"),
             ("Update", "src/queue/worker.ts", "Updated with 9 additions and 2 removals"),
             ("Write", "test/queue/worker.test.ts", "Wrote 81 lines to test/queue/worker.test.ts"),
             ("Bash", "npm test -- queue webhooks", f"{GR}PASS{R}{GY} worker.test.ts (9)  {GR}PASS{R}{GY} retry.test.ts (5)")]
    return (title(t("Webhook retries", "Повторы вебхуков")) + f"{OR}✻{R} {B}Claude Code{R} {GY}v2.3.1 · Opus 5.5 · ~/Developer/ledger-api{R}\n\n"
            + ask(t("Move webhook retries to the queue, so a restart doesn't lose them",
                    "Перенеси повторы вебхуков в очередь, чтобы перезапуск их не терял"))
            + f"{DOT} " + t("I'll look at the retry helper and the queue worker first.",
                           "Сначала посмотрю на помощник повторов и обработчик очереди.") + "\n\n"
            + "".join(tool(*s) for s in steps[:8])
            + f"{DOT} " + t("Retries live in memory now, so a deploy in the middle of the backoff drops the event.\n"
                            "  I'll store the attempt number and the next run time in the queue row:\n\n"
                            "  1. The handler puts the event in the queue and answers 200 at once.\n"
                            "  2. The worker sends it and, on a 5xx or a timeout, sets the next run time.\n"
                            "  3. After five attempts the event goes to the dead letter table.",
                            "Сейчас повторы живут в памяти, и выкладка посреди паузы теряет событие.\n"
                            "  Номер попытки и время следующего запуска запишу в строку очереди:\n\n"
                            "  1. Обработчик кладет событие в очередь и сразу отвечает 200.\n"
                            "  2. Очередь отправляет его и при 5xx или таймауте ставит время следующей попытки.\n"
                            "  3. После пяти попыток событие уходит в таблицу недоставленных.") + "\n\n"
            + "".join(tool(*s) for s in steps[8:]))


def question():
    """Запрос разрешения Claude Code на месте поля ввода."""
    return (f"{RULE}{'─' * W}{R}\n {B}Bash command{R}\n\n   npm run migrate -- --env staging\n   {GY}"
            + t("Add the retry columns to the staging database", "Добавить столбцы повторов в базу staging") + f"{R}\n\n"
            f" Do you want to proceed?\n {CY}❯ 1. Yes{R}\n   2. Yes, and don't ask again for npm run migrate\n   3. No\n\n"
            f" {GY}Esc to cancel · Tab to amend{R}\n")


def draft(text):
    line = f"{RULE}{'─' * W}{R}\n"
    return line + f"{GY}❯{R} {text}{E}7m {R}\n" + line


def screens():
    return {
        "pinned-input.txt": long_answer()
            + f"{DOT} " + t("Retries are in the queue now and survive a restart. All 14 tests pass.",
                           "Повторы теперь в очереди и переживают перезапуск. Все 14 тестов проходят.") + "\n\n"
            + draft(t("Add a metric for events that ran out of attempts", "Добавь метрику для событий, у которых кончились попытки"))
            + sill("ledger-api", "webhook-retries", "Opus 5.5", 31, 18, 42, "main KZ", changed=3),
        "pinned-question.txt": long_answer() + tool("Bash", "npm run migrate -- --env staging", "Waiting…") + question(),
        "claude.txt":
            title(t("Webhook retries", "Повторы вебхуков")) + f"{OR}✻{R} {B}Claude Code{R} {GY}v2.3.1 · Opus 5.5 · ~/Developer/ledger-api{R}\n\n"
            + ask(t("Add retry with backoff to the payment webhook handler and cover it with tests",
                    "Добавь повторы с паузой в обработчик платежных вебхуков и покрой их тестами"))
            + f"{DOT} " + t("I'll check how webhook delivery works now, then wrap the provider call.",
                           "Посмотрю, как сейчас доставляются вебхуки, и оберну вызов провайдера.") + "\n\n"
            + tool("Read", "src/webhooks/payments.ts", "Read 142 lines")
            + tool("Grep", '"deliverWebhook", path: "src"', "Found 3 files")
            + f"{TOOL} {B}Update{R}(src/webhooks/payments.ts)\n"
              f"  {GY}⎿  Updated src/webhooks/payments.ts with 21 additions and 6 removals{R}\n"
            + diff([(48, "-", "  const res = await provider.send(event)"),
                    (48, "+", "  const res = await withRetry(() => provider.send(event), {"),
                    (49, "+", "    tries: 5, baseMs: 500, maxMs: 8000,"),
                    (50, "+", "    retryOn: (e) => e.status >= 500 || e.code === 'ETIMEDOUT',"),
                    (51, "+", "  })")])
            + tool("Write", "test/webhooks/retry.test.ts", "Wrote 64 lines to test/webhooks/retry.test.ts")
            + tool("Bash", "npm test -- webhooks", f"{GR}PASS{R}{GY} payments.test.ts (12)  {GR}PASS{R}{GY} retry.test.ts (5)")
            + f"{DOT} " + t("Delivery now retries 5xx answers and timeouts after 0.5, 1, 2 and 4 seconds,\n"
                            "  five tries in total. A 4xx answer fails at once, so a bad signature doesn't\n"
                            "  hammer the provider. All 17 webhook tests pass.",
                            "Теперь доставка повторяет ответы 5xx и таймауты через 0,5, 1, 2 и 4 секунды,\n"
                            "  всего пять попыток. Ответ 4xx сразу считается ошибкой, и плохая подпись не\n"
                            "  заваливает провайдера запросами. Все 17 тестов вебхуков проходят.") + "\n\n"
            + ask(t("Also log each retry with the attempt number", "Еще пиши в лог каждую попытку с ее номером"))
            + tool("Update", "src/webhooks/retry.ts", "Updated src/webhooks/retry.ts with 4 additions")
            + f"{DOT} " + t("Each retry now logs the event id, the attempt number and the delay before the next try.",
                           "Каждая попытка теперь пишет в лог id события, номер попытки и паузу до следующей.") + "\n\n"
            + box('Try "open a PR for this"')
            + sill("ledger-api", "webhook-retries", "Opus 5.5", 31, 18, 42, "main KZ", changed=3),
        "claude2.txt":
            title(t("Billing dark mode", "Темная тема")) + f"{OR}✻{R} {B}Claude Code{R} {GY}v2.3.1 · Opus 5.5 · ~/Developer/atlas-web{R}\n\n"
            + ask(t("The billing page ignores dark mode, fix it without touching brand colors",
                    "Страница оплаты не видит темную тему, поправь, не трогая фирменные цвета"))
            + tool("Read", "app/billing/page.tsx", "Read 211 lines")
            + tool("Update", "app/billing/invoice-table.tsx", "Updated with 9 additions and 9 removals")
            + tool("Bash", "pnpm test billing", f"{GR}✓{R}{GY} 23 passed")
            + f"{DOT} " + t("The invoice table hard-coded #fff and #111. It now uses the surface and text\n"
                            "  tokens and follows the system theme. Brand colors are untouched.",
                            "В таблице счетов были зашиты #fff и #111. Теперь она берет токены фона и текста\n"
                            "  и следует теме системы. Фирменные цвета не тронуты.") + "\n\n"
            + box("")
            + sill("atlas-web", "billing-dark", "Opus 5.5", 12, 18, 42, "backup KZ", detail="hysteria2 198.51.100.7", ahead=1),
        "claude3.txt":
            title(t("Idempotency keys", "Ключи идемпотентности")) + f"{OR}✻{R} {B}Claude Code{R} {GY}v2.3.1 · Opus 5.5 · ~/Developer/ledger-api{R}\n\n"
            + ask(t("Reject a repeated POST /transfers with the same key", "Отклоняй повторный POST /transfers с тем же ключом"))
            + tool("Read", "src/transfers/create.ts", "Read 88 lines")
            + box("")
            + sill("ledger-api", "webhook-retries", "Opus 5.5", 8, 18, 42, "main KZ", changed=3),
        "codex.txt":
            title(t("Launch list snapshots", "Снимки запусков")) + f"{B}>_ OpenAI Codex{R} {GY}(v0.98.0) · gpt-5.5 · ~/Developer/orbit-ios{R}\n\n"
            f"{CY}›{R} " + t("Add snapshot tests for the launch list in light and dark mode",
                             "Добавь снимочные тесты списка запусков в светлой и темной теме") + "\n\n"
            f"{GY}•{R} Explored\n  {GY}└ Read LaunchListView.swift, LaunchRow.swift{R}\n\n"
            f"{GY}•{R} Edited Tests/LaunchListSnapshotTests.swift {GR}(+58 -0){R}\n\n"
            f"{GY}•{R} Ran xcodebuild test -scheme Orbit -only-testing:OrbitTests/LaunchListSnapshotTests\n"
            f"  {GY}└{R} {GR}Test Suite 'LaunchListSnapshotTests' passed (4 tests, 3.2 s){R}\n\n"
            f"{GY}•{R} " + t("Four snapshots cover the list in light and dark mode, with and without a delay.",
                             "Четыре снимка покрывают список в светлой и темной теме, с задержкой и без.") + "\n\n"
            + status("orbit-ios", "gpt-5.5", "41% context left", proxy="proxy work SE"),
        "terminal.txt":
            f"{GR}demo@mac{R} {CY}~/Developer/infra{R} {GY}main{R}\n$ git push\n"
            "Enumerating objects: 9, done.\nWriting objects: 100% (5/5), 812 bytes | 812.00 KiB/s, done.\n"
            "To github.com:example/infra.git\n   4f1c2a9..b81d07e  main -> main\n\n"
            f"{GR}demo@mac{R} {CY}~/Developer/infra{R} {GY}main{R}\n$ ssh db-1.internal\n"
            f"{RD}ssh: connect to host db-1.internal port 22: Operation not permitted{R}\n\n"
            f"{GR}demo@mac{R} {CY}~/Developer/infra{R} {GY}main{R}\n$ ",
    }


def sound(name):
    # путь одинаковый у всех: в демо важны названия, а не звук
    return {"id": name, "path": "/System/Library/Sounds/Glass.aiff"}


SOUNDS = {"done": sound("iphone:Chord"), "ask": sound("own:Question"), "subtask": sound("own:Subtask"), "choices": [
    sound(f"{group}:{name}") for group, names in (
        ("own", "Prompt Question Subtask Wood Glow Drop Flute Pixel Knock Harp Bell"),
        ("iphone", "Tri-Tone Aurora Bamboo Chord Circles Complete Hello Input Keys Note Popcorn Pulse Synth"),
        ("mac", "Basso Blow Bottle Frog Funk Glass Hero Morse Ping Pop Purr Sosumi Submarine Tink"),
        ("file", "Spaceline")) for name in names.split()]}


def session(i, project, title, branch, ago, size, agent="claude", running=False):
    return {"id": f"0c1d2e3f-4a5b-4c6d-8e7f-{i:012d}", "cwd": f"{D}/{project}", "title": title, "branch": branch,
            "mtime": NOW - ago, "size": size, "running": running, "cwdExists": True, "agent": agent}


def build(out):
    os.makedirs(out, exist_ok=True)
    subs = [{"name": "main", "port": 17892, "country": "KZ", "exit": "KZ", "ip": "203.0.113.24", "protocol": "vless",
             "inCascade": True, "blocked": False},
            {"name": "backup", "port": 17891, "country": "KZ", "exit": "KZ", "ip": "198.51.100.7", "protocol": "hysteria2",
             "inCascade": True, "blocked": False},
            {"name": "work", "port": 17893, "country": "SE", "exit": "SE", "ip": "198.51.100.12", "protocol": "trojan",
             "inCascade": False, "blocked": False}]
    proxy = {"configured": True, "running": True, "port": 17890, "current": "main", "blocked": False, "exit": "KZ",
             "protocol": "vless", "ip": "203.0.113.24", "node": "kz-almaty-1", "defaultRoute": "proxy", "sessions": 3,
             "timezoneZone": "Asia/Almaty", "localeName": "kk_KZ.UTF-8",
             "defaultSubscription": None, "routes": {"codex": "vps:backup", "browser": "ask"}, "subscriptions": subs}
    modes = {"humanize": True, "translate": True, "guard": True, "buildlog": True, "notify": True, "lid": False, "alias": True}
    state = {
        "version": "1.23.0", "lang": LANG, "langSetting": LANG, "projectsDir": D, "projectsDirs": [D],
        "sessionDefaults": {"mode": "caffeinate", "remoteControl": True, "restartUpdate": True, "askModel": "sonnet", "compactHintK": 200},
        "review": True, "claudeContext": True, "generatedAt": NOW, "errors": {},
        "projects": [{"name": n, "path": f"{D}/{n}"} for n in ("atlas-web", "infra", "ledger-api", "orbit-ios")],
        "sessions": [
            session(1, "ledger-api", t("Retry with backoff for payment webhooks", "Повторы с паузой для платежных вебхуков"), "webhook-retries", 120, 2_400_000, running=True),
            session(2, "ledger-api", t("Idempotency keys on POST /transfers", "Ключи идемпотентности для POST /transfers"), "main", 3 * 3600, 5_100_000),
            session(3, "atlas-web", t("Dark mode for the billing page", "Темная тема для страницы оплаты"), "billing-dark", 600, 1_300_000, running=True),
            session(4, "atlas-web", t("Fix the flaky checkout e2e test", "Починить нестабильный e2e-тест оплаты"), "main", 26 * 3600, 3_800_000),
            session(5, "infra", t("Postgres 17 upgrade plan", "План перехода на Postgres 17"), "main", 2 * 86400, 900_000),
            session(6, "orbit-ios", t("Widget for upcoming launches", "Виджет ближайших запусков"), "widget", 5 * 86400, 7_200_000)],
        "codexSessions": [dict(session(7, "orbit-ios", t("Snapshot tests for the launch list", "Снимочные тесты списка запусков"), "snapshots", 300, 1_100_000,
                                       agent="codex", running=True), created=NOW - 3000)],
        "live": [], "proxy": proxy, "modes": modes,
        "hostRun": {"running": True, "commands": 4, "log": H + "/.local/state/mnrh/host-run/host-run.log",
                    "list": [{"name": name, "cwd": cwd, "run": run.split(), "args": False} for name, cwd, run in HOST_RUN]},
        "signedIn": {"claude": True, "codex": True, "agy": True, "ori": True}, "retentionDays": 30,
        "models": {"claude": "opus", "codex": "gpt-5.5"}}
    settings = {
        "errors": {},
        "browser": [{"app": "/Applications/Google Chrome.app", "name": "Chrome", "version": "159.0.8154.113",
                     "installed": "159.0.8154.113", "status": "ok", "accepted": ["proxy", "webrtc", "language"], "rejected": [],
                     "time": int(NOW - 3600)}],
        "remote": {"relay": "https://relay.example.com", "page": "https://phone.example.com", "enabled": True, "token": True,
                   "key": "enclave", "phones": [{"id": "a1b2c3d4", "name": t("Work phone", "Рабочий телефон"), "device": "Pixel 10 Pro",
                                                 "added": NOW - 9 * 86400, "push": "text",
                                                 "app": {"platform": "android", "version": "0.1.0", "build": 76}, "seen": NOW - 180},
                                                {"id": "c3d4e5f6", "name": t("Kitchen iPad", "iPad на кухне"), "device": "iPad Air", "added": NOW - 5 * 86400,
                                                 "push": "text", "app": {"platform": "ios", "version": "0.1.1", "build": 33}, "seen": NOW - 26 * 3600,
                                                 "access": "answer"},
                                                {"id": "b2c3d4e5", "name": t("Office MacBook", "MacBook на работе"), "device": "mbp-14-7c21",
                                                 "added": NOW - 3 * 86400, "mac": True,
                                                 "app": {"platform": "mac", "version": "1.84.0"}, "seen": NOW - 2 * 3600}]},
        "notify": {"on": True, "after": 30, "sound": True, "sounds": SOUNDS, "away": 300,
                   "telegram": {"connected": True, "bot": "demo_agents_bot", "when": "away", "away": 300, "approve": True},
                   "phone": {"mode": "off", "configured": True},
                   "tossling": {"mode": "off", "configured": True, "server": "https://tossling.example.com", "source": "cli",
                                "topic": "agentmeister", "body": "full", "docs": "https://tossling.github.io/docs/install/"},
                   "ntfy": {"mode": "always", "configured": True, "server": "https://ntfy.sh",
                            "topic": "agentmeister-q7Lm2vXc9RkTa0pWbE4n", "body": "title", "token": False, "public": True,
                            "subscribe": "https://ntfy.sh/agentmeister-q7Lm2vXc9RkTa0pWbE4n"},
                   "bark": {"mode": "away", "configured": True, "server": "https://api.day.app", "body": "full",
                            "encrypted": True, "public": True,
                            "error": {"at": int(NOW - 40 * 60), "text": "HTTP 400, the server doesn't know this device key. "
                                                                         "Copy the key again in the Bark app"}},
                   "gotify": {"mode": "away", "configured": True, "server": "https://gotify.example.com", "body": "full",
                              "priority": {"urgent": 8, "normal": 4}},
                   "webhook": {"mode": "always", "configured": True, "host": "ha.example.com", "body": "full", "auth": True},
                   "pushover": {"mode": "off", "configured": False, "body": "title"},
                   "apprise": {"mode": "off", "configured": False, "installed": False, "config": None, "body": "title",
                               "tag": None}},
        "guard": {"on": True, "log": [stamp(NOW - 26 * 3600, "%d.%m %H:%M") + "  ask   force-push     git push --force origin main",
                                      stamp(NOW - 3 * 3600, "%d.%m %H:%M") + "  hold  rm-root        rm -rf ../build-cache"],
                  "lastHit": int(NOW - 3 * 3600), "logPath": H + "/Library/Logs/mnrh-guard.log", "secrets": ["*.tfvars", "~/.kube/config"], "rules": [
            {"id": "rm-root", "text": "rm -rf вне проекта", "textEn": "rm -rf outside the project", "on": True},
            {"id": "force-push", "text": "git push --force в main", "textEn": "git push --force to main", "on": True},
            {"id": "curl-sh", "text": "curl | sh", "textEn": "curl | sh", "on": True}]},
        "hostRun": {"running": True, "pid": 4211, "version": "3", "commands": [
            {"name": "orbit-ios-build", "cwd": D + "/orbit-ios", "run": ["xcodebuild", "-scheme", "Orbit", "build"], "args": False},
            {"name": "ledger-api-deploy", "cwd": D + "/ledger-api", "run": ["fly", "deploy"], "args": True}]},
        "modesInfo": {"buildlogDays": 7, "buildlogLines": 40, "humanizeTypography": False, "buildlogDir": H + "/.cache/mnrh/buildlog", "lidReady": False,
                      "translateKey": "file", "translateModel": "gemini-3.1-flash-lite",
                      "translateProvider": "google", "translateFallback": "openrouter",
                      "translateLog": [stamp(NOW - 50 * 60) + " 3f9c2a1e 240 зн 5910 мс Google AI Studio не ответил вовремя, перевел OpenRouter",
                                       stamp(NOW - 31 * 60) + " 3f9c2a1e 182 зн 640 мс переведен",
                                       stamp(NOW - 12 * 60) + " 3f9c2a1e 96 зн пропущен, похоже на секрет (ключ API)",
                                       stamp(NOW - 4 * 60) + " 3f9c2a1e 131 зн 1380 мс переведен"],
                      "translateMedianMs": 1380,
                      "translateLogPath": H + "/Library/Logs/mnrh-translate.log"},
        "proxy": dict(proxy, country="KZ", strictCheck={"time": int(NOW - 25 * 60), "ok": True, "failed": []},
                      shield={"on": True, "ok": True, "problem": None, "time": int(NOW - 40)}), "modes": modes,
        "claude": {"installed": True, "path": "/opt/homebrew/bin/claude", "version": "2.3.1", "installedVia": "brew", "channel": "stable",
                   "model": "opus", "signedIn": True, "email": "dev@example.com", "plan": "Max 5x"},
        "codex": {"installed": True, "path": "/opt/homebrew/bin/codex", "version": "0.98.0", "installedVia": "brew",
                  "model": "gpt-5.5", "signedIn": True, "email": "dev@example.com", "plan": "Pro"},
        "agy": {"installed": True, "path": "/opt/homebrew/bin/agy", "version": "1.5.20", "installedVia": "homebrew",
                "model": None, "signedIn": True, "email": "dev@example.com", "plan": "Google"},
        "ori": {"installed": True, "path": H + "/.local/bin/ori", "version": "0.18.5", "installedVia": "installer",
                "model": None, "signedIn": True, "email": None, "plan": "OpenRouter"}}
    tabs = [
        {"project": "ledger-api", "path": D + "/ledger-api", "agent": "claude", "screen": "claude.txt", "selected": True,
         "session": session(1, "", "", "", 0, 0)["id"]},
        {"project": "orbit-ios", "path": D + "/orbit-ios", "agent": "codex", "subscription": "work", "screen": "codex.txt"},
        {"project": "atlas-web", "path": D + "/atlas-web", "agent": "claude", "subscription": "backup", "screen": "claude2.txt"},
        {"project": "infra", "path": D + "/infra", "terminal": True, "screen": "terminal.txt"}]
    # сцены busy-folder: второй агент в папке ledger-api
    busy = tabs + [{"project": "ledger-api", "path": D + "/ledger-api", "agent": "claude", "screen": "claude3.txt",
                    "session": session(2, "", "", "", 0, 0)["id"]}]
    commits = [("b81d07e", 40 * 60, "webhooks: retry 5xx and timeouts with backoff"),
               ("4f1c2a9", 5 * 3600, "transfers: idempotency keys on POST /transfers"),
               ("9e03b1d", 26 * 3600, "ledger: double-entry check runs in one transaction"),
               ("71ac5f2", 2 * 86400, "api: 429 with Retry-After for bursts")]
    project = {
        "path": D + "/ledger-api", "name": "ledger-api", "errors": {},
        "git": {"branch": "webhook-retries", "dirty": 3,
                "commits": [{"sha": sha, "time": int(NOW - ago), "subject": text} for sha, ago, text in commits]},
        "last": {"id": "0c1d2e3f-4a5b-4c6d-8e7f-000000000001", "title": t("Retry with backoff for payment webhooks", "Повторы с паузой для платежных вебхуков"),
                 "last": NOW - 120, "size": 2_400_000,
                 "summary": t("Webhook delivery retries 5xx and timeouts, 17 tests pass.",
                             "Доставка вебхуков повторяет 5xx и таймауты, 17 тестов проходят.")},
        "todos": [{"n": 1, "text": t("Alert when a webhook gives up after five tries", "Предупреждать, когда вебхук сдается после пяти попыток"), "done": False},
                  {"n": 2, "text": t("Document the idempotency key header", "Описать заголовок ключа идемпотентности"), "done": False},
                  {"n": 3, "text": t("Move ledger checks to the nightly job", "Перенести проверки ledger в ночную задачу"), "done": True}],
        "parallel": [{"branch": "rate-limit-headers", "task": t("Return Retry-After on 429", "Отдавать Retry-After при 429"), "ahead": "2",
                      "dirty": 0, "running": True, "path": D + "/ledger-api/.worktrees/rate-limit-headers"}],
        "tools": {"releaseSince": "v2.4.0"}}
    # agentmeister pr --json: открытые PR ledger-api. Один ответ и для ветки вкладки, и для экрана проекта
    def pr(number, title, branch, state, checks, draft=False):
        url = f"https://github.com/example/ledger-api/pull/{number}"
        return {"number": number, "title": title, "url": url, "branch": branch, "base": "main", "draft": draft,
                "commit": f"{number:040x}", "state": state, "ended": 0,
                "checks": [{"name": name, "workflow": flow, "state": st, "log": st == "fail",
                            "link": f"https://github.com/example/ledger-api/actions/runs/{number}/job/{i}"}
                           for i, (name, flow, st) in enumerate(checks)]}
    pulls = {"state": "ok", "repo": "example/ledger-api", "error": "", "pulls": [
        pr(41, "webhooks: retry 5xx and timeouts with backoff", "webhook-retries", "failed",
           [("unit tests (node 24)", "CI", "fail"), ("integration (postgres 17)", "CI", "pending"), ("lint", "CI", "pass"),
            ("typecheck", "CI", "pass"), ("CodeQL", "Security", "pass"), ("publish preview", "Deploy", "skip")]),
        pr(39, "api: 429 with Retry-After for bursts", "rate-limit-headers", "running",
           [("unit tests (node 24)", "CI", "pending"), ("lint", "CI", "pass"), ("typecheck", "CI", "pass")]),
        pr(36, "docs: how reconciliation works", "docs-reconciliation", "passed", [("lint", "CI", "pass")], draft=True)]}
    # parallel list --all --json: копии проекта, сделанные по-разному
    def tree(path, branch, size, ago, builds=(), dirty=0, unmerged=0, **more):
        return {"path": path, "branch": branch, "head": "4f1c2a9e", "main": False, "task": False, "base": "main", "unmerged": unmerged,
                "lost": 0, "dirty": dirty, "changed": NOW - ago, "sessions": [], "keep": False, "locked": None, "missing": False,
                "offline": False, "submodules": False, "nested": 0, "bare": False, "size": size,
                "build": [{"path": p, "size": n} for p, n in builds], **more}
    trees = {"root": D + "/ledger-api", "worktrees": [
        tree(D + "/ledger-api", "webhook-retries", 1_900_000_000, 120, [("node_modules", 1_400_000_000), ("dist", 60_000_000)], 3, 2, main=True),
        tree(D + "/ledger-api/.worktrees/rate-limit-headers", "rate-limit-headers", 1_500_000_000, 900, [("node_modules", 1_400_000_000)], 0, 2,
             task=True, sessions=[t("Return Retry-After on 429", "Отдавать Retry-After при 429")]),
        tree(D + "/ledger-api/.claude/worktrees/csv-export", "worktree-csv-export", 1_600_000_000, 9 * 86400,
             [("node_modules", 1_400_000_000), ("dist", 80_000_000)]),
        tree(H + "/.codex/worktrees/7c1e/ledger-api", "codex/fix-ledger-locks", 210_000_000, 4 * 86400, [("dist", 60_000_000)], 5, 1),
        tree(D + "/ledger-api-build", None, 1_700_000_000, 6 * 3600, [("node_modules", 1_400_000_000)], keep=True)]}
    notes = [(NOW - 8 * 60, "ledger-api", "Heads up", 1,
              t("The new retry test waits for real seconds between tries, so the suite gets slower with every retry case.",
                "Новый тест повторов ждет настоящие секунды между попытками, и с каждым таким случаем набор тестов идет дольше.")),
             (NOW - 25 * 60, "ledger-api", "Heads up", 1,
              t("The retry loop resends webhooks with the same idempotency key, so a partner that ignores the key "
                "will book the payment twice.",
                "Цикл повторов шлет вебхук с тем же ключом идемпотентности, и партнер, который ключ не проверяет, "
                "проведет платеж дважды.")),
             (NOW - 3 * 3600, "atlas-web", "You should know", 1,
              t("Dark mode reads the theme from a cookie that the CDN caches for an hour, so some users will see "
                "the old theme after switching.",
                "Темная тема читается из cookie, которую CDN кэширует на час, и часть пользователей после "
                "переключения увидит старую тему.")),
             (NOW - 26 * 3600, "infra", "Heads up", 2,
              t("The Postgres 17 plan drops the old replica before the new one has caught up, so reads go to the "
                "primary for a while.",
                "План Postgres 17 удаляет старую реплику раньше, чем новая ее догонит, и какое-то время чтение "
                "идет в основную базу.")),
             (None, None, None, 1, t("The force push guard is off for this project, so a rebase can overwrite main.",
                                    "Защита от force push в этом проекте выключена, rebase может переписать main."))]
    headsup = {"path": H + "/.local/state/mnrh/headsup.jsonl", "plugin": True, "max": 500, "entries": [
        {"ts": ts, "headline": text, "project": proj, "cwd": f"{D}/{proj}" if proj else None,
         "session": session(1, "", "", "", 0, 0)["id"] if proj == "ledger-api" else None,
         "tag": tag, "times": times} for ts, proj, tag, times, text in notes]}
    # у самой новой заметки нажимали Learn more: хук сохранил пояснение с карточки
    headsup["entries"][0]["detail"] = t(
        "**Retry tests sleep for real**\n- Each retry case waits 0.5, 1, 2 and 4 seconds, so five cases add about 40 seconds.\n"
        "- A fake timer (`vi.useFakeTimers`) keeps the same checks and runs them instantly.",
        "**Тесты повторов спят по-настоящему**\n- Каждый случай ждет 0,5, 1, 2 и 4 секунды, пять случаев добавляют около 40 секунд.\n"
        "- Поддельный таймер (`vi.useFakeTimers`) оставит те же проверки и пройдет мгновенно.")
    # диагностика: одно замечание с "Исправить" в группе Mac, остальные группы в порядке и свернуты
    rows = [("install", "ok", t("agentmeister 1.32.1", "agentmeister 1.32.1")),
            ("install", "ok", "Claude Code 2.1.326"),
            ("commands", "ok", t("commands /restart, /forget and 11 more in place", "команды /restart, /forget и еще 11 на месте")),
            ("settings", "ok", t("Claude Code hooks in place", "хуки Claude Code на месте")),
            ("settings", "ok", t("transcripts kept for 365 days", "переписки хранятся 365 дней")),
            ("statusline", "ok", t("Promptsill status line", "строка состояния Promptsill")),
            ("mcp", "ok", t("MCP server agentmeister responding, 22 tools", "MCP-сервер agentmeister отвечает, 22 инструмента")),
            ("iterm", "ok", t("iTerm2 status: it2 handle-agent-hook", "статус iTerm2: it2 handle-agent-hook")),
            ("restart", "ok", t("restart hook in ~/.zshrc", "хук перезапуска в ~/.zshrc")),
            ("codex", "ok", "Codex 0.172.0"),
            ("codex", "ok", t("Codex MCP responding, 6 tools", "Codex MCP отвечает, 6 инструментов")),
            ("codex", "off", t("Codex translate is off", "Codex translate выключен")),
            ("codex", "ok", t("Codex humanize, 3 of 3 hooks trusted", "Codex humanize, доверенных хуков 3 из 3")),
            ("agy", "ok", "Antigravity CLI 1.5.20"),
            ("agy", "ok", t("Signed in to Antigravity", "Вход в Antigravity выполнен")),
            ("agy", "ok", t("Antigravity humanize, hook installed", "Antigravity humanize, хук стоит")),
            ("agy", "ok", t("The agentmeister MCP in Antigravity responds, 6 tools", "MCP agentmeister в Antigravity отвечает, инструментов 6")),
            ("ori", "ok", "Ori 0.18.5"),
            ("ori", "ok", t("Signed in to OpenRouter", "Вход в OpenRouter выполнен")),
            ("ori", "ok", t("The agentmeister MCP in Ori Code responds, 6 tools", "MCP agentmeister в Ori Code отвечает, инструментов 6")),
            ("proxy", "ok", t("proxy configured (test the exit: agentmeister proxy test)", "прокси настроен (проверить выход: agentmeister proxy test)")),
            ("notify", "ok", t("notifications: ~/Library/Application Support/Agentmeister/agentmeister Notify.app",
                               "уведомления: ~/Library/Application Support/Agentmeister/agentmeister Notify.app")),
            ("lid", "warn", t("lid: closing the lid puts the Mac to sleep even in caffeinate sessions (agentmeister lid setup)",
                              "крышка: закрытая крышка усыпит Mac и в caffeinate-сессии (agentmeister lid setup)")),
            ("modes", "ok", t("modes: humanize on, translate off, guard off, notify on, buildlog on, lid on",
                              "режимы: humanize вкл, translate выкл, guard выкл, notify вкл, buildlog вкл, lid вкл"))]
    doctor = {"rows": [{"check": c, "level": lv, "text": text, "fix": ["lid", "setup", "--gui"] if c == "lid" else []}
                       for c, lv, text in rows]}
    # раздел "Правила и скиллы": одна папка на двоих, разошедшиеся копии, сломанная ссылка и скиллы одного агента
    def skill(name, state, agents, description, problems=(), **more):
        homes = {"claude": H + "/.claude/skills/", "codex": H + "/.agents/skills/"}
        return {"name": name, "state": state, "description": description, "problems": list(problems), "weight": 0,
                "agents": {a: {"path": homes[a] + name, "real": homes[a] + name, "link": state == "ok", "broken": state == "broken"}
                           for a in agents}, **more}
    both = ("claude", "codex")
    skills = {"skills": [
        skill("code-review", "ok", both, t("Review the diff before a commit", "Проверить изменения перед коммитом")),
        skill("deploy-checklist", "differs", both, t("Steps before a deploy", "Шаги перед выкладкой"),
              differs=["SKILL.md", "check.sh"], newer="claude"),
        skill("figma-tokens", "single", ("codex",), t("Colors and type from Figma", "Цвета и шрифты из Figma")),
        skill("git-pr", "ok", both, t("Branch, PR and merge", "Ветка, PR и слияние")),
        skill("old-lint", "broken", ("codex",), "", [t("the link leads nowhere", "ссылка никуда не ведет")]),
        skill("release-notes", "ok", both, t("What's new for a release", "Что нового в выпуске")),
        skill("sql-migrations", "copies", both, t("Safe Postgres migrations", "Безопасные миграции Postgres"))],
        "rules": {"claude": {"path": H + "/.claude/CLAUDE.md", "real": H + "/rules/RULES.md", "bytes": 3480},
                  "codex": {"path": H + "/.codex/AGENTS.md", "real": H + "/rules/RULES.md", "bytes": 3480}},
        "load": {"claude": 4210, "codex": 5120}, "shared": True}
    # sessions clean --json для листа "Очистить лишние"
    clean = {"empty": [{"id": f"{i:08x}-0000-4000-8000-000000000000", "title": t(f"api · {i + 2} Nov, 1 prompt", f"api · {i + 2} нояб, 1 запрос"),
                        "size": 150_000} for i in range(14)],
             "broken": [{"path": "~/.claude/projects/-Users-me-Developer-app/4f1c9a2e.jsonl", "target": "/Volumes/Work/app/4f1c9a2e.jsonl"},
                        {"path": "~/.claude/projects/-Users-me-Developer-old/a90e11b3.jsonl", "target": "~/old/a90e11b3.jsonl"},
                        {"path": "~/.claude/projects/-Users-me-tmp/77b2c4d0.jsonl", "target": "/tmp/77b2c4d0.jsonl"}],
             "orphans": [{"home": "~/Developer/prototype", "sessions": 9, "size": 31_000_000, "memory": True, "open": False},
                         {"home": "~/Developer/hackathon", "sessions": 4, "size": 17_000_000, "memory": False, "open": False}],
             "misnamed": [{"home": "~/Developer/orbit-ios", "sessions": 3, "size": 2_400_000, "memory": False, "open": False,
                           "merge": True}],
             "away": ["/Volumes/Work/app"], "unknown": 2}
    # app-state search для палитры и библиотеки: один ответ на любой запрос, снимать с запросом timeout
    hit = lambda at, role, ago, text: {"at": at, "role": role, "time": NOW - ago, "snippet": text}
    search = {"query": "timeout", "exact": True, "scanned": 7, "results": [
        {"id": session(5, "infra", "", "", 0, 0)["id"], "title": t("Postgres 17 upgrade plan", "План перехода на Postgres 17"),
         "home": f"{D}/infra", "last": NOW - 2 * 86400, "count": 2, "size": 900_000,
         "hits": [hit(12, "claude", 2 * 86400, t("pg_upgrade --link hit the 30 s statement timeout on the replica",
                                                 "pg_upgrade --link уперся в statement timeout 30 с на реплике"))]},
        {"id": session(6, "orbit-ios", "", "", 0, 0)["id"], "title": t("Widget for upcoming launches", "Виджет ближайших запусков"),
         "home": f"{D}/orbit-ios", "last": NOW - 5 * 86400, "count": 1, "size": 7_200_000,
         "hits": [hit(4, "user", 5 * 86400, t("the timeline provider gets a 5 s timeout, keep the request short",
                                              "у timeline provider таймаут 5 с, запрос должен быть коротким"))]}]}
    shown = state["sessions"][1]
    read = {"id": shown["id"], "title": shown["title"], "home": shown["cwd"], "total": 4, "first": NOW - 5 * 3600, "last": shown["mtime"],
            "error": None, "messages": [
                {"at": 1, "role": "user", "time": NOW - 5 * 3600, "text": t("Reject a repeated POST /transfers with the same key",
                                                                         "Отклоняй повторный POST /transfers с тем же ключом")},
                {"at": 2, "role": "assistant", "time": NOW - 5 * 3600 + 90, "text": t("The key is stored with the transfer. A repeat with the same body gets the first answer, a different body gets 409.",
                                                                                     "Ключ хранится вместе с переводом. Повтор с тем же телом получает первый ответ, с другим телом 409.")},
                {"at": 3, "role": "user", "time": NOW - 4 * 3600, "text": t("Delete keys older than a day", "Удаляй ключи старше суток")},
                {"at": 4, "role": "assistant", "time": shown["mtime"], "text": t("An hourly job removes them. All 23 tests pass.",
                                                                                "Их убирает задача раз в час. Все 23 теста проходят.")}]}
    usage, traffic, limits = usage_demo()
    for name, data in (("app-state.json", state), ("host-runs.json", host_runs()), ("app-state-settings.json", settings), ("tabs.json", tabs),
                       ("tabs-busy.json", busy),
                       ("app-state-search.json", search), ("app-state-usage.json", usage),
                       ("app-state-traffic.json", traffic), ("app-state-claude-limits.json", limits),
                       ("app-state-project.json", project), ("pr.json", pulls), ("app-state-headsup.json", headsup),
                       ("app-state-doctor.json", doctor), ("app-state-skills.json", skills), ("sessions-clean.json", clean), ("app-state-read.json", read),
                       ("parallel-list.json", trees)):
        with open(os.path.join(out, name), "w") as f:
            json.dump(data, f, indent=1, ensure_ascii=False)
    folder = os.path.join(out, "diffs")
    os.makedirs(folder, exist_ok=True)
    for path, text in diffs().items():
        with open(os.path.join(folder, path.replace("/", "-") + ".diff"), "w") as f:
            f.write(text)
    for theme in PALETTES:
        use(theme)
        for name, text in screens().items():
            if theme == "light":
                name = name.replace(".txt", "-light.txt")
            with open(os.path.join(out, name), "w") as f:
                # у агента курсор стоит в поле ввода, а не под строкой состояния: прячем курсор терминала
                f.write(text if name.startswith("terminal") else text + E + "?25l")



def hunk(start, section, body):
    """Кусок диффа: числа в заголовке считаются по строкам. start это первая строка в старом и новом файле."""
    lines = body.strip("\n").split("\n")
    lines = [line or " " for line in lines]
    old, new = (sum(line[0] in signs for line in lines) for signs in (" -", " +"))
    return f"@@ -{start[0]},{old} +{start[1]},{new} @@ {section}".rstrip() + "\n" + "\n".join(lines) + "\n"


def diffs():
    """Диффы для сцен changes. Числа строк те же, что в списке файлов (Demo.changes)."""
    retry = hunk((1, 1), "", """
 import { deliver } from "./deliver";
 import { log } from "../log";
+import { backoff } from "../lib/backoff";
 import type { Webhook } from "./types";

-const DELAYS = [1000, 5000, 30000];
-
-function sleep(ms: number) {
-  return new Promise((resolve) => setTimeout(resolve, ms));
-}
+const POLICY = { attempts: 5, base: 500, max: 60_000 };

 /** Sends a webhook until the partner answers 2xx. */
 export async function retry(hook: Webhook) {
-  let attempt = 0;
-  while (true) {
-    try {
-      const res = await deliver(hook);
-      if (res.status < 300) {
-        return res;
-      }
-      if (res.status === 429) {
-        await sleep(60_000);
-        continue;
-      }
-      if (res.status < 500) {
-        throw new Error(`rejected: ${res.status}`);
-      }
-    } catch (e) {
-      log.warn("webhook failed", e);
-    }
-    if (attempt >= DELAYS.length) {
-      log.error("webhook dropped", hook.id);
-      return null;
-    }
-    await sleep(DELAYS[attempt]);
-    attempt += 1;
-  }
+  return backoff(() => deliver(hook), {
+    ...POLICY,
+    retryable: (e) => e.status >= 500 || e.timeout,
+  });
 }
""") + hunk((58, 34), "export async function drain(queue: Queue)", """
   for (const hook of queue.pending()) {
-    const res = await retry(hook);
-    if (res === null) {
+    if (!(await retry(hook))) {
       queue.park(hook);
     }
   }
""")
    rows = "".join(f"""
+  {name}: {{
+    timeout: {timeout},
+    signature: "{sign}",
+    idempotent: {flag},
+  }},""" for name, timeout, sign, flag in [
        ("acme", 5000, "hmac-sha256", "true"), ("borealis", 8000, "hmac-sha256", "true"), ("cargo", 5000, "ed25519", "true"),
        ("delta", 12000, "hmac-sha256", "false"), ("everest", 5000, "ed25519", "true"), ("foxtrot", 5000, "hmac-sha256", "true"),
        ("granite", 9000, "hmac-sha512", "true"), ("harbor", 5000, "ed25519", "false"), ("indigo", 7000, "hmac-sha256", "true"),
        ("juniper", 5000, "hmac-sha256", "true"), ("kestrel", 5000, "ed25519", "true"), ("lumen", 15000, "hmac-sha512", "false"),
        ("meridian", 5000, "hmac-sha256", "true"), ("nimbus", 6000, "ed25519", "true"), ("orchid", 5000, "hmac-sha256", "true"),
        ("pioneer", 5000, "hmac-sha256", "true"), ("quartz", 8000, "ed25519", "true"), ("ripple", 5000, "hmac-sha256", "true")])
    deliver = hunk((3, 3), "", """
 import type { Webhook } from "./types";

+/** What each partner accepts. */
+const PARTNERS: Record<string, Partner> = {""" + rows + """
+};
+
 export async function deliver(hook: Webhook) {
-  const res = await fetch(hook.url, { method: "POST", body: hook.body });
+  const partner = PARTNERS[hook.partner];
+  return fetch(hook.url, {
+    method: "POST",
+    body: hook.body,
+    signal: AbortSignal.timeout(partner.timeout),
+  });
-  return res;
 }
""")
    doc = t("""# Webhook retries

A webhook goes out again when the partner answers 5xx or
doesn't answer in time. 4xx means the request is wrong,
and it isn't repeated.

## Pauses

The first retry waits half a second, then the pause
doubles up to a minute. There are five attempts.

## After the last attempt

The webhook is parked. The `drain` job tries parked
webhooks once an hour.

## Idempotency

Every attempt carries the same key, so a partner that
checks it never books a payment twice.

## Partners

Timeouts and signatures are in `deliver.ts`.
""", """# Повторы вебхуков

Вебхук уходит еще раз, если партнер ответил 5xx или не
ответил вовремя. 4xx значит, что ошибка в самом запросе,
и его не повторяем.

## Паузы

Первый повтор ждет полсекунды, дальше пауза удваивается
до минуты. Попыток пять.

## После последней попытки

Вебхук откладывается. Задача `drain` пробует отложенные
раз в час.

## Идемпотентность

У каждой попытки один ключ, поэтому партнер, который его
проверяет, не проведет платеж дважды.

## Партнеры

Таймауты и подписи лежат в `deliver.ts`.
""")
    found = {"src/webhooks/retry.ts": retry, "src/webhooks/deliver.ts": deliver,
             "docs/retries.md": hunk((0, 1), "", "\n".join("+" + line for line in doc.strip("\n").split("\n")))}
    for path, want in (("src/webhooks/retry.ts", (7, 31)), ("src/webhooks/deliver.ts", (100, 2)), ("docs/retries.md", (24, 0))):
        lines = found[path].split("\n")
        got = tuple(sum(line.startswith(sign) for line in lines) for sign in "+-")
        assert got == want, f"{path}: {got}, а в Demo.changes {want}"
    return found


def host_runs():
    """Запуски команд host-run (HostRuns.demoRuns): новые первыми, время в секундах назад от показа."""
    commands = {name: (cwd, run.split()) for name, cwd, run in HOST_RUN}

    def run(name, start, end, code, log, session=False):
        cwd, argv = commands[name]
        return {"record": {"id": f"{int(NOW) * 1000 + start * 1000:013d}-0000000{len(log) % 10}", "name": name, "cwd": cwd, "run": argv,
                           "session": session, "start": start, "end": end, "code": code}, "log": "\n".join(log) + "\n"}

    layers = ["#8 [4/6] RUN npm ci --omit=dev", "#8 6.214 added 212 packages in 6s", "#8 DONE 6.9s", "#9 [5/6] COPY src ./src",
              "#9 DONE 0.1s", "#10 [6/6] RUN npm run build", "#10 1.022 > ledger-api@2.5.0 build", "#10 1.022 > tsc -p tsconfig.build.json"]
    e2e = ["> ledger-api@2.5.0 test:e2e", "> vitest run --config vitest.e2e.ts", "", " RUN  v3.2.4 ~/Developer/ledger-api", "",
           " ✓ e2e/transfers.test.ts (9 tests) 4120ms", " ✓ e2e/idempotency.test.ts (5 tests) 2310ms",
           " ❯ e2e/webhooks.test.ts (6 tests | 1 failed) 31044ms", "   ✓ delivers a signed payload", "   ✓ retries a 503",
           "   × gives up after five tries", "", " FAIL  e2e/webhooks.test.ts > gives up after five tries",
           "AssertionError: expected 6 to be 5", " ❯ e2e/webhooks.test.ts:88:28", "", " Test Files  1 failed | 2 passed (3)",
           "      Tests  1 failed | 19 passed (20)", "   Duration  38.02s"]
    return [run("ledger-api-image", -132, None, None, layers, session=True),
            run("ledger-api-e2e", -22 * 60, -21 * 60 - 20, 1, e2e),
            run("ledger-api-deploy", -5 * 3600, -5 * 3600 + 96, 0,
                ["==> Building image", "==> Pushing image done", "✓ Machine e286 updated", "Visit your newly deployed app"]),
            run("ledger-api-e2e", -26 * 3600, -26 * 3600 + 41, 0, e2e[:7] + ["", " Test Files  3 passed (3)"])]


def usage_demo():
    """Раздел "Статистика" (сцена settings-usage): неделя работы по проектам, трафик маршрутов и недельные лимиты."""
    names = ["ledger-api", "orbit-ios", "infra", "web-console", "notes"]
    share = [0.42, 0.27, 0.15, 0.1, 0.06]
    hours = [5.5, 7.2, 3.1, 0.8, 6.4, 8.9, 4.7]
    daily = []
    for i, h in enumerate(hours):
        day = time.strftime("%Y-%m-%d", time.localtime(NOW - (len(hours) - 1 - i) * 86400))
        # доли проектов по дням немного гуляют, чтобы столбики не были одинаковыми
        split = {n: round(h * 3600 * s * (1 + 0.3 * ((i + k) % 3 - 1)), 0) for k, (n, s) in enumerate(zip(names, share))}
        daily.append({"day": day, "active": sum(split.values()), "projects": split})
    active = sum(d["active"] for d in daily)
    projects = [{"name": n, "home": f"{D}/{n}", "sessions": [9, 6, 4, 3, 2][k], "active": round(active * s),
                 "tokens": [int(900_000 * s), int(4_200_000 * s), int(610_000_000 * s), int(21_000_000 * s), int(5400 * s)]}
                for k, (n, s) in enumerate(zip(names, share))]
    total = [sum(p["tokens"][i] for p in projects) for i in range(5)]
    heavy = [{"id": session(k, n, "", "", 0, 0)["id"], "agent": "claude", "cwd": f"{D}/{n}", "title": title, "project": n,
              "active": a, "last": NOW - ago, "total": tot, "output": out, "work": work}
             for k, (n, title, a, ago, tot, out, work) in enumerate([
                 ("ledger-api", t("Ledger reconciliation rewrite", "Переписать сверку ledger"), 5.2 * 3600, 86400, 312_000_000, 1_100_000, 9_400_000),
                 ("orbit-ios", t("Widget for upcoming launches", "Виджет ближайших запусков"), 3.4 * 3600, 2 * 86400, 188_000_000, 760_000, 6_100_000),
                 ("infra", t("Postgres 17 upgrade plan", "План перехода на Postgres 17"), 2.1 * 3600, 3 * 86400, 97_000_000, 420_000, 3_300_000),
                 ("web-console", t("Billing page redesign", "Новая страница оплаты"), 1.3 * 3600, 4 * 86400, 51_000_000, 230_000, 1_900_000)])]
    models = [{"name": "claude-opus-5-5", "agent": "claude", "sessions": 19,
               "tokens": [int(x * 0.8) for x in total]},
              {"name": "claude-sonnet-5-5", "agent": "claude", "sessions": 3, "tokens": [int(x * 0.12) for x in total]},
              {"name": "gpt-6.2", "agent": "codex", "sessions": 2, "tokens": [int(x * 0.08) for x in total]}]
    usage = {"days": 7, "since": NOW - 6 * 86400, "sessions": 24, "active": active, "requests": total[4],
             "tokens": total[:4], "projects": projects, "models": models, "heavy": heavy, "daily": daily}
    traffic = [{"id": "proxy:main", "name": "proxy main", "received": 1_840_000_000, "sent": 96_000_000,
                "month": 6_200_000_000, "limit": 20_000_000_000},
               {"id": "direct", "name": "direct", "received": 310_000_000, "sent": 21_000_000, "month": 900_000_000, "limit": 0},
               {"id": "proxy:backup", "name": "proxy backup", "received": 0, "sent": 0, "month": 0, "limit": 0},
               {"id": "proxy:work", "name": "proxy work", "received": 0, "sent": 0, "month": 0, "limit": 0}]
    limits = {"seven_day": {"used_percentage": 64, "resets_at": NOW + 2.6 * 86400},
              "seven_day_fable": {"used_percentage": 23, "resets_at": NOW + 2.6 * 86400}, "fetched_at": NOW - 1800}
    return usage, traffic, limits


def main():
    global LANG
    for LANG, out in (("en", OUT), ("ru", os.path.join(OUT, "ru"))):
        build(out)


if __name__ == "__main__":
    main()
