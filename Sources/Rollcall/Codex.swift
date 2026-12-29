import Foundation
import SQLite3

// Read visible assistant progress and final file links only. Never select prompts or reasoning.
private final class DB {
    var db: OpaquePointer?
    init(_ path: String) throws {
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db); db = nil; throw CocoaError(.fileReadNoPermission)
        }
        sqlite3_busy_timeout(db, 120)
    }
    deinit { sqlite3_close(db) }
    func query(_ sql: String, _ args: [String] = []) throws -> [[String]] {
        var result = [[String]]()
        try scan(sql, args) { row in
            result.append(row)
            return true
        }
        return result
    }
    func readProgress(_ sql: String, _ args: [String], while shouldContinue: ([String]) -> Bool) throws {
        // Outside WAL, finish the read before parsing so writers can commit.
        if try query("PRAGMA journal_mode").first?.first == "wal" {
            try scan(sql, args, while: shouldContinue)
        } else {
            for row in try query(sql, args) {
                if !shouldContinue(row) { break }
            }
        }
    }
    private func scan(_ sql: String, _ args: [String], while shouldContinue: ([String]) -> Bool) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw CocoaError(.fileReadCorruptFile) }
        defer { sqlite3_finalize(statement) }
        for (i, arg) in args.enumerated() {
            sqlite3_bind_text(statement, Int32(i+1), arg, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                let row = (0..<sqlite3_column_count(statement)).map { index in
                    sqlite3_column_text(statement, index).map { String(cString:$0) } ?? ""
                }
                if !shouldContinue(row) { return }
            case SQLITE_DONE: return
            default: throw CocoaError(.fileReadUnknown)
            }
        }
    }
}

