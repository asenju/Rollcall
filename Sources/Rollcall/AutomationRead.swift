import Foundation
import SQLite3

/// Codex Desktop keeps local automation inbox receipts separately from thread receipts.
/// Only an explicit Mark Read click reaches this operation. Fail closed if the row
/// changed, the schema no longer matches, or the database has write side effects.
enum AutomationRead {
    static func supports(_ session: Session) -> Bool {
        session.provider == .codex && session.isAutomation && !session.ongoing &&
            session.sourceUnread == true && UUID(uuidString:session.key) != nil && session.inboxStamp != nil
    }

    static func mark(_ session: Session, root: URL = home.appendingPathComponent(".codex")) -> String? {
        markAll([session],root:root)
    }

    // Snapshot only the eligible rows shown at click time. Never run a blanket
    // inbox update. A stale receipt rolls back the entire selection.
    static func markAll(_ sessions: [Session], root: URL = home.appendingPathComponent(".codex")) -> String? {
        let unavailable = "Couldn’t verify the Codex inbox. Nothing was marked read."
        let stale = sessions.count == 1 ? "This run changed in Codex. Refresh and try again." :
            "An automation changed in Codex. Nothing was marked read. Refresh and try again."
        guard !sessions.isEmpty, sessions.allSatisfy(supports),
              Set(sessions.map(\.id)).count == sessions.count else { return unavailable }
        let file = root.appendingPathComponent("sqlite/codex.db")
        guard file.resolvingSymlinksInPath() == file.standardizedFileURL,
              (try? file.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile) == true else { return unavailable }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else { return unavailable }
        sqlite3_busy_timeout(db, 500)
        func exec(_ sql: String) -> Bool { sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK }
        guard exec("PRAGMA trusted_schema=OFF"), exec("BEGIN IMMEDIATE") else { return unavailable }
        var committed = false
        defer { if !committed { _ = exec("ROLLBACK") } }
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        let filter = "WHERE thread_id=?2 AND updated_at=?3 AND status='PENDING_REVIEW'"
        func statement(_ sql:String, session:Session, check:(OpaquePointer)->Bool) -> Bool {
            guard let stamp = session.inboxStamp else { return false }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil) == SQLITE_OK, let stmt else { return false }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt,1,timestamp)
            sqlite3_bind_text(stmt,2,session.key,-1,unsafeBitCast(-1,to:sqlite3_destructor_type.self))
            sqlite3_bind_int64(stmt,3,stamp)
            return check(stmt)
        }
        let sql = """
            UPDATE automation_runs SET read_at=?1 \(filter) AND read_at IS NULL
            AND NOT EXISTS (SELECT 1 FROM sqlite_master WHERE type='trigger' AND tbl_name='automation_runs')
            """
        for session in sessions {
            guard statement(sql,session:session,check:{ sqlite3_step($0) == SQLITE_DONE }) else { return unavailable }
            guard sqlite3_changes(db) == 1 else { return stale }
            guard statement("SELECT count(*) FROM automation_runs \(filter) AND read_at=?1",session:session,check:{
                sqlite3_step($0) == SQLITE_ROW && sqlite3_column_int($0,0) == 1
            }) else { return unavailable }
        }
        guard exec("COMMIT") else { return unavailable }
        committed = true
        return nil
    }
}
