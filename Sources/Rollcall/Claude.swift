import Foundation

// Decode activity fields only. Never retain prompts, tool arguments, results, or response text.
private struct Tool: Decodable { let type, name, id, tool_use_id: String? }
private struct Message: Decodable {
    let id, stop_reason: String?
    let tools: [Tool]
    enum CodingKeys: String, CodingKey { case id, stop_reason, content }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy:CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey:.id)
        stop_reason = try c.decodeIfPresent(String.self, forKey:.stop_reason)
        tools = (try? c.decode([Tool].self,forKey:.content)) ?? []
    }
}
private struct Event: Decodable {
    let type: String
    let subtype, timestamp, cwd, customTitle, aiTitle: String?
    let message: Message?
    let isSidechain, isMeta: Bool?
}
// Decode text separately, only for completed assistant messages. Discard the text
// immediately after resolving explicit document links.
private struct FinalReply: Decodable {
    struct Block: Decodable {
        var text: String?
        enum CodingKeys: String, CodingKey { case type, text }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy:CodingKeys.self)
            if try c.decode(String.self,forKey:.type) == "text" {
                text = try c.decodeIfPresent(String.self,forKey:.text)
            }
        }
    }
    struct Body: Decodable { let content: [Block] }
    let message: Body
}
private struct Desktop: Decodable {
    let cliSessionId, sessionId, cwd, originCwd, title: String?
    let latestUserFrameAt, lastActivityAt, lastTurnEdgeAt, createdAt: Double?
    var threadStart: Date? { createdAt.map { Date(timeIntervalSince1970:$0/1000) } }
    let isArchived: Bool?
}

struct ClaudeLog {
    var offset: UInt64 = 0
    var tail = Data()
    var inode:UInt64 = 0
    var fileCreated: Date?
    var start: Date?
    var last = Date.distantPast
    var phase = Phase.quiet
    var request: String?
    // IDs of the latest message's tool calls that have no result yet.
    var openCalls = Set<String>()
    var messageID: String?
    var folder = "", title = ""
    var outputs: [URL] = []
    private static let decoder = JSONDecoder()
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime,.withFractionalSeconds]; return f
    }()
    private static let whole = ISO8601DateFormatter()
    // Bounded initial read followed by appended bytes only. Incomplete lines wait for their newline.
    mutating func update(_ file: URL) throws {
        let handle = try FileHandle(forReadingFrom:file)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        if size < offset { self = ClaudeLog() }
        guard size > offset else { return }
        if size - offset > 768 * 1024 {
            offset = size - 768 * 1024
            tail.removeAll(keepingCapacity:false)
        }
        try handle.seek(toOffset:offset)
        let delta = try handle.read(upToCount:Int(size - offset)) ?? Data()
        offset += UInt64(delta.count)
        tail.append(delta)
        let data = tail
        tail = Data()
        for line in data.split(separator:10, omittingEmptySubsequences:false).dropLast() {
            guard !line.isEmpty, let e = try? Self.decoder.decode(Event.self, from:line), e.isSidechain != true else { continue }
            if let s = e.cwd { folder = s }
            if let s = e.customTitle ?? e.aiTitle { title = s }
            guard let raw = e.timestamp, let date = Self.iso.date(from:raw) ?? Self.whole.date(from:raw), date >= last else { continue }
            switch e.type {
            case "user" where e.isMeta != true:
                let results = e.message?.tools.filter { $0.type == "tool_result" } ?? []
                if results.isEmpty { start = date; openCalls = [] }
                for result in results { openCalls.remove(result.tool_use_id ?? "") }
                outputs = []
                phase = .running
            case "assistant":
                outputs = []
                // Parallel calls share a message. A new message means the earlier calls are settled.
                if e.message?.id != messageID { openCalls = []; messageID = e.message?.id }
                for tool in e.message?.tools ?? [] where tool.type == "tool_use" { openCalls.insert(tool.id ?? "") }
                if ["end_turn","stop_sequence","max_tokens","refusal"].contains(e.message?.stop_reason ?? "") {
                    phase = .finished
                    if e.message?.stop_reason == "end_turn", line.count <= 128 * 1024,
                       let reply = try? Self.decoder.decode(FinalReply.self, from:line) {
                        let text = reply.message.content.compactMap(\.text).joined(separator:"\n")
                        outputs = Deliverables.links(in:text, folder:folder)
                    }
                } else if e.message?.tools.contains(where:{ $0.type == "tool_use" && ["AskUserQuestion","ExitPlanMode"].contains($0.name ?? "") }) == true {
                    request = e.message?.tools.contains(where:{ $0.name == "ExitPlanMode" }) == true ? "Review the plan in Claude" : "Answer a question in Claude"
                    phase = .waiting
                } else { phase = .running }
            case "result": phase = e.subtype == "success" ? .finished : .failed
            case "system" where ["turn_duration","stop_hook_summary"].contains(e.subtype ?? ""):
                // Logged after the reply. The finish keeps the time of the reply.
                if phase == .finished { continue }
                if phase != .waiting { phase = .finished }
            case "progress" where phase == .running: break
            default: continue
            }
            last = date
        }
        if data.last != 10 {
            let i = data.lastIndex(of:10).map { $0+1 } ?? data.startIndex
            if data.endIndex-i <= 256*1024 { tail = Data(data[i...]) }
        }
    }
}

