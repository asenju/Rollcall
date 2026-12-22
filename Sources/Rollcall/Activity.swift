import Foundation

enum Provider: String, CaseIterable { case codex = "Codex", claude = "Claude" }
enum Phase: String { case running = "Active", waiting = "Needs input", quiet = "Quiet", finished = "Ended", stopped = "Stopped", failed = "Failed" }

struct Session: Identifiable, Equatable {
    let provider: Provider
    let key: String
    var title: String
    var folder: String
    let start: Date?
    let last: Date
    var phase: Phase
    var turnID: String?
    var threadStart: Date?
    var progress: SessionProgress?
    var isAutomation = false
    var outputs: [URL] = []
    var sourceUnread: Bool?
    var readRevision: String?
    var desktopID: String?
    var inboxStamp: Int64?
    var inputRequest: String?
    // Claude's last message has a tool call without a result.
    var openCall = false
    // An attached conversation has its own turn, checklist, link and read state.
    struct Parent: Equatable {
        let id, title, folder: String
    }
    var parent: Parent?
    var fullTitle: String {
        guard let parent else { return title }
        return parent.title == title ? title : parent.title + " › " + title
    }
    var id: String { provider.rawValue + key }
    var project: String { folder.isEmpty ? provider.rawValue : URL(fileURLWithPath: folder).lastPathComponent }
    var ongoing: Bool { [.running, .waiting, .quiet].contains(phase) }
    // Codex publishes completion and its read receipt separately. Never use
    // a previous turn's revision to acknowledge the new turn.
    func awaitingReceipt(at now:Date) -> Bool {
        guard provider == .codex, phase == .finished, now.timeIntervalSince(last) < 15 else { return false }
        if isAutomation { return sourceUnread == nil || (sourceUnread == true && inboxStamp == nil) }
        return readRevision == nil
    }
    // Now keeps each thread in place across events and follow-up turns.
    // Recent retains newest-finish-first order.
    static func displayOrder(_ a: Session, _ b: Session) -> Bool {
        if a.ongoing != b.ongoing { return a.ongoing }
        if a.ongoing {
            let left = a.threadStart ?? a.start ?? .distantFuture
            let right = b.threadStart ?? b.start ?? .distantFuture
            if left != right { return left < right }
        } else if a.last != b.last { return a.last > b.last }
        return a.id < b.id
    }
    func elapsed(_ now: Date) -> TimeInterval? { start.map { max(0, (phase == .running ? now : last).timeIntervalSince($0)) } }
    func recentAge(at now:Date) -> String {
        let minutes = max(0,Int(now.timeIntervalSince(last) / 60))
        if minutes == 0 { return "Less than a minute ago" }
        if minutes < 60 { return "\(minutes)m ago" }
        let remainder = minutes % 60
        return remainder == 0 ? "\(minutes / 60)h ago" : "\(minutes / 60)h \(remainder)m ago"
    }
    func long(_ now: Date) -> Bool { (elapsed(now) ?? 0) >= 300 }
    // A permission prompt, a long command and a crash all leave the same record: a tool
    // call without a result. Prompts can wait overnight, so allow 12 hours before giving up.
    static let quietAfter: TimeInterval = 180
    static let openCallLimit: TimeInterval = 12 * 3600
    func silence(at now:Date) -> String? {
        let minutes = Int(now.timeIntervalSince(last) / 60)
        guard phase == .running, openCall, now.timeIntervalSince(last) > Self.quietAfter else { return nil }
        let time = minutes < 60 ? "\(minutes)m" : "\(minutes / 60)h \(minutes % 60)m"
        return "No output for \(time). May need permission"
    }
    // Quiet means that we lost positive evidence of activity. It does not imply completion.
    func effective(at now: Date) -> Session? {
        let age = now.timeIntervalSince(last)
        guard age < 86400 else { return nil }
        if phase == .running && age > (openCall ? Self.openCallLimit : Self.quietAfter) {
            var quiet = self
            quiet.phase = .quiet
            return quiet
        }
        return self
    }
}

struct Checklist: Identifiable, Equatable {
    struct Item: Decodable, Equatable {
        let title, status: String
        var inScope: Bool { !["deferred","cancelled","canceled"].contains(status) }
    }
    struct Board: Decodable { let tasks: [Item] }
    let path: String
    let tag: String
    let tasks: [Item]
    let updated: Date
    var id: String { path + "#" + tag }
    var folder: String { URL(fileURLWithPath: path).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path }
    var name: String { URL(fileURLWithPath: folder).lastPathComponent + (tag == "master" ? "" : " · " + tag) }
    var count: Int { tasks.filter(\.inScope).count }
    var done: Int { tasks.filter { $0.status == "done" }.count }
    var blocked: Int { tasks.filter { $0.status == "blocked" }.count }
    var active: [Item] { tasks.filter { $0.status == "in-progress" } }
    static func read(_ path: String) throws -> [Checklist] {
        let url = URL(fileURLWithPath: path)
        let values = try url.resourceValues(forKeys: [.contentModificationDateKey,.isRegularFileKey,.fileSizeKey,.isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) < 16_000_000 else { throw CocoaError(.fileReadCorruptFile) }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        let all: [String: Board]
        if let flat = try? decoder.decode(Board.self, from: data) { all = ["master":flat] }
        else { all = try decoder.decode([String: Board].self, from: data) }
        return all.map { Checklist(path:path,tag:$0.key,tasks:$0.value.tasks,updated:values.contentModificationDate ?? .distantPast) }
    }
}

struct Snapshot: Equatable {
    var sessions = [Session]()
    var boards = [Checklist]()
    var warnings = [String]()
    var now = Date()
    var live: [Session] { sessions.filter { $0.phase == .running } }
    var inputCount: Int { sessions.filter { $0.phase == .waiting }.count }
    var longCount: Int { live.filter { $0.long(now) }.count }
}

func displayTitle(_ name: String?, provider: Provider, key: String) -> String {
    let s = (name ?? "").components(separatedBy:.newlines).first?.trimmingCharacters(in:.whitespaces) ?? ""
    return s.isEmpty ? "\(provider.rawValue) · \(key.prefix(8))" : String(s.prefix(120))
}

let fm = FileManager.default
let home = fm.homeDirectoryForCurrentUser
func modified(_ url: URL) -> Date { (try? url.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast }

// Untouched rows retain their normal checklist previews. Bulk collapse hides
// previews too, without forgetting the state of rows outside the current filter.
struct RowDisclosure {
    private(set) var expanded = Set<String>()
    private(set) var collapsed = Set<String>()

    func hasOpenRows(_ ids:Set<String>, previews:Set<String>) -> Bool {
        !expanded.isDisjoint(with:ids) || ids.contains { previews.contains($0) && !collapsed.contains($0) }
    }

    mutating func set(_ ids:Set<String>, expanded open:Bool) {
        if open {
            expanded.formUnion(ids)
            collapsed.subtract(ids)
        } else {
            expanded.subtract(ids)
            collapsed.formUnion(ids)
        }
    }
}
