import io
import os
import struct
import sys
import tempfile
import unittest
import wave
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "libexec", "agentmeister", "lib"))
import notify
import sounds

TAB = "a812d4fa-e535-463a-8369-f1433fa25652"


def write_wav(path, seconds, rate=44100):
    with wave.open(path, "wb") as f:
        f.setnchannels(1)
        f.setsampwidth(2)
        f.setframerate(rate)
        f.writeframes(struct.pack("<h", 9000) * int(seconds * rate))


class Sounds(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home, self.config = os.path.join(tmp.name, "home"), {}
        self.tones = os.path.join(tmp.name, "tones")
        os.makedirs(os.path.join(self.tones, "Modern"))
        os.makedirs(self.home)
        write_wav(os.path.join(self.tones, "Modern", "Chord.m4r"), 0.2)
        write_wav(os.path.join(self.tones, "Modern", "Glass.m4r"), 0.2)

        def write(**values):
            for key, value in values.items():
                self.config.pop(key, None) if value is None else self.config.__setitem__(key, value)

        for name, value in (("HOME", self.home), ("TONES", self.tones), ("STAMPS", os.path.join(tmp.name, "asked")),
                            ("read_config", lambda: dict(self.config)), ("write_config", write)):
            patch = mock.patch.object(sounds, name, value)
            patch.start()
            self.addCleanup(patch.stop)

    def path(self, name):
        return os.path.join(self.home, "Library", "Sounds", name)

    def seconds(self, name):
        with wave.open(self.path(name), "rb") as f:
            return f.getnframes() / f.getframerate()

    def test_defaults_and_missing_iphone_folder(self):
        self.assertEqual([sounds.chosen(e) for e in sounds.EVENTS], ["iphone:Chord", "own:Question", "own:Subtask"])
        with mock.patch.object(sounds, "TONES", "/nope"):
            self.assertEqual(sounds.chosen("done"), "own:Prompt")
            self.config["notify_sound"] = "iphone:Tri-Tone"
            self.assertEqual(sounds.chosen("done"), "own:Prompt")

    def test_old_names_still_mean_macos(self):
        self.config["notify_sound"] = "Glass"
        self.assertEqual(sounds.chosen("done"), "mac:Glass")
        self.config["notify_sound"] = "Prompt"
        self.assertEqual(sounds.chosen("done"), "own:Prompt")

    def test_unknown_name_from_config_is_never_a_path(self):
        for value in ("file:../../secret", "../x", "own:../../x", "iphone:Nope"):
            self.config["notify_sound_ask"] = value
            self.assertEqual(sounds.chosen("ask"), "own:Question", value)

    def test_every_own_sound_has_a_file(self):
        for name in sounds.OWN:
            self.assertTrue(os.path.isfile(sounds.sources()[f"own:{name}"]), name)

    def test_installed_files(self):
        self.assertEqual(sounds.installed("mac:Glass"), "Agentmeister-Glass.aiff")
        self.assertEqual(sounds.installed("iphone:Glass"), "Agentmeister-iPhone-Glass.wav")
        self.assertAlmostEqual(self.seconds("Agentmeister-iPhone-Glass.wav"), 0.2, places=2)
        # испорченный или прежний файл своего звука чинится
        for _ in range(2):
            self.assertEqual(sounds.installed("own:Prompt"), "Agentmeister-Prompt.wav")
            with open(self.path("Agentmeister-Prompt.wav"), "rb") as f, open(sounds.sources()["own:Prompt"], "rb") as g:
                self.assertEqual(f.read(), g.read())
            with open(self.path("Agentmeister-Prompt.wav"), "wb") as f:
                f.write(b"old")

    def test_a_link_in_place_of_the_copy_is_replaced(self):
        os.makedirs(self.path(""))
        victim = os.path.join(self.home, "victim")
        with open(victim, "w") as f:
            f.write("keep")
        os.symlink(victim, self.path("Agentmeister-Prompt.wav"))
        sounds.installed("own:Prompt")
        with open(victim) as f:
            self.assertEqual(f.read(), "keep")
        self.assertFalse(os.path.islink(self.path("Agentmeister-Prompt.wav")))

    def test_own_file_is_cut_and_can_be_removed(self):
        source = os.path.join(self.home, "Over: the.horizon.wav")
        write_wav(source, 8)
        added = sounds.add(source)
        self.assertEqual(added, "file:Over the.horizon")
        self.assertAlmostEqual(self.seconds("Agentmeister-File-Over the.horizon.wav"), sounds.USER_SECONDS, places=2)
        with wave.open(self.path("Agentmeister-File-Over the.horizon.wav"), "rb") as f:
            data = f.readframes(f.getnframes())
        self.assertEqual(struct.unpack("<h", data[-2:])[0], 0)
        os.unlink(source)
        self.config["notify_sound"] = added
        self.assertEqual(sounds.chosen("done"), added)
        self.assertFalse(sounds.remove("own:Prompt"))
        self.assertTrue(sounds.remove("Over the.horizon"))
        self.assertEqual(self.config, {})

    def test_bad_files(self):
        text = os.path.join(self.home, "a.ogg")
        with open(text, "w") as f:
            f.write("not a sound")
        for path, kind in ((text, "format"), (self.home, "missing"), (self.home + "/none.wav", "missing")):
            with self.assertRaises(sounds.SoundError) as e:
                sounds.add(path)
            self.assertEqual(e.exception.kind, kind)
        with mock.patch.object(sounds, "MAX_FILE", 3), self.assertRaises(sounds.SoundError) as e:
            sounds.add(text)
        self.assertEqual(e.exception.kind, "big")
        self.assertEqual([n for n in os.listdir(self.path("")) if not n.startswith(".")], [])

    def test_off_for_one_event_keeps_the_question(self):
        sounds.choose("done", "off")
        self.assertIsNone(sounds.chosen("done"))
        self.assertEqual(sounds.chosen("ask"), "own:Question")

    def test_old_off_silenced_questions_too(self):
        self.config["notify_sound"] = "off"
        self.assertIsNone(sounds.chosen("ask"))

    def test_migration_keeps_what_was_heard(self):
        for before, question, subtask, after in (
                ({}, True, True, {}),
                ({}, False, False, {"notify_sound_ask": "own:Prompt", "notify_sound_subtask": "off"}),
                ({"notify_sound": "Glass"}, False, True, {"notify_sound": "Glass", "notify_sound_ask": "Glass"}),
                ({"notify_sound": "off"}, True, True, {"notify_sound": "off", "notify_sound_ask": "own:Question"}),
                ({"notify_sound": "off"}, False, True, {"notify_sound": "off", "notify_sound_ask": "off"}),
                ({"notify_sound_ask": "own:Bell"}, False, True, {"notify_sound_ask": "own:Bell"})):
            self.config = dict(before)
            sounds.migrate(question, subtask)
            self.assertEqual(self.config, after, before)

    def test_the_app_stamp_silences_the_banner_for_a_while(self):
        self.assertFalse(sounds.app_played(TAB))
        os.makedirs(sounds.STAMPS)
        path = os.path.join(sounds.STAMPS, TAB + ".app")
        with open(path, "w"):
            pass
        self.assertTrue(sounds.app_played(TAB))
        os.utime(path, (1, 1))
        self.assertFalse(sounds.app_played(TAB))
        self.assertFalse(sounds.app_played("../" + TAB))
        sounds.stamp(TAB)
        self.assertTrue(os.path.isfile(os.path.join(sounds.STAMPS, TAB + ".banner")))

    def test_command(self):
        def run(*args):
            out = io.StringIO()
            with redirect_stdout(out), redirect_stderr(out):
                return notify.sound_command(list(args)), out.getvalue()
        self.assertEqual(run("ask", "glow")[0], 0)
        self.assertEqual(self.config, {"notify_sound_ask": "own:Glow"})
        self.assertEqual(run("Glass")[0], 0)
        self.assertEqual(self.config["notify_sound"], "mac:Glass")
        self.assertEqual(run("done", "iphone:Glass")[0], 0)
        self.assertTrue(os.path.isfile(self.path("Agentmeister-iPhone-Glass.wav")))
        self.assertEqual(run("default")[0], 0)
        self.assertNotIn("notify_sound", self.config)
        self.assertEqual(run("Nope")[0], 1)
        code, text = run()
        self.assertEqual(code, 0)
        self.assertIn("iphone: Chord, Glass", text)

    def test_questions_and_failures(self):
        def ask(event, kind=None):
            return notify.is_question({"hook_event_name": event, "notification_type": kind})
        self.assertTrue(ask("PermissionRequest"))
        self.assertTrue(ask("Notification", "permission_prompt"))
        self.assertFalse(ask("Notification", "idle_prompt"))
        self.assertFalse(ask("StopFailure"))
        self.assertFalse(ask("Notification", "quota_auto_resume_stale"))
        self.assertFalse(ask("Stop"))


if __name__ == "__main__":
    unittest.main()
