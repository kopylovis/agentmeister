import contextlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.dont_write_bytecode = True
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "libexec", "agentmeister", "lib"))
import channels  # noqa: E402
import notify  # noqa: E402
import pr_status as pr  # noqa: E402

# Поддельный gh: записывает вызов и папку, отвечает файлами list.json и log.txt, а с файлом fail падает с его текстом
FAKE_GH = r'''#!/usr/bin/env python3
import json, os, sys
state = os.environ["FAKE_GH_STATE"]
def read(name, default=""):
    try:
        with open(os.path.join(state, name), encoding="utf-8") as f:
            return f.read()
    except OSError:
        return default
with open(os.path.join(state, "calls.log"), "a") as f:
    f.write(json.dumps({"args": sys.argv[1:], "cwd": os.getcwd()}) + "\n")
# "fail" роняет любой вызов, "fail-run" только gh run
fail = read("fail") or read("fail-" + sys.argv[1])
if fail:
    code, _, text = fail.partition(" ")
    sys.stderr.write(text)
    sys.exit(int(code))
sys.stdout.reconfigure(encoding="utf-8")
if sys.argv[1:3] == ["pr", "list"]:
    sys.stdout.write(read("list.json", "[]"))
else:
    try:
        with open(os.path.join(state, "log.txt"), "rb") as f:
            sys.stdout.buffer.write(f.read())
    except OSError:
        pass
'''
NOW = 1_790_000_000
JOB = "https://github.com/acme/demo/actions/runs/11/job/22"


def at(ago):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(NOW - ago))


def run(name, result="SUCCESS", ago=300, took=60, workflow="CI", link=JOB, status="COMPLETED"):
    done = status == "COMPLETED"
    return {"__typename": "CheckRun", "name": name, "workflowName": workflow, "status": status,
            "conclusion": result if done else "", "startedAt": at(ago + took) if ago is not None else "0001-01-01T00:00:00Z",
            "completedAt": at(ago) if done else "0001-01-01T00:00:00Z", "detailsUrl": link}


def raw(number=41, checks=(), branch="feat/x", **more):
    return {"number": number, "title": "Retry webhooks", "url": f"https://github.com/acme/demo/pull/{number}",
            "headRefName": branch, "baseRefName": "main", "headRefOid": "a" * 40, "isDraft": False,
            "isCrossRepository": False, "headRepositoryOwner": {"login": "acme"}, "statusCheckRollup": list(checks), **more}


def sh(cwd, *args):
    return subprocess.run(["git", "-C", cwd, *args], capture_output=True, text=True, check=True).stdout.strip()


