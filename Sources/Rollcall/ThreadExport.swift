import Foundation

/// An optional JSON copy of the thread list for other tools, such as a phone widget.
/// Titles, projects, states, step counts and times only. Never prompts, replies, tool arguments
/// or input requests. Pass a snapshot that already leaves out hidden threads.
final class ThreadExport {
    private let files: [URL]
    private var lastKey = ""
    private var lastWrite = Date.distantPast
    private var cleared = false

    init(root: URL = home) {
        // The second copy, ~/Rollcall, is for readers that cannot open ~/Library.
        files = ["Library/Application Support/Rollcall", "Rollcall"].map {
            root.appendingPathComponent($0).appendingPathComponent("threads.json")
        }
    }

    func update(_ report: Snapshot, on: Bool) {
        guard on else {
            guard !cleared else { return }
            // Also clears files from the first version, which had no setting.
            for file in files { try? fm.removeItem(at:file) }
            cleared = !files.contains { fm.fileExists(atPath:$0.path) }
            lastKey = ""
            return
        }
        cleared = false
        let iso = ISO8601DateFormatter()
        func row(_ s: Session) -> [String:Any] {
            var r: [String:Any] = ["tool": s.provider == .codex ? "Codex" : "Claude Code",
                                   "title": s.fullTitle, "project": s.project,
                                   "state": s.phase.rawValue, "last": iso.string(from:s.last)]
            if let start = s.threadStart ?? s.start { r["started"] = iso.string(from:start) }
            if s.isAutomation { r["automation"] = true }
            if let tasks = s.progress?.tasks.filter(\.inScope), !tasks.isEmpty {
                r["done"] = tasks.filter { $0.status == "done" || $0.status == "completed" }.count
                r["steps"] = tasks.count
            }
            return r
        }
        let ongoing = report.sessions.filter(\.ongoing)
        let recent = report.sessions.filter { !$0.ongoing }.sorted { $0.last > $1.last }.prefix(20)
        let body: [String:Any] = ["at": iso.string(from:report.now),
                                  "ongoing": ongoing.map(row), "recent": recent.map(row)]
        guard let data = try? JSONSerialization.data(withJSONObject:body, options:[.sortedKeys]) else { return }
        // Skip the write when only the timestamp would change.
        let key = data.count.description + String(describing: (ongoing.map { $0.id + $0.phase.rawValue }, recent.map { $0.id + $0.phase.rawValue }))
        if key == lastKey && Date().timeIntervalSince(lastWrite) < 300 { return }
        var saved = true
        for file in files {
            do {
                try fm.createDirectory(at:file.deletingLastPathComponent(), withIntermediateDirectories:true)
                try data.write(to:file, options:.atomic)
            } catch { saved = false }
        }
        if saved { lastKey = key; lastWrite = Date() }
    }
}