final class ClaudeReader {
    let logs: URL
    let tasksRoot: URL
    let desktop: [URL]
    private var meta = [URL:(Date, Desktop)]()
    private var cache = [URL:(Date, ClaudeLog)]()
    private var subagents = [URL:(checked:Date, newest:Date)]()
    private var knownFiles = Set<URL>()
    private var lastIndex = Date.distantPast
    private var checkedDirs = Date.distantPast
    private var dirVersions = [String: Date]()
    private func version(_ path: String) -> Date {
        (try? fm.attributesOfItem(atPath:path)[.modificationDate] as? Date) ?? .distantPast
    }
    init(home: URL = fm.homeDirectoryForCurrentUser) {
        let home = home.resolvingSymlinksInPath()
        tasksRoot = home.appendingPathComponent(".claude/tasks")
        logs = home.appendingPathComponent(".claude/projects")
        desktop = ["claude-code-sessions","local-agent-mode-sessions"].map { home.appendingPathComponent("Library/Application Support/Claude/" + $0) }
    }
    private func contents(_ folder:URL) -> [URL] {
        (try? fm.contentsOfDirectory(at:folder,includingPropertiesForKeys:[.isDirectoryKey,.contentModificationDateKey,.isSymbolicLinkKey],options:.skipsHiddenFiles)) ?? []
    }
    private func dirs(_ folder:URL) -> [URL] {
        contents(folder).filter { u in
            guard let v = try? u.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey]) else { return false }
            return v.isDirectory == true && v.isSymbolicLink != true
        }
    }
    // The parent log is silent while subagents work. Their file times show activity,
    // so their contents stay unread. Keep a time that still proves activity. Look again
    // as soon as it doesn't, and every 15 seconds after that.
    private func subagentActivity(_ log:URL, at now:Date) -> Date {
        if let old = subagents[log], now.timeIntervalSince(old.newest) <= Session.quietAfter ||
            now.timeIntervalSince(old.checked) < 15 && old.checked.timeIntervalSince(old.newest) > Session.quietAfter { return old.newest }
        let folder = log.deletingPathExtension().appendingPathComponent("subagents")
        let files = fm.enumerator(at:folder,includingPropertiesForKeys:[.contentModificationDateKey],options:.skipsHiddenFiles)
        var newest = Date.distantPast
        while let file = files?.nextObject() as? URL {
            if file.pathExtension == "jsonl" { newest = max(newest,modified(file)) }
        }
        subagents[log] = (now,newest)
        return newest
    }
    private func index(_ now:Date) {
        let time = now.addingTimeInterval(-2*86400)
        knownFiles.removeAll()
        subagents.removeAll()
        let buckets = dirs(logs) + desktop.flatMap { dirs($0).flatMap(dirs) }
        dirVersions = [:]
        for dir in [logs] + desktop + desktop.flatMap(dirs) + buckets { dirVersions[dir.path] = version(dir.path) }
        checkedDirs = now
        for dir in buckets {
            for file in contents(dir) where (file.pathExtension == "jsonl" || (file.pathExtension == "json" && file.lastPathComponent.hasPrefix("local_"))) {
                guard modified(file) > time, (try? file.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink) != true else { continue }
                knownFiles.insert(URL(fileURLWithPath:file.path))
            }
        }
        cache = cache.filter { knownFiles.contains($0.key) }
        meta = meta.filter { knownFiles.contains($0.key) }
        lastIndex = now
    }
    func read(_ now:Date, changes: Set<String> = [], force:Bool = false) throws -> [Session] {
        // Directory changes are a fallback for coalesced or missed file events.
        var reindex = force || now.timeIntervalSince(lastIndex) > 120
        if now.timeIntervalSince(checkedDirs) >= 4 {
            checkedDirs = now
            if dirVersions.contains(where:{ version($0.key) != $0.value }) { reindex = true }
        }
        if reindex { index(now) }
        for path in changes {
            let file = URL(fileURLWithPath:path)
            let top = file.deletingLastPathComponent().deletingLastPathComponent()
            if (file.pathExtension == "jsonl" && top.path == logs.path) ||
                (file.pathExtension == "json" && file.lastPathComponent.hasPrefix("local_") && desktop.contains(where:{$0.path == top.deletingLastPathComponent().path})) {
                knownFiles.insert(file)
            }
        }
        guard fm.isReadableFile(atPath:logs.path) || desktop.contains(where: { fm.isReadableFile(atPath:$0.path) }) else { throw CocoaError(.fileReadNoPermission) }
        for file in knownFiles {
            guard let attr = try? fm.attributesOfItem(atPath:file.path), let mod = attr[.modificationDate] as? Date,
                  attr[.type] as? FileAttributeType == .typeRegular else {
                cache[file] = nil; meta[file] = nil; continue
            }
            let inode = (attr[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            let size = (attr[.size] as? NSNumber)?.uint64Value ?? 0
            if file.pathExtension == "jsonl" && (cache[file]?.0 != mod || cache[file]?.1.inode != inode || cache[file]?.1.offset != size) {
                var log = cache[file]?.1 ?? ClaudeLog()
                if log.inode != inode || size <= log.offset { log = ClaudeLog() }
                if (try? log.update(file)) != nil {
                    log.fileCreated = attr[.creationDate] as? Date
                    log.inode = inode
                    cache[file] = (mod,log)
                }
            } else if file.pathExtension == "json" && meta[file]?.0 != mod {
                if let data = try? Data(contentsOf:file), let d = try? JSONDecoder().decode(Desktop.self,from:data) { meta[file] = (mod,d) }
            }
        }
        var metadata = [String:Desktop]()
        for (_,d) in meta.values {
            guard let id = d.cliSessionId ?? d.sessionId else { continue }
            if (metadata[id]?.lastActivityAt ?? 0) <= (d.lastActivityAt ?? 0) { metadata[id] = d }
        }
        var result = [Session]()
        for (file,(_,log)) in cache {
            let id = file.deletingPathExtension().lastPathComponent
            let d = metadata.removeValue(forKey:id)
            guard d?.isArchived != true, log.last != .distantPast else { continue }
            let start = log.start ?? d?.latestUserFrameAt.map { Date(timeIntervalSince1970:$0/1000) }
            let title = displayTitle(d?.title ?? log.title, provider:.claude,key:id)
            let folder = d?.originCwd ?? d?.cwd ?? log.folder
            let ended = log.phase == .finished
            let silent = log.phase == .running && now.timeIntervalSince(log.last) > Session.quietAfter
            let activity = ended || silent ? subagentActivity(file,at:now) : .distantPast
            let last = max(log.last,activity)
            // A turn can end while its subagents keep working. It finishes when they go quiet.
            let phase = ended && now.timeIntervalSince(activity) <= Session.quietAfter ? .running : log.phase
            let outputs = phase == .finished ? log.outputs.compactMap { Deliverables.validated($0,folder:folder) } : []
            result.append(Session(provider:.claude, key:id,title:title,folder:folder,
                start:start, last:last, phase:phase, threadStart:d?.threadStart ?? log.fileCreated,
                outputs:outputs, desktopID:d?.sessionId,inputRequest:log.phase == .waiting ? log.request : nil,
                openCall:!log.openCalls.isEmpty))
        }
        // A Desktop record without a matching local event stream proves recent activity only.
        for (id,d) in metadata where d.isArchived != true {
            guard let stamp = d.lastActivityAt else { continue }
            let user = d.latestUserFrameAt ?? 0
            let edge = d.lastTurnEdgeAt ?? 0
            let ended = edge > user && user > 0
            result.append(Session(provider:.claude, key:id, title:displayTitle(d.title,provider:.claude,key:id),
                folder:d.originCwd ?? d.cwd ?? "", start:user > 0 ? Date(timeIntervalSince1970:user/1000) : nil,
                last:Date(timeIntervalSince1970:(ended ? edge : stamp)/1000),phase:ended ? .finished : .quiet,threadStart:d.threadStart,
                desktopID:d.sessionId))
        }
        return result
    }
}
