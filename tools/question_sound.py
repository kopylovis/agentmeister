"""Собирает share/agentmeister/notify/Agentmeister-Question.wav, звук вопроса агента в приложении.

Агент ждет решения: Claude Code показал выбор (вопрос, разрешение, план), Codex задал вопрос или просит одобрения.
Prompt (готово) и подзадача звучат ударами колокольчика. Вопрос нарочно другой: мягкий тянущийся тон, как свист
или окарина, и интонация вопроса голосом "хм?". Короткая низкая нота ля первой октавы, потом вторая, которая
плавно, с ускорением, едет вверх от ре до ля второй октавы и обрывается наверху.
Запуск: python3 tools/question_sound.py
"""
import math
import os
import struct
import wave

RATE = 44100
PEAK = 9500  # тише Prompt (около 11600), громче подзадачи (7000)
# (начало, длина, частота в начале, частота в конце) в секундах и герцах
NOTES = [(0.0, 0.12, 440.0, 440.0), (0.16, 0.34, 587.33, 880.0)]
LENGTH = 0.56


def voice(phase):
    """Тембр свистка: основной тон и слабые второй и третий обертоны."""
    return math.sin(phase) + 0.28 * math.sin(2 * phase) + 0.08 * math.sin(3 * phase)


def note(t, length, f0, f1):
    if t < 0 or t > length:
        return 0.0
    # частота растет как (t/length)^2: в начале почти стоит, к концу подъем заметнее, как у вопроса голосом
    phase = 2 * math.pi * (f0 * t + (f1 - f0) * t ** 3 / (3 * length ** 2))
    attack = min(1.0, t / 0.015)
    release = min(1.0, (length - t) / 0.05)
    return attack * release * voice(phase)


def main():
    samples = []
    for i in range(int(RATE * LENGTH)):
        t = i / RATE
        samples.append(sum((0.7 if k == 0 else 1.0) * note(t - start, length, f0, f1)
                           for k, (start, length, f0, f1) in enumerate(NOTES)))
    scale = PEAK / max(abs(s) for s in samples)
    out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "share", "agentmeister", "notify",
                       "Agentmeister-Question.wav")
    with wave.open(out, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(b"".join(struct.pack("<h", round(s * scale)) for s in samples))
    print(os.path.normpath(out))


if __name__ == "__main__":
    main()
