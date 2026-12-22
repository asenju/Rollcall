import Foundation
import CryptoKit

enum SetupMode {
    case firstRun, review

    static func initial(_ defaults: UserDefaults) -> Self? {
        // Earlier versions persisted either preferences or a Changes baseline.
        defaults.data(forKey:"displayOptions") == nil && defaults.data(forKey:"seenTurns") == nil ? .firstRun : nil
    }
}

struct SourceSelection {
    var codex: Bool
    var claude: Bool
    var projects: Bool
    var needsAlert: Bool
    let foundCodex: Bool
    let foundClaude: Bool

    init(_ options: Preferences, mode: SetupMode, root: URL = home) {
        // Check only folder presence before consent. Readers start on confirmation.
        let claudeReader = ClaudeReader(home:root)
        foundCodex = fm.fileExists(atPath:root.appendingPathComponent(".codex").path)
        foundClaude = ([claudeReader.logs] + claudeReader.desktop).contains { fm.fileExists(atPath:$0.path) }
        codex = mode == .firstRun ? foundCodex : options.showCodex
        claude = mode == .firstRun ? foundClaude : options.showClaude
        projects = mode == .review && options.showProjects
        needsAlert = options.alerts && options.needsAlert
    }

    func applying(to options: Preferences) -> Preferences {
        var result = options
        result.showCodex = codex
        result.showClaude = claude
        result.showProjects = projects
        guard needsAlert != (options.alerts && options.needsAlert) else { return result }
        if needsAlert {
            result.needsAlert = true
            // Start with this alert only. Feed turns alerts on once macOS allows them.
            if !options.alerts {
                result.finishAlert = false
                result.failureAlert = false
                result.quietAlert = false
            }
        } else if options.finishAlert || options.failureAlert || options.quietAlert {
            result.needsAlert = false
        } else { result.alerts = false }
        return result
    }
}

struct Preferences: Codable, Equatable {
    var firstTab = "Now", theme = "System", tint = "Teal", menu = "Active count"
    var width = 450, height = 590, refreshSeconds = 5, staleMinutes = 5, historyHours = 24
    var layout = "Standard", order = "Oldest first", longMinutes = 5, snoozeMinutes = 15
    var longOnly = false, hideQuiet = false, mask = false, alerts = false
    var needsAlert = true, finishAlert = true, failureAlert = true, quietAlert = false
    var sound = false, quietHours = false, quietStart = 22, quietEnd = 8
    var showCodex = true, showClaude = true, showProjects = true, shortcut = false
    var hideAutomations = false, showUpdates = true
    var largerText: Bool?
    var exportThreads: Bool?
    var excluded = [String]()

    func includes(_ folder: String) -> Bool {
        !excluded.contains { folder == $0 || folder.hasPrefix($0 + "/") }
    }
    func includes(_ s: Session) -> Bool {
        (s.provider == .codex ? showCodex : showClaude) && !(s.isAutomation && hideAutomations)
          && includes(s.folder) && (s.progress?.workFolder.map(includes) ?? true)
    }
    func silent(hour: Int) -> Bool {
        quietHours && (quietStart < quietEnd ? (quietStart..<quietEnd).contains(hour) : hour >= quietStart || hour < quietEnd)
    }
    func alert(_ phase: Phase) -> Bool {
        guard alerts else { return false }
        switch phase {
        case .waiting: return needsAlert
        case .quiet: return quietAlert
        case .finished: return finishAlert
        case .failed: return failureAlert
        default: return false
        }
    }
}

extension Session {
    var turnKey: String { turnID ?? start.map { String(Int64($0.timeIntervalSince1970 * 1000)) } ?? "unknown" }
    var blocked: Bool { progress?.tasks.contains { $0.status == "blocked" } == true }
    var blockedRun: Bool { phase == .running && blocked }
    var needsAttention: Bool { phase == .waiting || blockedRun }
    // The quiet alert keeps its three-minute cutoff while the row stays in Now.
    func alertPhase(at now:Date) -> Phase {
        silence(at:now) != nil ? .quiet : needsAttention ? .waiting : phase
    }
    var notificationTitle: String {
        if blockedRun { return "Blocked" }
        if ready { return "Ready to review" }
        return phase == .finished ? "Finished" : phase.rawValue
    }
    var ready: Bool { phase == .finished && !outputs.isEmpty }
    var version: String {
        turnKey + ":" + phase.rawValue + (ongoing ? "" : ":" + String(Int64(last.timeIntervalSince1970 * 1000)))
    }
}

