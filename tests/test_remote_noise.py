"""Шифрование удаленного доступа (remote/PROTOCOL.md): эталон на Python, векторы и реализация для телефона на JS.

Эталон сверяется с официальными векторами Noise (cacophony) для тех же шаблонов IK и IKpsk1 на X25519: так
проверяется сама машинерия Noise, а не только совпадение наших реализаций между собой. Потом эталон
воспроизводит remote/vectors/noise.json, и node прогоняет те же векторы через remote/web/noise.js.
Реализацию на Swift проверяет app/Tests/AgentmeisterTests/RemoteNoiseTests.swift на тех же векторах.
"""
import json
import os
import shutil
import subprocess
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VECTORS = os.path.join(ROOT, "remote", "vectors")
sys.path.insert(0, VECTORS)
sys.dont_write_bytecode = True

try:
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric import x25519
    import noise_ref as nr
except ImportError:  # пакета cryptography нет: эталон не запустить
    nr = None


def load(name):
    with open(os.path.join(VECTORS, name)) as f:
        return json.load(f)


if nr:
    class X25519(nr.KeyPair):
        curve = "25519"
        publen = 32

        def __init__(self, priv):
            self.priv = priv
            self.pub = priv.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)

        @classmethod
        def raw(cls, hexkey):
            return cls(x25519.X25519PrivateKey.from_private_bytes(bytes.fromhex(hexkey)))

        def dh(self, pub):
            return self.priv.exchange(x25519.X25519PublicKey.from_public_bytes(pub))


@unittest.skipIf(nr is None, "нет пакета cryptography")
class Cacophony(unittest.TestCase):
    def test_official_ik_vectors(self):
        for v in load("cacophony_ik.json")["vectors"]:
            with self.subTest(v["protocol_name"]):
                pattern = v["protocol_name"].split("_")[1]
                psk = bytes.fromhex(v["init_psks"][0]) if v.get("init_psks") else None
                ini = nr.Handshake(pattern, True, "", X25519.raw(v["init_static"]),
                                   rs=bytes.fromhex(v["init_remote_static"]), psk=psk,
                                   e=X25519.raw(v["init_ephemeral"]), raw_prologue=bytes.fromhex(v["init_prologue"]))
                res = nr.Handshake(pattern, False, "", X25519.raw(v["resp_static"]), psk=psk,
                                   e=X25519.raw(v["resp_ephemeral"]), raw_prologue=bytes.fromhex(v["resp_prologue"]))
                msgs = v["messages"]
                for i, m in enumerate(msgs[:2]):
                    a, b = (ini, res) if i == 0 else (res, ini)
                    c = a.write(bytes.fromhex(m["payload"]))
                    self.assertEqual(c.hex(), m["ciphertext"])
                    self.assertEqual(b.read(c).hex(), m["payload"])
                self.assertEqual(ini.hash.hex(), v["handshake_hash"])
                (i_send, i_recv), (r_send, r_recv) = ini.split(), res.split()
                for i, m in enumerate(msgs[2:]):
                    send, recv = (i_send, r_recv) if i % 2 == 0 else (r_send, i_recv)
                    c = send.encrypt(b"", bytes.fromhex(m["payload"]))
                    self.assertEqual(c.hex(), m["ciphertext"])
                    self.assertEqual(recv.decrypt(b"", c).hex(), m["payload"])


@unittest.skipIf(nr is None, "нет пакета cryptography")
class Vectors(unittest.TestCase):
    def test_vectors_file_is_current(self):
        """noise.json это ровно то, что выдает эталон: ни правкой руками, ни сдвигом эталона не разойтись."""
        self.assertEqual(load("noise.json"), json.loads(json.dumps(nr.vectors())))

    def test_shape(self):
        for c in load("noise.json")["cases"]:
            self.assertEqual(len(bytes.fromhex(c["mac_static"]["pub"])), 65)
            self.assertRegex(c["sas"], r"^\d{6}$")
            self.assertEqual(bytes.fromhex(c["prologue"]), b"agentmeister-remote/1\x00" + c["mailbox"].encode())


