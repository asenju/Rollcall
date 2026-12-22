import SwiftUI
import ServiceManagement
import UserNotifications

struct TaskLink: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.fontWeight(.medium).foregroundStyle(.tint)
            .opacity(enabled ? (configuration.isPressed ? 0.5 : 1) : 0.4)
            .contentShape(Rectangle())
    }
}

extension Preferences {
    var color: Color {
        switch tint {
        case "Blue": return .blue
        case "Indigo": return .indigo
        case "Graphite": return .secondary
        default:
            return Color(nsColor:NSColor(name:nil) { appearance in
                appearance.bestMatch(from:[.aqua,.darkAqua]) == .darkAqua ?
                    NSColor(srgbRed:0.27,green:0.85,blue:0.77,alpha:1) :
                    NSColor(srgbRed:0.00,green:0.45,blue:0.41,alpha:1)
            })
        }
    }
    var appearance: NSAppearance? {
        switch theme {
        case "Light": return NSAppearance(named:.aqua)
        case "Dark": return NSAppearance(named:.darkAqua)
        default: return nil
        }
    }
}

@MainActor final class Feed: ObservableObject {
    @Published private var latest: Snapshot?
    var report: Snapshot? { latest.map(book.visible) }
    @Published private(set) var lastHidden: String?
    private var undoTimer: Task<Void,Never>?
    var visibilityChanged = {}
    @Published var error: String?
    @Published var refreshing = false
    @Published var refreshedAt: Date?
    // Opening a checklist in Now or Changes should not expand it in history.
    @Published private var activityRows = RowDisclosure()
    @Published private var recentRows = RowDisclosure()
    var rows: RowDisclosure {
        get { tab == "Recent" ? recentRows : activityRows }
        set {
            if tab == "Recent" { recentRows = newValue }
            else { activityRows = newValue }
        }
    }
    @Published var reading = Set<String>()
    @Published var tab: String {
        didSet { if oldValue == "Changes" && tab != oldValue { finishReview() } }
    }
    @Published var settings = false {
        didSet { if settings { finishReview() } }
    }
    @Published var panelVisible = false {
        didSet { if !panelVisible { finishReview() } }
    }
    private var displayedSteps = [String:Checkpoint]()

    func viewedProgress(_ session:Session) {
        guard panelVisible, tab == "Changes", !settings, !options.mask,
              book.clearsWhenSeen(session) else { return }
        // Keep the first view of this turn. More steps can arrive before the tab closes.
        if displayedSteps[session.id]?.turn != session.turnKey || session.phase == .finished {
            displayedSteps[session.id] = Checkpoint(session)
        }
    }
    private func finishReview() {
        defer { displayedSteps.removeAll() }
        guard !displayedSteps.isEmpty, let latest else { return }
        var updated = book
        if updated.reviewProgress(displayedSteps,in:latest.sessions,at:latest.now) { book = updated }
    }
    @Published var setup = SetupMode.initial(.standard)
    var startWatching = {}

    func finishSetup(_ selection: SourceSelection) {
        let firstRun = setup == .firstRun
        let turnOnAlerts = selection.needsAlert && !options.alerts
        options = selection.applying(to:options)
        setup = nil
        settings = false
        if turnOnAlerts { requestAlerts(true) }
        if firstRun { startWatching() }
    }
    @Published var options: Preferences {
        didSet {
            if let bytes = try? JSONEncoder().encode(options) { UserDefaults.standard.set(bytes, forKey:"displayOptions") }
            configure(oldValue)
        }
    }
    @Published var book: ChangeBook {
        didSet {
            if let bytes = try? JSONEncoder().encode(book) { UserDefaults.standard.set(bytes, forKey:"seenTurns") }
            if oldValue.hidden != book.hidden { visibilityChanged() }
        }
    }
    var configure: (Preferences) -> Void = { _ in }
    var expansionChanged: (Set<String>) -> Void = { _ in }
    var refresh = {}
    var checkReadState = {}
    var addFolder = {}
    var excludeFolder = {}
    var loginEnabled: Bool { SMAppService.mainApp.status == .enabled }
    var changes: [Session] {
        guard let report else { return [] }
        return report.sessions.filter { !book.snoozed($0,at:report.now) && book.change($0) != nil }
    }

    init() {
        let prefs = UserDefaults.standard
        var fallback = Preferences()
        fallback.longOnly = prefs.bool(forKey:"longOnly")
        let initial = prefs.data(forKey:"displayOptions").flatMap { try? JSONDecoder().decode(Preferences.self,from:$0) } ?? fallback
        options = initial
        tab = initial.firstTab
        book = prefs.data(forKey:"seenTurns").flatMap { try? JSONDecoder().decode(ChangeBook.self,from:$0) } ?? ChangeBook()
    }