// Only IDs, times, task counts and fingerprints survive a restart. A tool call,
// unchanged checklist or a refresh must never count as another completed step.
struct Checkpoint: Codable, Equatable {
    let version: String
    let turn: String
    let phase: String
    let done: Int
    let count: Int
    let fingerprint: Data?
    let completed: [Data]?
    let request: Data?
    static func digest(_ value:String) -> Data { Data(SHA256.hash(data:Data(value.utf8))) }
    let date: Date
    init(_ session: Session) {
        turn = session.turnKey
        version = session.version
        phase = session.phase.rawValue
        date = session.last
        let tasks = session.progress?.tasks.filter(\.inScope) ?? []
        request = session.inputRequest.map(Self.digest)
        completed = tasks.filter { $0.status == "done" }.map { Self.digest($0.title) }
        done = tasks.filter { $0.status == "done" }.count
        count = tasks.count
        fingerprint = tasks.isEmpty ? nil : Data(SHA256.hash(data: Data(tasks.map {
            $0.status + "\u{0}" + $0.title
        }.joined(separator:"\n").utf8)))
    }
}

extension Snapshot {
    var nowSummary: String {
        let blocked = sessions.filter(\.blockedRun).count
        let waiting = inputCount
        var parts = ["\(live.count - blocked) running"]
        if waiting > 0 { parts.append("\(waiting) \(waiting == 1 ? "needs" : "need") input") }
        if blocked > 0 { parts.append("\(blocked) blocked") }
        return parts.joined(separator:" · ")
    }
}

struct Change: Equatable {
    var label: String
    var steps = 0
    var detail: String?
}

struct ChangeBook: Codable {
    private(set) var since: Date?
    private var seen = [String:Checkpoint]()
    private var read = [String:String]()
    var pins = Set<String>()
    var snoozes = [String:Date]()
    // Optional fields allow older saved pins and read checkpoints to load unchanged.
    private var pinOrder: [String]?
    private var hiddenIDs: Set<String>?
    var hidden: Set<String> { hiddenIDs ?? [] }
    // When Rollcall first followed Claude. Earlier finishes never count as unread.
    private(set) var claudeSince: Date?

    mutating func togglePin(_ id:String) {
        var order = pinOrder ?? []
        order.removeAll { $0 == id }
        if pins.insert(id).inserted { order.insert(id,at:0) }
        else { pins.remove(id) }
        pinOrder = order
    }

    mutating func setHidden(_ id:String, _ hide:Bool) {
        var ids = hidden
        if hide { ids.insert(id) } else { ids.remove(id) }
        hiddenIDs = ids
    }

    // Leave provider receipts and checkpoints intact so restoring is reversible.
    func visible(_ snapshot:Snapshot) -> Snapshot {
        guard !hidden.isEmpty else { return snapshot }
        var copy = snapshot
        copy.sessions.removeAll { hidden.contains($0.id) }
        for i in copy.sessions.indices {
            if let parent = copy.sessions[i].parent, hidden.contains(parent.id) {
                copy.sessions[i].parent = nil
            }
        }
        return copy
    }

    func inSnoozedGroup(_ session:Session, at now:Date) -> Bool {
        !pins.contains(session.id) && snoozed(session,at:now)
    }

