"""Снимки экрана для README из демо: python3 docs/screenshots/shoot.py [--theme dark|light|both]
[--lang en|ru|both] [--out папка] [сцена ...]. Без сцен снимаются README_SCENES, без --theme и --lang обе темы
и оба языка. Русские снимки ложатся в подпапку ru.
Сначала собрать приложение (swift build в app/ или host-run agentmeister-app-build) и данные (make_demo.py,
draw_icons.py), поставить pngquant (brew install pngquant). Скрипт запускает отладочную сборку с --demo для
каждой сцены, снимает ее окно по pid процесса (настоящее приложение рядом не мешает) и кладет <сцена>-<тема>.png
в docs/screenshots или в --out."""
import argparse
import json
import os
import signal
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
APP = os.path.join(ROOT, "app", ".build", "out", "Products", "Debug", "Agentmeister")
# сцена: (что снимать, через сколько секунд)
SCENES = {"main": ("main", 7), "subtasks": ("main", 8), "new-session": ("sheet", 8), "new-session-ori": ("sheet", 8), "new-session-files": ("sheet", 8), "new-session-resume": ("sheet", 8), "new-session-parallel": ("sheet", 8), "new-session-terminal": ("sheet", 8), "settings-agents-agy": ("settings", 9), "new-tab": ("sheet", 8), "remote-qr": ("main", 9), "remote-choice": ("main", 9), "settings-remote": ("settings", 9), "settings-remote-keys": ("settings", 10), "settings-remote-key-new": ("sheet", 10), "settings-remote-key-issued": ("sheet", 10), "settings-remote-key-limits": ("sheet", 10), "settings-remote-details": ("settings", 10), "settings-remote-rename": ("sheet", 10), "remote-mac": ("main", 9), "remote-mac-question": ("main", 9), "remote-mac-composer": ("main", 9), "remote-mac-draft": ("main", 9), "remote-mac-translate": ("main", 9), "remote-mac-browser": ("sheet", 9), "remote-mac-transcript": ("main", 9), "remote-mac-slash": ("main", 9), "remote-mac-limits": ("main", 9), "remote-mac-narrow": ("main", 9), "remote-mac-notes": ("sheet", 9), "remote-mac-palette": ("sheet", 9), "remote-mac-find": ("main", 9), "remote-mac-prompts": ("main", 9), "remote-mac-offline": ("main", 9), "remote-mac-connecting": ("main", 9), "remote-mac-silent": ("main", 9), "remote-mac-no-relay": ("main", 9), "remote-mac-locked": ("main", 9), "remote-mac-rail": ("main", 9), "remote-mac-return": ("main", 11), "remote-mac-alert": ("main", 9), "remote-mac-subtask": ("sheet", 9), "remote-mac-project": ("main", 9), "remote-mac-parallel": ("sheet", 9), "remote-mac-search": ("sheet", 9), "remote-mac-pair": ("sheet", 9), "remote-mac-new": ("sheet", 9), "remote-mac-new-direct": ("sheet", 9), "remote-mac-new-resume": ("sheet", 9), "remote-mac-move": ("main", 9), "remote-pair": ("sheet", 9), "remote-pair-mac": ("sheet", 9), "remote-pair-confirm": ("sheet", 9), "palette": ("sheet", 8), "new-browser": ("sheet", 8), "link-place": ("sheet", 8), "sign-in": ("sheet", 8), "browser-start": ("settings", 9), "browser-tabs": ("settings", 9), "project": ("main", 8), "settings": ("settings", 9),
          "settings-modes": ("settings", 9), "settings-notify": ("settings", 9), "settings-general": ("settings", 9), "settings-buildlog": ("settings", 9), "settings-lid": ("settings", 9), "settings-humanize": ("settings", 9), "settings-guard": ("settings", 9), "onboarding-proxy": ("main", 9), "onboarding-agents": ("main", 9), "onboarding-agents-new": ("main", 9), "onboarding-proxy-new": ("main", 9), "onboarding-signin": ("main", 9), "onboarding-permissions": ("main", 9), "settings-setup-steps": ("settings", 9), "settings-terminal": ("settings", 9), "settings-terminal-lower": ("settings", 10), "settings-theme-editor": ("sheet", 10), "settings-agents": ("settings", 9), "settings-skills": ("settings", 9), "settings-search": ("settings", 9), "waiting-list": ("main", 9), "context-menu": ("main", 9), "whats-new": ("sheet", 9), "whats-new-all": ("sheet", 9), "settings-agents-progress": ("settings", 9), "settings-agents-codex": ("settings", 9), "theme-dracula": ("main", 8), "theme-solarized-light": ("main", 8), "remote-mac-alerts-only": ("main", 9), "remote-mac-answer": ("main", 9), "changes": ("settings", 10), "changes-narrow": ("settings", 10), "changes-review": ("settings", 10), "changes-review-narrow": ("settings", 10), "changes-review-running": ("settings", 10), "changes-review-sheet": ("sheet", 10), "waiting-rule": ("main", 9), "waiting-rule-narrow": ("main", 9), "pr-project": ("main", 9), "pr-checks": ("main", 9), "pr-checks-narrow": ("main", 9), "session-preview": ("main", 8), "subtasks-list": ("main", 8), "subtasks-flows": ("main", 8), "subtasks-flow-list": ("main", 10), "subtasks-flow-closed": ("main", 9), "subtasks-flow-narrow": ("main", 8), "remote-mac-flows": ("main", 11), "remote-mac-flow-narrow": ("main", 9), "turn-failed": ("main", 8), "turn-failed-narrow": ("main", 8), "turn-failed-error": ("main", 8), "turn-failed-login": ("main", 8), "waiting-failed": ("main", 8), "wakeups": ("main", 8), "wakeups-narrow": ("main", 8),
          "settings-notify-phone": ("settings", 10), "settings-notify-sound": ("settings", 10), "settings-notify-add": ("settings", 10), "rail": ("main", 8), "settings-proxy-lower": ("settings", 10), "settings-browser": ("settings", 9), "settings-browser-lower": ("settings", 10), "menubar": ("settings", 9), "menubar-remote": ("settings", 9), "menubar-remote-offline": ("settings", 9), "menubar-remote-locked": ("settings", 9), "about": ("settings", 8), "headsup": ("settings", 9),
          "inspector-scroll": ("main", 7), "settings-doctor": ("settings", 9), "settings-doctor-fixing": ("settings", 10), "settings-doctor-failed": ("settings", 10), "settings-doctor-fixed": ("settings", 10), "settings-usage": ("settings", 10), "settings-usage-lower": ("settings", 11),
          "command-running": ("settings", 10), "command-done": ("settings", 10), "command-failed": ("settings", 10),
          "proxy-change": ("settings", 10), "proxy-add": ("settings", 10), "proxy-edit": ("settings", 10),
          "sessions-clean": ("settings", 10), "agent-updates": ("sheet", 8), "agent-updates-progress": ("sheet", 8), "headsup-session": ("main", 9), "headsup-detail": ("main", 9),
          "telegram-token": ("settings", 10), "telegram-wait": ("settings", 10), "telegram-shared": ("settings", 10), "busy-folder": ("main", 8), "busy-folder-narrow": ("main", 8), "worktrees": ("main", 9), "worktrees-narrow": ("main", 9), "backlog-start": ("main", 9), "backlog-start-project": ("main", 9), "backlog-start-project-narrow": ("main", 9), "backlog-sheet": ("sheet", 9), "backlog-parallel": ("sheet", 9), "backlog-done": ("main", 9), "host-run": ("main", 9), "host-run-project": ("main", 9), "host-run-project-narrow": ("main", 9), "host-run-log": ("sheet", 9), "host-run-running": ("sheet", 9),
          "pinned-input": ("main", 9), "pinned-question": ("main", 9), "sleep": ("main", 9), "sleep-narrow": ("main", 9), "settings-sleep": ("settings", 10), "to-codex": ("sheet", 9)}
