import SwiftUI

func duration(_ seconds: TimeInterval) -> String {
    let t = max(0, Int(seconds))
    if t < 60 { return "\(t)s" }
    if t < 3600 { return "\(t/60)m \(t%60)s" }
    return "\(t/3600)h \(t/60%60)m"
}

struct Panel: View {
    @ObservedObject var feed: Feed
    @State private var query = ""
    @State private var source = "All"
    @State private var search = false
    @State private var automationsOnly = false
    @FocusState private var focused: Bool
    var body: some View {
        VStack(spacing:0) {
            if let mode = feed.setup {
                SetupView(options:feed.options,mode:mode)
            } else {
                mainContent
            }
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .background(Color(nsColor:.windowBackgroundColor).opacity(0.96))
        .environmentObject(feed).tint(feed.options.color)
        .onChange(of:feed.tab) { _, _ in automationsOnly = false }
        .onChange(of:feed.options.hideAutomations) { _, _ in automationsOnly = false }
        .onChange(of:feed.options.showCodex) { _, _ in automationsOnly = false }
        .onChange(of:feed.options.mask) { _, mask in
            if mask { query = ""; search = false }
        }
        .onChange(of:feed.settings) { _, value in if value { feed.expansionChanged([]) } }
    }

    @ViewBuilder private var mainContent: some View {
        header
        if let error = feed.error {
            HStack {
                Label(error,systemImage:"exclamationmark.triangle").foregroundStyle(.orange)
                Spacer()
                Button("Dismiss") { feed.error = nil }.buttonStyle(TaskLink())
            }.padding(.horizontal,18).padding(.bottom,8)
        }
        if feed.settings { PreferencesView() }
        else if let data = feed.report {
            HStack(spacing:2) {
                ForEach(["Now","Changes","Recent"],id:\.self) { name in
                    let selected = feed.tab == name
                    let count = name == "Changes" ? feed.changes.count :
                        name == "Recent" ? feed.book.recentUnreadCount(data,options:feed.options) : 0
                    Button {
                        feed.tab = name
                        if source == "Automations" || source == "Unread" || source == "Snoozed" { clearFilters() }
                    } label: {
                        Text(count > 0 ? "\(name) · \(count)" : name)
                            .font(.system(size:13,weight:selected ? .semibold : .medium))
                            .frame(maxWidth:.infinity).frame(height:28)
                            .background {
                                if selected {
                                    RoundedRectangle(cornerRadius:6).fill(Color(nsColor:.controlBackgroundColor))
                                        .shadow(color:.black.opacity(0.12),radius:2,y:1)
                                }
                            }.contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                }
            }.padding(3).background(.secondary.opacity(0.11),in:RoundedRectangle(cornerRadius:9))
                .padding(.horizontal,18).padding(.bottom,4)
            if search || source != "All" || !query.isEmpty { filters }
            ForEach(data.warnings,id:\.self) { warning in
                Label(warning,systemImage:"exclamationmark.triangle").foregroundStyle(.orange)
                    .font(.callout).padding(.horizontal,16).padding(.top,6)
            }
            content(data)
            footer(data)
        } else {
            Spacer()
            ProgressView("Checking local sessions…").controlSize(.small)
            Spacer()
        }
    }

    private var header: some View {
        HStack(spacing:12) {
            Image(systemName:"checkmark.circle").foregroundStyle(feed.options.color).font(.system(size:20,weight:.medium))
            Text(feed.settings ? "Settings" : "Rollcall").font(.system(size:17,weight:.semibold))
            Spacer()
            if feed.settings {
                Button("Done") { feed.settings = false }.keyboardShortcut(.cancelAction).buttonStyle(TaskLink())
            } else {
                Button {
                    if search { clearFilters() }
                    else { search = true; DispatchQueue.main.async { focused = true } }
                } label: { Image(systemName:"magnifyingglass") }
                    .help("Search and filter (⌘F)").accessibilityLabel("Search and filter").keyboardShortcut("f")
                Button { feed.options.mask.toggle() } label: {
                    Image(systemName:feed.options.mask ? "eye.slash.fill" : "eye.slash")
                        .foregroundStyle(feed.options.mask ? feed.options.color : .primary)
                }.help(feed.options.mask ? "Show private details" : "Hide names, steps and files")
                    .accessibilityLabel(feed.options.mask ? "Show private details" : "Hide private details")
                Button { feed.settings = true } label: { Image(systemName:"gearshape") }
                    .help("Settings (⌘,)").accessibilityLabel("Settings").keyboardShortcut(",")
            }
        }.font(.system(size:14)).buttonStyle(.plain)
            .padding(.horizontal,19).padding(.top,16).padding(.bottom,13)
    }

    private var filters: some View {
        HStack {
            if !feed.options.mask {
                TextField("Find a thread or task",text:$query).textFieldStyle(.roundedBorder).focused($focused)
            } else { Text("Filter").foregroundStyle(.secondary); Spacer() }
            Picker("Show",selection:$source) {
                ForEach(searchFilters,id:\.self) { Text($0) }
            }.labelsHidden().fixedSize().pickerStyle(.menu)
            Button { clearFilters() } label: { Image(systemName:"xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Clear filters").accessibilityLabel("Clear filters")
        }.padding(.horizontal,18).padding(.vertical,6)
    }
    private var searchFilters: [String] {
        if feed.tab != "Recent" { return ["All","Codex","Claude","Automations","Unread","Snoozed"] }
        return automationsOnly ? ["All","Unread","Snoozed"] : ["All","Codex","Claude","Unread","Snoozed"]
    }
    private func clearFilters() { search = false; query = ""; source = "All" }
    private func matches(_ value:String) -> Bool { query.isEmpty || value.localizedCaseInsensitiveContains(query) }
    private func include(_ s:Session, boards:[Checklist], now:Date) -> Bool {
        if feed.tab == "Recent" && automationsOnly && !s.isAutomation { return false }
        switch source {
        case "Automations": if !s.isAutomation { return false }
        case "Snoozed": if !feed.book.snoozed(s,at:now) { return false }
        case "Unread": if !feed.book.unread(s) { return false }
        case "All": break
        default: if s.provider.rawValue != source { return false }
        }
        let progress = s.progress ?? SessionProgress()
        return matches(s.title + " " + s.folder) || progress.tasks.contains { matches($0.title) }
            || !progress.roadmaps(for:s,among:boards).isEmpty
    }

    @ViewBuilder private func content(_ data:Snapshot) -> some View {
        let now = data.now
        let boards = data.projectChecklists(for:feed.tab).filter { matches($0.name) || $0.tasks.contains { matches($0.title) } }
        let matchingRuns = data.sessions.filter { include($0,boards:boards,now:now) }
        let visible = feed.book.threads(matchingRuns,for:feed.tab,at:now,options:feed.options)
        let changes = feed.tab == "Changes"
        let recent = feed.tab == "Recent"
        let ids = Set(visible.map(\.id))
        let previews = recent
            ? Set(visible.filter { feed.book.hasRecentPreview($0,at:now,options:feed.options) }.map(\.id))
            : (feed.options.layout == "Compact" || feed.options.mask ? Set<String>() : ids)
        let collapse = feed.rows.hasOpenRows(ids,previews:previews)
        VStack(spacing:0) {
            HStack {
                if changes {
                    let steps = visible.compactMap { feed.book.change($0)?.steps }.reduce(0,+)
                    VStack(alignment:.leading,spacing:3) {
                        Text("While you were away").font(.headline).foregroundStyle(.primary)
                        if let since = feed.book.since {
                            let time = since.formatted(date:Calendar.current.isDateInToday(since) ? .omitted : .abbreviated,time:.shortened)
                            Text(steps == 0 ? "Since \(time)" : "\(steps) \(steps == 1 ? "step" : "steps") done since \(time)")
                        }
                    }
                    Spacer()
                    Button("Mark Seen") {
                        feed.book.markSeen(visible,at:visible.count == feed.changes.count ? now : nil)
                    }.help("Clear these changes in Rollcall only").disabled(visible.isEmpty)
                } else {
                    if recent && feed.options.showCodex && !feed.options.hideAutomations {
                        Picker("Recent threads",selection:$automationsOnly) {
                            Text("All").tag(false)
                            Text("Automations").tag(true)
                        }.labelsHidden().pickerStyle(.segmented).fixedSize()
                            .onChange(of:automationsOnly) { _, only in
                                if only && (source == "Claude" || source == "Codex") { source = "All" }
                            }
                    } else if !recent {
                        Text(Snapshot(sessions:visible).nowSummary).lineLimit(1)
                    }
                    if recent && !automationsOnly && (source != "All" || !query.isEmpty) {
                        let unread = visible.filter { feed.book.unread($0) }.count
                        Text("\(unread) unread").lineLimit(1).help("\(visible.count) recent threads")
                    }
                    Spacer(minLength:0)
                    if recent && automationsOnly {
                        let unread = visible.filter(AutomationRead.supports)
                        let busy = unread.contains { feed.reading.contains($0.id) }
                        Button(busy ? "Marking…" : "Mark All as Read") {
                            feed.markAutomationsRead(unread)
                        }.disabled(busy || unread.isEmpty || feed.options.mask)
                            .fixedSize()
                            .help("Mark all \(unread.count) unread automations in these results as read in Rollcall and Codex")
                    }
                    let label = collapse ? "Collapse All" : "Expand All"
                    Button {
                        feed.rows.set(ids,expanded:!collapse)
                    } label: {
                        if recent && automationsOnly {
                            Image(systemName:collapse ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                                .frame(width:22,height:20).contentShape(Rectangle())
                        } else { Text(label) }
                    }.accessibilityLabel(label).help(label).disabled(ids.isEmpty || feed.options.mask)
                }
            }.buttonStyle(TaskLink()).foregroundStyle(.secondary).font(.callout).padding(.vertical,10)
        }.padding(.horizontal,19)
        ScrollView {
            LazyVStack(alignment:.leading,spacing:0) {
                if ids.isEmpty {
                    if !query.isEmpty || source != "All" { empty("No matches", "Try another search or clear the filters.") }
                    else if changes { empty("You’re caught up", "New steps, requests and results will appear here.") }
                    else if recent && automationsOnly { empty("No recent automations", "Select All to see your other threads.") }
                    else if recent { empty("No recent threads","Finished runs from the past \(feed.options.historyHours) hours appear here.") }
                    else if !feed.options.showCodex && !feed.options.showClaude {
                        empty("No tools selected", "Choose Codex or Claude Code to watch local threads.")
                        Button("Choose Tools") { feed.setup = .review }.buttonStyle(TaskLink()).frame(maxWidth:.infinity)
                    } else if data.sessions.isEmpty {
                        empty("Waiting for a thread", "Start a local thread in " + (feed.options.showCodex && feed.options.showClaude ? "Codex or Claude Code" : feed.options.showCodex ? "Codex" : "Claude Code") + ".")
                        Button("Review Setup…") { feed.setup = .review }.buttonStyle(TaskLink()).frame(maxWidth:.infinity)
                    } else { empty("No active threads", "Finished threads appear in Recent.") }
                }
                if changes || recent {
                    ForEach(visible) { s in
                        SessionRow(session:s,now:now,change:changes ? feed.book.change(s) : nil)
                    }
                } else {
                    let asleep = visible.filter { feed.book.inSnoozedGroup($0,at:now) }
                    ForEach(visible.filter { !feed.book.inSnoozedGroup($0,at:now) }) { s in
                        SessionRow(session:s,now:now,change:nil)
                    }
                    if !asleep.isEmpty {
                        Text("Snoozed").font(.headline).foregroundStyle(.secondary).padding(.vertical,10)
                        ForEach(asleep) { s in SessionRow(session:s,now:now,change:nil) }
                    }
                }
            }.padding(.horizontal,19).padding(.bottom,10)
        }.id(feed.tab).frame(maxWidth:.infinity,maxHeight:.infinity)
            .onChange(of:feed.options.mask ? [] : feed.rows.expanded.intersection(visible.map(\.id)),initial:true) { _, ids in
                feed.expansionChanged(ids)
            }
    }

    private func empty(_ title:String,_ detail:String) -> some View {
        VStack(spacing:9) {
            Image(systemName:"checkmark.circle").font(.system(size:30)).foregroundStyle(feed.options.color)
            Text(title).font(.headline)
            Text(detail).foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity).padding(.top,64)
    }

    @ViewBuilder private func footer(_ data:Snapshot) -> some View {
        Divider().padding(.horizontal,18)
        HStack(spacing:6) {
            Button(action:feed.refresh) {
                HStack(spacing:6) {
                    Image(systemName:data.warnings.isEmpty ? "arrow.clockwise" : "exclamationmark.circle")
                    if feed.refreshing { Text("Checking…") }
                    else if let date = feed.refreshedAt, data.now.timeIntervalSince(date) < 4 {
                        Text("Refreshed \(date.formatted(date:.omitted,time:.standard))")
                    } else { Text("Checked \(data.now.formatted(date:.omitted,time:.standard))") }
                }.monospacedDigit().padding(.vertical,6).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(feed.refreshing).keyboardShortcut("r").help("Refresh now (⌘R)")
                .accessibilityHint("Refresh local sessions and checklists")
            Spacer()
            if let id = feed.lastHidden, !feed.options.mask {
                Button("Undo Hide") { feed.restore(id) }.buttonStyle(TaskLink())
                    .help("Restore the last hidden thread. Manage hidden threads in Settings → Threads.")
            } else if feed.options.longOnly && feed.tab == "Now" {
                Button("Clear \(feed.options.longMinutes)m filter") { feed.options.longOnly = false }.buttonStyle(TaskLink())
            } else { Text(feed.options.mask ? "Private" : "On this Mac") }
        }.font(.callout).foregroundStyle(.secondary).padding(.horizontal,19).padding(.vertical,6)
    }
}
