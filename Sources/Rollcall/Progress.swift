import Foundation

struct SessionProgress: Equatable {
    var tasks = [Checklist.Item]()
    var taskDate: Date?
    var update = ""
    var updateDate: Date?
    var workFolder: String?
    var unavailable = false
    struct Event: Equatable, Identifiable {
        enum Kind: String {
            case commandExecution, mcpToolCall, webSearch, fileChange, imageView, dynamicToolCall
        }
        let kind: Kind
        let count: Int
        let last: Date
        var id: Kind { kind }
        var label: String {
            let names: (String,String)
            switch kind {
            case .commandExecution: names = ("command","commands")
            case .mcpToolCall: names = ("integration call","integration calls")
            case .webSearch: names = ("web search","web searches")
            case .fileChange: names = ("file edit","file edits")
            case .imageView: names = ("image view","image views")
            case .dynamicToolCall: names = ("tool call","tool calls")
            }
            return "\(count) \(count == 1 ? names.0 : names.1)"
        }
    }
    var activity = [Event]()
    var callsSinceChecklist: Int { activity.reduce(0) { $0 + $1.count } }

    // A recent message or a file save doesn't refresh this turn's checklist.
    func gap(for session:Session, at now:Date, minutes threshold:Int = 5) -> String? {
        if let silence = session.silence(at:now) { return silence }
        guard !unavailable, session.provider == .codex,
              session.phase == .running || session.phase == .quiet,
              let since = taskDate ?? session.start, now.timeIntervalSince(since) >= Double(threshold * 60) else { return nil }
        let minutes = Int(now.timeIntervalSince(since) / 60)
        let title = taskDate == nil ? "No turn checklist yet" : "Checklist last updated \(minutes)m ago"
        guard callsSinceChecklist > 0 else { return title }
        let calls = callsSinceChecklist == 1 ? "1 tool call" : "\(callsSinceChecklist) tool calls"
        return title + " · " + calls + (taskDate == nil ? "" : " since then")
    }

    // A workspace can contain many unrelated projects. Only use a directory the
    // session actually worked in, falling back to its own root. Never guess by title.
    func roadmaps(for session: Session, among boards: [Checklist]) -> [Checklist] {
        for path in [workFolder, session.folder].compactMap({ $0 }) where path.hasPrefix("/") {
            let matches = boards.filter { path == $0.folder || path.hasPrefix($0.folder + "/") }
            if let closest = matches.max(by: { $0.folder.count < $1.folder.count }) {
                return matches.filter { $0.folder == closest.folder }
            }
        }
        return []
    }

    // Only count explicit checklist entries. Narrative updates do not imply
    // that an unchecked task finished or that the next one has started.
    static func parse(_ message: String) -> (tasks:[Checklist.Item], note:String) {
        var note = [String]()
        var fenced = false
        var items = [Checklist.Item]()
        for line in message.components(separatedBy:.newlines) {
            let count = items.count
            defer { if items.count == count { note.append(line) } }
            var text = line.trimmingCharacters(in:.whitespaces)
            if text.hasPrefix("```") || text.hasPrefix("~~~") { fenced.toggle(); continue }
            if fenced { continue }
            if ["- ", "* ", "+ "].contains(String(text.prefix(2))) { text.removeFirst(2) }
            guard text.count > 4 else { continue }
            let status: String
            switch text.prefix(4).lowercased() {
            case "[x] ": status = "done"
            case "[ ] ": status = "pending"
            case "[~] ", "[>] ": status = "in-progress"
            case "[!] ": status = "blocked"
            default: continue
            }
            let title = text.dropFirst(4).trimmingCharacters(in:.whitespaces)
            if !title.isEmpty { items.append(.init(title:title, status:status)) }
        }
        return (items,note.joined(separator:"\n").trimmingCharacters(in:.whitespacesAndNewlines))
    }
}

extension ClaudeReader {
    private struct TaskFile: Decodable {
        let id, subject, status: String
        let blockedBy: [String]?
    }

    func progress(for session: Session) throws -> SessionProgress {
        var result = SessionProgress()
        let key = session.key
        guard !key.isEmpty, !key.contains("/"), key != ".", key != ".." else { return result }
        let dir = tasksRoot.appendingPathComponent(key)
        guard fm.fileExists(atPath:dir.path), dir.resolvingSymlinksInPath().path == dir.path else { return result }
        let files = try fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey,.contentModificationDateKey])
        var rows = [TaskFile]()
        for file in files where file.pathExtension == "json" {
            let info = try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey,.contentModificationDateKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? .max) < 1_000_000 else { continue }
            let row = try JSONDecoder().decode(TaskFile.self,from:Data(contentsOf:file))
            if row.status == "deleted" { continue }
            rows.append(row)
            if let date = info.contentModificationDate { result.taskDate = max(result.taskDate ?? .distantPast,date) }
        }
        let unfinished = Set(rows.filter { $0.status != "completed" }.map(\.id))
        result.tasks = rows.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }.map { row in
            let status: String
            switch row.status {
            case "completed": status = "done"
            case "in_progress": status = "in-progress"
            case "pending" where !unfinished.isDisjoint(with:row.blockedBy ?? []): status = "blocked"
            default: status = row.status
            }
            return .init(title:row.subject,status:status)
        }
        return result
    }
}

extension Snapshot {
    // A project can outlive many turns. Keep Now scoped to the thread,
    // including search results and expanded rows awaiting review.
    func projectChecklists(for tab: String) -> [Checklist] {
        tab == "Now" ? [] : boards
    }
}

extension Checklist.Item {
    static func preview(_ tasks:[Self]) -> [Self] {
        let visible = tasks.filter(\.inScope)
        if visible.count <= 5 { return visible }
        let current = visible.filter { $0.status == "in-progress" }
        let next = visible.filter { $0.status == "pending" }
        let rest = visible.filter { !["in-progress","pending"].contains($0.status) }
        return Array((current.prefix(4) + next + current.dropFirst(4) + rest).prefix(5))
    }
}
