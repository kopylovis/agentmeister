"""Эталон шифрования удаленного доступа agentmeister (remote/PROTOCOL.md) и генератор тестовых векторов.

Noise IK и IKpsk1 на P-256, AES-GCM и SHA-256. Это проверочная реализация: приложение (Swift) и страница
телефона (JS) пишутся отдельно и обязаны совпасть с векторами из noise.json байт в байт. Нужен пакет
cryptography. Перегенерировать векторы: /usr/bin/python3 remote/vectors/noise_ref.py --write.
"""
import base64
import hashlib
import hmac
import json
import os
import sys

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

HASHLEN = 32
DHLEN = 32
PUBLEN = 65
TAGLEN = 16
MAX_MESSAGE = 65535
# самый длинный открытый текст канала: дополненный до кратного 256 и с тегом влезает в MAX_MESSAGE
MAX_PLAINTEXT = 65280
PROTOCOL = b"agentmeister-remote/1"
PATTERNS = {
    # токены сообщений; "<- s" в предварительном сообщении общий для обоих: телефон заранее знает ключ Mac
    "IK": [["e", "es", "s", "ss"], ["e", "ee", "se"]],
    "IKpsk1": [["e", "es", "s", "ss", "psk"], ["e", "ee", "se"]],
}


class NoiseError(Exception):
    pass


def b64u(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def unb64u(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def protocol_name(pattern, curve="P256"):
    return f"Noise_{pattern}_{curve}_AESGCM_SHA256".encode()


def prologue(mailbox):
    return PROTOCOL + b"\x00" + mailbox.encode()


class KeyPair:
    """Ключ P-256. Открытый ключ в несжатом виде SEC1 (65 байт), общий секрет это координата x (32 байта)."""
    curve = "P256"
    publen = PUBLEN

    def __init__(self, priv):
        self.priv = priv
        self.pub = priv.public_key().public_bytes(serialization.Encoding.X962,
                                                  serialization.PublicFormat.UncompressedPoint)

    @classmethod
    def from_d(cls, d):
        return cls(ec.derive_private_key(int.from_bytes(d, "big"), ec.SECP256R1()))

    @classmethod
    def generate(cls):
        return cls(ec.generate_private_key(ec.SECP256R1()))

    def d(self):
        return self.priv.private_numbers().private_value.to_bytes(32, "big")

    def dh(self, pub):
        if len(pub) != PUBLEN or pub[0] != 4:
            raise NoiseError("bad public key")
        try:
            peer = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), pub)
        except ValueError as e:
            raise NoiseError("bad public key") from e
        return self.priv.exchange(ec.ECDH(), peer)


def hkdf(ck, ikm, n):
    temp = hmac.new(ck, ikm, hashlib.sha256).digest()
    out, prev = [], b""
    for i in range(1, n + 1):
        prev = hmac.new(temp, prev + bytes([i]), hashlib.sha256).digest()
        out.append(prev)
    return out


def nonce(n):
    return b"\x00" * 4 + n.to_bytes(8, "big")


class CipherState:
    def __init__(self, k=None):
        self.k, self.n = k, 0

    def encrypt(self, ad, plaintext):
        if len(plaintext) > MAX_MESSAGE - TAGLEN:
            raise NoiseError("message too long")
        if self.k is None:
            return plaintext
        if self.n >= 2 ** 64 - 1:
            raise NoiseError("nonce exhausted")
        c = AESGCM(self.k).encrypt(nonce(self.n), plaintext, ad)
        self.n += 1
        return c

    def decrypt(self, ad, ciphertext):
        if len(ciphertext) > MAX_MESSAGE:
            raise NoiseError("message too long")
        if self.k is None:
            return ciphertext
        if self.n >= 2 ** 64 - 1:
            raise NoiseError("nonce exhausted")
        try:
            p = AESGCM(self.k).decrypt(nonce(self.n), ciphertext, ad)
        except Exception as e:
            raise NoiseError("decrypt failed") from e
        self.n += 1
        return p


class SymmetricState:
    def __init__(self, name):
        self.h = name.ljust(HASHLEN, b"\x00") if len(name) <= HASHLEN else hashlib.sha256(name).digest()
        self.ck = self.h
        self.cs = CipherState()

    def mix_hash(self, data):
        self.h = hashlib.sha256(self.h + data).digest()

    def mix_key(self, ikm):
        self.ck, k = hkdf(self.ck, ikm, 2)
        self.cs = CipherState(k)

    def mix_key_and_hash(self, ikm):
        self.ck, temp_h, k = hkdf(self.ck, ikm, 3)
        self.mix_hash(temp_h)
        self.cs = CipherState(k)

    def encrypt_and_hash(self, p):
        c = self.cs.encrypt(self.h, p)
        self.mix_hash(c)
        return c

    def decrypt_and_hash(self, c):
        p = self.cs.decrypt(self.h, c)
        self.mix_hash(c)
        return p

    def split(self):
        k1, k2 = hkdf(self.ck, b"", 2)
        return CipherState(k1), CipherState(k2)


