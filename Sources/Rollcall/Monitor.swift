import Foundation
import CoreServices

/// All reads and caches are confined to this serial queue. Only snapshots reach the UI.
final class Monitor {
    private let queue = DispatchQueue(label:"local.rollcall.read",qos:.utility)
    private let timer: DispatchSourceTimer
    private var stream: FSEventStreamRef?
    private let codex: CodexReader
    private let claude: ClaudeReader
    private var projects: Projects
    private var started = false
    private let root: URL
    private var changed = Set<String>()
    private var visible = false
    private var options = Preferences()
    private var priorActive = Set<String>()
    private var finished = [String:(String,SessionProgress)]()
    private var expanded = Set<String>()
    private var waitingForReceipt = false
    private var lastRead = Date.distantPast
    private var lastExportKey = ""
    private var lastExport = Date.distantPast
    private let send: (Snapshot) -> Void

    init(root: URL = home, send:@escaping (Snapshot)->Void) {
        self.root = root
        codex = CodexReader(root.appendingPathComponent(".codex"))
        claude = ClaudeReader(home:root)
        projects = Projects(root:root)
        self.send = send
        timer = DispatchSource.makeTimerSource(queue:queue)
    }
    private func watchSources() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
        changed.removeAll()
        var paths = [String]()
        if options.showCodex { paths.append(codex.root.path) }
        if options.showClaude { paths += [claude.logs.path,claude.tasksRoot.path] + claude.desktop.map(\.path) }
        if options.showProjects { paths += projects.bases }
        guard !paths.isEmpty else { return }
        var context = FSEventStreamContext(version:0,info:Unmanaged.passUnretained(self).toOpaque(),retain:nil,release:nil,copyDescription:nil)
        let flags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagIgnoreSelf
        stream = FSEventStreamCreate(nil, { _, context, _, paths, _, _ in
            guard let context else { return }
            let watcher = Unmanaged<Monitor>.fromOpaque(context).takeUnretainedValue()
            let files = unsafeBitCast(paths,to:NSArray.self) as? [String] ?? []
            for path in files {
                let file = (path as NSString).lastPathComponent
                if file.hasPrefix("thread_history_") && (file.hasSuffix(".sqlite-wal") || file.hasSuffix(".sqlite")) ||
                   file == "codex.db-wal" || file == "codex.db" || file.hasPrefix("state_") && (file.hasSuffix(".sqlite-wal") || file.hasSuffix(".sqlite")) ||
                   path.hasPrefix(watcher.claude.tasksRoot.path + "/") && file.hasSuffix(".json") ||
                   path.hasSuffix(watcher.projects.suffix) ||
                   path.hasPrefix(watcher.claude.logs.path + "/") && file.hasSuffix(".jsonl") ||
                   file.hasPrefix("local_") && file.hasSuffix(".json") {
                    watcher.changed.insert(path)
                }
            }
        }, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),0.18,FSEventStreamCreateFlags(flags))
        if let s = stream {
            FSEventStreamSetDispatchQueue(s,queue)
            if !FSEventStreamStart(s) {
                FSEventStreamInvalidate(s); FSEventStreamRelease(s); stream = nil
            }
        }
    }

    func start(visible:Bool = false) {
        queue.async { [self] in
            guard !started else { return }
            started = true
            self.visible = visible
            watchSources()
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                if !self.changed.isEmpty || (self.visible && self.waitingForReceipt) ||
                    Date().timeIntervalSince(self.lastRead) >= Double(self.options.refreshSeconds) - 0.4 {
                    self.collect(false)
                }
            }
            scheduleTimer()
            timer.resume()
            collect(true)
        }
    }
    private func scheduleTimer() {
        let quick = visible && waitingForReceipt
        let interval = DispatchTimeInterval.milliseconds(quick ? 200 : 650)
        timer.schedule(deadline:.now()+interval,repeating:interval,leeway:.milliseconds(quick ? 25 : 100))
    }

    func checkReadState() {
        queue.async { self.collect(false) }
    }
    func refresh(completion: @escaping () -> Void = {}) {
        queue.async {
            self.collect(true)
            DispatchQueue.main.async { completion() }
        }
    }
    func configure(_ options: Preferences) {
        queue.async { [self] in
            let old = self.options
            self.options = options
            if old.showCodex != options.showCodex || old.showClaude != options.showClaude ||
               old.showProjects != options.showProjects {
                // Drop known task paths when a provider who supplied them is disabled.
                projects = Projects(root:root)
                if started { watchSources() }
            }
        }
    }
    func setVisible(_ value:Bool) {
        queue.async {
            self.visible = value
            if self.waitingForReceipt { self.scheduleTimer() }
            if value { self.collect(false) }
        }
    }
    func setExpanded(_ ids: Set<String>) {
        queue.async {
            self.expanded = ids
            self.collect(false)
        }
    }
    func snapshot(force:Bool) -> Snapshot {
        var report = Snapshot()
        let now = report.now
        do { if options.showCodex { report.sessions += try codex.read(now,force:force) } }
        catch { report.warnings.append("Codex activity unavailable") }
        do { if options.showClaude { report.sessions += try claude.read(now, changes:changed, force:force) } }
        catch { report.warnings.append("Claude activity unavailable") }
        report.sessions = report.sessions.compactMap { $0.effective(at:now) }.filter(options.includes).sorted(by:Session.displayOrder)
        var sites = Set(report.sessions.map(\.folder).filter { !$0.isEmpty })
        for index in report.sessions.indices {
            if let parent = report.sessions[index].parent, !options.includes(parent.folder) {
                report.sessions[index].parent = nil
            }
            let session = report.sessions[index]
            if !session.ongoing, let final = finished[session.id], final.0 == session.version,
               !force || !expanded.contains(session.id) {
                report.sessions[index].progress = final.1
                continue
            }
            guard session.ongoing || priorActive.contains(session.id) || (visible && expanded.contains(session.id)) else { continue }
            do {
                let progress = try session.provider == .codex ? codex.progress(for:session,now:now,staleMinutes:options.staleMinutes) : claude.progress(for:session)
                report.sessions[index].progress = progress
                if !session.ongoing && (priorActive.contains(session.id) || finished[session.id] != nil) {
                    finished[session.id] = (session.version, progress)
                }
                if let folder = progress.workFolder { sites.insert(folder) }
            } catch { report.sessions[index].progress = SessionProgress(unavailable:true) }
        }
        report.sessions = report.sessions.filter(options.includes)
        priorActive = Set(report.sessions.filter(\.ongoing).map(\.id))
        let retained = Set(report.sessions.filter { !$0.ongoing }.map(\.id))
        finished = finished.filter { retained.contains($0.key) }
        if options.showProjects {
            report.boards = projects.read(now:now,changes:changed,sites:Array(sites),codex:options.showCodex ? codex : nil,force:force)
                .filter { options.includes($0.folder) }
            if projects.unreadable > 0 { report.warnings.append("\(projects.unreadable) unreadable task lists") }
        }
        report.now = Date()
        changed.removeAll(keepingCapacity:true)
        return report
    }
    private func collect(_ full:Bool) {
        var report = snapshot(force:full)
        if started && stream == nil && (options.showCodex || options.showClaude || options.showProjects) { report.warnings.append("File events unavailable. Using timed checks.") }
        lastRead = report.now
        let waiting = report.sessions.contains { $0.awaitingReceipt(at:report.now) }
        if waiting != waitingForReceipt {
            waitingForReceipt = waiting
            scheduleTimer()
        }
        let value = report
        exportThreads(value)
        DispatchQueue.main.async { self.send(value) }
    }

    // Writes a small JSON summary of the thread list for outside readers (such as a
    // phone widget fed by a scheduled task). Titles, projects, states and times only.
    // Never prompts, replies, tool arguments or input requests.
    private func exportThreads(_ report: Snapshot) {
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
        // The second copy, ~/Rollcall, is for readers that cannot open ~/Library.
        let folders = ["Library/Application Support/Rollcall", "Rollcall"].map { root.appendingPathComponent($0) }
        // Skip the write when only the timestamp would change.
        let key = data.count.description + String(describing: (ongoing.map { $0.id + $0.phase.rawValue }, recent.map { $0.id + $0.phase.rawValue }))
        if key == lastExportKey && Date().timeIntervalSince(lastExport) < 300 { return }
        var saved = true
        for folder in folders {
            do {
                try FileManager.default.createDirectory(at:folder, withIntermediateDirectories:true)
                try data.write(to:folder.appendingPathComponent("threads.json"), options:.atomic)
            } catch { saved = false }
        }
        if saved { lastExportKey = key; lastExport = Date() }
    }
}
