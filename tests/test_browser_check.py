import contextlib
import io
import json
import os
import plistlib
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "libexec/agentmeister/lib"))
import browser_check as bc  # noqa: E402
import doctor  # noqa: E402

CHROME = "/Applications/Google Chrome.app"
# как их собирает приложение (LinkPlace.swift)
OLD = "--force-webrtc-ip-handling-policy=" + bc.POLICY
ARGS = ["--proxy-server=http://127.0.0.1:9", f"{bc.WEBRTC}={bc.POLICY}", OLD, "--accept-lang=kk-KZ,kk"]
GOOD = {"proxy": {"mode": "fixed_servers", "server": "http://127.0.0.1:9"},
        "webrtc.ip_handling_policy": bc.POLICY, "intl.selected_languages": "kk-KZ,kk"}


class ProbeShutdown(unittest.TestCase):
    def setUp(self):
        self.pipe = bc.Pipe.__new__(bc.Pipe)
        self.pipe.timer = Mock()
        self.pipe.proc = Mock()
        self.pipe.proc.poll.return_value = None
        self.pipe.last = 7
        self.reader, self.pipe.out = os.pipe()
        self.pipe.inp, self.writer = os.pipe()
        self.addCleanup(os.close, self.writer)

    def test_browser_closes_its_own_profile(self):
        self.addCleanup(os.close, self.reader)
        self.pipe.close()
        self.pipe.timer.cancel.assert_called_once()
        data = os.read(self.reader, 256)
        self.assertEqual(data[-1:], b"\0")
        self.assertEqual(json.loads(data[:-1]), {"method": "Browser.close", "id": 8})
        self.assertEqual(os.read(self.reader, 1), b"")
        self.pipe.proc.terminate.assert_not_called()
        self.pipe.proc.kill.assert_not_called()

    def test_broken_pipe_and_unresponsive_browser(self):
        os.close(self.reader)
        self.pipe.proc.wait.side_effect = [bc.subprocess.TimeoutExpired("probe", 3),
                                           bc.subprocess.TimeoutExpired("probe", 2), 0]
        self.pipe.close()
        self.pipe.proc.kill.assert_called_once()
        self.assertEqual(self.pipe.proc.wait.call_count, 3)

    def test_exited_browser_is_not_signalled(self):
        self.addCleanup(os.close, self.reader)
        self.pipe.proc.poll.return_value = 1
        self.pipe.close()
        self.assertEqual(os.read(self.reader, 1), b"")
        self.pipe.proc.terminate.assert_not_called()