class Handshake:
    """initiator это телефон, responder это Mac. rs телефону нужен заранее (ключ Mac из QR или сопряжения)."""

    def __init__(self, pattern, initiator, mailbox, s, rs=None, psk=None, e=None, raw_prologue=None):
        if pattern not in PATTERNS:
            raise NoiseError("unknown pattern")
        if ("psk" in pattern) != (psk is not None) or (psk is not None and len(psk) != 32):
            raise NoiseError("psk required for psk patterns, 32 bytes")
        if initiator and rs is None:
            raise NoiseError("initiator needs the responder static key")
        self.pattern, self.initiator, self.s, self.rs, self.psk, self.e = pattern, initiator, s, rs, psk, e
        self.re = None
        self.failed = False
        self.publen = type(s).publen
        self.ss = SymmetricState(protocol_name(pattern, type(s).curve))
        self.ss.mix_hash(prologue(mailbox) if raw_prologue is None else raw_prologue)
        self.ss.mix_hash(rs if initiator else s.pub)
        self.step = 0

    def _dh(self, token):
        # es: e инициатора и s ответчика; se: s инициатора и e ответчика
        mine, theirs = {"ee": ("e", "e"), "ss": ("s", "s"),
                        "es": ("e", "s") if self.initiator else ("s", "e"),
                        "se": ("s", "e") if self.initiator else ("e", "s")}[token]
        key = self.e if mine == "e" else self.s
        return key.dh(self.re if theirs == "e" else self.rs)

    def _tokens(self):
        if self.step >= 2:
            raise NoiseError("handshake finished")
        return PATTERNS[self.pattern][self.step]

    def write(self, payload=b""):
        """Сообщение рукопожатия. После любой ошибки рукопожатие негодно: каждый следующий вызов тоже ошибка."""
        if self.failed:
            raise NoiseError("handshake failed")
        try:
            return self._write(payload)
        except Exception:
            self.failed = True
            raise

    def read(self, msg):
        """Принять сообщение. Ключи собеседника (re, rs) видны только после проверки всего сообщения: в IK
        чужак может зашифровать любой s, и он расшифруется, пока не сорвется полезная нагрузка."""
        if self.failed:
            raise NoiseError("handshake failed")
        prev = (self.re, self.rs)
        try:
            return self._read(msg)
        except Exception:
            self.failed = True
            self.re, self.rs = prev
            raise

    def _write(self, payload):
        if (self.step == 0) != self.initiator:
            raise NoiseError("not our turn")
        out = b""
        for t in self._tokens():
            if t == "e":
                self.e = self.e or type(self.s).generate()
                out += self.e.pub
                self.ss.mix_hash(self.e.pub)
                if self.psk is not None:
                    self.ss.mix_key(self.e.pub)
            elif t == "s":
                out += self.ss.encrypt_and_hash(self.s.pub)
            elif t == "psk":
                self.ss.mix_key_and_hash(self.psk)
            else:
                self.ss.mix_key(self._dh(t))
        out += self.ss.encrypt_and_hash(payload)
        if len(out) > MAX_MESSAGE:
            raise NoiseError("message too long")
        self.step += 1
        return out

    def _read(self, msg):
        if (self.step == 0) == self.initiator:
            raise NoiseError("not their turn")
        if len(msg) > MAX_MESSAGE:
            raise NoiseError("message too long")
        for t in self._tokens():
            if t == "e":
                if len(msg) < self.publen:
                    raise NoiseError("short message")
                self.re, msg = msg[:self.publen], msg[self.publen:]
                self.ss.mix_hash(self.re)
                if self.psk is not None:
                    self.ss.mix_key(self.re)
            elif t == "s":
                n = self.publen + (TAGLEN if self.ss.cs.k else 0)
                if len(msg) < n:
                    raise NoiseError("short message")
                self.rs = self.ss.decrypt_and_hash(msg[:n])
                msg = msg[n:]
            elif t == "psk":
                self.ss.mix_key_and_hash(self.psk)
            else:
                self.ss.mix_key(self._dh(t))
        payload = self.ss.decrypt_and_hash(msg)
        self.step += 1
        return payload

    @property
    def finished(self):
        return self.step == 2 and not self.failed

    def split(self):
        """(send, recv) для этой стороны и хеш рукопожатия."""
        if not self.finished:
            raise NoiseError("handshake not finished")
        c1, c2 = self.ss.split()
        return (c1, c2) if self.initiator else (c2, c1)

    @property
    def hash(self):
        """Хеш рукопожатия, из него код сверки. Только у завершенного: после ошибки код был бы чужим."""
        if not self.finished:
            raise NoiseError("handshake not finished")
        return self.ss.h


