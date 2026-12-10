"""Local calendar-day traffic totals and shared monthly budgets for agent connections."""
from datetime import date, timedelta
from pathlib import Path
import sqlite3

from mnrhlib import STATE_HOME, app_dir


def connect():
    folder = Path(app_dir(STATE_HOME)) / "traffic"
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    db = sqlite3.connect(folder / "usage.sqlite", timeout=5)
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("PRAGMA synchronous=NORMAL")
    db.execute("CREATE TABLE IF NOT EXISTS daily(route TEXT, day TEXT, rx INTEGER NOT NULL, tx INTEGER NOT NULL, PRIMARY KEY(route,day))")
    db.execute("CREATE TABLE IF NOT EXISTS limits(route TEXT PRIMARY KEY, bytes INTEGER NOT NULL)")
    return db


def remaining(db, route, today):
    row = db.execute("SELECT bytes FROM limits WHERE route=?", (route,)).fetchone()
    if row is None:
        return None
    used, = db.execute("SELECT COALESCE(SUM(rx+tx),0) FROM daily WHERE route=? AND day BETWEEN ? AND ?",
                       (route, today.replace(day=1).isoformat(), today.isoformat())).fetchone()
    return max(0, row[0] - used)


def charge(db, route, incoming, requested):
    with db:
        db.execute("BEGIN IMMEDIATE")
        today = date.today()
        left = remaining(db, route, today)
        size = min(requested, left) if left is not None else requested
        if size:
            db.execute("INSERT INTO daily VALUES(?,?,?,?) ON CONFLICT(route,day) DO UPDATE SET "
                       "rx=rx+excluded.rx, tx=tx+excluded.tx",
                       (route, today.isoformat(), size if incoming else 0, 0 if incoming else size))
        return size


def route_names():
    import proxy
    names = {"direct": "direct"}
    if proxy.configured():
        names["proxy"] = "proxy (auto)"
        for name in proxy.sub_names():
            country = proxy.sub_country(name)
            label = country.upper() if name == proxy.MAIN and country else name
            if country and country.lower() != label.lower():
                label += " · " + country.upper()
            names["proxy:" + name] = "proxy " + label
    return names


def snapshot(days):
    today = date.today()
    start = today - timedelta(days=days - 1) if days else date.min
    names = route_names()
    db = connect()
    try:
        db.execute("BEGIN")
        limits = dict(db.execute("SELECT route, bytes FROM limits"))
        totals = {key: (rx, tx, month) for key, rx, tx, month in db.execute(
            "SELECT route,SUM(CASE WHEN day>=? THEN rx ELSE 0 END),SUM(CASE WHEN day>=? THEN tx ELSE 0 END),"
            "SUM(CASE WHEN day>=? THEN rx+tx ELSE 0 END) FROM daily WHERE day<=? GROUP BY route",
            (start.isoformat(), start.isoformat(), today.replace(day=1).isoformat(), today.isoformat()))}
    finally:
        db.close()
    result = []
    for key in names.keys() | totals.keys() | limits.keys():
        rx, tx, used = totals.get(key, (0, 0, 0))
        result.append(dict(id=key, name=names.get(key, key.replace("proxy:", "proxy ")),
                           received=rx, sent=tx, month=used, limit=limits.get(key, 0)))
    return sorted(result, key=lambda x: (-x["received"]-x["sent"], x["id"]))


def set_limit(route, value):
    if not 0 <= value <= 10**15 or route not in {r["id"] for r in snapshot(0)}:
        raise ValueError("Invalid traffic limit or route")
    db = connect()
    try:
        with db:
            if value:
                db.execute("INSERT OR REPLACE INTO limits VALUES(?,?)", (route, value))
            else:
                db.execute("DELETE FROM limits WHERE route=?", (route,))
    finally:
        db.close()