@unittest.skipIf(nr is None, "нет пакета cryptography")
class Negative(unittest.TestCase):
    def setUp(self):
        self.mac, self.phone = nr.KeyPair.generate(), nr.KeyPair.generate()
        self.psk = os.urandom(32)

    def pair(self, pattern="IKpsk1", phone_psk=None, mac_psk=None, rs=None, phone_mbx="m", mac_mbx="m"):
        psk = pattern.endswith("psk1")
        ini = nr.Handshake(pattern, True, phone_mbx, self.phone, rs=rs or self.mac.pub,
                           psk=(phone_psk or self.psk) if psk else None)
        res = nr.Handshake(pattern, False, mac_mbx, self.mac, psk=(mac_psk or self.psk) if psk else None)
        return ini, res

    def test_round_trip(self):
        ini, res = self.pair()
        res.read(ini.write(b"hi"))
        ini.read(res.write(b"ok"))
        self.assertEqual(res.rs, self.phone.pub)
        self.assertEqual(nr.sas(ini.hash), nr.sas(res.hash))

    def test_wrong_pairing_secret(self):
        ini, res = self.pair(phone_psk=os.urandom(32))
        with self.assertRaises(nr.NoiseError):
            res.read(ini.write(b"hi"))

    def test_wrong_mac_key(self):
        """Телефон думает, что говорит с другим Mac (подмена в QR или на ретрансляторе): Mac не прочтет."""
        for pattern in ("IK", "IKpsk1"):
            ini, res = self.pair(pattern, rs=nr.KeyPair.generate().pub)
            with self.assertRaises(nr.NoiseError):
                res.read(ini.write(b"hi"))

    def test_other_mailbox(self):
        ini, res = self.pair("IK", phone_mbx="a", mac_mbx="b")
        with self.assertRaises(nr.NoiseError):
            res.read(ini.write(b"hi"))

    def test_tampering(self):
        for idx in (0, 70, 150, -1):
            ini, res = self.pair()
            m1 = bytearray(ini.write(b"hello"))
            m1[idx] ^= 1
            with self.subTest(byte=idx), self.assertRaises(nr.NoiseError):
                res.read(bytes(m1))
        ini, res = self.pair()
        res.read(ini.write(b""))
        m2 = bytearray(res.write(b"ok"))
        m2[-1] ^= 1
        with self.assertRaises(nr.NoiseError):
            ini.read(bytes(m2))

    def test_not_a_curve_point(self):
        ini, res = self.pair("IK")
        m1 = bytearray(ini.write(b""))
        m1[1:33] = b"\xff" * 32
        with self.assertRaises(nr.NoiseError):
            res.read(bytes(m1))

    def channel(self):
        ini, res = self.pair("IK")
        res.read(ini.write(b""))
        ini.read(res.write(b""))
        return ini.split()[0], res.split()[1]

    def test_transport_reorder(self):
        send, recv = self.channel()
        send.encrypt(b"", b"one")
        with self.assertRaises(nr.NoiseError):
            recv.decrypt(b"", send.encrypt(b"", b"two"))

    def test_transport_replay(self):
        send, recv = self.channel()
        a = send.encrypt(b"", b"one")
        self.assertEqual(recv.decrypt(b"", a), b"one")
        with self.assertRaises(nr.NoiseError):
            recv.decrypt(b"", a)

    def test_turns_and_psk_rules(self):
        ini, res = self.pair("IK")
        with self.assertRaises(nr.NoiseError):
            res.write(b"")
        with self.assertRaises(nr.NoiseError):
            nr.Handshake("IKpsk1", False, "m", self.mac)
        with self.assertRaises(nr.NoiseError):
            nr.Handshake("IK", True, "m", self.phone)

    def test_off_curve_static_in_message_one(self):
        """Чужак шлет в зашифрованном s точку вне кривой: Mac считает ss своим постоянным ключом, это классическая
        атака на неверную кривую. Mac должен отказаться до DH, а ключ собеседника не должен остаться."""
        bad = bytearray(self.phone.pub)
        bad[-1] ^= 1  # та же x, другой y: точки на кривой с такими координатами нет

        class Liar(nr.KeyPair):
            pub = bytes(bad)

            def __init__(self, real):
                self.priv = real.priv

        ini = nr.Handshake("IK", True, "m", Liar(self.phone), rs=self.mac.pub, e=nr.KeyPair.generate())
        res = nr.Handshake("IK", False, "m", self.mac)
        with self.assertRaisesRegex(nr.NoiseError, "bad public key"):
            res.read(ini.write(b""))
        self.assertIsNone(res.rs)

    def test_failed_read_leaves_no_peer_key_and_blocks_reuse(self):
        """Чужак шифрует в s ключ сопряженного телефона: s расшифруется, а полезная нагрузка нет. Mac не должен
        увидеть этот ключ, и рукопожатие после ошибки не годится ни на что."""
        ini, res = self.pair("IK")
        m1 = bytearray(ini.write(b"payload"))
        m1[-1] ^= 1
        with self.assertRaises(nr.NoiseError):
            res.read(bytes(m1))
        self.assertIsNone(res.rs)
        self.assertIsNone(res.re)
        self.assertFalse(res.finished)
        for call in (lambda: res.read(bytes(m1)), lambda: res.write(b"")):
            with self.assertRaisesRegex(nr.NoiseError, "handshake failed"):
                call()
        with self.assertRaisesRegex(nr.NoiseError, "not finished"):
            res.hash  # noqa: B018

    def test_forged_transport_does_not_advance_nonce(self):
        send, recv = self.channel()
        good = send.encrypt(b"", b"one")
        forged = bytearray(good)
        forged[0] ^= 1
        with self.assertRaises(nr.NoiseError):
            recv.decrypt(b"", bytes(forged))
        self.assertEqual(recv.decrypt(b"", good), b"one")

    def test_seal_and_open(self):
        send, recv = self.channel()
        c = nr.seal(send, b'{"t":"x"}')
        self.assertEqual(len(c), 256 + 16)
        self.assertEqual(json.loads(nr.open_(recv, c)), {"t": "x"})
        self.assertEqual(len(nr.seal(send, b"x" * nr.MAX_PLAINTEXT)), nr.MAX_PLAINTEXT + 16)
        with self.assertRaises(nr.NoiseError):
            nr.seal(send, b"x" * (nr.MAX_PLAINTEXT + 1))
        send, recv = self.channel()
        with self.assertRaisesRegex(nr.NoiseError, "bad padding"):
            nr.open_(recv, send.encrypt(b"", b'{"t":"x"}'))  # отправитель забыл дополнить
        with self.assertRaisesRegex(nr.NoiseError, "too long"):
            send.encrypt(b"", b"x" * (nr.MAX_MESSAGE - 15))
        with self.assertRaisesRegex(nr.NoiseError, "empty"):
            nr.seal(send, b"")

    def test_pad(self):
        self.assertEqual(len(nr.pad(b"{}")), 256)
        self.assertEqual(json.loads(nr.pad(b'{"t":"x"}')), {"t": "x"})
        self.assertEqual(len(nr.pad(b"x" * 256)), 256)


