import sqlite3
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "script"))
from rollcall_progress import reminder

with TemporaryDirectory() as tmp:
    root = Path(tmp)
    cache = root / "cache"
    state = sqlite3.connect(root / "state_5.sqlite")
    history = sqlite3.connect(root / "thread_history_1.sqlite")
    state.executescript("""
        CREATE TABLE threads(id, archived, source, originator, thread_source);
        INSERT INTO threads VALUES ('s',0,'vscode','Codex Desktop','user');
    """)
    history.executescript("""
        CREATE TABLE thread_turns(thread_id, turn_id, started_at, status);
        CREATE TABLE thread_items(thread_id, turn_id, item_type, created_at_ms, item_json, rollout_ordinal);
        INSERT INTO thread_turns VALUES ('s','t',1000,'inProgress');
        INSERT INTO thread_items VALUES
        ('s','old','agentMessage',1250000,'{"phase":"commentary","text":"- [~] Old turn"}',1),
        ('s','t','userMessage',1250000,'{"phase":"commentary","text":"- [x] User"}',2),
        ('s','t','agentMessage',1250000,'{"phase":"commentary","text":"Testing now."}',3);
    """)
    def check(now, **extra):
        event = dict(session_id="s", turn_id="t", hook_event_name="PostToolUse", **extra)
        return reminder(event,root,cache,now)
    assert not check(1299) and not check(1300,agent_id="worker")
    state.executescript("UPDATE threads SET thread_source='automation';")
    assert not check(1300)
    state.executescript("UPDATE threads SET thread_source='agent_created_thread';")
    with ThreadPoolExecutor(max_workers=4) as pool:
        sent = [item for item in pool.map(check,[1300]*4) if item]
    assert len(sent)==1 and set(sent[0])=={"hookSpecificOutput"}
    assert sent[0]["hookSpecificOutput"]["hookEventName"]=="PostToolUse"
    assert not check(1599)
    history.executescript("""INSERT INTO thread_items VALUES
        ('s','t','agentMessage',1500000,'{"phase":"commentary","text":"- [~] Test"}',4);""")
    assert not check(1600) and not check(1799) and check(1800)
    history.executescript("UPDATE thread_turns SET status='completed';")
    assert not check(2200)
    state.close()
    history.close()
    print("PASS five-minute boundary, concurrent tools, cooldown, fresh and stale steps, prior turns, workers, automations and completion")
