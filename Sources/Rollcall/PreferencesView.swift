import SwiftUI

struct PreferencesView: View {
    @EnvironmentObject private var feed:Feed
    @State private var page = "General"
    private var p:Preferences { feed.options }

    var body: some View {
        VStack(spacing:0) {
            Picker("Settings",selection:$page) {
                ForEach(["General","Threads","Alerts","Sources"],id:\.self) { Text($0) }
            }.pickerStyle(.segmented).labelsHidden().padding(.horizontal,18)
            Form {
                switch page {
                case "Threads": threads
                case "Alerts": alerts
                case "Sources": sources
                default: general
                }
            }.formStyle(.grouped).scrollContentBackground(.hidden).id(page)
            Divider()
            HStack {
                Text("Changes save automatically").foregroundStyle(.secondary)
                Spacer()
                Button("Quit Rollcall") { NSApp.terminate(nil) }.buttonStyle(.link).keyboardShortcut("q")
            }.font(.callout).padding(.horizontal,19).padding(.vertical,11)
        }
    }

    @ViewBuilder private var general:some View {
        Section {
            Toggle("Launch at login",isOn:Binding(get:{feed.loginEnabled},set:{ _ in feed.setLogin() }))
            Toggle("Open from anywhere with ⌃⌥T",isOn:$feed.options.shortcut)
            choice("Show", $feed.options.menu, ["Active count","Needs you count","By provider","Progress ring","Icon only"])
            choice("Open to", $feed.options.firstTab, ["Now","Changes","Recent"])
            number("Check every", $feed.options.refreshSeconds, [2,5,10,30,60], "s")
        } header: { Text("Menu bar")
        } footer: {
            Text("File changes also trigger a check. Click the time at the bottom of the menu to refresh immediately.")
        }
        Section("Appearance") {
            choice("Appearance",$feed.options.theme,["System","Light","Dark"])
            choice("Accent",$feed.options.tint,["Teal","Blue","Indigo","Graphite"])
            choice("Thread details",$feed.options.layout,["Compact","Standard","Detailed"])
            Toggle("Larger thread text",isOn:Binding(get:{p.largerText ?? false},set:{ feed.options.largerText = $0 }))
            number("Width",$feed.options.width,[400,450,500,560]," pt")
            number("Height",$feed.options.height,[480,590,680,780]," pt")
        }
        Section {
            Toggle("Hide names, steps and files",isOn:$feed.options.mask)
            Toggle("Show progress notes and questions",isOn:$feed.options.showUpdates)
        } header: { Text("Privacy")
        } footer: {
            Text("Use the eye in the toolbar before sharing your screen. Private mode also hides titles in new alerts.")
        }
        Section {
            Toggle("Save thread list to a file",isOn:Binding(get:{p.exportThreads ?? false},set:{ feed.options.exportThreads = $0 }))
        } header: { Text("Other tools")
        } footer: {
            Text("Saves titles, projects, states, step counts and times to threads.json in ~/\u{2060}Rollcall and Application Support, so a widget or script can read them. Hidden threads are left out. Private mode doesn’t change the file. Turning this off deletes it.")
        }
    }
    @ViewBuilder private var threads:some View {
        if !feed.book.hidden.isEmpty {
            Section {
                ForEach(feed.book.hidden.sorted(),id:\.self) { id in
                    HStack {
                        Text(feed.hiddenName(id)).lineLimit(2).truncationMode(.middle)
                        Spacer()
                        Button("Unhide") { feed.restore(id) }.disabled(p.mask).fixedSize()
                    }
                }
            } header: { Text("Hidden threads") } footer: {
                Text("Hidden threads stay out of lists, counts and alerts. Hiding keeps their read status and pins.")
            }
        }
        Section {
            choice("Order",$feed.options.order,["Oldest first","Newest first","Needs you first"])
            Toggle("Hide quiet threads in Recent",isOn:$feed.options.hideQuiet)
            Toggle("Hide automations",isOn:$feed.options.hideAutomations)
            Toggle("Only show long runs in Now",isOn:$feed.options.longOnly)
            number("Long after",$feed.options.longMinutes,[1,3,5,10,15,30]," min")
            number("Recent history",$feed.options.historyHours,[1,4,8,12,24]," hr")
            number("Snooze for",$feed.options.snoozeMinutes,[5,15,30,60]," min")
        } header: { Text("Thread list")
        } footer: {
            Text("Now shows running threads and requests for input. Finished threads move to Recent. After three minutes without activity, a thread moves to Recent as Quiet and returns to Now when work resumes. A Claude thread with an unanswered tool call stays in Now for up to 12 hours because it may need permission. A Claude thread counts as finished once its subagents have been quiet for three minutes.")
        }
        Section {
            number("Flag a stale checklist after",$feed.options.staleMinutes,[3,5,10,15,30]," min")
        } header: { Text("Progress")
        } footer: {
            Text("When a checklist is missing or stale, expand the thread to see recent tool activity. Only reported steps count toward completion.")
        }
        Section("While you were away") {
            Text("When you leave Changes, Rollcall clears the steps and finished Claude threads you saw. Questions, blockers, failures and unread Codex results stay until you address them or choose Mark Seen. Mark Read also updates supported Codex threads and automations. Recent keeps your history regardless of read status.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }
    @ViewBuilder private var alerts:some View {
        Section {
            Toggle("Allow alerts",isOn:Binding(get:{p.alerts},set:feed.requestAlerts))
            Group {
                Toggle("Needs input or blocked",isOn:$feed.options.needsAlert)
                Toggle("Run finished",isOn:$feed.options.finishAlert)
                Toggle("Run failed",isOn:$feed.options.failureAlert)
                Toggle("Thread went quiet",isOn:$feed.options.quietAlert)
                Toggle("Play a sound",isOn:$feed.options.sound)
            }.disabled(!p.alerts)
        } header: { Text("Notifications")
        } footer: {
            Text("Alerts are local. Snoozing a thread pauses its alerts and hides it from Changes until it returns.")
        }
        Section("Quiet hours") {
            Toggle("Silence on a schedule",isOn:$feed.options.quietHours)
            if p.quietHours {
                hour("From",$feed.options.quietStart)
                hour("Until",$feed.options.quietEnd)
            }
        }.disabled(!p.alerts)
    }
    @ViewBuilder private var sources:some View {
        Section {
            Button("Review Setup…") { feed.setup = .review }
            Toggle("Codex",isOn:$feed.options.showCodex)
            if p.showCodex {
                LabeledContent("Codex threads",value:status(.codex))
                if hookInstalled { LabeledContent("Checklist hook",value:"Configured") }
            }
            Toggle("Claude Code",isOn:$feed.options.showClaude)
            if p.showClaude { LabeledContent("Claude threads",value:status(.claude)) }
        } header: { Text("On this Mac")
        } footer: {
            Text("Rollcall reads local activity, explicit checklists, visible updates and document links in final replies. It stores change counts and identifiers locally." + (p.showCodex && hookInstalled ? " Manage hook trust in Codex Settings." : ""))
        }
        Section {
            Toggle("Show saved Task Master checklists",isOn:$feed.options.showProjects)
            if p.showProjects {
                LabeledContent("Checklists found",value:String(feed.report?.boards.count ?? 0))
                Button("Choose a project folder…",action:feed.addFolder)
            }
        } header: { Text("Project checklists · Optional")
        } footer: {
            Text("Only for projects that use Task Master. Choose the project folder containing .taskmaster/tasks/tasks.json. Its roadmap appears in matching threads in Recent and Changes. Now always shows the current thread’s progress.")
        }
        Section {
            ForEach(p.excluded,id:\.self) { folder in
                HStack {
                    Text(p.mask ? "Hidden folder" : folder).lineLimit(2).truncationMode(.middle)
                    Spacer()
                    Button("Remove") { feed.options.excluded.removeAll { $0 == folder } }.disabled(p.mask)
                }
            }
            Button("Exclude a folder…",action:feed.excludeFolder).disabled(p.mask)
        } header: { Text("Excluded folders")
        } footer: {
            Text("Hide matching threads and checklists from the menu, Changes and alerts.")
        }
    }
    private func status(_ provider:Provider) -> String {
        guard let report = feed.report else { return "Checking…" }
        if report.warnings.contains(provider.rawValue + " activity unavailable") { return "Unavailable" }
        return "\(report.sessions.filter { $0.provider == provider }.count) in 24h"
    }
    private var hookInstalled: Bool {
        let root = home.appendingPathComponent(".codex")
        guard let config = try? String(contentsOf:root.appendingPathComponent("hooks.json"),encoding:.utf8) else { return false }
        return ["rollcall_progress.py","task_watch_progress.py"].contains { name in
            config.contains(name) && fm.fileExists(atPath:root.appendingPathComponent("hooks/" + name).path)
        }
    }
    private func choice(_ title:String,_ value:Binding<String>,_ values:[String]) -> some View {
        Picker(title,selection:value) { ForEach(values,id:\.self) { Text($0) } }
    }
    private func number(_ title:String,_ value:Binding<Int>,_ values:[Int],_ unit:String) -> some View {
        Picker(title,selection:value) { ForEach(values,id:\.self) { Text("\($0)\(unit)") } }
    }
    private func hour(_ title:String,_ value:Binding<Int>) -> some View {
        Picker(title,selection:value) { ForEach(0..<24,id:\.self) { Text(String(format:"%02d:00",$0)) } }
    }
}