final class CodexReader {
    private var cache = [String:Session]()
    private var indexed = Date.distantPast
    private var highWater: Int64 = 0
    let root: URL
    init(_ root: URL = home.appendingPathComponent(".codex")) { self.root = root }
    private func database(_ prefix: String) throws -> DB {
        let files = try fm.contentsOfDirectory(atPath:root.path).filter {
            $0.hasPrefix(prefix + "_") && $0.hasSuffix(".sqlite") && Int($0.dropFirst(prefix.count+1).dropLast(7)) != nil
        }
        guard let file = files.max(by: { $0.localizedStandardCompare($1) == .orderedAscending }) else { throw CocoaError(.fileNoSuchFile) }
        return try DB(root.appendingPathComponent(file).path)
    }
    func roots() throws -> [String] {
        try database("state").query("""
        SELECT DISTINCT cwd FROM threads WHERE archived = 0 AND source NOT LIKE '%subagent%'
        UNION SELECT path FROM project_roots
        """).compactMap(\.first)
    }
    static func addedThreadsSQL(after highWater: Int64, newest: Int64) -> String {
        // DISTINCT may scan the whole thread index on idle polls, but that index can win on catch-up.
        // Cap the span even for high starting rowids. Gaps only affect the hint, never the result.
        let (span, overflow) = newest.subtractingReportingOverflow(highWater)
        let seek = span == 0 || (!overflow && (1...512).contains(span) && span <= highWater)
        let hint = seek ? " NOT INDEXED" : ""
        return "SELECT DISTINCT thread_id FROM thread_turns\(hint) WHERE rowid>\(highWater)"
    }
    static func latestTurnsSQL(cutoff: Int, targetCount: Int, batch: Bool = true) -> String {
        let select = """
          SELECT t.thread_id,t.status,t.started_at,t.completed_at,
                 (SELECT max(coalesce(i.completed_at_ms,0),coalesce(i.started_at_ms,0),i.created_at_ms)
                    FROM thread_items i WHERE i.thread_id=t.thread_id AND i.turn_id=t.turn_id
                    ORDER BY i.rollout_ordinal DESC LIMIT 1), t.turn_id
        """
        if batch && targetCount > 1 {
            // Compute max once per target, not once per historical turn. Keep
            // every tied row so the reader can detect an ambiguous result.
            let values = Array(repeating:"(?)",count:targetCount).joined(separator:",")
            return """
              WITH targets(id) AS (VALUES \(values)), latest(id,ordinal) AS MATERIALIZED (
                  SELECT id, (SELECT max(p.rollout_ordinal) FROM thread_turns p WHERE p.thread_id=targets.id)
                  FROM targets
              )
              \(select)
              FROM latest JOIN thread_turns t ON t.thread_id=latest.id AND t.rollout_ordinal=latest.ordinal
            """
        }
        let ids = Array(repeating:"?",count:targetCount).joined(separator:",")
        let filter = targetCount == 0 ? "(t.status='inProgress' OR t.completed_at >= \(cutoff))" : "t.thread_id IN (\(ids))"
        return """
          \(select)
          FROM thread_turns t WHERE \(filter)
             AND t.rollout_ordinal=(SELECT max(p.rollout_ordinal) FROM thread_turns p WHERE p.thread_id=t.thread_id)
        """
    }
    func read(_ now: Date, force: Bool = false) throws -> [Session] {
        let history = try database("thread_history")
        let state = try database("state")
        let cutoff = Int(now.timeIntervalSince1970)-86400
        // Catch new turns by rowid, and refresh only those already in flight between full reads.
        let newest = Int64(try history.query("SELECT coalesce(max(rowid),0) FROM thread_turns").first?.first ?? "0") ?? 0
        let full = force || now.timeIntervalSince(indexed) > 120 || newest < highWater
        var targets = Set(cache.values.filter(\.ongoing).map(\.key))
        if !full {
            let added = try history.query(Self.addedThreadsSQL(after:highWater, newest:newest))
            targets.formUnion(added.compactMap(\.first))
            if targets.isEmpty { return withReceipts(state) }
        }
        let arguments = full ? [] : Array(targets)
        func latest(_ batch: Bool) throws -> [[String]] {
            try history.query(Self.latestTurnsSQL(cutoff:cutoff, targetCount:arguments.count, batch:batch), arguments)
        }
        var rows = try latest(true)
        // On a tie use the original lookup: SQLite's first row can depend on the index.
        if arguments.count > 1 && Set(rows.map { $0[0] }).count < rows.count {
            rows = try latest(false)
        }
        var next = full ? [:] : cache
        if !full { for id in targets { next.removeValue(forKey:id) } }
        let turns = Dictionary(rows.map { ($0[0],$0) }, uniquingKeysWith: { first,_ in first })
        let ids = Array(turns.keys)
        // Codex lists some conversations under a parent in its sidebar. Resolve the
        // title even if the parent did not run today. Older databases lack this link.
        let attached = try state.query("PRAGMA table_info(threads)").contains { $0[1] == "attached_thread_parent_id" }
        let parentKey = attached ? "t.attached_thread_parent_id" : "NULL"
        let names = try state.query("""
          SELECT t.id, t.name, t.cwd, t.rollout_path, t.created_at, t.thread_source, p.id, p.name, p.cwd
          FROM threads t LEFT JOIN threads p ON p.id=\(parentKey) AND p.id<>t.id AND p.archived=0
            AND p.source NOT LIKE '%subagent%' AND coalesce(p.thread_source,'') NOT IN ('subagent','guardian_review')
          WHERE t.archived=0 AND t.source NOT LIKE '%subagent%' AND coalesce(t.thread_source,'') NOT IN ('subagent','guardian_review')
          AND t.id IN (\(ids.map { _ in "?" }.joined(separator:",")))
        """,ids)
        let sessions = names.compactMap { info -> Session? in
            guard let row = turns[info[0]], let start = Double(row[2]) else { return nil }
            let phase: Phase
            var inputRequest: String?
            switch row[1] {
            case "inProgress":
                inputRequest = question(history, thread:info[0], turn:row[5])
                phase = inputRequest != nil ? .waiting : .running
            case "completed": phase = .finished
            case "interrupted": phase = .stopped
            case "failed": phase = .failed
            default: return nil
            }
            var stamp = Double(row[3]) ?? max(start, (Double(row[4]) ?? 0) / 1000)
            if phase == .running && info[3].hasPrefix(root.path + "/sessions/") {
                let written = modified(URL(fileURLWithPath:info[3])).timeIntervalSince1970
                // A historical session touched by an indexer is not new work.
                if written <= stamp + 180 { stamp = max(written,stamp) }
            }
            var session = Session(provider:.codex, key:info[0], title:displayTitle(info[1],provider:.codex,key:info[0]),
                folder:info[2], start:Date(timeIntervalSince1970:start), last:Date(timeIntervalSince1970:stamp), phase:phase, turnID:row[5],
                threadStart:Double(info[4]).map { Date(timeIntervalSince1970:$0) }, isAutomation:info[5] == "automation",inputRequest:inputRequest)
            if !info[6].isEmpty, !info[7].trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                session.parent = .init(id:Provider.codex.rawValue + info[6],
                    title:displayTitle(info[7],provider:.codex,key:info[6]), folder:info[8])
            }
            if phase == .finished {
                if !force, let old = cache[session.key], old.phase == .finished,
                   old.turnID == session.turnID, old.folder == session.folder, old.last == session.last {
                    session.outputs = old.outputs.compactMap { Deliverables.validated($0, folder:session.folder) }
                } else if let reply = try? history.query("""
                    SELECT substr(json_extract(item_json,'$.text'),1,32768) FROM thread_items
                    WHERE thread_id=? AND turn_id=? AND item_type='agentMessage'
                      AND json_extract(item_json,'$.phase')='final_answer'
                      AND coalesce(json_array_length(item_json,'$.questions'),0)=0
                    ORDER BY rollout_ordinal DESC LIMIT 1
                    """, [session.key,row[5]]).first?.first {
                    session.outputs = Deliverables.links(in:reply, folder:session.folder)
                }
            }
            return session
        }
        for session in sessions where session.effective(at:now) != nil { next[session.key] = session }
        cache = next
        highWater = newest
        if full { indexed = now }
        return withReceipts(state)
    }

    // Async notices can have phase=final_answer even while a question is open.
    // A user event or a synchronous final answer ends the pending request.
    private func question(_ db: DB, thread: String, turn: String) -> String? {
        let result = try? db.query("""
            SELECT CASE WHEN item_type='agentMessage' AND json_valid(item_json)
                   THEN json_extract(item_json,'$.questions') END
            FROM thread_items WHERE thread_id=? AND turn_id=? AND
              (item_type='userMessage' OR (item_type='agentMessage' AND
                CASE WHEN json_valid(item_json) THEN
                    json_array_length(item_json,'$.questions') > 0 OR
                    (json_extract(item_json,'$.phase')='final_answer' AND
                     coalesce(json_extract(item_json,'$.delivery'),'') != 'async')
                END))
            ORDER BY rollout_ordinal DESC LIMIT 1
            """, [thread,turn])
        guard let raw = result?.first?.first,
              let questions = try? JSONSerialization.jsonObject(with:Data(raw.utf8)) as? [Any],
              !questions.isEmpty else { return nil }
        let first = (questions.first as? [String:Any])?["title"] as? String
        let title = first?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
        let summary = title.isEmpty ? "Answer a question in Codex" : String(title.prefix(512))
        return questions.count == 1 ? summary : summary + " · +\(questions.count-1) more"
    }

    // Opening a completed conversation changes its receipt without creating a new turn.
    // Older installations lack receipts. In that case leave both values unknown.
    private func withReceipts(_ db: DB) -> [Session] {
        let ids = Array(cache.keys)
        guard !ids.isEmpty else { return [] }
        let rows = (try? db.query("""
            SELECT thread_id, first_unread_turn IS NOT NULL, revision, last_published_turn
            FROM thread_read_receipts WHERE thread_id IN (\(ids.map { _ in "?" }.joined(separator:",")))
            """,ids)) ?? []
        let receipts = Dictionary(rows.map { ($0[0],$0) },uniquingKeysWith:{ first,_ in first })
        // The automation inbox has its own read state, independent of the conversation.
        let runs = cache.values.filter(\.isAutomation).map(\.key)
        var inbox = [String:[String]]()
        if !runs.isEmpty, let automation = try? DB(root.appendingPathComponent("sqlite/codex.db").path),
           let pending = try? automation.query("""
               SELECT thread_id, status, read_at IS NULL, updated_at FROM automation_runs
               WHERE status IN ('PENDING_REVIEW','ACCEPTED','ARCHIVED') AND thread_id IN (\(runs.map { _ in "?" }.joined(separator:",")))
               """,runs) {
            for row in pending { inbox[row[0]] = row }
        }
        return cache.values.map { session in
            var result = session
            if let row = receipts[session.key], row[3] == session.turnID {
                result.sourceUnread = row[1] == "1"
                if !row[2].isEmpty { result.readRevision = row[2] }
            }
            if let run = inbox[session.key] {
                result.inboxStamp = run[1] == "PENDING_REVIEW" ? Int64(run[3]) : nil
                result.sourceUnread = run[1] == "PENDING_REVIEW" && run[2] == "1"
            }
            return result
        }
    }
}

