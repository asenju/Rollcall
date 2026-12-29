import Foundation
import SQLite3

let sandbox = URL(fileURLWithPath:fm.currentDirectoryPath).appendingPathComponent(".build").appendingPathComponent("Rollcall-tests-"+UUID().uuidString)
defer { try? fm.removeItem(at:sandbox) }
func check(_ pass:Bool,line: Int = #line) {
    if !pass { print("Failed at test line",line); exit(1) }
}
func put(_ path:String,_ text:String) throws {
    let f = sandbox.appendingPathComponent(path)
    try fm.createDirectory(at:f.deletingLastPathComponent(),withIntermediateDirectories:true)
    try Data(text.utf8).write(to:f, options:.atomic)
}
func database(_ name:String,_ sql:String) throws {
    let root = sandbox.appendingPathComponent(".codex")
    try fm.createDirectory(at:root,withIntermediateDirectories:true)
    let path = root.appendingPathComponent(name+".sqlite").path
    var db:OpaquePointer?
    check(sqlite3_open(path,&db)==0)
    defer {sqlite3_close(db)}
    check(sqlite3_exec(db,sql,nil,nil,nil)==0)
}
let now = Date()
let stamp = Int(now.timeIntervalSince1970)
let recent = stamp - 3
try database("state_5","""
CREATE TABLE threads (id TEXT,name TEXT,cwd TEXT,archived INT,rollout_path TEXT,source TEXT,thread_source TEXT);
CREATE TABLE project_roots(path TEXT);
INSERT INTO threads VALUES
('a','Long task','/tmp/one',0,'','vscode','user'),
('b','Stale','/tmp/two',0,'','vscode','user'),
('c','Worker','/tmp/one',0,'','subagent','subagent'),
('d','Done','/tmp/two',0,'','vscode','automation'),
('e','Archived','/tmp/two',1,'','vscode','user');
ALTER TABLE threads ADD COLUMN created_at INT;
UPDATE threads SET created_at=\(stamp-7200) WHERE id='a';
""")
try database("thread_history_1","""
CREATE TABLE thread_turns(thread_id TEXT,turn_id TEXT,status TEXT,rollout_ordinal INT,started_at INT,completed_at INT);
CREATE INDEX turns_by_thread ON thread_turns(thread_id,rollout_ordinal);
CREATE TABLE thread_items(thread_id TEXT,turn_id TEXT,rollout_ordinal INT,completed_at_ms INT,started_at_ms INT,created_at_ms INT);
INSERT INTO thread_turns VALUES
('a','1','inProgress',1,\(stamp-450),NULL),
('b','2','inProgress',1,\(stamp-3600),NULL),
('c','3','inProgress',1,\(stamp-25),NULL),
('d','4','inProgress',1,\(stamp-20),NULL),
('d','previous','completed',2,\(stamp-13),\(recent)),
('e','6','inProgress',1,\(stamp-4),NULL);
INSERT INTO thread_items VALUES('a','1',4,NULL,NULL,\(recent*1000));
""")
do {
    // Check which queries constrain SQLite, without requiring a particular planner version.
    func seeks(_ cursor: Int64, _ newest: Int64) -> Bool {
        CodexReader.addedThreadsSQL(after:cursor, newest:newest).contains("NOT INDEXED")
    }
    check(seeks(10_000,10_000) && seeks(10_000,10_512) && !seeks(10_000,10_513))
    check(seeks(400,800) && !seeks(399,800))
    check(!seeks(1,10_000) && !seeks(1_000_001,1_010_000))
    check(seeks(.max-1,.max) && !seeks(.min,.max))
}
let codex = CodexReader(sandbox.appendingPathComponent(".codex"))
let sessions = try codex.read(now).compactMap{$0.effective(at:now)}
check(sessions.count==3 && sessions.filter{$0.phase == .running && $0.long(now)}.count==1)
check(sessions.first{$0.key=="b"}?.phase == .quiet && sessions.first{$0.key=="d"}?.phase == .finished)
try database("thread_history_1","UPDATE thread_turns SET status='completed',completed_at=\(stamp) WHERE thread_id='a';")
let done = try codex.read(now)
check(done.first{$0.key=="a"}?.phase == .finished)
try database("thread_history_1","""
DROP INDEX turns_by_thread;
CREATE INDEX turns_by_thread ON thread_turns(thread_id,rollout_ordinal,turn_id);
INSERT INTO thread_turns VALUES
('d','intermediate','completed',3,\(recent),\(stamp-2)),
('a','7','inProgress',2,\(stamp),NULL),
('a','unknown','completed',NULL,\(stamp),\(stamp)),
('d','restarted','completed',4,\(stamp-1),\(stamp));
""")
let changed = try codex.read(now)
check(changed.first{$0.key=="a"}?.turnID == "7" && changed.first{$0.key=="a"}?.phase == .running)
check(changed.filter{$0.key=="d"}.map(\.turnID) == ["restarted"])
try database("thread_history_1","INSERT INTO thread_turns VALUES ('d','another','inProgress',4,\(stamp),NULL);")
do {
    // Keep both tied turns for the reader. The original query's first match can
    // depend on the index, so choosing the lowest rowid here is not equivalent.
    var db: OpaquePointer?
    let path = sandbox.appendingPathComponent(".codex/thread_history_1.sqlite").path
    check(sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
    defer { sqlite3_close(db) }
    func tiedTurns(batch: Bool) -> [String] {
        let query = CodexReader.latestTurnsSQL(cutoff:0, targetCount:2, batch:batch)
        var stmt: OpaquePointer?
        check(sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        let copy = unsafeBitCast(-1, to:sqlite3_destructor_type.self)
        check(sqlite3_bind_text(stmt, 1, "d", -1, copy) == SQLITE_OK)
        check(sqlite3_bind_text(stmt, 2, "a", -1, copy) == SQLITE_OK)
        var ids = [String]()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if String(cString:sqlite3_column_text(stmt, 0)) == "d" {
                ids.append(String(cString:sqlite3_column_text(stmt, 5)))
            }
        }
        return ids
    }
    let original = tiedTurns(batch:false)
    check(original.count == 2 && tiedTurns(batch:true).sorted() == original.sorted())
    let tied = try codex.read(now)
    check(tied.first { $0.key == "d" }?.turnID == original.first)
}
// A single turn after a large rowid gap must refresh an already finished thread.
try database("thread_history_1","""
INSERT INTO thread_turns(rowid,thread_id,turn_id,status,rollout_ordinal,started_at,completed_at)
VALUES (10000,'d','5','completed',5,\(stamp),\(stamp));
""")
let gapped = try codex.read(now)
check(gapped.filter{$0.key=="d"}.map(\.turnID) == ["5"])
print("PASS Codex active, quiet, completion, restart, archive and worker exclusion")
try database("thread_history_1","""
ALTER TABLE thread_items ADD COLUMN item_type TEXT;
ALTER TABLE thread_items ADD COLUMN item_json TEXT;
INSERT INTO thread_items VALUES
 ('a','1',6,NULL,NULL,\(stamp*1000),'agentMessage','{"phase":"commentary","text":"- [x] Old turn"}'),
 ('a','7',7,NULL,NULL,\(stamp*1000),'commandExecution','{"cwd":"/tmp/one/child","command":"private"}'),
 ('a','7',8,NULL,NULL,\(stamp*1000),'agentMessage','{"phase":"commentary","text":"- [x] Read\\n- [~] Test\\n- [ ] Build\\n- [!] Ship"}'),
 ('a','7',9,NULL,NULL,\(stamp*1000),'agentMessage','{"phase":"commentary","text":"Tests running."}'),
 ('a','7',10,NULL,NULL,\(stamp*1000),'agentMessage','{"phase":"final_answer","text":"- [x] Final response"}'),
 ('a','7',11,NULL,NULL,\(stamp*1000),'userMessage','{"phase":"commentary","text":"- [x] User text"}'),
 ('a','7',12,NULL,NULL,\(stamp*1000),'reasoning','{"phase":"commentary","text":"- [x] Private text"}');
""")
let run = changed.first { $0.key == "a" }!
let detail = try codex.progress(for:run)
check(detail.update == "Tests running." && detail.tasks.map(\.status) == ["done","in-progress","pending","blocked"])
check(detail.workFolder == "/tmp/one/child")
check(SessionProgress.parse("```\n- [ ] example\n```").tasks.isEmpty)
let child = Checklist(path:"/tmp/one/child/.taskmaster/tasks/tasks.json",tag:"master",tasks:[],updated:now)
let sibling = Checklist(path:"/tmp/one/ch/.taskmaster/tasks/tasks.json",tag:"master",tasks:[],updated:now)
check(detail.roadmaps(for:run,among:[sibling,child]) == [child])
check(detail.roadmaps(for:run,among:[sibling]).isEmpty)
check(SessionProgress().roadmaps(for:run,among:[child]).isEmpty)
print("PASS current-turn checklist, visible update only, exact workspace matching")
let path = ".claude/projects/folder/test-1.jsonl"
let file = sandbox.appendingPathComponent(path)
let iso = ISO8601DateFormatter()
func at(_ seconds:Int) -> String { iso.string(from:now.addingTimeInterval(Double(seconds))) }
let start = #"{"type":"user","cwd":"/tmp/project","timestamp":"\#(at(-540))","message":{"content":"Never display me"}}"# + "\n"
let waiting = #"{"type":"assistant","timestamp":"\#(at(-5))","message":{"content":[{"type":"tool_use","name":"AskUserQuestion"}],"stop_reason":"tool_use"}}"# + "\n"
let tool = #"{"type":"user","timestamp":"\#(at(-2))","message":{"content":[{"type":"tool_result"}]}}"# + "\n"
let end = #"{"type":"assistant","timestamp":"\#(at(0))","message":{"stop_reason":"end_turn"}}"# + "\n"
try put(path,start+waiting)
try put("Library/Application Support/Claude/claude-code-sessions/a/b/local_example.json",#"{"cliSessionId":"test-1","title":"Cross project","createdAt":\#((stamp-3600)*1000),"lastActivityAt":\#(recent*1000)}"#)
let claude = ClaudeReader(home:sandbox)
let q = try claude.read(now)
check(q.count==1 && q[0].title=="Cross project" && q[0].phase == .waiting)
try put(path,start+waiting+tool+end.prefix(17))
let p = try claude.read(now)
check(p.count==1 && p[0].phase == .running && p[0].long(now))
try put(path,start+waiting+tool+end)
let final = try claude.read(now)
check(final[0].phase == .finished && final[0].long(now))
print("PASS Claude waiting, matching desktop, tool result, split line, duration and completion")
try put(".claude/tasks/test-1/1.json",#"{"id":"1","subject":"First","status":"in_progress"}"#)
try put(".claude/tasks/test-1/2.json",#"{"id":"2","subject":"Second","status":"pending","blockedBy":["1"]}"#)
let blocked = try claude.progress(for:q[0])
check(blocked.tasks.map(\.status) == ["in-progress","blocked"])
try put(".claude/tasks/test-1/1.json",#"{"id":"1","subject":"First","status":"completed"}"#)
let unblocked = try claude.progress(for:q[0])
check(unblocked.tasks.map(\.status) == ["done","pending"])
print("PASS Claude Code task list, status change and dependency release")
let taskPath = "Projects/One/.taskmaster/tasks/tasks.json"
try put(taskPath,#"{"master":{"tasks":[{"title":"A","status":"done"},{"title":"B","status":"blocked"},{"title":"C","status":"deferred"}]},"beta":{"tasks":[{"title":"D","status":"in-progress"}]}}"#)
let projects = Projects(root:sandbox)
let boards = projects.read(now:now,changes:[],sites:[],codex:codex,force:true)
check(boards.count==2 && boards.map(\.count).reduce(0,+)==3 && boards.map(\.blocked).reduce(0,+)==1)
try put(taskPath,"{")
let failed = projects.read(now:now,changes:[],sites:[],codex:codex,force:true)
check(failed.isEmpty && projects.unreadable==1)
try put(taskPath,#"{"tasks":[{"title":"A","status":"review"}]}"#)
print("PASS Task Master multi-tag, deferred, blocked, malformed and legacy cases")
var time:Date?
var observed = false
let monitor = Monitor(root:sandbox) { data in
    print("Stream report",data.live.count,data.warnings)
    if time == nil {
        check(data.boards.count==1 && data.live.count==1)
        time = Date()
        let cp = Process()
        cp.executableURL = URL(fileURLWithPath:"/bin/cp")
        cp.arguments = [sandbox.appendingPathComponent("fixture").path,file.deletingLastPathComponent().appendingPathComponent("new.jsonl").path]
        try! cp.run()
    } else if data.live.count==2 && !observed {
        observed = true
        print("PASS file event detected a new session in",Int(Date().timeIntervalSince(time!)*1000),"ms")
    }
}
try put("fixture",start+waiting+tool)
monitor.start()
let deadline = Date().addingTimeInterval(8)
while Date()<deadline && !observed { RunLoop.current.run(until:Date().addingTimeInterval(0.05)) }
check(observed)
var refreshed = false
try put(taskPath,#"{"tasks":[{"title":"Changed","status":"done"}]}"#)
var report: Snapshot?
let manual = Monitor(root:sandbox) { report = $0 }
manual.setVisible(true)
manual.setExpanded([run.id])
manual.refresh { refreshed = true }
let timeout = Date().addingTimeInterval(5)
while Date() < timeout && !refreshed { RunLoop.current.run(until:Date().addingTimeInterval(0.05)) }
check(refreshed && report?.boards.first?.done == 1)
check(report?.sessions.first(where:{$0.id == run.id})?.progress == detail)
check(report?.sessions.first(where:{$0.key == "test-1"})?.progress == nil)
print("PASS manual refresh, expanded session data and collapsed privacy")
let offline = ClaudeReader(home:sandbox)
let previous = try offline.read(Date())
try put(".claude/projects/folder/another.jsonl",start + tool)
let rediscovered = try offline.read(Date().addingTimeInterval(6))
check(rediscovered.count == previous.count + 1)
print("PASS discovery without a file event")

let project = Checklist(path:child.path,tag:child.tag,tasks:[
    .init(title:"Project-only milestone",status:"blocked")
],updated:now)
var thread = run
thread.progress = detail
var view = Snapshot(sessions:[thread],boards:[project,sibling],now:now)
check(view.projectChecklists(for:"Now").isEmpty)
check(view.sessions[0].progress?.tasks == detail.tasks)
view.sessions[0].phase = .finished
check(detail.roadmaps(for:thread,among:view.projectChecklists(for:"Now")).isEmpty)
for tab in ["Recent","Changes"] {
    check(detail.roadmaps(for:thread,among:view.projectChecklists(for:tab)) == [project])
}
view.sessions = []
check(view.projectChecklists(for:"Now").isEmpty && view.boards.count == 2)
print("PASS project lists stay out of Now during a run, after completion and when empty")
let preview = Checklist.Item.preview(detail.tasks)
check(preview == detail.tasks)
let longPlan = Array(repeating:Checklist.Item(title:"Completed",status:"done"),count:10) + detail.tasks
let short = Checklist.Item.preview(longPlan)
check(short.count == 5 && short[0].status == "in-progress" && short[1].status == "pending")
print("PASS checklist priority and compact preview")

try database("thread_history_1","""
INSERT INTO thread_items VALUES
 ('a','7',13,NULL,NULL,\(stamp*1000),'agentMessage','{"phase":"commentary","text":"Tested.\\n- [x] Read\\n- [x] Test\\n- [~] Build\\n- [!] Ship"}'),
 ('a','7',14,NULL,NULL,\(stamp*1000),'agentMessage','{"phase":"commentary","text":"::browser-complete{title=foo}"}');
""")
let fresh = try codex.progress(for:run)
check(fresh.tasks.map(\.status) == ["done","done","in-progress","blocked"] && fresh.update == "Tested.")
let openMenu = Monitor(root:sandbox) { report = $0 }
report = nil
openMenu.setVisible(true)
let opened = Date().addingTimeInterval(3)
while Date() < opened && report == nil { RunLoop.current.run(until:Date().addingTimeInterval(0.05)) }
check(report?.sessions.first(where:{$0.id == run.id})?.progress == fresh)
check(report?.sessions.first(where:{$0.phase == .finished})?.progress == nil)
try database("thread_history_1","""
INSERT INTO thread_items VALUES ('a','7',15,NULL,NULL,\(stamp*1000),'agentMessage','{"phase":"commentary","text":"Building now."}');
""")
let retained = try codex.progress(for:run)
check(retained.update == "Building now." && retained.tasks == fresh.tasks)
try database("thread_history_1","INSERT INTO thread_turns VALUES ('a','8','inProgress',3,\(stamp),NULL);")
let nextRun = try codex.read(Date()).first { $0.key == "a" }!
let reset = try codex.progress(for:nextRun)
check(reset.tasks.isEmpty && reset.update.isEmpty)
print("PASS menu-open progress without expansion, full checklist replacement, prose retention and turn reset")

let born = nextRun.start!
let early = born.addingTimeInterval(299)
let late = born.addingTimeInterval(300)
check(reset.gap(for:nextRun,at:early) == nil)
check(reset.gap(for:nextRun,at:late) == "No turn checklist yet")
try database("thread_history_1","""
INSERT INTO thread_items VALUES
('a','8',16,NULL,NULL,\((stamp+10)*1000),'agentMessage','{"phase":"commentary","text":"- [~] Build"}'),
('a','8',17,NULL,NULL,\((stamp+11)*1000),'commandExecution','{"cwd":"/tmp/one"}'),
('a','8',18,NULL,NULL,\((stamp+12)*1000),'mcpToolCall','{}');
WITH RECURSIVE rows(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM rows WHERE n < 35)
INSERT INTO thread_items SELECT 'a','8',18+n,NULL,NULL,\((stamp+290)*1000),'agentMessage','{"phase":"commentary","text":"Still working."}' FROM rows;
""")
let staleTime = late.addingTimeInterval(10)
let stale = try codex.progress(for:nextRun,now:staleTime)
check(stale.tasks.count == 1 && stale.update == "Still working.")
check(stale.gap(for:nextRun,at:late) == nil)
check(stale.gap(for:nextRun,at:staleTime) == "Checklist last updated 5m ago · 2 tool calls since then")
check(stale.gap(for:final[0],at:staleTime) == nil)
try database("thread_history_1","INSERT INTO thread_items VALUES ('a','8',55,NULL,NULL,\((stamp+310)*1000),'agentMessage','{\"phase\":\"commentary\",\"text\":\"- [x] Build\"}');")
let current = try codex.progress(for:nextRun,now:staleTime)
check(current.gap(for:nextRun,at:staleTime) == nil && current.tasks.first?.status == "done")
print("PASS automatic missing/stale detection, long turns, actual activity counts, and recovery")
do {
    let sample = Session(provider:.codex,key:"fallback",title:"Activity",folder:"",start:born,last:late,phase:.running,turnID:"8")
    try database("thread_history_1","""
        INSERT INTO thread_items VALUES
        ('fallback','8',1,NULL,NULL,\((stamp+15)*1000),'commandExecution','{"command":"private"}'),
        ('fallback','8',2,NULL,NULL,\((stamp+30)*1000),'commandExecution','{"status":"failed"}'),
        ('fallback','8',3,NULL,NULL,\((stamp+31)*1000),'webSearch','{}'),
        ('fallback','8',4,NULL,NULL,\((stamp+32)*1000),'reasoning','{"text":"- [x] private"}'),
        ('fallback','9',5,NULL,NULL,\((stamp+33)*1000),'fileChange','{}');
        """)
    let before = try codex.progress(for:sample,now:early)
    let activity = try codex.progress(for:sample,now:late)
    let custom = try codex.progress(for:sample,now:early,staleMinutes:3)
    check(before.activity.isEmpty && activity.activity == custom.activity)
    check(activity.activity.map(\.label) == ["1 web search","2 commands"] && activity.tasks.isEmpty)
    check(stale.activity.count == 2 && current.activity.isEmpty)
    try database("thread_history_1","""
        INSERT INTO thread_items VALUES
        ('fallback','8',6,NULL,NULL,\((stamp+301)*1000),'plan','{"text":"- [x] Test\\n- [ ] Ship"}'),
        ('fallback','8',7,NULL,NULL,\((stamp+302)*1000),'agentMessage','{"phase":"commentary","text":"New note"}');
        """)
    let recovered = try codex.progress(for:sample,now:staleTime)
    check(recovered.activity.isEmpty && recovered.tasks.map(\.title) == ["Test","Ship"] && recovered.update == "New note")
    try database("thread_history_1","""
        INSERT INTO thread_items VALUES
        ('fallback','8',8,NULL,NULL,\((stamp+303)*1000),'plan','{"text":"- [~] Ship"}'),
        ('fallback','8',9,NULL,NULL,NULL,'agentMessage','{"phase":"commentary","text":"Undated"}'),
        ('fallback','8',10,NULL,NULL,\((stamp+305)*1000),'agentMessage','invalid');
        """)
    // Keep a writer open and initialize the WAL files for the read-only connection.
    var writer: OpaquePointer?
    check(sqlite3_open(sandbox.appendingPathComponent(".codex/thread_history_1.sqlite").path,&writer) == SQLITE_OK)
    defer { sqlite3_close(writer) }
    for mode in ["wal", "delete"] {
        var statement: OpaquePointer?
        check(sqlite3_prepare_v2(writer,"PRAGMA journal_mode=\(mode)",-1,&statement,nil) == SQLITE_OK)
        check(sqlite3_step(statement) == SQLITE_ROW)
        check(String(cString:sqlite3_column_text(statement,0)) == mode)
        check(sqlite3_finalize(statement) == SQLITE_OK)
        check(sqlite3_exec(writer,"SELECT 1 FROM thread_items LIMIT 1",nil,nil,nil) == SQLITE_OK)
        let newerPlan = try codex.progress(for:sample,now:staleTime)
        check(newerPlan.tasks.map(\.title) == ["Ship"] && newerPlan.update == "New note")
        check(newerPlan.updateDate == recovered.updateDate && newerPlan.taskDate == born.addingTimeInterval(303))
        let latest = try codex.progress(for:nextRun,now:staleTime)
        check(latest == current)
    }
    print("PASS hook-free activity, custom warning threshold, plan recovery and no invented steps")
}


check(nextRun.threadStart == Date(timeIntervalSince1970:Double(stamp-7200)))
check(q[0].threadStart == Date(timeIntervalSince1970:Double(stamp-3600)))
func orderedExample(_ key:String, _ created:Int?, _ started:Int, _ last:Int, _ phase:Phase = .running) -> Session {
    Session(provider:.codex,key:key,title:key,folder:"",start:now.addingTimeInterval(Double(started)),
            last:now.addingTimeInterval(Double(last)),phase:phase,
            threadStart:created.map { now.addingTimeInterval(Double($0)) })
}
let older = orderedExample("old",-7200,-20,-15)
let newer = orderedExample("new",-600,-500,-1)
let tie = orderedExample("same",-600,-480,0)
let fallback = orderedExample("fallback",nil,-10,-2)
let oldFinish = orderedExample("earlier",-40,-39,-25,.finished)
let newFinish = orderedExample("later",-300,-299,-10,.finished)
let expected = ["old","new","same","fallback","later","earlier"]
check([tie,newFinish,older,fallback,newer,oldFinish].sorted(by:Session.displayOrder).map(\.key) == expected)
let resumed = orderedExample("old",-7200,0,0)
check([oldFinish,newer,resumed,tie,newFinish,fallback].sorted(by:Session.displayOrder).map(\.key) == expected)
print("PASS oldest thread first across updates, resumed turns, ties, missing creation date and recent finishes")

do {
    var book = ChangeBook()
    var options = Preferences()
    var run = older
    let question = orderedExample("question",-800,-400,-350,.waiting)
    let quiet = orderedExample("idle",-900,-600,-230).effective(at:now)!
    let failed = orderedExample("failure",-200,-190,-14,.failed)
    let stopped = orderedExample("stop",-100,-50,-15,.stopped)
    book.start(Snapshot(sessions:[run],now:now))
    func rows(_ tab:String) -> [Session] {
        book.threads([quiet,stopped,failed,run,question],for:tab,at:now,options:options)
    }
    check(rows("Now") == [run,question])
    check(rows("Recent") == [failed,stopped,quiet] && quiet.phase == .quiet)
    options.hideQuiet = true
    check(rows("Recent") == [failed,stopped] && rows("Now") == [run,question])
    options.longOnly = true
    check(rows("Now") == [question])
    options.longOnly = false
    run.phase = .finished
    run.sourceUnread = true
    run.outputs = [URL(fileURLWithPath:"/tmp/report.pdf")]
    check(rows("Now") == [question] && rows("Recent").contains(run))
    check(rows("Changes").contains(run) && book.unread(run))
    run.isAutomation = true
    run.inboxStamp = 123
    book.pins.insert(run.id)
    book.snoozes[run.id] = now.addingTimeInterval(600)
    check(rows("Now") == [question] && rows("Recent").first == run)
    run = resumed
    check(rows("Now").contains(run) && !rows("Recent").contains(run))
    print("PASS Now only includes active runs and input requests. Recent receives quiet, ended, failed, stopped, pinned and snoozed results.")
}

do {
    var book = ChangeBook()
    var options = Preferences()
    options.historyHours = 1
    var run = older
    var automation = newFinish
    automation.isAutomation = true
    automation.sourceUnread = true
    var expired = orderedExample("expired",-8000,-7000,-3700,.finished)
    expired.sourceUnread = true
    var quiet = orderedExample("silent",-900,-600,-240,.quiet)
    quiet.sourceUnread = true
    func recent() -> [Session] {
        book.threads([run,automation,expired,quiet],for:"Recent",at:now,options:options)
    }
    book.start(Snapshot(sessions:[run],now:now))
    check(recent() == [automation,quiet] && !book.unread(quiet))
    run.phase = .finished
    run.sourceUnread = true
    check(recent() == [automation,run,quiet])
    book.markSeen([run,automation],at:now)
    check(recent() == [automation,run,quiet] && book.unread(automation))
    run.sourceUnread = false
    check(recent() == [automation,run,quiet])
    automation.sourceUnread = false
    check(recent() == [automation,run,quiet])
    run.sourceUnread = nil
    check(recent() == [automation,run,quiet])
    options.historyHours = 4
    check(recent() == [automation,run,quiet,expired])
    print("PASS Recent keeps finished and quiet threads in order across reads, reviews and missing receipts")
}

do {
    var book = ChangeBook()
    let options = Preferences()
    let since = now.addingTimeInterval(-300)
    book.start(Snapshot(sessions:[],now:since))
    var run = older
    run.turnID = "first"
    run.progress = SessionProgress(tasks:[.init(title:"Test checkout",status:"in-progress")])
    func changes() -> [Session] {
        book.threads([run],for:"Changes",at:now,options:options)
    }
    check(changes().isEmpty)
    run.phase = .finished
    run.sourceUnread = true
    check(changes() == [run])
    run.sourceUnread = false
    check(changes().isEmpty && !book.unread(run))
    check(book.threads([run],for:"Recent",at:now,options:options) == [run])
    run.isAutomation = true
    check(changes().isEmpty)
    run.isAutomation = false
    run.sourceUnread = true
    let previous = run
    run.turnID = "follow-up"
    run.phase = .running
    check(changes().isEmpty && book.threads([run],for:"Now",at:now,options:options) == [run])
    run.progress?.tasks = [.init(title:"Earlier step",status:"done"),.init(title:"Retest",status:"in-progress")]
    book.reconcile([run], after:[previous])
    check(changes().isEmpty && book.since == since)
    run.progress?.tasks[1] = .init(title:"Retest",status:"done")
    check(book.change(run)?.steps == 1)
    run.phase = .waiting
    run.inputRequest = "Which version?"
    check(book.change(run)?.detail == "Which version?")
    let pending = run
    run.inputRequest = nil
    run.phase = .running
    book.reconcile([run], after:[pending])
    check(changes().isEmpty)
    run.progress?.tasks.append(.init(title:"Access needed",status:"blocked"))
    check(book.change(run)?.label == "Blocked")
    run.phase = .finished
    run.sourceUnread = true
    check(changes() == [run])
    run.sourceUnread = false
    book.reconcile([run], after:[])
    run.sourceUnread = nil
    let restored = try JSONDecoder().decode(ChangeBook.self,from:JSONEncoder().encode(book))
    check(restored.change(run) == nil && !restored.unread(run))
    run.turnID = "third"
    check(restored.change(run) == nil)
    run.sourceUnread = true
    check(restored.change(run) != nil)
    print("PASS Changes clears reads, reruns and answered questions but retains subsequent steps, blockers and results")
}

do {
    var book = ChangeBook()
    book.start(Snapshot(sessions:[],now:now.addingTimeInterval(-3600)))
    let options = Preferences()
    let cli = Session(provider:.claude,key:"job",title:"Job",folder:"",start:now,last:now,phase:.finished)
    var desktop = Session(provider:.claude,key:"desktop",title:"Thread",folder:"",start:now,last:now,
                          phase:.finished,desktopID:"local_thread")
    desktop.outputs = [sandbox.appendingPathComponent("report.md")]
    var result = orderedExample("late-receipt",nil,-300,-1,.finished)
    var automation = result
    automation.isAutomation = true
    let unknown = [cli,desktop,result]
    check(book.threads(unknown,for:"Recent",at:now,options:options).count == unknown.count)
    // Finishes stay out of Changes until Rollcall starts following Claude.
    check(!unknown.contains(where:book.unread))
    check(book.threads(unknown,for:"Changes",at:now,options:options).isEmpty)
    book.followClaude(Snapshot(sessions:unknown,now:now))
    check(!unknown.contains(where:book.unread))
    check(book.threads(unknown,for:"Changes",at:now,options:options).isEmpty)
    check(book.change(automation) == nil && !book.unread(automation))
    result.sourceUnread = true
    check(book.change(result) != nil && book.unread(result))
    result.sourceUnread = false
    check(book.change(result) == nil && !book.unread(result))
    for state in [Phase.failed,.waiting] {
        desktop.phase = state
        check(book.change(desktop) != nil && !book.unread(desktop))
    }
    print("PASS Only confirmed unread finishes count. Unknown results stay in Recent, failures and questions remain visible.")
}

do {
    func claude(_ key:String,_ started:Int,_ last:Int,_ phase:Phase = .finished) -> Session {
        Session(provider:.claude,key:key,title:key,folder:"",start:now.addingTimeInterval(Double(started)),
                last:now.addingTimeInterval(Double(last)),phase:phase)
    }
    func moment(_ seconds:Int) -> Date { now.addingTimeInterval(Double(seconds)) }
    func restarted(_ book:ChangeBook) throws -> ChangeBook {
        try JSONDecoder().decode(ChangeBook.self,from:JSONEncoder().encode(book))
    }
    let before = claude("before",-900,-700)
    let active = claude("active",-800,-601,.running)
    var book = ChangeBook()
    book.start(Snapshot(sessions:[before,active],now:moment(-600)))
    book.followClaude(Snapshot(sessions:[before,active],now:moment(-600)))
    func keys(_ sessions:[Session],_ seconds:Int = 0) -> [String] {
        book.threads(sessions,for:"Changes",at:moment(seconds),options:Preferences()).map(\.key)
    }

    // A thread that ended before setup isn't news, even if its log turns up later.
    check(keys([before,claude("found later",-900,-650)]).isEmpty && !book.unread(before))
    let ended = claude("active",-800,-300)
    check(keys([ended]) == ["active"] && book.unread(ended) && book.change(ended)?.label == "Finished")
    // Subagents can go silent just before setup, so the finish carries an earlier time.
    check(keys([claude("active",-800,-601)]) == ["active"])

    // Only a finish that was on screen is cleared, and a restart keeps both states.
    let other = claude("other",-500,-250)
    let shown = [ended.id:Checkpoint(ended)]
    check(!book.reviewProgress([ended.id:Checkpoint(active)],in:[ended],at:now))
    check(book.clearsWhenSeen(ended) && book.reviewProgress(shown,in:[ended,other],at:now))
    check(!book.reviewProgress(shown,in:[ended,other],at:now) && !book.clearsWhenSeen(ended))
    check(keys([ended,other]) == ["other"] && !book.unread(ended))
    book = try restarted(book)
    check(keys([ended,other]) == ["other"])
    // The prompt of a long turn can be missing from the part of the log read after a restart.
    let unknownStart = Session(provider:.claude,key:"active",title:"",folder:"",start:nil,last:ended.last,phase:.finished)
    check(keys([unknownStart]).isEmpty && !book.unread(unknownStart))

    // Resuming moves the thread to Now. Its next finish counts again, seen or not.
    for previous in [ended,other] {
        let again = claude(previous.key,-100,-90,.running)
        book.reconcile([again],after:[previous])
        check(keys([again]).isEmpty)
        let second = claude(previous.key,-100,-50)
        check(!book.reviewProgress([previous.id:Checkpoint(previous)],in:[second],at:now))
        check(keys([second]) == [previous.key])
    }
    // Work can also continue in the same turn, such as after a stop hook.
    book.markSeen([ended])
    check(keys([claude("active",-800,-200)]) == ["active"])

    // Snoozed and hidden finishes wait, even when Mark Seen clears the rest.
    let snoozed = claude("snoozed",-400,-200), hidden = claude("hidden",-400,-210)
    book.snoozes[snoozed.id] = moment(60)
    book.setHidden(hidden.id,true)
    let all = Snapshot(sessions:[snoozed,hidden,other],now:now)
    check(keys(book.visible(all).sessions) == ["other"])
    check(!book.reviewProgress([snoozed.id:Checkpoint(snoozed),hidden.id:Checkpoint(hidden)],in:all.sessions,at:now))
    book.markSeen([other],at:now)
    check(keys(book.visible(all).sessions).isEmpty)
    book = try restarted(book)
    check(keys(book.visible(all).sessions,61) == ["snoozed"])
    book.setHidden(hidden.id,false)
    check(keys(all.sessions,61) == ["snoozed","hidden"])
    book.markSeen([snoozed,hidden])
    check(keys(all.sessions,61).isEmpty)

    // Updating Rollcall must not fill Changes with finishes from before the update.
    var updated = ChangeBook()
    updated.start(Snapshot(sessions:[active],now:moment(-600)))
    let saved = try JSONEncoder().encode(updated)
    check(!String(decoding:saved,as:UTF8.self).contains("claudeSince"))
    updated = try JSONDecoder().decode(ChangeBook.self,from:saved)
    updated.followClaude(Snapshot(sessions:[ended,other],now:moment(-200)))
    check(updated.since == moment(-600) && updated.change(ended) == nil && updated.change(other) == nil)
    check(updated.change(claude("other",-190,-100)) != nil)

    // Codex still needs its own receipt.
    let codexEnd = orderedExample("codex-end",-400,-300,-100,.finished)
    check(!book.unread(codexEnd) && book.change(codexEnd) == nil && !book.clearsWhenSeen(codexEnd))
    print("PASS finished Claude threads show in Changes until seen, across setup, updates, restarts, resumes, snoozing and hiding")
}

do {
    var book = ChangeBook()
    let since = now.addingTimeInterval(-600)
    book.start(Snapshot(sessions:[],now:since))
    var shown = older
    shown.turnID = "first"
    shown.progress = SessionProgress(tasks:[.init(title:"First",status:"done")])
    var offscreen = newer
    offscreen.progress = shown.progress
    let rows = [shown.id:Checkpoint(shown)]
    var next = shown
    next.progress?.tasks.append(.init(title:"Second",status:"done"))
    var changed = next
    changed.turnID = "another"
    check(!book.reviewProgress(rows,in:[changed],at:now))
    changed = shown
    changed.progress?.tasks = [.init(title:"Replacement",status:"done")]
    check(!book.reviewProgress(rows,in:[changed],at:now))
    for phase in [Phase.waiting,.finished,.failed,.quiet] {
        changed = next
        changed.phase = phase
        changed.sourceUnread = true
        check(!book.reviewProgress(rows,in:[changed],at:now) && book.change(changed) != nil)
    }
    changed = next
    changed.progress?.tasks.append(.init(title:"Approval",status:"blocked"))
    check(!book.reviewProgress(rows,in:[changed],at:now) && book.change(changed)?.label == "Blocked")
    book.setHidden(shown.id,true)
    check(!book.reviewProgress(rows,in:[shown],at:now))
    book.setHidden(shown.id,false)
    book.snoozes[shown.id] = now.addingTimeInterval(60)
    check(!book.reviewProgress(rows,in:[shown],at:now))
    book.snoozes.removeAll()
    check(book.reviewProgress(rows,in:[next,offscreen],at:now))
    check(book.change(next)?.steps == 1 && book.change(next)?.detail == "Second")
    check(book.change(offscreen)?.steps == 1 && book.since == since)
    check(book.reviewProgress([next.id:Checkpoint(next)],in:[next],at:now))
    check(!book.reviewProgress(rows,in:[next],at:now))
    let restored = try JSONDecoder().decode(ChangeBook.self,from:JSONEncoder().encode(book))
    check(restored.change(next) == nil && restored.change(offscreen)?.steps == 1)
    print("PASS Reviewed progress survives restart without clearing new steps, unseen rows, reruns or requests")
}

do {
    var book = ChangeBook()
    let options = Preferences()
    var snapshot = Snapshot(sessions:[older,newer,tie],now:now)
    book.start(snapshot)
    book.pins.insert(older.id)
    let legacy = try JSONEncoder().encode(book)
    check(!String(decoding:legacy,as:UTF8.self).contains("hiddenIDs"))
    book = try JSONDecoder().decode(ChangeBook.self,from:legacy)
    check(book.hidden.isEmpty && book.pins == [older.id])
    book.togglePin(newer.id)
    book.togglePin(tie.id)
    func rows(_ tab:String) -> [Session] {
        book.threads(book.visible(snapshot).sessions,for:tab,at:now,options:options)
    }
    check(rows("Now") == [tie,newer,older])
    book.snoozes[tie.id] = now.addingTimeInterval(600)
    check(!book.inSnoozedGroup(tie,at:now) && book.snoozed(tie,at:now))
    book.setHidden(tie.id,true)
    check(rows("Now") == [newer,older] && book.visible(snapshot).live.count == 2)
    snapshot.sessions[2].phase = .waiting
    snapshot.sessions[2].turnID = "follow-up"
    check(book.visible(snapshot).inputCount == 0 && rows("Now") == [newer,older])
    book.snoozes[tie.id] = nil
    snapshot.sessions[2].phase = .finished
    snapshot.sessions[2].sourceUnread = true
    snapshot.sessions[2].isAutomation = true
    let saved = try JSONEncoder().encode(book)
    book = try JSONDecoder().decode(ChangeBook.self,from:saved)
    check(book.hidden == [tie.id] && rows("Recent").isEmpty && rows("Changes").isEmpty)
    check(!rows("Recent").contains(where:book.unread))
    check(snapshot.sessions[2].sourceUnread == true && book.pins.contains(tie.id))
    book.setHidden(tie.id,false)
    check(rows("Recent").first?.id == tie.id && rows("Changes").first?.id == tie.id)
    check(rows("Recent").filter(book.unread) == [snapshot.sessions[2]])
    snapshot.sessions[2] = tie
    check(rows("Now") == [tie,newer,older])
    book.togglePin(tie.id)
    book.togglePin(newer.id)
    check(rows("Now") == [older,newer,tie])
    print("PASS pin order, unpin, snooze, hide and restore across turns, counts, unread state and restart with legacy pins")
}

do {
    let row = orderedExample("recent-age",nil,-300,0,.finished)
    check(row.recentAge(at:now.addingTimeInterval(59)) == "Less than a minute ago")
    check(row.recentAge(at:now.addingTimeInterval(60)) == "1m ago")
    check(row.recentAge(at:now.addingTimeInterval(3599)) == "59m ago")
    check(row.recentAge(at:now.addingTimeInterval(3600)) == "1h ago")
    check(row.recentAge(at:now.addingTimeInterval(6071)) == "1h 41m ago")
    print("PASS Recent timestamps stay stable between minute boundaries")
}

var disclosure = RowDisclosure()
let showing: Set<String> = ["running","quiet","board"]
let defaults: Set<String> = ["running","board"]
check(disclosure.hasOpenRows(showing,previews:defaults))
disclosure.set(["otherTab"],expanded:true)
disclosure.set(showing,expanded:false)
check(!disclosure.hasOpenRows(showing,previews:defaults))
check(disclosure.collapsed == showing && disclosure.expanded == ["otherTab"])
disclosure.set(showing,expanded:true)
check(disclosure.expanded == showing.union(["otherTab"]) && disclosure.collapsed.isEmpty)
disclosure.set(["running"],expanded:false)
check(!disclosure.hasOpenRows(["running"],previews:defaults))
check(disclosure.hasOpenRows(showing,previews:defaults))
check(!disclosure.hasOpenRows([],previews:defaults))
print("PASS collapse hides previews, expand restores details, filtered and other-tab rows retain their state")

do {
    let project = sandbox.appendingPathComponent("Signal Project")
    let document = project.appendingPathComponent("Review (1).pdf")
    try put("Signal Project/Review (1).pdf","fixture")
    try put("Signal Project/hidden.sh","fixture")
    try put("Signal Project/.private.txt","fixture")
    try put("Other/escape.pdf","fixture")
    let alias = project.appendingPathComponent("alias.pdf")
    try fm.createSymbolicLink(at:alias,withDestinationURL:sandbox.appendingPathComponent("Other/escape.pdf"))
    let links = "[PDF](Review%20(1).pdf) [same](\(document.path)) [script](hidden.sh) [hidden](.private.txt) [out](../Other/escape.pdf) [alias](alias.pdf) [url](https://example.org/report.pdf)"
    check(Deliverables.links(in:links,folder:project.path).map(\.path) == [document.path])
    check(Deliverables.validated(alias,folder:project.path) == nil)
    check(sessions.first { $0.key == "d" }?.isAutomation == true)
    check(sessions.allSatisfy { $0.sourceUnread == nil && $0.readRevision == nil })
    let sqlPath = project.path.replacingOccurrences(of:"'",with:"''")
    try database("state_5","""
        CREATE TABLE thread_read_receipts(thread_id TEXT PRIMARY KEY, first_unread_turn TEXT, revision TEXT, last_published_turn TEXT);
        INSERT INTO thread_read_receipts VALUES('d','5','revision-1','5'),('b','1','revision-2','1');
        UPDATE threads SET cwd='\(sqlPath)' WHERE id='d';
        """)
    try database("thread_history_1","""
        INSERT INTO thread_items VALUES
        ('b','2',13,NULL,NULL,\(stamp*1000),'agentMessage','{"phase":"final_answer","questions":[{"title":"Choose"}],"delivery":"async"}'),
        ('b','2',14,NULL,NULL,\(stamp*1000),'commandExecution','{}'),
        ('d','5',20,NULL,NULL,\(stamp*1000),'agentMessage','{"phase":"final_answer","text":"[PDF](Review%20(1).pdf)"}'),
        ('d','5',21,NULL,NULL,\(stamp*1000),'userMessage','{"phase":"final_answer","text":"[private](never.pdf)"}');
        """)
    let snapshot = try codex.read(now,force:true)
    let first = snapshot.first { $0.key == "d" }
    check(first?.outputs.map(\.path) == [document.path])
    check(first?.sourceUnread == true && first?.readRevision == "revision-1")
    check(snapshot.first { $0.key == "b" }?.phase == .waiting)
    check(snapshot.first { $0.key == "b" }?.inputRequest == "Choose")
    check(snapshot.first { $0.key == "b" }?.readRevision == nil)
    try database("thread_history_1","""
        INSERT INTO thread_items VALUES
        ('b','2',15,NULL,NULL,\(stamp*1000),'agentMessage','{"phase":"final_answer","delivery":"async","questions":[],"text":"FYI"}');
        """)
    let notice = try codex.read(now)
    check(notice.first { $0.key == "b" }?.inputRequest == "Choose")
    try database("thread_history_1","""
        INSERT INTO thread_items VALUES
        ('b','2',16,NULL,NULL,\(stamp*1000),'agentMessage','{"questions":[{"title":"  "},{"title":"Next"}]}');
        """)
    let multi = try codex.read(now)
    check(multi.first { $0.key == "b" }?.inputRequest == "Answer a question in Codex · +1 more")
    try database("thread_history_1","""
        INSERT INTO thread_items VALUES
        ('b','2',17,NULL,NULL,\(stamp*1000),'agentMessage','{"phase":"final_answer","text":"Finished?"}');
        """)
    let cleared = try codex.read(now)
    check(cleared.first { $0.key == "b" }?.phase == .running)
    try database("thread_history_1","""
        INSERT INTO thread_items VALUES
        ('b','2',18,NULL,NULL,\(stamp*1000),'agentMessage','{"questions":[{"title":"Another question"}]}');
        """)
    try database("state_5","UPDATE thread_read_receipts SET first_unread_turn=NULL, revision='seen' WHERE thread_id='d';")
    try database("thread_history_1","INSERT INTO thread_items VALUES('b','2',19,NULL,NULL,\(stamp*1000),'userMessage','{}');")
    let updated = try codex.read(now)
    check(updated.first { $0.key == "d" }?.sourceUnread == false)
    check(updated.first { $0.key == "d" }?.readRevision == "seen")
    check(updated.first { $0.key == "b" }?.phase == .running)
    try database("state_5","UPDATE thread_read_receipts SET first_unread_turn=NULL WHERE thread_id='b';")
    let staleRead = try codex.read(now).first { $0.key == "b" }
    check(staleRead != nil && staleRead?.sourceUnread == nil && staleRead?.readRevision == nil)
    try put(".claude/projects/folder/signal.jsonl",
        #"{"type":"assistant","cwd":"\#(project.path)","timestamp":"\#(at(-1))","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"[PDF](Review%20(1).pdf)"}]}}"# + "\n")
    try put("Library/Application Support/Claude/claude-code-sessions/a/b/local_signal.json",
        #"{"cliSessionId":"signal","sessionId":"local_signal","lastActivityAt":\#(stamp*1000)}"#)
    try put("Library/Application Support/Claude/claude-code-sessions/a/b/local_noLog.json",
        #"{"cliSessionId":"noLog","sessionId":"local_noLog","lastActivityAt":\#(stamp*1000)}"#)
    let desktopSessions = try claude.read(now,force:true)
    let matched = desktopSessions.first { $0.key == "signal" }
    check(matched?.desktopID == "local_signal" && matched?.outputs.map(\.path) == [document.path])
    check(desktopSessions.first { $0.key == "noLog" }?.desktopID == "local_noLog")
    try put("Library/Application Support/Claude/claude-code-sessions/a/b/local_noLog.json",
        #"{"cliSessionId":"noLog","sessionId":"local_noLog","latestUserFrameAt":\#((stamp-90)*1000),"lastTurnEdgeAt":\#((stamp-60)*1000),"lastActivityAt":\#(stamp*1000)}"#)
    let endedRecord = try claude.read(now,force:true).first { $0.key == "noLog" }
    check(endedRecord?.phase == .finished && endedRecord?.last == Date(timeIntervalSince1970:Double(stamp-60)))
    let inboxFolder = sandbox.appendingPathComponent(".codex/sqlite")
    try fm.createDirectory(at:inboxFolder,withIntermediateDirectories:true)
    func inboxSQL(_ sql: String) {
        var db: OpaquePointer?
        check(sqlite3_open(inboxFolder.appendingPathComponent("codex.db").path,&db) == 0)
        defer { sqlite3_close(db) }
        check(sqlite3_exec(db,sql,nil,nil,nil)==0)
    }
    inboxSQL("""
        CREATE TABLE automation_runs(thread_id TEXT PRIMARY KEY,status TEXT,updated_at INTEGER,read_at INTEGER);
        INSERT INTO automation_runs VALUES('d','PENDING_REVIEW',123,NULL);
        """)
    let pendingRun = try codex.read(now).first { $0.key == "d" }
    check(pendingRun?.inboxStamp == 123 && pendingRun?.sourceUnread == true)
    inboxSQL("UPDATE automation_runs SET read_at=456")
    let readRun = try codex.read(now).first { $0.key == "d" }
    check(readRun?.inboxStamp == 123 && readRun?.sourceUnread == false)
    inboxSQL("UPDATE automation_runs SET status='ARCHIVED', read_at=NULL")
    let archivedRun = try codex.read(now).first { $0.key == "d" }
    check(archivedRun?.inboxStamp == nil && archivedRun?.sourceUnread == false)
    inboxSQL("UPDATE automation_runs SET status='ACCEPTED', read_at=654")
    let acceptedRun = try codex.read(now).first { $0.key == "d" }
    check(acceptedRun?.inboxStamp == nil && acceptedRun?.sourceUnread == false)
    print("PASS automation flags, current-turn receipts, explicit questions, safe output links and Claude desktop IDs")
}
do {
    let key = UUID().uuidString
    var item = Session(provider:.codex, key:key, title:"Private thread", folder:"/one", start:now, last:now, phase:.running, turnID:"abc")
    item.progress = SessionProgress(tasks:[.init(title:"Private task", status:"in-progress")])
    var book = ChangeBook()
    book.start(Snapshot(sessions:[item],now:now))
    check(book.change(item) == nil)
    item.progress?.tasks[0] = .init(title:"Private task",status:"done")
    check(book.change(item)?.steps == 1)
    item.phase = .finished
    item.isAutomation = true
    check(!book.unread(item))
    item.inboxStamp = 1234
    item.sourceUnread = true
    check(book.change(item) == Change(label:"Finished",steps:1,detail:"Private task"))
    book.markSeen([item],at:now)
    check(book.change(item) == nil && book.unread(item))
    book.pins.insert(key)
    book.snoozes[item.id] = now.addingTimeInterval(600)
    let encoded = try JSONEncoder().encode(book)
    check(!String(decoding:encoded,as:UTF8.self).contains("Private"))
    let restored = try JSONDecoder().decode(ChangeBook.self,from:encoded)
    check(restored.snoozed(item,at:now) && !restored.snoozed(item,at:now.addingTimeInterval(601)))
    check(restored.pins.contains(key) && restored.change(item) == nil)
    var prefs = Preferences()
    prefs.quietHours = true
    check(prefs.silent(hour:23) && prefs.silent(hour:7) && !prefs.silent(hour:8))
    prefs.excluded = ["/one"]
    check(!prefs.includes(item) && !prefs.includes("/one/project") && prefs.includes("/one-two"))
    check(!prefs.alert(.waiting))
    prefs.alerts = true
    check(prefs.alert(.waiting) && !prefs.alert(.running) && !prefs.alert(.quiet))
    print("PASS persistent changes, private checkpoints, read vs seen, snoozing, exclusions and alert settings")

    let root = sandbox.appendingPathComponent(".codex")
    var db:OpaquePointer?
    check(sqlite3_open(root.appendingPathComponent("sqlite/codex.db").path,&db)==0)
    defer {sqlite3_close(db)}
    func executeSQL(_ sql:String) { check(sqlite3_exec(db,sql,nil,nil,nil)==0) }
    func readCount(_ sql:String) -> Int {
        var stmt:OpaquePointer?
        check(sqlite3_prepare_v2(db,sql,-1,&stmt,nil)==0)
        defer { sqlite3_finalize(stmt) }
        check(sqlite3_step(stmt)==SQLITE_ROW)
        return Int(sqlite3_column_int(stmt,0))
    }
    executeSQL("INSERT INTO automation_runs VALUES('untouched','PENDING_REVIEW',1235,NULL)")
    executeSQL("INSERT INTO automation_runs VALUES('\(key)','PENDING_REVIEW',1235,NULL)")
    check(AutomationRead.mark(item,root:root) != nil)
    check(readCount("SELECT COUNT(*) FROM automation_runs WHERE status='PENDING_REVIEW' AND read_at IS NOT NULL") == 0)
    try database("state_5","INSERT INTO threads VALUES('\(key)','Inbox fixture','/tmp/two',0,'','vscode','automation',\(stamp-900))")
    try database("thread_history_1","INSERT INTO thread_turns VALUES('\(key)','abc','completed',1,\(stamp-300),\(recent))")
    let pending = try codex.read(now,force:true).first { $0.key == key }
    check(pending?.sourceUnread == true && pending?.inboxStamp == 1235)
    guard let selected = pending, AutomationRead.supports(selected) else { fatalError("Missing inbox read action") }
    item = selected
    executeSQL("CREATE TRIGGER test AFTER UPDATE ON automation_runs BEGIN UPDATE automation_runs SET status='ARCHIVED'; END")
    check(AutomationRead.mark(item,root:root) != nil)
    executeSQL("DROP TRIGGER test")
    check(AutomationRead.mark(item,root:root) == nil)
    check(AutomationRead.mark(item,root:root) != nil)
    check(readCount("SELECT COUNT(*) FROM automation_runs WHERE status='PENDING_REVIEW' AND read_at IS NOT NULL") == 1)
    check(readCount("SELECT COUNT(*) FROM automation_runs WHERE status='ACCEPTED' AND read_at=654") == 1)
    check(readCount("SELECT COUNT(*) FROM automation_runs WHERE thread_id='\(key)' AND read_at>0 AND status='PENDING_REVIEW' AND updated_at=1235") == 1)
    let reread = try codex.read(now).first { $0.key == key }
    check(reread?.sourceUnread == false && reread?.inboxStamp == 1235)
    item = reread!
    book.markRead(item)
    check(!book.unread(item))
    item.turnID = "new"
    item.sourceUnread = true
    check(book.unread(item) && book.change(item) != nil)
    print("PASS one selected automation read timestamp, stale and repeated clicks rejected, other rows untouched")

    let ids = (0..<4).map { _ in UUID().uuidString }
    func addRun(_ id:String) throws {
        executeSQL("INSERT INTO automation_runs VALUES('\(id)','PENDING_REVIEW',5678,NULL)")
        try database("state_5","INSERT INTO threads VALUES('\(id)','Bulk fixture','/tmp/two',0,'','vscode','automation',\(stamp-900))")
        try database("thread_history_1","INSERT INTO thread_turns VALUES('\(id)','bulk','completed',1,\(stamp-300),\(recent))")
    }
    for id in ids.prefix(3) { try addRun(id) }
    let before = try codex.read(now,force:true)
    let selectedRuns = before.filter { ids.prefix(2).contains($0.key) && AutomationRead.supports($0) }
    check(selectedRuns.count == 2)
    try addRun(ids[3]) // Arrived after selection. Another run was outside the search.
    var ordinary = selectedRuns[1]
    ordinary.isAutomation = false
    var running = selectedRuns[1]
    running.phase = .running
    for invalid in [[], [selectedRuns[0],ordinary], [selectedRuns[0],running], [selectedRuns[0],selectedRuns[0]]] {
        check(AutomationRead.markAll(invalid,root:root) != nil)
    }
    executeSQL("UPDATE automation_runs SET updated_at=5679 WHERE thread_id='\(selectedRuns[1].key)'")
    check(AutomationRead.markAll(selectedRuns,root:root) != nil)
    check(readCount("SELECT count(*) FROM automation_runs WHERE updated_at>=5678 AND read_at IS NOT NULL") == 0)
    let current = try codex.read(now,force:true).filter { ids.prefix(2).contains($0.key) && AutomationRead.supports($0) }
    check(current.count == 2 && AutomationRead.markAll(current,root:root) == nil)
    check(AutomationRead.markAll(current,root:root) != nil)
    let after = try codex.read(now)
    for (index,id) in ids.enumerated() {
        check(after.first { $0.key == id }?.sourceUnread == (index >= 2))
    }
    check(readCount("SELECT count(*) FROM automation_runs WHERE status='PENDING_REVIEW' AND read_at IS NOT NULL AND updated_at>=5678") == 2)
    check(readCount("SELECT count(*) FROM automation_runs WHERE thread_id='untouched' AND read_at IS NULL") == 1)
    check(readCount("SELECT count(*) FROM automation_runs WHERE status='ACCEPTED' AND read_at=654") == 1)
    print("PASS bulk automation reads, stale batch rollback, filtered and newly arrived runs preserved")
}

do {
    // The thread can finish before the inbox or the current turn's receipt appears.
    let thread = UUID().uuidString, automation = UUID().uuidString
    let ended = Int(Date().timeIntervalSince1970)
    try database("state_5","""
        INSERT INTO threads VALUES('\(thread)','Finished','/tmp/a',0,'','vscode','user',\(ended-600));
        INSERT INTO threads VALUES('\(automation)','Automation','/tmp/a',0,'','vscode','automation',\(ended-600));
        INSERT INTO thread_read_receipts VALUES('\(thread)',NULL,'old','old-turn');
        """)
    try database("thread_history_1","""
        INSERT INTO thread_turns VALUES('\(thread)','latest','completed',2,\(ended-10),\(ended));
        INSERT INTO thread_turns VALUES('\(automation)','auto','completed',2,\(ended-10),\(ended));
        """)
    var sawPending = false, sawConfirmed = false
    let watch = Monitor(root:sandbox) { data in
        guard let row = data.sessions.first(where: { $0.key == thread }),
              let run = data.sessions.first(where: { $0.key == automation }) else { return }
        if row.awaitingReceipt(at:data.now) && run.awaitingReceipt(at:data.now) {
            check(!row.awaitingReceipt(at:row.last.addingTimeInterval(16)))
            check(!AutomationRead.supports(run))
            sawPending = true
        }
        if !row.awaitingReceipt(at:data.now) && row.readRevision == "current" && row.sourceUnread == true &&
            !run.awaitingReceipt(at:data.now) && AutomationRead.supports(run) { sawConfirmed = true }
    }
    var options = Preferences()
    options.refreshSeconds = 60
    watch.configure(options)
    watch.start()
    watch.setVisible(true)
    let startDeadline = Date().addingTimeInterval(3)
    while !sawPending && Date() < startDeadline { RunLoop.current.run(until:Date().addingTimeInterval(0.015)) }
    check(sawPending)
    RunLoop.current.run(until:Date().addingTimeInterval(0.3))
    let arrival = Date()
    try database("state_5","UPDATE thread_read_receipts SET first_unread_turn='latest',revision='current',last_published_turn='latest' WHERE thread_id='\(thread)'")
    var inbox:OpaquePointer?
    check(sqlite3_open(sandbox.appendingPathComponent(".codex/sqlite/codex.db").path,&inbox)==SQLITE_OK)
    check(sqlite3_exec(inbox,"INSERT INTO automation_runs VALUES('\(automation)','PENDING_REVIEW',8999,NULL)",nil,nil,nil)==SQLITE_OK)
    sqlite3_close(inbox)
    while !sawConfirmed && Date().timeIntervalSince(arrival)<1.5 { RunLoop.current.run(until:Date().addingTimeInterval(0.01)) }
    check(sawConfirmed)
    let ms = Int(Date().timeIntervalSince(arrival)*1000)
    print("PASS late Codex and automation receipts arrived without manual refresh in",ms,"ms with checks set to 60s")
    watch.setVisible(false)
}

do {
    let defaults = UserDefaults(suiteName:"local.rollcall.setup-test-\(UUID().uuidString)")!
    check(SetupMode.initial(defaults) == .firstRun)
    defaults.setVolatileDomain(["seenTurns":Data()],forName:UserDefaults.argumentDomain)
    check(SetupMode.initial(defaults) == nil)
    defaults.setVolatileDomain(["displayOptions":Data()],forName:UserDefaults.argumentDomain)
    check(SetupMode.initial(defaults) == nil)
    var prefs = Preferences()
    prefs.theme = "Light"
    prefs.showClaude = false
    let empty = SourceSelection(prefs,mode:.firstRun,root:sandbox.appendingPathComponent("missing"))
    check(!empty.codex && !empty.claude && !empty.projects)
    var firstRun = SourceSelection(prefs,mode:.firstRun,root:sandbox)
    check(firstRun.codex && firstRun.claude && !firstRun.projects)
    let review = SourceSelection(prefs,mode:.review,root:sandbox)
    check(review.applying(to:prefs) == prefs)
    firstRun.claude = false
    let saved = firstRun.applying(to:prefs)
    check(saved.showCodex && !saved.showClaude && !saved.showProjects && saved.theme == "Light")
    // The setup switch starts off, adds only the needs-input alert and keeps alerts chosen in Settings.
    check(!firstRun.needsAlert && !saved.alerts && saved.finishAlert)
    firstRun.needsAlert = true
    var alerted = firstRun.applying(to:prefs)
    check(!alerted.alerts)
    alerted.alerts = true
    check(alerted.alert(.waiting) && ![Phase.finished,.failed,.quiet].contains(where:alerted.alert))
    var alertReview = SourceSelection(alerted,mode:.review,root:sandbox)
    check(alertReview.needsAlert && alertReview.applying(to:alerted) == alerted)
    alertReview.needsAlert = false
    check(!alertReview.applying(to:alerted).alerts)
    alerted.finishAlert = true
    let finishOnly = alertReview.applying(to:alerted)
    check(finishOnly.alert(.finished) && !finishOnly.alert(.waiting))
    alertReview.needsAlert = true
    check(alertReview.applying(to:finishOnly) == alerted)
    // A board outside the standard workspaces is discoverable only through Codex roots.
    let known = sandbox.appendingPathComponent("other-workspace")
    try put("other-workspace/.taskmaster/tasks/tasks.json",#"{"tasks":[{"title":"Codex only","status":"pending"}]}"#)
    try database("state_5","INSERT INTO project_roots VALUES('\(known.path.replacingOccurrences(of:"'",with:"''"))');")
    var result:Snapshot?
    let sources = Monitor(root:sandbox) { result = $0 }
    func readSources(_ selection:Preferences) -> Snapshot {
        result = nil
        sources.configure(selection)
        var ready = false
        sources.refresh { ready = true }
        let deadline = Date().addingTimeInterval(5)
        while !ready && Date()<deadline { RunLoop.current.run(until:Date().addingTimeInterval(0.02)) }
        check(ready)
        return result!
    }
    sources.configure(saved)
    sources.start(visible:true)
    let codexOnly = readSources(saved)
    check(codexOnly.sessions.contains { $0.provider == .codex } && codexOnly.boards.isEmpty)
    check(!codexOnly.sessions.contains { $0.provider == .claude })
    let both = readSources(prefs)
    check(both.boards.contains { $0.folder == known.path })
    prefs.showCodex = false
    prefs.showClaude = true
    let claudeOnly = readSources(prefs)
    check(claudeOnly.sessions.contains { $0.provider == .claude })
    check(!claudeOnly.sessions.contains { $0.provider == .codex })
    check(!claudeOnly.boards.contains { $0.folder == known.path })
    let none = readSources(empty.applying(to:prefs))
    check(none.sessions.isEmpty && none.boards.isEmpty && none.warnings.isEmpty)
    print("PASS first run, upgrade, review, selected readers, disabled project discovery and source changes")
}

do {
    var blocked = run
    blocked.progress = SessionProgress(tasks:[.init(title:"Pending certificate",status:"blocked")])
    var waiting = blocked
    waiting.phase = .waiting
    waiting.inputRequest = "Select a date"
    check(Snapshot(sessions:[blocked]).nowSummary == "0 running · 1 blocked")
    check(Snapshot(sessions:[run,blocked,waiting]).nowSummary == "1 running · 1 needs input · 1 blocked")
    check(blocked.notificationTitle == "Blocked" && waiting.notificationTitle == "Needs input")
    check(waiting.needsAttention && !waiting.blockedRun)
    print("PASS blocked tasks stay distinct from explicit questions in counts and notification titles")
}

do {
    // The host conversation can be idle for days while its attached thread runs.
    try database("state_5","""
        ALTER TABLE threads ADD COLUMN attached_thread_parent_id TEXT;
        INSERT INTO threads VALUES
        ('host','Audio project','/tmp/host',0,'','vscode','user',\(stamp-172800),NULL),
        ('child','Test captions','/tmp/child',0,'','vscode','user',\(stamp-2000),'host');
        """)
    try database("thread_history_1","""
        INSERT INTO thread_turns VALUES ('child','live','inProgress',1,\(stamp-80),NULL);
        INSERT INTO thread_items VALUES ('child','live',1,NULL,NULL,\(stamp*1000),'agentMessage','{"phase":"commentary","text":"- [~] Check microphone"}');
        """)
    let reader = CodexReader(sandbox.appendingPathComponent(".codex"))
    let active = try reader.read(now).filter { ["host","child"].contains($0.key) }
    check(active.count == 1 && active[0].key == "child" && active[0].turnID == "live")
    let child = active[0]
    check(child.fullTitle == "Audio project › Test captions" && child.parent?.id == "Codexhost")
    check(child.phase == .running && child.threadStart == Date(timeIntervalSince1970:Double(stamp-2000)))
    let progress = try reader.progress(for:child)
    check(progress.tasks.map(\.title) == ["Check microphone"])
    var book = ChangeBook()
    book.setHidden("Codexhost",true)
    let filtered = book.visible(Snapshot(sessions:active))
    check(filtered.sessions.count == 1 && filtered.sessions[0].fullTitle == "Test captions")
    book.setHidden(child.id,true)
    check(book.visible(Snapshot(sessions:active)).sessions.isEmpty)
    var options = Preferences()
    options.excluded = ["/tmp/host"]
    var snapshot: Snapshot?
    let monitor = Monitor(root:sandbox) { snapshot = $0 }
    monitor.configure(options)
    monitor.start()
    let deadline = Date().addingTimeInterval(5)
    while snapshot == nil && Date()<deadline { RunLoop.current.run(until:Date().addingTimeInterval(0.02)) }
    check(snapshot?.sessions.first { $0.key == "child" }?.fullTitle == "Test captions")
    try database("state_5","UPDATE threads SET name='Audio tests' WHERE id='host'")
    let renamed = try reader.read(now).first { $0.key == "child" }
    check(renamed?.fullTitle == "Audio tests › Test captions")
    try database("state_5","UPDATE threads SET archived=1 WHERE id='host'")
    let archived = try reader.read(now).first { $0.key == "child" }
    check(archived?.fullTitle == "Test captions")
    print("PASS attached Codex conversation keeps both titles, one active row, child identity and progress, hidden, excluded and archived parent privacy")
}

do {
    let home = sandbox.appendingPathComponent("Waits")
    func event(_ seconds:Int,_ type:String,_ message:String) -> String {
        #"{"type":"\#(type)","timestamp":"\#(at(seconds))","message":\#(message)}"# + "\n"
    }
    func call(_ seconds:Int,_ name:String,_ ids:[String] = ["a"]) -> String {
        ids.map { event(seconds,"assistant",#"{"id":"m\#(seconds)","stop_reason":"tool_use","content":[{"type":"tool_use","id":"\#($0)","name":"\#(name)"}]}"#) }.joined()
    }
    func result(_ seconds:Int,_ id:String = "a") -> String {
        event(seconds,"user",#"{"content":[{"type":"tool_result","tool_use_id":"\#(id)"}]}"#)
    }
    func subagent(_ key:String,_ file:String,_ seconds:Int) throws {
        let path = "Waits/.claude/projects/sample/\(key)/subagents/\(file).jsonl"
        try put(path,"")
        // Only the file time counts, so an unreadable log still shows activity.
        try fm.setAttributes([.modificationDate:now.addingTimeInterval(Double(seconds)),.posixPermissions:0],ofItemAtPath:sandbox.appendingPathComponent(path).path)
    }
    let prompt = event(-80000,"user",#"{"content":"Start"}"#)
    let logs = [
        "permission": call(-400,"Edit"),
        "command": call(-4000,"Bash"),
        "parallel": call(-400,"Bash",["a","b"]) + result(-395),
        "overnight": call(-11*3600,"Bash"),
        "agents": call(-4000,"Agent"),
        "agentsSilent": call(-4000,"Agent"),
        "closed": call(-12*3600-60,"Bash"),
        "answered": call(-500,"Bash") + result(-400),
        "interrupted": call(-500,"Bash") + event(-400,"user",#"{"content":"Stop"}"#),
        "missed": call(-500,"Bash") + event(-400,"assistant",#"{"id":"next","content":[{"type":"text"}]}"#),
    ]
    for (key,log) in logs { try put("Waits/.claude/projects/sample/\(key).jsonl",prompt + log) }
    try subagent("agents","agent-1",-900)
    try subagent("agents","workflows/run/agent-2",-5)
    try subagent("agentsSilent","agent-1",-400)
    try subagent("closed","agent-1",-12*3600-60)
    let reader = ClaudeReader(home:home)
    let codexCall = orderedExample("codex",-900,-600,-400).effective(at:now)!
    var snapshot = Snapshot(sessions:try reader.read(now).compactMap { $0.effective(at:now) } + [codexCall],now:now)
    func found(_ key:String) -> Session { snapshot.sessions.first { $0.key == key }! }
    func note(_ key:String) -> String? { SessionProgress().gap(for:found(key),at:now) }
    check(note("permission") == "No output for 6m. May need permission")
    check(note("command") == "No output for 1h 6m. May need permission")
    check(note("parallel") == "No output for 6m. May need permission")
    check(note("overnight") == "No output for 11h 0m. May need permission")
    check(note("agents") == nil && found("agents").phase == .running && now.timeIntervalSince(found("agents").last) < 10)
    check(note("agentsSilent") == "No output for 6m. May need permission")
    let active = Set(["permission","command","parallel","overnight","agents","agentsSilent"])
    let quiet = Set(["closed","answered","interrupted","missed","codex"])
    check(quiet.allSatisfy { found($0).phase == .quiet })
    check(quiet.subtracting(["codex"]).allSatisfy { note($0) == nil } && note("codex") == "No turn checklist yet")
    var book = ChangeBook()
    book.start(Snapshot(now:now.addingTimeInterval(-90000)))
    func keys(_ tab:String) -> Set<String> {
        Set(book.threads(snapshot.sessions,for:tab,at:now,options:Preferences()).map(\.key))
    }
    check(keys("Now") == active && keys("Recent") == quiet && keys("Changes") == quiet)
    check(snapshot.live.count == 6 && snapshot.inputCount == 0 && snapshot.nowSummary == "6 running")
    book.snoozes[found("permission").id] = now.addingTimeInterval(600)
    check(book.inSnoozedGroup(found("permission"),at:now) && keys("Now") == active)
    book.setHidden(found("permission").id,true)
    check(book.visible(snapshot).live.count == 5)
    // A subagent that writes again counts as active on a later check.
    try fm.setAttributes([.modificationDate:now.addingTimeInterval(14)],ofItemAtPath:home.appendingPathComponent(".claude/projects/sample/agentsSilent/subagents/agent-1.jsonl").path)
    let later = now.addingTimeInterval(16)
    check(try reader.read(later).first { $0.key == "agentsSilent" }?.last == now.addingTimeInterval(14))
    // Alerts keep their original timing, and going quiet later isn't a second change.
    check(found("permission").alertPhase(at:now) == .quiet && found("closed").alertPhase(at:now) == .quiet)
    check(found("agents").alertPhase(at:now) == .running)
    let resumed = try ClaudeReader(home:home).read(now.addingTimeInterval(-350)).first { $0.key == "permission" }!
    check(resumed.silence(at:now.addingTimeInterval(-350)) == nil && resumed.alertPhase(at:now.addingTimeInterval(-350)) == .running)
    // A turn can end while its subagents keep working. It isn't finished until they go quiet.
    func ending(_ seconds:Int) -> String { event(seconds,"assistant",#"{"id":"end","stop_reason":"end_turn"}"#) }
    for key in ["between","after","handedBack","alone"] {
        try put("Waits/.claude/projects/sample/\(key).jsonl",prompt + ending(-20))
    }
    try subagent("between","agent-1",-190)
    try subagent("between","agent-2",-30)
    try subagent("after","agent-1",-5)
    try subagent("handedBack","agent-1",-400)
    let turns = try ClaudeReader(home:home).read(now)
    func turn(_ key:String) -> Session { turns.first { $0.key == key }! }
    for key in ["between","after"] {
        check(turn(key).phase == .running && turn(key).alertPhase(at:now) == .running && turn(key).effective(at:now)?.phase == .running)
        check(book.change(turn(key)) == nil)
    }
    for key in ["handedBack","alone"] {
        check(turn(key).phase == .finished && turn(key).last == turn("alone").last)
    }
    let holding = ClaudeReader(home:home)
    func expect(_ key:String,_ phase:Phase,after seconds:Int,last:Int) throws {
        let s = try holding.read(now.addingTimeInterval(Double(seconds))).first { $0.key == key }!
        check(s.phase == phase && abs(s.last.timeIntervalSince(now) - Double(last)) < 1)
    }
    try expect("between",.running,after:145,last:-20)
    // A write between two looks counts, however recent the last look was.
    try subagent("between","agent-1",148)
    try expect("between",.running,after:152,last:148)
    try expect("between",.running,after:327,last:148)
    try expect("between",.finished,after:329,last:148)
    book.followClaude(Snapshot(now:now))
    let quietEnd = try holding.read(now.addingTimeInterval(340)).first { $0.key == "between" }!
    check(quietEnd.alertPhase(at:now.addingTimeInterval(340)) == .finished && book.change(quietEnd)?.label == "Finished")
    // Notes that Claude logs after the reply don't make it a new finish.
    let bookkeeping = #"{"type":"system","subtype":"turn_duration","timestamp":"\#(at(-10))"}"# + "\n"
    try put("Waits/.claude/projects/sample/alone.jsonl",prompt + ending(-20) + bookkeeping)
    check(try ClaudeReader(home:home).read(now).first { $0.key == "alone" }?.last == turn("alone").last)
    try put("Waits/.claude/projects/sample/alone.jsonl",prompt + bookkeeping)
    check(try ClaudeReader(home:home).read(now).first { $0.key == "alone" }?.phase == .finished)

    snapshot.sessions = try ClaudeReader(home:home).read(now.addingTimeInterval(13*3600)).compactMap { $0.effective(at:now.addingTimeInterval(13*3600)) }
    check(snapshot.live.isEmpty)
    print("PASS unanswered Claude tool calls and active subagents stay in Now, abandoned and quiet threads leave, Codex unchanged")
}

do {
    let home = sandbox.appendingPathComponent("Export")
    let files = ["Library/Application Support/Rollcall","Rollcall"].map { home.appendingPathComponent($0 + "/threads.json") }
    func saved() throws -> [String] { try files.map { try String(contentsOf:$0,encoding:.utf8) } }
    var options = try JSONSerialization.jsonObject(with:JSONEncoder().encode(Preferences())) as! [String:Any]
    check(options["exportThreads"] == nil)
    options["exportThreads"] = true
    check(try JSONDecoder().decode(Preferences.self,from:JSONSerialization.data(withJSONObject:options)).exportThreads == true)

    var shown = older, secret = newer, child = tie
    shown.title = "Shown thread"
    secret.title = "Secret thread"
    child.title = "Child thread"
    child.parent = .init(id:secret.id,title:secret.title,folder:secret.folder)
    let snapshot = Snapshot(sessions:[shown,secret,child],now:now)
    var book = ChangeBook()

    // Off by default, and off clears files left by the version without a setting.
    for file in files { try put("Export/" + file.path.dropFirst(home.path.count + 1),"{}") }
    let export = ThreadExport(root:home)
    export.update(book.visible(snapshot),on:false)
    check(files.allSatisfy { !fm.fileExists(atPath:$0.path) })

    export.update(book.visible(snapshot),on:true)
    check(try saved().allSatisfy { $0.contains("Shown thread") && $0.contains("Secret thread") })
    // Hiding a thread rewrites the file at once and drops its title from attached rows.
    book.setHidden(secret.id,true)
    export.update(book.visible(snapshot),on:true)
    check(try saved().allSatisfy { $0.contains("Shown thread") && $0.contains("Child thread") && !$0.contains("Secret") })

    export.update(book.visible(snapshot),on:false)
    check(files.allSatisfy { !fm.fileExists(atPath:$0.path) })
    export.update(book.visible(snapshot),on:true)
    check(try saved().count == 2)
    print("PASS thread list file is off by default, leaves out hidden threads and is deleted when turned off")
}
