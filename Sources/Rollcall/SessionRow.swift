import SwiftUI

struct StepRail: View {
    let tasks:[Checklist.Item]
    @EnvironmentObject private var feed:Feed
    var body: some View {
        let items = tasks.filter(\.inScope)
        Canvas { context,size in
            guard !items.isEmpty else { return }
            let gap:CGFloat = items.count < 32 ? 3 : items.count < 80 ? 1 : 0
            let unit = (size.width + gap) / CGFloat(items.count)
            for (i,item) in items.enumerated() {
                let rect = CGRect(x:unit*CGFloat(i),y:0,width:unit-gap,height:size.height)
                let path = Path(roundedRect:rect,cornerRadius:1.5)
                let active = item.status == "in-progress"
                let color:Color = item.status == "done" ? feed.options.color : item.status == "blocked" ? .orange :
                    active ? feed.options.color.opacity(0.32) : Color.secondary.opacity(0.19)
                context.fill(path,with:.color(color))
                if active {
                    var segment = context
                    segment.clip(to:path)
                    var stripes = Path()
                    for x in stride(from:rect.minX-5,through:rect.maxX,by:6) {
                        stripes.move(to:CGPoint(x:x,y:size.height))
                        stripes.addLine(to:CGPoint(x:x+4,y:0))
                    }
                    segment.stroke(stripes,with:.color(feed.options.color),lineWidth:2.2)
                }
            }
        }.frame(height:3).accessibilityHidden(true)
    }
}

struct SessionRow: View {
    let session: Session
    let now: Date
    let change: Change?
    @EnvironmentObject private var feed: Feed
    @State private var hovering = false
    @FocusState private var focused:Bool
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    // Row controls stay out of sight until a pointer, the keyboard or VoiceOver needs them.
    private var reveal:Bool { hovering || expanded || focused || voiceOver }
    private var masked:Bool { feed.options.mask }
    private var recent:Bool { feed.tab == "Recent" }
    private var history:Bool { change != nil || recent }
    private var compact:Bool { feed.options.layout == "Compact" }
    private var expanded: Bool { !masked && feed.rows.expanded.contains(session.id) }
    private var preview: Bool { !masked && !feed.rows.collapsed.contains(session.id) && ((!recent && !compact) || expanded) }
    private var sleeping:Bool { feed.book.snoozed(session,at:now) }
    private var pinned:Bool { feed.book.pins.contains(session.id) }
    private var unread:Bool { !recent && feed.book.unread(session) }
    private var checkingRead:Bool { !recent && session.awaitingReceipt(at:now) }
    private var showsReadAction:Bool {
        checkingRead || (unread && (AutomationRead.supports(session) || Navigation.supportsRead(session)))
    }
    private var steps:[Checklist.Item] {
        session.progress?.tasks.filter(\.inScope) ?? []
    }
    private var showChecklist:Bool { !masked && (!history || expanded) && !steps.isEmpty }
    private var color:Color {
        if sleeping { return .secondary }
        if session.needsAttention { return .orange }
        switch session.phase {
        case .quiet, .stopped: return .secondary
        case .failed: return .red
        default: return feed.options.color
        }
    }
    private var symbol:String {
        if sleeping { return "moon.zzz" }
        if session.needsAttention { return "exclamationmark.circle" }
        switch session.phase {
        case .finished: return "checkmark.circle"
        case .failed: return "xmark.circle"
        case .quiet: return "clock"
        case .stopped: return "stop.circle"
        default: return "circle.inset.filled"
        }
    }
    private var status:String {
        if sleeping { return "Snoozed" }
        if session.phase == .waiting { return "Needs you" }
        if session.needsAttention { return "Blocked" }
        if session.ready { return "Ready" }
        switch session.phase {
        case .running: return session.silence(at:now) == nil ? "Working" : "No output"
        case .finished: return "Finished"
        default: return session.phase.rawValue
        }
    }
    private var detail:String {
        if sleeping, let until = feed.book.snoozes[session.id] { return "Until " + until.formatted(date:.omitted,time:.shortened) }
        if session.phase == .waiting {
            if feed.options.showUpdates, let question = session.inputRequest, !question.isEmpty { return question }
            return "Waiting for input in " + session.provider.rawValue
        }
        if !session.ongoing { return session.outputs.first?.lastPathComponent ?? "" }
        if let blocked = steps.first(where:{ $0.status == "blocked" }),session.needsAttention { return blocked.title }
        if gap != nil, let latest = session.progress?.activity.first {
            return "Latest activity · \(latest.label) · \(latest.last.formatted(date:.omitted,time:.shortened))"
        }
        if let active = steps.first(where:{ $0.status == "in-progress" }) { return active.title }
        if feed.options.showUpdates, let update = session.progress?.update, !update.isEmpty { return update }
        if let next = steps.first(where:{ $0.status == "pending" }) { return "Next · " + next.title }
        return session.phase == .quiet ? "No recent activity" : "Waiting for a progress update"
    }
    private var gap:String? { session.progress?.gap(for:session,at:now,minutes:feed.options.staleMinutes) }
    private var canOpen:Bool { Navigation.supportsOpen(session) }