@unittest.skipIf(not shutil.which("node"), "нет node")
class Web(unittest.TestCase):
    def test_js_matches_vectors(self):
        """remote/web/noise.js воспроизводит векторы и отвергает подделки (WebCrypto в node)."""
        test = os.path.join(ROOT, "remote", "web", "noise.test.mjs")
        r = subprocess.run(["node", "--test", test], capture_output=True, text=True, timeout=120,
                           stdin=subprocess.DEVNULL)
        self.assertEqual(r.returncode, 0, r.stdout[-3000:] + r.stderr[-2000:])


if __name__ == "__main__":
    unittest.main()


@unittest.skipIf(nr is None, "нет пакета cryptography")
class Wycheproof(unittest.TestCase):
    """ECDH P-256 из Wycheproof: точки вне кривой, на чужой кривой и в неверной кодировке отвергаются, верные дают
    тот же общий секрет. Сжатые точки протокол не принимает вовсе (раздел 2), даже если Wycheproof считает их верными."""

    def test_ecdh_p256(self):
        data = load("wycheproof_ecdh_p256.json")
        self.assertEqual(data["numberOfTests"], len(data["tests"]))
        checked = 0
        for t in data["tests"]:
            with self.subTest(tcId=t["tcId"], comment=t["flags"]):
                pub, d = bytes.fromhex(t["public"]), int(t["private"], 16)
                key = nr.KeyPair.from_d(d.to_bytes(32, "big"))
                ours = len(pub) == 65 and pub[0] == 4
                if not ours or t["result"] == "invalid":
                    with self.assertRaises(nr.NoiseError):
                        key.dh(pub)
                    continue
                self.assertEqual(key.dh(pub).hex(), t["shared"])
                checked += 1
        self.assertGreater(checked, 300)