    mutating func start(_ snapshot: Snapshot) {
        guard since == nil else { return }
        markSeen(snapshot.sessions, at:snapshot.now)
    }
    mutating func followClaude(_ snapshot: Snapshot) {
        claudeSince = snapshot.now
        markSeen(snapshot.sessions.filter { $0.provider == .claude && $0.phase == .finished })
    }
    mutating func markSeen(_ sessions:[Session], at time: Date? = nil) {
        if let time {
            since = time
            seen = seen.filter { time.timeIntervalSince($0.value.date) < 86400 }
            read = read.filter { seen[$0.key] != nil }
            snoozes = snoozes.filter { $0.value > time }
        }
        for s in sessions { seen[s.id] = Checkpoint(s) }
    }
    mutating func markRead(_ session: Session) {
        read[session.id] = session.version
        markSeen([session])
    }
    // A follow-up can inherit completed tasks. Count only work after the handoff,
    // without advancing the global "While you were away" time or writing to a provider.
    @discardableResult
    mutating func reconcile(_ sessions:[Session], after previous:[Session]) -> Bool {
        let prior = Dictionary(previous.map { ($0.id,$0) },uniquingKeysWith:{ a,_ in a })
        var changed = false
        for s in sessions {
            if !s.ongoing && s.sourceUnread == false {
                guard seen[s.id]?.version != s.version else { continue }
            } else {
                guard s.phase == .running, !s.blocked, let old = prior[s.id],
                      old.turnKey != s.turnKey || old.phase == .waiting else { continue }
            }
            seen[s.id] = Checkpoint(s)
            changed = true
        }
        return changed
    }
    func unread(_ session: Session) -> Bool {
        // A missing receipt says nothing about whether a result has been read.
        !session.ongoing && session.sourceUnread == true || unseenFinish(session)
    }
    // Claude has no receipts, so its finishes stay unread until they are seen here. Compare
    // times, because a long turn's start can be unknown after a restart.
    private func unseenFinish(_ session: Session) -> Bool {
        guard session.provider == .claude, session.phase == .finished, let claudeSince else { return false }
        guard let old = seen[session.id] else { return session.last > claudeSince }
        return old.phase != session.phase.rawValue || old.date < session.last
    }
    // Questions, blockers, failures and Codex results stay until they are dealt with.
    func clearsWhenSeen(_ session: Session) -> Bool {
        session.phase == .running && !session.blocked || unseenFinish(session)
    }
    // Acknowledge the steps and finishes that were on screen, never a newer snapshot of the thread.
    // Leave the global cutoff alone so filtered rows and late receipts can still appear.
    @discardableResult
    mutating func reviewProgress(_ displayed:[String:Checkpoint], in sessions:[Session], at now:Date) -> Bool {
        var changed = false
        for s in sessions {
            guard let shown = displayed[s.id], shown.turn == s.turnKey,
                  clearsWhenSeen(s), !hidden.contains(s.id), !snoozed(s,at:now),
                  let delta = change(s) else { continue }
            let current = Checkpoint(s)
            if s.phase == .finished {
                guard shown.version == current.version else { continue }
            } else {
                guard shown.done > current.done - delta.steps,
                      shown.fingerprint == current.fingerprint ||
                      (shown.done < current.done && Set(shown.completed ?? []).isSubset(of:current.completed ?? []))
                else { continue }
            }
            seen[s.id] = shown
            changed = true
        }
        return changed
    }
    func snoozed(_ s: Session, at now: Date) -> Bool { (snoozes[s.id] ?? .distantPast) > now }
    func change(_ session: Session) -> Change? {
        guard let since else { return nil }
        if !session.ongoing {
            if session.sourceUnread == false { return nil }
            if session.phase != .failed && !unread(session) { return nil }
        }
        let current = Checkpoint(session)
        let old = seen[session.id]
        // A finish held back for subagents can be older than the last Mark Seen.
        if old == nil && session.last <= since && !unseenFinish(session) { return nil }
        let sameTurn = old?.turn == current.turn
        let steps = max(0,current.done - (sameTurn ? old?.done ?? 0 : 0))
        // Now already shows starts, resumes and edits to the plan.
        if session.phase == .running && !session.blocked && steps == 0 { return nil }
        let description: String
        if !sameTurn || old?.version != current.version || old?.request != current.request {
            switch session.phase {
            case .finished: description = session.ready ? "Ready to review" : "Finished"
            case .stopped: description = "Stopped"
            case .failed: description = "Failed"
            case .waiting: description = "Needs your input"
            case .quiet: description = "Went quiet"
            case .running: description = session.blocked ? "Blocked" : "Progress"
            }
        } else if session.ongoing && current.fingerprint != nil && old?.fingerprint != current.fingerprint {
            if session.phase == .waiting { description = "Needs your input" }
            else { description = session.blockedRun ? "Blocked" : "Progress" }
        } else { return nil }
        let before = Set(sameTurn ? (old?.completed ?? []) : [])
        let tasks = session.progress?.tasks ?? []
        let step = tasks.first { $0.status == "done" && !before.contains(Checkpoint.digest($0.title)) }
        let detail = session.inputRequest ?? session.outputs.first?.lastPathComponent ??
            tasks.first { $0.status == "blocked" }?.title ?? (steps > 0 ? step?.title : nil) ??
            tasks.first { $0.status == "in-progress" }?.title
        return Change(label:description,steps:steps,detail:detail)
    }
    // Route by current activity before applying pins or grouping snoozed rows.
    // Going quiet moves a thread out of Now without declaring it finished.
    func threads(_ sessions:[Session], for tab:String, at now:Date, options:Preferences) -> [Session] {
        let order = options.order
        return sessions.filter { s in
            switch tab {
            case "Changes":
                return !snoozed(s,at:now) && change(s) != nil
            case "Recent":
                guard !s.ongoing || (s.phase == .quiet && !options.hideQuiet) else { return false }
                return now.timeIntervalSince(s.last) <= Double(options.historyHours * 3600)
            default:
                if s.needsAttention { return true }
                return s.phase == .running && (!options.longOnly || (s.elapsed(now) ?? 0) >= Double(options.longMinutes * 60))
            }
        }.sorted { a,b in
            if pins.contains(a.id) != pins.contains(b.id) { return pins.contains(a.id) }
            if pins.contains(a.id) {
                let left = pinOrder?.firstIndex(of:a.id) ?? Int.max
                let right = pinOrder?.firstIndex(of:b.id) ?? Int.max
                if left != right { return left < right }
            }
            if tab == "Recent" { return a.last == b.last ? a.id < b.id : a.last > b.last }
            if a.ongoing && b.ongoing {
                if order == "Newest first" { return Session.displayOrder(b,a) }
                if order == "Needs you first", a.needsAttention != b.needsAttention { return a.needsAttention }
            }
            return Session.displayOrder(a,b)
        }
    }
}