extension CodexReader {
    func progress(for session: Session, now:Date = Date(), staleMinutes:Int = 5) throws -> SessionProgress {
        var progress = SessionProgress()
        guard let turn = session.turnID else { return progress }
        let history = try database("thread_history")
        // The turn index keeps reads bounded even for a long-lived thread.
        let key = [session.key, turn]
        let directory = try history.query("""
            SELECT json_extract(item_json,'$.cwd') AS folder FROM thread_items
            WHERE thread_id=? AND turn_id=? AND item_type='commandExecution'
              AND folder LIKE '/%' AND folder != ?
            ORDER BY rollout_ordinal DESC LIMIT 1
            """, key + [session.folder])
        progress.workFolder = directory.first?.first
        var after: String?
        try history.readProgress("""
            SELECT created_at_ms, substr(json_extract(item_json,'$.text'),1,16384) AS note, item_type
            FROM thread_items WHERE thread_id=? AND turn_id=? AND item_type IN ('agentMessage','plan')
              AND json_valid(item_json)
              AND (item_type='plan' OR json_extract(item_json,'$.phase')='commentary')
              AND length(trim(note)) > 0 AND note NOT LIKE '::browser-complete%'
            ORDER BY rollout_ordinal DESC
            """,key) { row in
            let date = Double(row[0]).map { Date(timeIntervalSince1970:$0/1000) }
            let (tasks,note) = SessionProgress.parse(row[1])
            if progress.updateDate == nil && row[2] == "agentMessage" {
                progress.updateDate = date
                progress.update = String(note.prefix(1200))
            }
            if progress.tasks.isEmpty && !tasks.isEmpty {
                progress.tasks = tasks
                progress.taskDate = date
                after = row[0]
            }
            return progress.tasks.isEmpty || progress.updateDate == nil
        }
        // Activity is independent of the reminder hook. Count events, never
        // task completions. Only read event types and timestamps, not arguments.
        if progress.gap(for:session,at:now,minutes:staleMinutes) != nil {
            let calls = try history.query("""
                SELECT item_type, count(*), max(coalesce(completed_at_ms,started_at_ms,created_at_ms))
                FROM thread_items WHERE thread_id=? AND turn_id=?
                AND item_type IN ('commandExecution','mcpToolCall','webSearch','fileChange','imageView','dynamicToolCall')
                AND created_at_ms > CAST(? AS INTEGER)
                GROUP BY item_type ORDER BY 3 DESC, item_type
                """,key + [after ?? "0"])
            progress.activity = calls.compactMap { row in
                guard let kind = SessionProgress.Event.Kind(rawValue:row[0]), let count = Int(row[1]),
                      let stamp = Double(row[2]) else { return nil }
                return .init(kind:kind,count:count,last:Date(timeIntervalSince1970:stamp/1000))
            }
        }
        return progress
    }
}