# сцены, которые показывает README
README_SCENES = ["subtasks", "palette", "new-session", "project", "headsup-session", "settings", "browser-start",
                 "settings-usage", "settings-remote", "settings-agents", "remote-mac"]
THEMES = ["dark", "light"]
# язык снимка: английские для README.md в docs/screenshots, русские для README.ru.md в docs/screenshots/ru
LOCALES = {"en": "en_US", "ru": "ru_RU"}
LIST_JS = r'''
ObjC.import('CoreGraphics');
function run(argv) {
  var ref = $.CGWindowListCopyWindowInfo($.kCGWindowListOptionOnScreenOnly | $.kCGWindowListExcludeDesktopElements, $.kCGNullWindowID);
  var list = ObjC.deepUnwrap(ObjC.castRefToObject(ref)) || [], out = [];
  for (var i = 0; i < list.length; i++) {
    var w = list[i];
    if (String(w.kCGWindowOwnerPID) !== argv[0] || !w.kCGWindowBounds) continue;
    out.push({id: w.kCGWindowNumber, layer: w.kCGWindowLayer, title: w.kCGWindowName || "",
              w: w.kCGWindowBounds.Width, h: w.kCGWindowBounds.Height});
  }
  return JSON.stringify(out);
}
'''


ACTIVATE_JS = "ObjC.import('AppKit'); function run(argv) { $.NSRunningApplication.runningApplicationWithProcessIdentifier(Number(argv[0])).activateWithOptions(1 << 1); }"


