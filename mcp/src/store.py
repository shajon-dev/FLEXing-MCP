# SPDX-License-Identifier: GPL-3.0-or-later
"""What we remember about the phones between sessions.

A device keeps the same block of Mac ports for as long as this file exists, so a
port an agent was handed stays that phone's port across a rescan, a reconnect,
and a server restart. The rest is so a reply can name a phone before any app on
it has answered.

Standard library only. build.py imports this layer without a venv.
"""

import os
import sqlite3
import time
from pathlib import Path

#: Blocks are PORT_COUNT wide, so this is the ceiling on how far the range can
#: climb. Past it the least recently seen device gives its block up.
MAX_SLOTS = 8

_SCHEMA = """
CREATE TABLE IF NOT EXISTS devices (
    udid      TEXT PRIMARY KEY,
    slot      INTEGER NOT NULL UNIQUE,
    name      TEXT,
    hardware  TEXT,
    system    TEXT,
    last_seen REAL NOT NULL
)
"""


def path() -> Path:
    """Per-machine state, so not in the repository."""
    override = os.environ.get("FLEX_MCP_STATE")
    return Path(override) if override else Path.home() / ".flexing-mcp" / "devices.db"


def _open() -> sqlite3.Connection:
    file = path()
    file.parent.mkdir(parents=True, exist_ok=True)
    # An editor and a desktop app can each be running a server, so two processes
    # reach this file. The timeout is what makes the second one wait its turn
    # rather than fail, and WAL is what keeps a read from blocking on a write.
    db = sqlite3.connect(file, timeout=5.0)
    db.execute("PRAGMA journal_mode=WAL")
    db.execute(_SCHEMA)
    return db


def slots(udids: list[str]) -> dict[str, int]:
    """The block index each device keeps: assigned once, then remembered."""
    if not udids:
        return {}
    db = _open()
    try:
        known = dict(db.execute("SELECT udid, slot FROM devices").fetchall())
        taken = set(known.values())
        now = time.time()
        assigned = {}
        for udid in udids:
            slot = known.get(udid)
            if slot is None:
                slot = _free(db, taken)
                db.execute(
                    "INSERT INTO devices (udid, slot, last_seen) VALUES (?, ?, ?)",
                    (udid, slot, now),
                )
            else:
                db.execute("UPDATE devices SET last_seen = ? WHERE udid = ?", (now, udid))
            taken.add(slot)
            assigned[udid] = slot
        db.commit()
    finally:
        db.close()
    return assigned


def _free(db: sqlite3.Connection, taken: set[int]) -> int:
    for slot in range(MAX_SLOTS):
        if slot not in taken:
            return slot
    stale = db.execute("SELECT udid, slot FROM devices ORDER BY last_seen ASC LIMIT 1").fetchone()
    db.execute("DELETE FROM devices WHERE udid = ?", (stale[0],))
    return stale[1]


def remember(udid: str, info: dict) -> None:
    """Keep what an app told us about the phone it is running on."""
    if not udid:
        return
    db = _open()
    try:
        db.execute(
            "UPDATE devices SET name = ?, hardware = ?, system = ?, last_seen = ? WHERE udid = ?",
            (
                info.get("deviceName"),
                info.get("hardware"),
                info.get("systemVersion"),
                time.time(),
                udid,
            ),
        )
        db.commit()
    finally:
        db.close()


def recall(udid: str) -> dict:
    """What we know about a phone, which may be nothing."""
    if not udid:
        return {}
    db = _open()
    try:
        row = db.execute(
            "SELECT name, hardware, system FROM devices WHERE udid = ?", (udid,)
        ).fetchone()
    finally:
        db.close()
    if not row:
        return {}
    return {
        key: value for key, value in zip(("name", "hardware", "system"), row, strict=True) if value
    }
