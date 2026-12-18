import SwiftUI

struct RunDetails: View {
    let session: Session
    let progress: SessionProgress
    let boards: [Checklist]
    @EnvironmentObject private var feed: Feed
    let now: Date

    var body: some View {
        let hasSteps = !progress.tasks.isEmpty
        let gap = progress.gap(for:session,at:now,minutes:feed.options.staleMinutes)
        VStack(alignment:.leading,spacing:7) {
            if let gap {
                Label(gap,systemImage:"clock.badge.exclamationmark")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
            }
            if gap != nil && !progress.activity.isEmpty {
                VStack(alignment:.leading,spacing:5) {
                    Text(hasSteps ? "Activity since the last checklist" : "Activity this turn")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(progress.activity) { event in
                        HStack {
                            Text(event.label)
                            Spacer()
                            Text("Last " + event.last.formatted(date:.omitted,time:.shortened))
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                }.padding(.vertical,3).help("Tool activity can include failed attempts. Only reported tasks count toward completion.")
            }
            if hasSteps { TaskGroups(tasks:progress.tasks) }
            ForEach(boards) { board in
                if board.tasks != progress.tasks {
                    HStack {
                        Text("Project · " + board.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("\(board.done)/\(board.count)").monospacedDigit().foregroundStyle(.secondary)
                    }.padding(.top,4)
                    TaskGroups(tasks:board.tasks)
                }
                Button("Show task file") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath:board.path)])
                }.buttonStyle(.link).help("Saved \(board.updated.formatted(date:.abbreviated,time:.shortened))")
            }
            if progress.unavailable {
                Label("Couldn’t read session progress. Try Refresh.",systemImage:"exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else if feed.options.showUpdates && !progress.update.isEmpty {
                if hasSteps || !boards.isEmpty || !progress.activity.isEmpty {
                    HStack(spacing:5) {
                        Text("Latest update")
                        if let date = progress.updateDate {
                            Text("·")
                            Text(date.formatted(date:Calendar.current.isDateInToday(date) ? .omitted : .abbreviated,time:.shortened))
                        }
                    }.font(.caption).foregroundStyle(.secondary).padding(.top,3)
                }
                Text(progress.update).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
            } else if gap == nil && !hasSteps && boards.isEmpty && session.ongoing && session.inputRequest == nil {
                Text(session.provider == .codex ? "No checklist reported for this turn yet." : "No Claude checklist for this session.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct TaskGroups: View {
    let tasks: [Checklist.Item]
    private let order = ["in-progress","pending","review","blocked","done","deferred","cancelled","canceled"]

    static func style(_ status:String) -> (String,String,Color) {
        switch status {
        case "in-progress": return ("In progress","circle.lefthalf.filled",.teal)
        case "pending": return ("Up next","circle",.secondary)
        case "review": return ("In review","eye",.blue)
        case "blocked": return ("Blocked","lock.fill",.orange)
        case "done": return ("Done","checkmark.circle.fill",.green)
        default: return (status.capitalized,"minus.circle",.secondary)
        }
    }

    var body: some View {
        let groups = Dictionary(grouping:tasks,by:\.status)
        let keys = order.filter { groups[$0] != nil } + groups.keys.filter { !order.contains($0) }.sorted()
        let grouped = tasks.count > 6
        VStack(alignment:.leading,spacing:7) {
            ForEach(keys,id:\.self) { key in
                let rows = groups[key] ?? []
                let (name,icon,color) = Self.style(key)
                if grouped {
                    Text(name).font(.caption.weight(.medium)).foregroundStyle(.secondary).padding(.top,3)
                }
                ForEach(rows.indices,id:\.self) { i in
                    HStack(alignment:.firstTextBaseline,spacing:6) {
                        Image(systemName:icon).font(.callout).frame(width:14).foregroundStyle(color)
                            .accessibilityLabel(name).help(name)
                        Text(rows[i].title).fixedSize(horizontal:false,vertical:true)
                            .fontWeight(key == "in-progress" ? .medium : .regular)
                            .foregroundStyle(key == "done" || !rows[i].inScope ? Color.secondary : .primary)
                        if !grouped && !["done","pending"].contains(key) {
                            Spacer(minLength:2)
                            Text(key == "in-progress" ? "Now" : name)
                                .font(.caption.weight(.medium)).foregroundStyle(color).fixedSize()
                        }
                    }
                }
            }
        }.padding(.vertical,3)
    }
}

struct TaskPreview: View {
    let tasks: [Checklist.Item]
    let showAll: () -> Void

    var body: some View {
        let visible = Checklist.Item.preview(tasks)
        let hidden = tasks.filter(\.inScope).count - visible.count
        VStack(alignment:.leading,spacing:5) {
            ForEach(visible.indices,id:\.self) { index in
                let row = visible[index]
                let (name,icon,color) = TaskGroups.style(row.status)
                HStack(alignment:.firstTextBaseline,spacing:6) {
                    Image(systemName:icon).foregroundStyle(color).frame(width:14)
                        .accessibilityLabel(name).help(name)
                    Text(row.title).fontWeight(row.status == "in-progress" ? .medium : .regular)
                        .foregroundStyle(row.status == "done" ? Color.secondary : .primary)
                        .fixedSize(horizontal:false,vertical:true)
                    Spacer(minLength:2)
                    if row.status == "in-progress" || row.status == "blocked" {
                        Text(row.status == "in-progress" ? "Now" : name)
                            .font(.caption.weight(.medium)).foregroundStyle(color).fixedSize()
                    }
                }
            }
            if hidden > 0 {
                Button("Show all \(visible.count + hidden) tasks",action:showAll).buttonStyle(.link)
            }
        }.font(.callout)
    }
}
