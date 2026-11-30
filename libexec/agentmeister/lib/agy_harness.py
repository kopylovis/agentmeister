import os
import shutil
import sys

from harness_launch import exec_session, launch_args, project_directory
from mnrhlib import tr


def main(argv):
    try:
        args, forwarded = launch_args(argv, harness="agy",
                                     description=tr("Запуск Antigravity CLI в папке проекта.",
                                                    "Launch Antigravity CLI in a project folder."))
        agy = shutil.which("agy")
        if not agy:
            print(tr("Команда agy не найдена. Установи Antigravity CLI.",
                     "The agy command is missing. Install Antigravity CLI."), file=sys.stderr)
            return 1
        cwd = project_directory(args.project) if args.project else os.getcwd()
        exec_session([agy, *forwarded], cwd, args.mode, args.net or "direct", sandbox=False)
    except (OSError, ValueError) as error:
        print(error, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