    var body: some View {
        let inset:CGFloat = change != nil ? 23 : 0
        VStack(alignment:.leading,spacing:compact && !expanded ? 3 : history ? 4 : 6) {
            title
            metadata.padding(.leading,inset)
            if preview && showChecklist {
                StepRail(tasks:steps)
                    .help(session.progress?.taskDate.map { "Checklist updated \($0.formatted(date:.abbreviated,time:.shortened))" } ?? "Thread progress")
            }
            if expanded {
                details
            } else if preview {
                summary.padding(.leading,inset)
            }
        }.font(.system(size:feed.options.largerText == true ? 14 : 12))
            .padding(.vertical,compact && !expanded ? 8 : history && !expanded ? 10 : 12)
            .background {
                if feed.panelVisible, !masked, change != nil, feed.book.clearsWhenSeen(session) {
                    progressVisibility
                }
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .focused($focused)
            .contextMenu { if !masked { contextActions } }
        Divider().padding(.leading,inset)
    }

    // A lazy stack can construct rows outside the viewport. Require the title and
    // progress to stay visible briefly, so scrolling past a row doesn't dismiss it.
    private var progressVisibility: some View {
        GeometryReader { proxy in
            let viewport = proxy.bounds(of:.scrollView) ?? .zero
            let visible = proxy.size.height > 0 && viewport.minY <= 1 &&
                viewport.maxY >= min(proxy.size.height, 80) - 1
            Color.clear.task(id:visible ? session.version : nil) {
                guard visible else { return }
                do { try await Task.sleep(for:.milliseconds(800)) } catch { return }
                feed.viewedProgress(session)
            }
        }
    }

    private var finished:Bool { history && session.phase == .finished && !sleeping }

    private var title: some View {
        Button { feed.rows.set([session.id],expanded:!expanded) } label: {
            HStack(spacing:7) {
                if !recent {
                    Image(systemName:finished && unread ? "checkmark.circle.fill" : symbol)
                        .foregroundStyle(finished ? (unread ? Color.blue : .secondary) : color)
                        .font(.system(size:14,weight:.semibold))
                        .frame(width:history ? 16 : nil)
                        .accessibilityLabel(finished && unread ? "Unread, " + status : status)
                }
                VStack(alignment:.leading, spacing:2) {
                    Text(masked ? (session.isAutomation ? "Private automation" : "Private thread") : (session.parent?.title ?? session.title))
                        .font(.system(size:feed.options.largerText == true ? 16 : 14,weight:history && !unread && !session.needsAttention ? .medium : .semibold))
                    if !masked, let parent = session.parent, parent.title != session.title {
                        Text(session.title).foregroundStyle(.secondary)
                    }
                }.lineLimit(expanded ? 5 : 1).multilineTextAlignment(.leading)
                if unread && !finished { Circle().fill(.blue).frame(width:7,height:7).accessibilityLabel("Unread") }
                Spacer(minLength:2)
                if showChecklist {
                    let done = steps.filter { $0.status == "done" }.count
                    Text("\(done)/\(steps.count)").monospacedDigit().foregroundStyle(.secondary).fixedSize()
                        .accessibilityLabel("\(done) of \(steps.count) steps done")
                }
                if !masked {
                    Image(systemName:expanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.medium)).foregroundStyle(history ? .secondary : Color.primary)
                }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(masked)
    }

    // Show what changed since the last visit, not the full checklist total.
    private var historyStatus:String? {
        if sleeping { return nil }
        if recent && !expanded { return nil }
        if session.needsAttention || session.phase == .failed || session.phase == .stopped { return status }
        if session.phase == .quiet { return "Quiet" }
        if let count = change?.steps, count > 0 {
            return count == 1 ? "1 step done" : "\(count) steps done"
        }
        return nil
    }

    private var timing: some View {
        Group {
            if recent {
                Text(session.recentAge(at:now))
            } else if session.ongoing && session.phase != .quiet, let elapsed = session.elapsed(now) {
                Text(duration(elapsed))
            } else { Text(duration(now.timeIntervalSince(session.last)) + " ago") }
        }.monospacedDigit().fixedSize()
            .help("Last event \(session.last.formatted(date:.abbreviated,time:.standard))")
    }

    private var historyInfo: some View {
        let label = historyStatus
        let statusColor:Color = session.needsAttention || session.phase == .failed ? color : .secondary
        return ViewThatFits(in:.horizontal) {
            HStack(spacing:6) {
                if session.isAutomation { Text("· Automation") }
                Text("·")
                timing
                if let label {
                    Text("·")
                    Text(label).foregroundStyle(statusColor).fontWeight(.medium)
                }
            }.fixedSize()
            HStack(spacing:6) {
                if session.isAutomation {
                    Image(systemName:"bolt.fill").help("Automation").accessibilityLabel("Automation")
                } else { Text("·") }
                if let label { Text(label).foregroundStyle(statusColor).fontWeight(.medium) }
                else { timing }
            }.fixedSize()
        }
    }

    private var metadata: some View {
        HStack(spacing:6) {
            if !masked && canOpen {
                Button { feed.error = Navigation.open(session) } label: {
                    HStack(spacing:3) {
                        Text(session.provider.rawValue)
                        Image(systemName:"arrow.up.right").font(.system(size:9,weight:.medium))
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).fixedSize()
                    .accessibilityLabel("Open in \(session.provider.rawValue)")
                    .help("Open in \(session.provider.rawValue)")
            } else { Text(session.provider.rawValue).fixedSize() }
            if history {
                historyInfo
            } else {
                if session.isAutomation { Text("· Automation").lineLimit(1) }
                Text("·")
                timing
                if !preview || (expanded && session.needsAttention) {
                    Text(status).foregroundStyle(color).fontWeight(.medium).lineLimit(1)
                }
            }
            Spacer(minLength:0)
            if !masked {
                if history {
                    ViewThatFits(in:.horizontal) {
                        threadControls.fixedSize()
                        if pinned { pinButton.buttonStyle(.plain) }
                        else { Color.clear.frame(width:0,height:0) }
                    }.layoutPriority(-1)
                }
                if sleeping {
                    Button { feed.snooze(session,minutes:nil) } label: {
                        if history && showsReadAction {
                            Image(systemName:"bell").frame(width:20,height:20).contentShape(Rectangle())
                        } else { Text("Unsnooze") }
                    }.buttonStyle(TaskLink()).fixedSize().accessibilityLabel("Unsnooze").help("Unsnooze")
                }
                if showsReadAction { markReadButton.buttonStyle(TaskLink()).fixedSize() }
                if !history { threadControls }
                Menu { contextActions } label: { Image(systemName:"ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .tint(history ? Color.secondary : feed.options.color)
                    .accessibilityLabel("Thread actions").help("Pin, hide, snooze and more")
                    .opacity(!recent || reveal ? 1 : 0)
            }
        }.foregroundStyle(.secondary).font(.system(size:feed.options.largerText == true ? 13 : 12))
    }

    @ViewBuilder private var summary: some View {
        let detailed = feed.options.layout == "Detailed" && !steps.isEmpty
        if let change {
            if let text = change.detail, session.inputRequest == nil || feed.options.showUpdates {
                if let file = session.outputs.first, text == file.lastPathComponent { fileLink(file) }
                else { Text(text).lineLimit(2).foregroundStyle(.primary) }
            }
        } else if session.ready, let file = session.outputs.first, !sleeping {
            fileLink(file)
        } else if sleeping || session.ongoing {
            if history {
                if sleeping { Text(detail).foregroundStyle(.secondary) }
            } else if sleeping || session.needsAttention || session.phase == .quiet {
                HStack(alignment:.firstTextBaseline,spacing:7) {
                    Text(status).fontWeight(.semibold).foregroundStyle(color).fixedSize()
                    Text(detail).lineLimit(2)
                }
            } else if !detailed {
                Text(detail).lineLimit(steps.isEmpty ? 1 : 2).truncationMode(.tail)
            }
        }
        if let gap { Label(gap,systemImage:"clock.badge.exclamationmark").foregroundStyle(.orange).lineLimit(2) }
        if detailed {
            TaskPreview(tasks:steps) { feed.rows.set([session.id],expanded:true) }
        }
    }

    private func fileLink(_ file:URL) -> some View {
        Button { feed.open(file,in:session) } label: {
            HStack(spacing:5) {
                Image(systemName:"doc").font(.callout)
                Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle)
            }
        }.buttonStyle(TaskLink()).help("Open \(file.lastPathComponent)")
    }

    private var pinButton: some View {
        Button { feed.pin(session) } label: {
            Image(systemName:pinned ? "pin.fill" : "pin")
                .foregroundStyle(pinned ? feed.options.color : Color.secondary)
                .frame(width:22,height:21).contentShape(Rectangle())
        }.accessibilityLabel(pinned ? "Unpin thread" : "Pin thread")
            .help(pinned ? "Unpin thread" : "Pin to the top of this list")
    }

    private var threadControls: some View {
        HStack(spacing:2) {
            pinButton.opacity(reveal || pinned ? 1 : 0)
            Button { feed.hide(session) } label: {
                Image(systemName:"eye.slash").foregroundStyle(.secondary)
                    .frame(width:22,height:21).contentShape(Rectangle())
            }.accessibilityLabel("Hide thread")
                .help("Hide thread and mute its alerts. Restore in Settings → Threads.")
                .opacity(reveal ? 1 : 0)
        }.buttonStyle(.plain).font(.system(size:12))
    }

    private var markReadButton:some View {
        Button {
            feed.markRead(session)
        } label: {
            HStack(spacing:5) {
                if checkingRead { ProgressView().controlSize(.mini) }
                Text(feed.reading.contains(session.id) ? "Marking…" : "Mark Read")
            }
        }.disabled(checkingRead || feed.reading.contains(session.id))
            .help(checkingRead ? "Waiting for Codex to confirm the read status of this run" :
                    session.isAutomation ? "Mark this run read in Rollcall and the local Codex automation inbox" : "Mark read in Rollcall and Codex")
    }
    @ViewBuilder private var contextActions:some View {
        if canOpen { Button("Open in " + session.provider.rawValue) { feed.error = Navigation.open(session) } }
        if showsReadAction { markReadButton }
        if change != nil { Button("Mark Seen in Changes") { feed.book.markSeen([session]) } }
        Button(pinned ? "Unpin" : "Pin") { feed.pin(session) }
        Button("Hide Thread") { feed.hide(session) }
        if sleeping { Button("Unsnooze") { feed.snooze(session,minutes:nil) } }
        else {
            Button("Snooze \(feed.options.snoozeMinutes)m") { feed.snooze(session,minutes:feed.options.snoozeMinutes) }
            Menu("Other durations") {
                ForEach([5,15,30,60].filter { $0 != feed.options.snoozeMinutes },id:\.self) { minutes in
                    Button("\(minutes) minutes") { feed.snooze(session,minutes:minutes) }
                }
            }
        }
        Divider()
        if session.folder.hasPrefix("/") {
            Button("Show project") { NSWorkspace.shared.selectFile(nil,inFileViewerRootedAtPath:session.folder) }
            Button("Copy project path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(session.folder,forType:.string)
            }
        }
        Button("Copy session ID") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(session.key,forType:.string)
        }
    }

    @ViewBuilder private var details:some View {
        if let request = session.inputRequest, feed.options.showUpdates {
            Label(request,systemImage:"questionmark.circle").foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
        }
        if let progress = session.progress {
            RunDetails(session:session,progress:progress,
                       boards:progress.roadmaps(for:session,among:feed.report?.projectChecklists(for:feed.tab) ?? []),
                       now:now)
        } else { ProgressView("Reading progress…").controlSize(.small) }
        ForEach(session.outputs,id:\.self) { file in fileLink(file) }
        if session.provider == .claude && session.desktopID == nil {
            Text("No linked Claude Desktop conversation. Copy the session ID from the menu.").foregroundStyle(.secondary)
        }
    }
}