class Fixture(unittest.TestCase):
    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        bindir, self.state = os.path.join(self.tmp, "bin"), os.path.join(self.tmp, "state")
        for d in (bindir, self.state):
            os.makedirs(d)
        self.gh = os.path.join(bindir, "gh")
        with open(self.gh, "w") as f:
            f.write(FAKE_GH)
        os.chmod(self.gh, 0o755)
        empty = os.path.join(self.tmp, "gitconfig")
        open(empty, "w").close()
        env = mock.patch.dict(os.environ, {
            "PATH": bindir + os.pathsep + os.environ["PATH"], "FAKE_GH_STATE": self.state, "GIT_CONFIG_GLOBAL": empty,
            "GIT_CONFIG_NOSYSTEM": "1", "GH_CONFIG_DIR": os.path.join(self.tmp, "gh"), "AGENTMEISTER_LANG": "ru",
            "MNRH_PROJECTS": self.tmp})
        env.start()
        self.addCleanup(env.stop)
        for patch in (mock.patch.object(pr, "SEEN", os.path.join(self.tmp, "cache", "seen.json")),
                      mock.patch.object(pr, "start_delivery", side_effect=AssertionError("уведомление не ждали"))):
            patch.start()
            self.addCleanup(patch.stop)
        self.root = os.path.join(self.tmp, "demo")
        subprocess.run(["git", "init", "-q", "-b", "main", self.root], check=True)
        sh(self.root, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "one")
        sh(self.root, "remote", "add", "origin", "git@github.com:acme/demo.git")
        sh(self.root, "checkout", "-q", "-b", "feat/x")

    def pushed(self, remote="origin", branch="feat/x"):
        sh(self.root, "update-ref", f"refs/remotes/{remote}/{branch}", "HEAD")

    def put(self, name, text):
        with open(os.path.join(self.state, name), "w", encoding="utf-8") as f:
            f.write(text if isinstance(text, str) else json.dumps(text))

    def calls(self):
        try:
            with open(os.path.join(self.state, "calls.log")) as f:
                return [json.loads(x) for x in f]
        except OSError:
            return []

    def cli(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = pr.main(list(args))
        return code, out.getvalue()


class Ask(Fixture):
    def test_branch_is_one_request_from_a_neutral_folder(self):
        self.pushed()
        self.put("list.json", [raw(checks=[run("build"), run("lint", "FAILURE")])])
        code, text = self.cli(self.root, "--branch", "feat/x", "--json")
        found = json.loads(text)
        self.assertEqual((code, found["state"], found["repo"]), (0, "ok", "acme/demo"))
        self.assertEqual([(p["number"], p["state"]) for p in found["pulls"]], [(41, "failed")])
        self.assertEqual([(c["name"], c["state"], c["log"]) for c in found["pulls"][0]["checks"]],
                         [("lint", "fail", True), ("build", "pass", False)])
        call, = self.calls()
        self.assertEqual(call["cwd"], "/")
        self.assertIn("--head=feat/x", call["args"])
        self.assertEqual(call["args"][call["args"].index("-R") + 1], "acme/demo")

    def test_unpushed_branch_asks_nobody(self):
        self.assertEqual(pr.ask(self.root, "feat/x")["state"], "unpushed")
        self.assertEqual(self.calls(), [])

    def test_same_branch_name_in_a_fork_is_not_ours(self):
        self.pushed()
        self.put("list.json", [raw(7, isCrossRepository=True, headRepositoryOwner={"login": "stranger"}), raw(41)])
        self.assertEqual([p["number"] for p in pr.ask(self.root, "feat/x")["pulls"]], [41])

    def test_own_fork_looks_in_upstream(self):
        sh(self.root, "remote", "add", "upstream", "https://github.com/big/demo.git")
        self.pushed()
        self.put("list.json", [raw(7, isCrossRepository=True, headRepositoryOwner={"login": "stranger"}),
                               raw(8, isCrossRepository=True, headRepositoryOwner={"login": "Acme"})])
        found = pr.ask(self.root, "feat/x")
        self.assertEqual((found["repo"], [p["number"] for p in found["pulls"]]), ("big/demo", [8]))
        sh(self.root, "config", "remote.origin.gh-resolved", "base")
        self.assertEqual(pr.source(self.root, "feat/x")[0], "acme/demo")

    def test_unknown_server_gets_nothing(self):
        self.pushed()
        sh(self.root, "remote", "set-url", "origin", "https://git.example.com/acme/demo.git")
        self.assertEqual(pr.ask(self.root, "feat/x")["state"], "no_repo")
        self.assertEqual(self.calls(), [])
        os.makedirs(os.environ["GH_CONFIG_DIR"])
        with open(os.path.join(os.environ["GH_CONFIG_DIR"], "hosts.yml"), "w") as f:
            f.write("github.com:\n    user: a\ngit.example.com:\n    user: a\n")
        self.assertEqual(pr.ask(self.root, "feat/x")["state"], "ok")
        self.assertIn("git.example.com/acme/demo", self.calls()[0]["args"])

    def test_no_gh_no_login_and_errors_are_told_apart(self):
        self.pushed()
        self.put("fail", "4 To get started with GitHub CLI, please run:  gh auth login")
        self.assertEqual(pr.ask(self.root)["state"], "no_auth")
        self.put("fail", "1 API rate limit exceeded\x1b[31m")
        found = pr.ask(self.root)
        self.assertEqual((found["state"], found["error"]), ("error", "API rate limit exceeded"))
        self.put("fail", "")
        self.put("list.json", "<html>")
        self.assertEqual(pr.ask(self.root)["state"], "error")
        code, text = self.cli(self.root)
        self.assertEqual(code, 1)
        self.assertIn("Не понял", text)
        with mock.patch.object(pr.shutil, "which", return_value=None):
            code, text = self.cli(self.root, "--json")
        self.assertEqual((code, json.loads(text)["state"]), (0, "no_gh"))

    def test_broken_git_config_is_an_error_not_a_crash(self):
        with open(os.path.join(self.root, ".git", "config"), "ab") as f:
            f.write(b'[branch "bad\xff"]\n\tremote = origin\n')
        code, text = self.cli(self.root, "--json")
        self.assertEqual((code, json.loads(text)["state"]), (0, "error"))

    def test_folder_without_git_and_unknown_project(self):
        plain = os.path.join(self.tmp, "plain")
        os.makedirs(plain)
        self.assertEqual(json.loads(self.cli(plain, "--json")[1])["state"], "no_repo")
        self.assertEqual(json.loads(self.cli("nothing", "--json")[1])["state"], "no_repo")
        self.assertEqual(self.calls(), [])

    def test_list_for_people(self):
        self.put("list.json", [raw(checks=[run("lint", "FAILURE"), run("build")]), raw(40, isDraft=True, title="Two\x1b]0;x\x07 lines\nhere")])
        code, text = self.cli(self.root)
        self.assertEqual(code, 0)
        self.assertIn("проверки упали: 1 из 2", text)
        self.assertIn(f"lint  {JOB}", text)
        self.assertIn("40  Two lines here", text)
        self.assertIn("черновик, проверок нет", text)
        self.assertNotIn("\x1b]", text)
        self.assertNotIn("--head", " ".join(self.calls()[0]["args"]))
        self.put("list.json", "[]")
        self.assertIn("Открытых PR в acme/demo нет", self.cli(self.root)[1])

    def test_command_is_wired(self):
        env = dict(os.environ, HOME=self.tmp, XDG_CONFIG_HOME=os.path.join(self.tmp, "conf"))
        self.put("list.json", [raw()])
        r = subprocess.run(["bash", os.path.join(ROOT, "libexec", "agentmeister", "cli.sh"), "pr", self.root, "--json"],
                           capture_output=True, text=True, env=env, stdin=subprocess.DEVNULL, timeout=60)
        self.assertEqual(json.loads(r.stdout)["pulls"][0]["number"], 41, r.stderr)


class Checks(unittest.TestCase):
    def state(self, *checks):
        p = pr.pull(raw(checks=checks), now=NOW)
        return p["state"], [c["name"] for c in p["checks"]]

    def test_overall_state(self):
        going = run("test", status="IN_PROGRESS")
        self.assertEqual(self.state(), ("none", []))
        self.assertEqual(self.state(run("a"), run("b", "SKIPPED")), ("passed", ["a", "b"]))
        self.assertEqual(self.state(run("a"), going), ("running", ["test", "a"]))
        self.assertEqual(self.state(going, run("b", "TIMED_OUT")), ("failed", ["b", "test"]))
        self.assertEqual(self.state(run("a", "CANCELLED")), ("failed", ["a"]))
        self.assertEqual(self.state({"__typename": "StatusContext", "context": "ci/circle", "state": "PENDING",
                                     "targetUrl": "https://ci.example.com/1", "startedAt": at(10)}), ("running", ["ci/circle"]))

    def test_just_passed_waits_for_the_next_job(self):
        self.assertEqual(self.state(run("build", ago=5))[0], "running")
        self.assertEqual(self.state(run("build", ago=pr.SETTLE))[0], "passed")
        self.assertEqual(self.state(run("build", ago=-120))[0], "passed")  # часы Mac отстают

    def test_rerun_replaces_the_old_result(self):
        self.assertEqual(self.state(run("a", "FAILURE", ago=3000), run("a", ago=300)), ("passed", ["a"]))
        self.assertEqual(self.state(run("a", "FAILURE", ago=3000), run("a", ago=None, status="QUEUED"))[0], "running")
        # push и pull_request одного коммита: упавшая не прячется за прошедшей
        self.assertEqual(self.state(run("a", "FAILURE", ago=301), run("a", ago=300))[0], "failed")
        # отмененная рядом с такой же идущей: ее отменила сама очередь GitHub
        self.assertEqual(self.state(run("a", "CANCELLED", ago=301), run("a", ago=300))[0], "passed")

    def test_strange_answers(self):
        p = pr.pull({"number": 1, "statusCheckRollup": [None, {}, {"name": 5, "detailsUrl": "javascript:x", "status": "WAITING"}],
                     "title": None, "url": "http://github.com/x"}, now=NOW)
        self.assertEqual((p["state"], p["url"], p["title"]), ("running", "", ""))
        self.assertEqual({c["link"] for c in p["checks"]}, {""})
        self.assertIsNone(pr.pull(raw(statusCheckRollup=None), now=NOW).get("error"))

    def test_text_from_outside_is_cleaned(self):
        self.assertEqual(pr.line("a\u202eb\x1b[31mred\x1b[0m\x07\u200b\n c\ud83d"), "abred c?")
        self.assertEqual(pr.link("https://ci.example.com/a b"), "")
        self.assertEqual(pr.link("https://ci.example.com/a\u202e"), "")


class Log(Fixture):
    def test_tail_without_prefixes_and_escapes(self):
        rows = [f"build\tRun tests\t2026-01-01T10:00:00.1234567Z row {i}" for i in range(200)]
        rows += ["build\tRun tests\t\ufeff2026-01-01T10:00:01.0000000Z \x1b[31mFAILED\x1b[0m\x1b[201~ test_x", "build\tRun tests\t2026-01-01T10:00:02Z ",
                 "build\tRun tests\t2026-01-01T10:00:02Z ##[error]Process completed with exit code 1.", ""]
        self.put("log.txt", "\n".join(rows))
        text, err = pr.log_tail(self.root, JOB)
        self.assertEqual(err, "")
        lines = text.split("\n")
        self.assertEqual(lines[-3:], ["FAILED test_x", "", "##[error]Process completed with exit code 1."])
        self.assertEqual((len(lines), lines[0]), (pr.LOG_LINES, "row 143"))
        args = self.calls()[0]["args"]
        self.assertEqual((args[args.index("--job") + 1], args[args.index("-R") + 1]), ("22", "acme/demo"))

    def test_long_log_is_cut(self):
        text = pr.tail("\n".join("x" * 5000 for _ in range(100)))
        self.assertLessEqual(len(text), pr.LOG_CHARS)
        self.assertEqual({len(x) for x in text.split("\n")}, {300})

    def test_only_this_project(self):
        for link in ("https://github.com/other/repo/actions/runs/1/job/2", "https://ci.example.com/job/2", "",
                     "https://github.com/acme/demo/actions/runs/1/job/2 --web"):
            self.assertEqual(pr.log_tail(self.root, link)[0], "")
        self.assertEqual(self.calls(), [])
        self.assertTrue(json.loads(self.cli(self.root, "--log", "https://x", "--json")[1])["error"])

    def test_failed_check_beside_running_ones(self):
        # gh run view ждет конца всего запуска, журнал законченной работы дает сам GitHub
        self.put("fail-run", "1 run 11 is still in progress; logs will be available when it is complete")
        self.put("log.txt", "\ufeff2026-01-01T10:00:00.1234567Z ##[group]Run tests\n2026-01-01T10:00:01.0000000Z a\tb\tc\n"
                            "2026-01-01T10:00:02.0000000Z ##[error]Process completed with exit code 1.\n"
                            "2026-01-01T10:00:03.0000000Z Post job cleanup.\n")
        text, err = pr.log_tail(self.root, JOB)
        self.assertEqual((text, err), ("##[group]Run tests\na    b    c\n##[error]Process completed with exit code 1.", ""))
        first, second = self.calls()
        self.assertEqual(first["args"][:2], ["run", "view"])
        self.assertEqual(second["args"], ["api", "--hostname", "github.com", "repos/acme/demo/actions/jobs/22/logs"])
        self.assertEqual(second["cwd"], "/")
        # работа без строки ошибки отдается как есть
        self.assertEqual(pr.to_error("a\nb\n"), "a\nb\n")

    def test_broken_bytes_do_not_lose_the_log(self):
        with open(os.path.join(self.state, "log.txt"), "wb") as f:
            f.write(b"build\ttest\t2026-01-01T10:00:00Z bad \xff byte\n")
        self.assertEqual(pr.log_tail(self.root, JOB), ("bad \ufffd byte", ""))

    def test_refusal_is_told(self):
        self.put("fail", "1 job 22 is still in progress")
        self.assertEqual(json.loads(self.cli(self.root, "--log", JOB, "--json")[1]), {"text": "", "error": "job 22 is still in progress"})


class News(Fixture):
    def news(self, *checks, commit="a", now=NOW):
        return pr.news("acme/demo", dict(pr.pull(raw(checks=checks), now=now), commit=commit), now=now)

    def test_once_per_commit(self):
        going, failed = run("t", status="IN_PROGRESS"), run("t", "FAILURE", ago=60)
        self.assertIsNone(self.news(going))
        self.assertEqual(self.news(failed), "failed")
        self.assertIsNone(self.news(failed))
        self.assertIsNone(self.news(going))  # запустили снова
        self.assertIsNone(self.news(run("t", ago=60)))
        self.assertEqual(self.news(run("t", ago=60), commit="b"), "passed")

    def test_old_result_is_not_news(self):
        old = run("t", "FAILURE", ago=pr.FRESH + 60)
        self.assertIsNone(self.news(old))
        self.assertIsNone(self.news(old))
        # пока Mac спал, проверки закончились: их видели идущими, значит об итоге еще не сказали
        self.assertIsNone(self.news(run("t", status="IN_PROGRESS"), commit="b"))
        self.assertEqual(self.news(old, commit="b"), "failed")

    def test_broken_state_file(self):
        os.makedirs(os.path.dirname(pr.SEEN))
        for text in ("[]", "{", '{"acme/demo#41": 5}'):
            with open(pr.SEEN, "w") as f:
                f.write(text)
            self.assertEqual(self.news(run("t", ago=60)), "passed")

    def test_state_file_does_not_grow(self):
        for n in range(pr.SEEN_LIMIT + 5):
            pr.news("acme/demo", dict(pr.pull(raw(n + 1), now=NOW)), now=NOW)
        with open(pr.SEEN) as f:
            self.assertEqual(len(json.load(f)), pr.SEEN_LIMIT)

    def test_app_poll_sends_through_the_channels(self):
        self.pushed()
        tab, jobs, sent, posted = "11111111-2222-4333-8444-555555555555", [], [], []
        self.put("list.json", [raw(checks=[dict(run("ktlint", "FAILURE"), completedAt=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))])])
        with mock.patch.object(pr, "start_delivery", jobs.append), mock.patch.object(notify, "enabled", return_value=True):
            for _ in range(2):
                self.assertEqual(self.cli(self.root, "--branch", "feat/x", "--json", "--notify", "--tab", tab)[0], 0)
            self.cli(self.root, "--json", "--notify")  # список проекта: чужие PR не новость
        job, = jobs
        self.assertEqual((job["project"], job["head"], job["body"], job["tab"]), ("demo", "Проверки упали", "ktlint", tab))
        with mock.patch.object(notify, "enabled", return_value=True), mock.patch.object(notify, "watching", return_value=False), \
                mock.patch.object(notify, "ensure_app", return_value=True), mock.patch.object(notify, "cm_path", return_value="/x/agentmeister"), \
                mock.patch.object(notify, "post", side_effect=lambda *a: posted.append(a) or "ok"), \
                mock.patch.object(channels, "targets", side_effect=lambda app_tells=True: [] if app_tells else ["ch"]), \
                mock.patch.object(notify, "send_to", side_effect=lambda chans, msg: sent.append((chans, msg))):
            pr.deliver(json.loads(json.dumps(job)))
            with mock.patch.object(notify, "watching", return_value=True):
                pr.deliver(job)  # на вкладку смотрят: баннера нет, а телефон решают каналы
        self.assertEqual(len(posted), 1)
        self.assertEqual(posted[0][0], "demo: Проверки упали")
        self.assertEqual(posted[0][4], f"/x/agentmeister focus app:{tab} {notify.APP_BUNDLE}")
        self.assertEqual([c for c, _ in sent], [["ch"], ["ch"]])
        self.assertTrue(sent[0][1].urgent)
        self.assertEqual(sent[0][1].title, "PR 41: Retry webhooks")

    def test_notifications_off(self):
        self.pushed()
        self.put("list.json", [raw(checks=[run("t", "FAILURE")])])
        with mock.patch.object(notify, "enabled", return_value=False):
            self.cli(self.root, "--branch", "feat/x", "--json", "--notify")
        self.assertFalse(os.path.exists(pr.SEEN))

    def test_worktree_keeps_the_project_name(self):
        path = os.path.join(self.tmp, "wt", "parallel-fix")
        sh(self.root, "worktree", "add", "-q", "-b", "parallel/fix", path)
        self.assertEqual(pr.project_label(path), "demo")
        self.assertEqual(pr.project_label(self.root), "demo")


if __name__ == "__main__":
    unittest.main()