    func accept(_ data: Snapshot) {
        if book.since == nil && (!data.sessions.isEmpty || data.warnings.isEmpty) { book.start(data) }
        if book.claudeSince == nil && options.showClaude { book.followClaude(data) }
        var updated = book
        if updated.reconcile(data.sessions, after:latest?.sessions ?? []) { book = updated }
        if let previous = latest, options.alerts,
           !options.silent(hour:Calendar.current.component(.hour,from:data.now)) {
            let prior = Dictionary(previous.sessions.map { ($0.id,$0) },uniquingKeysWith:{ a,_ in a })
            for session in book.visible(data).sessions where !book.snoozed(session,at:data.now) {
                let state = session.alertPhase(at:data.now)
                guard options.alert(state) else { continue }
                if let before = prior[session.id] {
                    let old = before.alertPhase(at:previous.now)
                    if old == state && (state == .quiet || before.phase == session.phase) && before.turnKey == session.turnKey &&
                       (state != .waiting || before.inputRequest == session.inputRequest) { continue }
                } else if session.last <= previous.now { continue }
                let content = UNMutableNotificationContent()
                content.title = state == .quiet ? state.rawValue : session.notificationTitle
                content.body = options.mask ? session.provider.rawValue + " thread" : session.fullTitle
                if options.sound { content.sound = .default }
                let request = UNNotificationRequest(identifier:session.id,content:content,trigger:nil)
                UNUserNotificationCenter.current().add(request,withCompletionHandler:nil)
            }
        }
        latest = data
    }

    static let alertsRefused = "Allow Rollcall in System Settings → Notifications to receive alerts."
    func allowAlerts() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound])) ?? false
    }
    func requestAlerts(_ enable: Bool) {
        if !enable { options.alerts = false; return }
        Task {
            let allowed = await allowAlerts()
            options.alerts = allowed
            if !allowed { error = Self.alertsRefused }
        }
    }

    func markRead(_ s: Session) {
        if AutomationRead.supports(s) {
            markAutomationsRead([s])
            return
        }
        updateRead([s]) {
            if Navigation.supportsRead(s) { return await Navigation.markRead(s) }
            return "Codex hasn’t confirmed this turn’s read state. Refresh to try again."
        }
    }

    func markAutomationsRead(_ sessions: [Session]) {
        updateRead(sessions) {
            await Task.detached(priority:.userInitiated) { AutomationRead.markAll(sessions) }.value
        }
    }

    private func updateRead(_ sessions:[Session], perform:@escaping @MainActor () async -> String?) {
        let ids = Set(sessions.map(\.id))
        guard !ids.isEmpty, reading.isDisjoint(with:ids) else { return }
        reading.formUnion(ids)
        error = nil
        Task {
            defer { reading.subtract(ids) }
            if let issue = await perform() { error = issue }
            else if var snapshot = latest {
                var updated = book
                for s in sessions {
                    guard let i = snapshot.sessions.firstIndex(where:{ $0.id == s.id && $0.version == s.version &&
                        $0.inboxStamp == s.inboxStamp && $0.readRevision == s.readRevision }) else { continue }
                    updated.markRead(s)
                    snapshot.sessions[i].sourceUnread = false
                }
                book = updated
                latest = snapshot
            }
            checkReadState()
        }
    }
    func snooze(_ s:Session, minutes:Int?) {
        book.snoozes[s.id] = minutes.map { Date().addingTimeInterval(Double($0 * 60)) }
    }
    func pin(_ s:Session) {
        book.togglePin(s.id)
    }
    func hide(_ s:Session) {
        guard !options.mask else { return }
        book.setHidden(s.id,true)
        lastHidden = s.id
        undoTimer?.cancel()
        undoTimer = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(8)) } catch { return }
            self?.lastHidden = nil
        }
    }
    func restore(_ id:String) {
        book.setHidden(id,false)
        if lastHidden == id {
            undoTimer?.cancel()
            lastHidden = nil
        }
    }
    func hiddenName(_ id:String) -> String {
        if options.mask { return "Private thread" }
        if let s = latest?.sessions.first(where:{ $0.id == id }) { return s.title }
        let provider = Provider.allCases.first { id.hasPrefix($0.rawValue) }?.rawValue ?? "Thread"
        return provider + " · " + id.suffix(8)
    }
    func open(_ file:URL, in session:Session) {
        guard let valid = Deliverables.validated(file,folder:session.folder),
              NSWorkspace.shared.open(valid) else {
            error = "Couldn’t open this file. It may have moved. Refresh to check again."
            return
        }
    }
    func setLogin() {
        do {
            if loginEnabled { try SMAppService.mainApp.unregister() }
            else {
                try SMAppService.mainApp.register()
                if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
            error = nil
        } catch { self.error = "Unable to change login settings. Check Login Items in System Settings." }
        objectWillChange.send()
    }
}
