#!/usr/bin/env python3
"""Заметки к релизу на GitHub из share/agentmeister/whats-new.json: notes.py <версия>. Тот же файл показывает окно «Что нового»."""
import json
import pathlib
import sys

root = pathlib.Path(__file__).resolve().parents[3]
news = json.loads((root / "share/agentmeister/whats-new.json").read_text())
found = next((n for n in news if n["version"] == sys.argv[1]), None)
if not found:
    sys.exit(f"в whats-new.json нет версии {sys.argv[1]}")
for group in found["groups"]:
    print(f"**{group['title']['en']}**\n")
    print("\n".join("- " + item["en"] for item in group["items"]) + "\n")