def windows(pid):
    r = subprocess.run(["osascript", "-l", "JavaScript", "-e", LIST_JS, str(pid)], capture_output=True, text=True)
    return [w for w in json.loads(r.stdout or "[]") if w["layer"] == 0 and w["w"] > 200]


def shoot(scene, theme, out_dir, lang="en"):
    kind, wait = SCENES[scene]
    # язык интерфейса и формат чисел из lang, какой бы язык ни стоял в системе. Тема и цвета терминала заданы
    # аргументами, а не настройками демо: снимок не зависит от того, что осталось от прошлых запусков
    args = [APP, "--demo", os.path.join(HERE, "demo"), "--scene", scene, "--demo-lang", lang,
            "-AppleLanguages", f"({lang})", "-AppleLocale", LOCALES[lang], "-appearance", theme,
            "-terminal.colors", "window"]
    if scene != "rail":
        # раскладка как у нового пользователя: боковая панель открыта, списки проектов и режимов развернуты
        args += ["-layout.sidebarCollapsed", "NO", "-layout.projectsOpen", "YES", "-layout.modesOpen", "YES",
                 "-layout.showInspector", "YES"]
    proc = subprocess.Popen(args,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        time.sleep(wait)
        # неактивное окно снялось бы с серыми кнопками и меньшей тенью
        subprocess.run(["osascript", "-l", "JavaScript", "-e", ACTIVATE_JS, str(proc.pid)], capture_output=True)
        time.sleep(1)
        ws = windows(proc.pid)
        main = next((w for w in ws if w["title"] == "Agentmeister Demo"), None)
        if kind == "main":
            target = main
        elif kind == "sheet":
            # лист у окна свой, без заголовка и меньше главного
            target = next((w for w in ws if w is not main and w["title"] == ""), None)
        else:
            target = next((w for w in ws if w is not main), None)
        if not target:
            sys.exit(f"{scene}: окно не нашлось среди {ws}")
        out = os.path.join(out_dir, f"{scene}-{theme}.png")
        lights = ["osascript", "-l", "JavaScript", os.path.join(HERE, "lights.js"), out]
        for attempt in range(6):
            subprocess.run(["screencapture", "-x", "-l", str(target["id"]), out], check=True)
            subprocess.run(["sips", "-Z", "2200", out], capture_output=True)
            # меньше цветных кнопок, чем должно быть: окно снялось неактивным, macOS не всегда отдает фокус, пока
            # человек работает в другом приложении. Под листом кнопка закрытия серая всегда. Пробуем еще раз
            colors = subprocess.run(lights + ["colors"], capture_output=True, text=True).stdout.strip()
            if colors == "3" or (kind == "sheet" and colors == "2"):
                break
            subprocess.run(["osascript", "-l", "JavaScript", "-e", ACTIVATE_JS, str(proc.pid)], capture_output=True)
            time.sleep(2)
        # git хранит каждую версию снимка, а PNG окна весит около мегабайта: с палитрой он меньше раза в четыре.
        subprocess.run(["pngquant", "--quality", "85-98", "--speed", "1", "--strip", "--skip-if-larger", "--force",
                        "--output", out, out])
        # у неактивного окна не только серые кнопки, но и тень меньше и выделение бледнее. Такой снимок не
        # перекрашиваем, а снимаем сцену заново
        active = colors == "3" or (kind == "sheet" and colors == "2")
        print(out if active else f"{out}: окно неактивно")
        return active
    finally:
        proc.send_signal(signal.SIGTERM)
        proc.wait(timeout=10)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--theme", choices=THEMES + ["both"], default="both")
    parser.add_argument("--lang", choices=list(LOCALES) + ["both"], default="both")
    parser.add_argument("--out", help="папка для снимков, по умолчанию docs/screenshots и docs/screenshots/ru")
    parser.add_argument("scenes", nargs="*", metavar="scene", help=", ".join(SCENES))
    opts = parser.parse_args()
    unknown = [name for name in opts.scenes if name not in SCENES]
    if unknown:
        parser.error(f"нет таких сцен: {', '.join(unknown)}")
    failed = []
    for lang in LOCALES if opts.lang == "both" else [opts.lang]:
        out = os.path.join(opts.out or HERE, "ru") if lang == "ru" else opts.out or HERE
        os.makedirs(out, exist_ok=True)
        for name in opts.scenes or README_SCENES:
            for theme in THEMES if opts.theme == "both" else [opts.theme]:
                # до трех запусков сцены, пока окно не снимется активным
                if not any(shoot(name, theme, out, lang) for _ in range(3)):
                    failed.append(os.path.join(out, f"{name}-{theme}.png"))
    if failed:
        sys.exit("сняты неактивными, переснять, когда мак свободен: " + ", ".join(failed))
