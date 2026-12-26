"""Собирает звуки уведомлений на выбор: Wood, Glow, Drop, Flute, Pixel, Knock, Harp, Bell в share/agentmeister/notify.

Они в духе телефонных, но мелодии свои: чужие звуки в публичный репозиторий класть нельзя.
Запуск: python3 tools/notify_sounds.py
"""
import math
import os
import random
import struct
import wave

R = 44100
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "share", "agentmeister", "notify")
S, P = math.sin, 2 * math.pi

def mix(length, parts):
    buf = [0.0] * int(R * length)
    for start, samples in parts:
        o = int(start * R)
        for i, v in enumerate(samples):
            if o + i < len(buf): buf[o + i] += v
    n = int(R * 0.03)
    for i in range(n): buf[-1 - i] *= i / n
    return buf

def tone(f, length, decay, partials=((1, 1, 1),), attack=0.003):
    return [min(1, (i / R) / attack) * sum(a * math.exp(-(i / R) * decay * d) * S(P * f * m * i / R) for m, a, d in partials)
            for i in range(int(R * length))]

def pluck(f, length, damp=0.996, seed=1):
    rnd = random.Random(seed); n = int(R / f)
    line = [rnd.uniform(-1, 1) for _ in range(n)]
    for _ in range(3): line = [(line[i] + line[i - 1]) / 2 for i in range(n)]
    out = []
    for i in range(int(R * length)):
        v = line[i % n]; out.append(v); line[i % n] = damp * (v + line[(i + 1) % n]) / 2
    return out

def drop(f0, f1, length):
    out, ph = [], 0.0
    for i in range(int(R * length)):
        t = i / R; ph += P * (f0 + (f1 - f0) * (1 - math.exp(-t * 28))) / R
        out.append(min(1, t / 0.002) * math.exp(-t * 17) * (S(ph) + 0.12 * S(2 * ph)))
    return out

def flute(f, length, seed):
    rnd = random.Random(seed); out, ph, lp = [], 0.0, 0.0
    for i in range(int(R * length)):
        t = i / R; ph += P * f * (1 + 0.006 * S(P * 5.5 * t) * min(1, t / 0.15)) / R
        lp += 0.25 * (rnd.uniform(-1, 1) - lp)
        out.append(min(1, t / 0.03) * min(1, (length - t) / 0.09) * (S(ph) + 0.18 * S(2 * ph) + 0.06 * S(3 * ph) + 0.10 * lp))
    return out

def square(f, length):
    return [math.exp(-(i / R) * 9) * sum(S(P * f * k * i / R) / k for k in (1, 3, 5, 7)) for i in range(int(R * length))]

def knock(f, seed):
    rnd = random.Random(seed); out, lp = [], 0.0
    for i in range(int(R * 0.16)):
        t = i / R; lp += 0.18 * (rnd.uniform(-1, 1) - lp)
        out.append(math.exp(-t * 42) * (S(P * f * t) + 0.5 * S(P * f * 2.7 * t)) + 1.6 * math.exp(-t * 130) * lp)
    return out

MAR = ((1, 1, 1), (3.93, 0.35, 3.2), (9.2, 0.10, 7))
BELL = ((1, 1, 1), (2.0, 0.5, 1.5), (2.41, 0.35, 1.9), (3.0, 0.22, 2.4), (4.52, 0.16, 3.4), (5.36, 0.08, 4.5))
SETS = {
    "Wood": (0.75, [(0, tone(659.26, .7, 9, MAR)), (.13, tone(440, .6, 8, MAR))]),
    "Glow": (1.5, [(k * .035, [.6 * v for v in tone(f, 1.45, 2.6, ((1, 1, 1), (1.004, .7, 1), (2, .16, 2)), .07)])
                   for k, f in enumerate((349.23, 523.25, 659.26, 783.99))]),
    "Drop": (0.62, [(0, drop(420, 1050, .3)), (.17, [.75 * v for v in drop(560, 1480, .4)])]),
    "Flute": (0.72, [(0, flute(783.99, .2, 1)), (.2, flute(1046.5, .15, 2)), (.35, flute(880, .36, 3))]),
    "Pixel": (0.5, [(k * .065, square(f, .3)) for k, f in enumerate((587.33, 880, 739.99, 1174.66))]),
    "Knock": (0.42, [(0, knock(310, 1)), (.14, [.85 * v for v in knock(365, 2)])]),
    "Harp": (1.2, [(k * .055, pluck(f, 1.1, seed=k + 1)) for k, f in enumerate((440, 554.37, 659.26, 830.61, 987.77))]),
    "Bell": (1.7, [(0, tone(932.33, 1.7, 3.2, BELL))]),
}
for name, (length, parts) in SETS.items():
    b = mix(length, parts); k = 11600 / max(map(abs, b))
    with wave.open(os.path.join(OUT, f"Agentmeister-{name}.wav"), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(R)
        w.writeframes(b"".join(struct.pack("<h", round(v * k)) for v in b))
