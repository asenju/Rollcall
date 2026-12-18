"""Non-blocking Codex PostToolUse reminder. No network, prompt or tool logging."""
import hashlib
import json
from pathlib import Path
import re
import sqlite3
import sys
import time

INTERVAL = 300
LINE = re.compile(r"^(?:[-*+] )?\[[ xX~>!]\] +\S")


def has_list(note):
    fenced = False
    for line in note.splitlines():
        line = line.strip()
        if line.startswith(("```", "~~~")):
            fenced = not fenced
        elif not fenced and LINE.match(line):
            return True
    return False


def database(root, prefix):
    candidates = [p for p in root.glob(prefix + "_*.sqlite") if p.stem.split("_")[-1].isdigit()]
    path = max(candidates, key=lambda p: int(p.stem.split("_")[-1]))
    return sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=0.08)


def reminder(event, root, cache, now):
    if event.get("hook_event_name") != "PostToolUse" or event.get("agent_id"):
        return
    session, turn = event.get("session_id"), event.get("turn_id")
    if not session or not turn:
        return
    # The exact desktop turn is authoritative. Don't run for automations, workers,
    # CLI jobs, completed turns or sessions whose history is unavailable.
    history = database(root, "thread_history")
    try:
        row = history.execute("""
            SELECT started_at FROM thread_turns WHERE thread_id=? AND turn_id=?
            AND status='inProgress'""", (session, turn)).fetchone()
        if not row or now - row[0] < INTERVAL:
            return
        state = database(root, "state")
        try:
            if not state.execute("""
                SELECT 1 FROM threads WHERE id=? AND archived=0 AND source='vscode'
                AND originator='Codex Desktop' AND thread_source IN ('user','agent_created_thread')
                """, (session,)).fetchone():
                return
        finally:
            state.close()
        notes = history.execute("""
            SELECT substr(json_extract(item_json,'$.text'),1,16384) FROM thread_items
            WHERE thread_id=? AND turn_id=? AND item_type='agentMessage'
            AND created_at_ms > ? AND json_extract(item_json,'$.phase')='commentary'
            ORDER BY rollout_ordinal DESC""", (session, turn, int((now - INTERVAL) * 1000)))
        if any(has_list(note or "") for (note,) in notes):
            return
    finally:
        history.close()

    # Parallel tools can finish together. Rate-limit with only a hashed turn ID
    # and a timestamp, never content. No writes to Codex history.
    cache.mkdir(mode=0o700, parents=True, exist_ok=True)
    key = hashlib.sha256((session + ":" + turn).encode()).hexdigest()
    db = sqlite3.connect(cache / "reminders.sqlite", timeout=0.1)
    try:
        with db:
            db.execute("CREATE TABLE IF NOT EXISTS sent (id TEXT PRIMARY KEY, stamp INTEGER)")
            db.execute("DELETE FROM sent WHERE stamp <= ?", (now - INTERVAL,))
            if db.execute("INSERT OR IGNORE INTO sent VALUES (?,?)", (key, now)).rowcount != 1:
                return
    finally:
        db.close()
    return {"hookSpecificOutput": {
        "hookEventName": "PostToolUse",
        "additionalContext": (
            "Rollcall: this turn has no checklist update in the last five minutes. "
            "At the next permitted progress message, post the full current checklist in visible "
            "commentary, one line per step, outside code fences. Use - [x] verified, - [~] active, "
            "- [ ] pending, - [!] blocked, followed by the actual step names. Keep names and order "
            "stable. Use evidence only. Respect requests for silence or a specific output format."
        )
    }}


if __name__ == "__main__":
    try:
        # Ignore oversized payloads. Only event and turn identifiers are used.
        raw = sys.stdin.buffer.read(8 * 1024 * 1024 + 1)
        if len(raw) <= 8 * 1024 * 1024:
            home = Path.home()
            result = reminder(json.loads(raw), home / ".codex", home / "Library/Caches/Rollcall", int(time.time()))
            if result:
                print(json.dumps(result))
    except (OSError, sqlite3.Error, ValueError, TypeError, AttributeError):
        # A monitoring failure must never block or change the underlying tool.
        pass
