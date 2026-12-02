"""Собирает share/agentmeister/notify/Agentmeister-Subtask.wav, звук конца подзадачи в приложении.

Prompt (уведомление о самой сессии) идет двумя нотами вверх, ми и ля второй октавы, 0,54 с. Подзадача
звучит выше, короче и тише, чтобы их не путать: два быстрых касания, до-диез и ми третьей октавы, тембр
маленького колокольчика (основной тон и слабый обертон 2,76). Запуск: python3 tools/subtask_sound.py
"""
import math
import os
import struct
import wave

RATE = 44100
LENGTH = 0.38
# (начало в секундах, частота, громкость)
NOTES = [(0.0, 1108.73, 0.8), (0.075, 1318.51, 1.0)]
PEAK = 7000  # у Prompt пик около 11600 из 32767: подзадача тише


def note(t, freq):
    if t < 0:
        return 0.0
    attack = min(1.0, t / 0.004)
    body = math.exp(-t * 14) * math.sin(2 * math.pi * freq * t)
    shimmer = 0.25 * math.exp(-t * 30) * math.sin(2 * math.pi * freq * 2.76 * t)
    return attack * (body + shimmer)


def main():
    samples = []
    for i in range(int(RATE * LENGTH)):
        t = i / RATE
        samples.append(sum(gain * note(t - start, freq) for start, freq, gain in NOTES))
    # последние 30 мс плавно в ноль, чтобы не щелкало
    fade = int(RATE * 0.03)
    for i in range(fade):
        samples[-fade + i] *= 1 - i / fade
    scale = PEAK / max(abs(s) for s in samples)
    out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "share", "agentmeister", "notify",
                       "Agentmeister-Subtask.wav")
    with wave.open(out, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(b"".join(struct.pack("<h", round(s * scale)) for s in samples))
    print(os.path.normpath(out))


if __name__ == "__main__":
    main()