def sas(handshake_hash):
    """Код сверки при сопряжении: шесть цифр, одинаковые на Mac и телефоне."""
    n = int.from_bytes(hashlib.sha256(PROTOCOL + b" sas" + handshake_hash).digest()[:4], "big")
    return f"{n % 1_000_000:06d}"


def pad(plaintext):
    """JSON дополняется пробелами до кратного 256, чтобы по размеру нельзя было отличить короткие сообщения."""
    return plaintext + b" " * (-len(plaintext) % 256)


def seal(cipher, plaintext):
    """Сообщение канала: дополнить и зашифровать. Длиннее MAX_PLAINTEXT делит прикладной уровень."""
    if not plaintext:
        raise NoiseError("empty message")
    padded = pad(plaintext)
    if len(padded) > MAX_PLAINTEXT:
        raise NoiseError("message too long")
    return cipher.encrypt(b"", padded)


def open_(cipher, ciphertext):
    """Расшифровать сообщение канала. Не дополненное до кратного 256 отвергается: значит, отправитель
    забыл дополнить, и размер выдал бы содержимое."""
    p = cipher.decrypt(b"", ciphertext)
    if not p or len(p) % 256 or len(p) > MAX_PLAINTEXT:
        raise NoiseError("bad padding")
    return p


# --- векторы ---

def seeded_key(label):
    """Детерминированный ключ из метки: d = SHA-256(метка) по модулю порядка кривой (не ноль)."""
    order = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551
    d = int.from_bytes(hashlib.sha256(b"agentmeister vector " + label.encode()).digest(), "big") % (order - 1) + 1
    return KeyPair.from_d(d.to_bytes(32, "big"))


def key_json(k):
    return {"d": b64u(k.d()), "x": b64u(k.pub[1:33]), "y": b64u(k.pub[33:]), "pub": k.pub.hex()}


def make_case(name, pattern, psk):
    mailbox = "mbx-" + name
    mac, phone = seeded_key(name + " mac static"), seeded_key(name + " phone static")
    mac_e, phone_e = seeded_key(name + " mac ephemeral"), seeded_key(name + " phone ephemeral")
    ini = Handshake(pattern, True, mailbox, phone, rs=mac.pub, psk=psk, e=phone_e)
    res = Handshake(pattern, False, mailbox, mac, psk=psk, e=mac_e)
    p1 = json.dumps({"ts": 1765500000, "device": "iPhone"}, separators=(",", ":")).encode()
    p2 = json.dumps({"ok": True}, separators=(",", ":")).encode()
    m1 = ini.write(p1)
    assert res.read(m1) == p1 and res.rs == phone.pub
    m2 = res.write(p2)
    assert ini.read(m2) == p2 and ini.hash == res.hash
    i_send, i_recv = ini.split()
    r_send, r_recv = res.split()
    transport = []
    for sender, text in (("phone", b'{"t":"tabs"}'), ("mac", b'{"t":"tabs","tabs":[]}'),
                         ("phone", pad(b'{"t":"send","tab":"1","text":"\xd0\x9f\xd1\x80\xd0\xb8\xd0\xb2\xd0\xb5\xd1\x82"}')),
                         ("mac", b"")):
        send, recv = (i_send, r_recv) if sender == "phone" else (r_send, i_recv)
        c = send.encrypt(b"", text)
        assert recv.decrypt(b"", c) == text
        transport.append({"from": sender, "plaintext": text.hex(), "ciphertext": c.hex()})
    case = {"name": name, "protocol": protocol_name(pattern).decode(), "pattern": pattern, "mailbox": mailbox,
            "prologue": prologue(mailbox).hex(), "mac_static": key_json(mac), "phone_static": key_json(phone),
            "mac_ephemeral": key_json(mac_e), "phone_ephemeral": key_json(phone_e),
            "psk": psk.hex() if psk else None,
            "msg1_payload": p1.hex(), "msg1": m1.hex(), "msg2_payload": p2.hex(), "msg2": m2.hex(),
            "handshake_hash": ini.hash.hex(), "sas": sas(ini.hash), "transport": transport}
    return case


def vectors():
    psk = hashlib.sha256(b"agentmeister vector pairing secret").digest()
    return {"comment": "Generated by remote/vectors/noise_ref.py. Keys are deterministic test keys, never use them.",
            "cases": [make_case("pairing", "IKpsk1", psk), make_case("session", "IK", None)]}


VECTORS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "noise.json")

if __name__ == "__main__":
    data = json.dumps(vectors(), indent=1, ensure_ascii=False) + "\n"
    if sys.argv[1:] == ["--write"]:
        with open(VECTORS, "w") as f:
            f.write(data)
        print("written", VECTORS)
    else:
        sys.stdout.write(data)