class Folder(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        for p in (patch.object(bc.proxy, "STATE", self.tmp.name + "/state"), patch("mnrhlib.lang", return_value="en")):
            p.start()
            self.addCleanup(p.stop)

    def app(self, version):
        path = os.path.realpath(self.tmp.name) + "/Google Chrome.app"
        os.makedirs(path + "/Contents", exist_ok=True)
        with open(path + "/Contents/Info.plist", "wb") as f:
            plistlib.dump({"CFBundleName": "Google Chrome", "CFBundleExecutable": "x", "CFBundleShortVersionString": version}, f)
        return path


class Compare(unittest.TestCase):
    def test_each_ignored_switch_is_named(self):
        want = bc.switches(ARGS)
        self.assertEqual(bc.compare(want, GOOD), [])
        self.assertEqual(bc.compare(want, dict(GOOD, **{"webrtc.ip_handling_policy": "default"})), ["webrtc"])
        self.assertEqual(bc.compare(want, dict(GOOD, **{"intl.selected_languages": "en-US,en"})), ["language"])
        self.assertEqual(bc.compare(want, dict(GOOD, proxy={"mode": "system"})), ["proxy"])
        self.assertEqual(bc.compare(want, dict(GOOD, proxy={"mode": "fixed_servers", "server": "127.0.0.1:91"})), ["proxy"])
        # язык как у Mac: ключа нет, и сверять нечего
        self.assertEqual(bc.compare(bc.switches(ARGS[:3]), dict(GOOD, **{"intl.selected_languages": "en"})), [])

    def test_the_app_passes_the_switch_the_check_knows(self):
        source = (ROOT / "app/Sources/Agentmeister/LinkPlace.swift").read_text()
        for switch in (f'"{bc.WEBRTC}={bc.POLICY}"', f'"{OLD}"', f'"{bc.PROXY}=', f'"{bc.LANGUAGE}='):
            self.assertIn(switch, source)


class Record(Folder):
    def test_browser_is_asked_once_per_version(self):
        app, prefs = self.app("159.0"), dict(GOOD)
        with patch.object(bc, "read_prefs", side_effect=lambda *a: prefs) as ask:
            self.assertEqual(bc.check(app, ARGS)["status"], "ok")
            # другой порт и язык те же ключи
            bc.check(app, ["--proxy-server=http://127.0.0.1:17891", ARGS[1], "--accept-lang=en-US,en"])
            self.assertEqual(ask.call_count, 1)
            self.app("160.0")
            prefs["webrtc.ip_handling_policy"] = "default"
            self.assertEqual(doctor.check_browser()[0][0], "off")  # обновился, но еще не проверен
            got = bc.check(app, ARGS)
            self.assertEqual((got["status"], got["rejected"], got["version"]), ("rejected", ["webrtc"], "160.0"))
            self.assertEqual(ask.call_count, 2)
        level, text, fix = doctor.fields(doctor.check_browser()[0])
        self.assertEqual((level, fix), ("bad", ["browser-check"]))
        self.assertIn("Chrome 160.0 didn't accept WebRTC", text)
        self.assertEqual(bc.state()[0]["accepted"], ["proxy", "language"])
        self.assertEqual(os.stat(bc.record_file()).st_mode & 0o777, 0o600)

    def test_failed_check_is_not_a_refusal_and_is_retried_every_time(self):
        app = self.app("159.0")
        with patch.object(bc, "read_prefs", side_effect=EOFError("closed")) as ask:
            self.assertEqual(bc.check(app, ARGS)["status"], "unknown")
            bc.check(app, ARGS)
            self.assertEqual(ask.call_count, 2)
        self.assertEqual(doctor.fields(doctor.check_browser()[0])[::2], ("warn", ["browser-check"]))
        with patch.object(bc, "read_prefs", return_value={}):
            self.assertEqual(bc.check(app, ARGS, force=True)["status"], "unknown")

    def test_broken_record_and_removed_browser_are_skipped(self):
        self.assertEqual(bc.rows(), [])
        self.assertEqual(doctor.check_browser(), [])
        os.makedirs(bc.proxy.STATE)
        Path(bc.record_file()).write_text(json.dumps({"/nope.app": {"format": 1, "status": "ok", "args": []}, "x": 1}))
        self.assertEqual(bc.rows(), [])

    def test_command_line(self):
        app, out = self.app("159.0"), io.StringIO()
        with patch.object(bc, "read_prefs", return_value=dict(GOOD)), patch.object(bc.proxy, "in_session", return_value=False), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(bc.main(["--bad"]), 2)
            self.assertEqual(bc.main(["--json", "--profile", self.tmp.name + "/p", "--app", app, "--", *ARGS]), 0)
            self.assertEqual(json.loads(out.getvalue())["status"], "ok")
            self.assertEqual(bc.main([]), 0)
        self.assertIn("Chrome 159.0 accepted proxy, WebRTC, language", out.getvalue())
        self.assertTrue(os.path.exists(self.tmp.name + "/p/Default/Preferences"))


class Profile(Folder):
    def test_webrtc_is_locked_and_the_rest_of_the_profile_stays(self):
        folder = Path(self.tmp.name, "p")
        kept = {"webrtc": {"ip_handling_url": []}, "big": 13411234567890123, "zoom": 1.25, "text": "привет"}
        for name in ("Default", "Profile 2"):
            (folder / name).mkdir(parents=True)
            (folder / name / "Preferences").write_text(json.dumps(kept))
        (folder / "Profile 3").mkdir()
        (folder / "Profile 3" / "Preferences").write_text("{broken")
        bc.lock_webrtc(str(folder))
        for name in ("Default", "Profile 2"):
            got = json.loads((folder / name / "Preferences").read_text())
            self.assertEqual(got["webrtc"].pop("ip_handling_policy"), bc.POLICY)
            self.assertEqual(got, kept)
        self.assertEqual((folder / "Profile 3" / "Preferences").read_text(), "{broken")
        before = os.stat(folder / "Default/Preferences").st_ino
        bc.lock_webrtc(str(folder))
        self.assertEqual(os.stat(folder / "Default/Preferences").st_ino, before)  # второй раз файл не пишется


@unittest.skipUnless(os.path.isdir(CHROME), "requires Google Chrome")
class RealChrome(Folder):
    """Настоящий Chrome: он сам обновляется, и поддельный про новое имя ключа не рассказал бы."""

    def test_chrome_accepts_what_the_app_passes(self):
        got = bc.probe(CHROME, ARGS)
        self.assertEqual((got["status"], got["rejected"]), ("ok", []), got)

    def test_an_ignored_switch_is_caught(self):
        exe = bc.app_info(CHROME)[2]
        prefs = bc.read_prefs(exe, [ARGS[0], "--webrtc-no-such-switch=" + bc.POLICY], self.tmp.name + "/a")
        self.assertEqual(bc.compare(bc.switches(ARGS), prefs), ["webrtc", "language"])

    def test_a_used_profile_keeps_webrtc_closed_without_the_switch(self):
        exe, folder = bc.app_info(CHROME)[2], self.tmp.name + "/b"
        self.assertEqual(bc.read_prefs(exe, ARGS[:1], folder)["webrtc.ip_handling_policy"], "default")
        bc.lock_webrtc(folder)
        self.assertEqual(bc.read_prefs(exe, ARGS[:1], folder)["webrtc.ip_handling_policy"], bc.POLICY)


if __name__ == "__main__":
    unittest.main()
