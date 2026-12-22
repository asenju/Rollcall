import SwiftUI

struct SetupView: View {
    @EnvironmentObject private var feed: Feed
    @State private var selection: SourceSelection
    @State private var alertsRefused = false
    let mode: SetupMode

    init(options: Preferences, mode: SetupMode) {
        self.mode = mode
        _selection = State(initialValue:SourceSelection(options,mode:mode))
    }

    var body: some View {
        VStack(spacing:0) {
            ScrollView {
                VStack(alignment:.leading,spacing:17) {
                    HStack(spacing:9) {
                        Image(systemName:"checkmark.circle").foregroundStyle(feed.options.color)
                        Text(mode == .firstRun ? "Welcome to Rollcall" : "Rollcall setup")
                    }.font(.system(size:21,weight:.semibold))
                    Text("Choose which threads to follow in your menu bar. Now shows active work and questions. Finished threads move to Recent.")
                        .fixedSize(horizontal:false,vertical:true)
                    VStack(alignment:.leading,spacing:12) {
                        source("Codex",found:selection.foundCodex,enabled:$selection.codex,
                               hint:"Activity, plans and visible progress updates")
                        Divider()
                        source("Claude Code",found:selection.foundClaude,enabled:$selection.claude,
                               hint:"Session activity and task lists")
                    }.padding(15).background(.secondary.opacity(0.085),in:RoundedRectangle(cornerRadius:12))
                    alerts.padding(15).background(.secondary.opacity(0.085),in:RoundedRectangle(cornerRadius:12))
                    VStack(alignment:.leading,spacing:8) {
                        Label("On this Mac",systemImage:"lock").font(.headline)
                        Text("Rollcall reads local session files and looks for document links in final replies. It saves settings, thread IDs and progress summaries locally.")
                        if selection.codex {
                            Text("Clicking Mark Read updates Codex. For automations, it saves the read time in the local inbox.")
                        }
                        if !selection.codex && !selection.claude {
                            Text("Choose Codex or Claude Code to see threads. You can turn on a tool before you start your first session.")
                                .foregroundStyle(.orange)
                        }
                    }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    if selection.codex {
                        Label("No hook required. If a checklist is missing after \(feed.options.staleMinutes) minutes, expand the thread to see recorded tool activity.",systemImage:"list.bullet")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    }
                }.frame(maxWidth:.infinity,alignment:.leading).padding(22)
            }
            Divider()
            HStack {
                if mode == .firstRun {
                    Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.plain).foregroundStyle(.secondary)
                } else {
                    Button("Cancel") { feed.setup = nil }.keyboardShortcut(.cancelAction)
                }
                Spacer()
                Button(mode == .firstRun ? "Start Watching" : "Save Changes") { feed.finishSetup(selection) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(!selection.codex && !selection.claude)
            }.padding(.horizontal,22).padding(.vertical,14)
        }
    }

    private var alerts: some View {
        let name = "Tell me when a thread needs me"
        let hint = "A notification for questions and blocked threads"
        return VStack(alignment:.leading,spacing:8) {
            Toggle(isOn:Binding(get:{ selection.needsAlert },set:setAlerts)) {
                VStack(alignment:.leading,spacing:4) {
                    Text(name).font(.headline)
                    Text(hint).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.toggleStyle(.switch).accessibilityLabel(name).accessibilityHint(hint)
            if alertsRefused {
                Text(Feed.alertsRefused).font(.callout).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
            }
        }
    }

    // Ask macOS right away, but save the choice with the rest of setup.
    private func setAlerts(_ on:Bool) {
        selection.needsAlert = on
        alertsRefused = false
        guard on else { return }
        Task {
            let allowed = await feed.allowAlerts()
            guard !allowed, selection.needsAlert else { return }
            selection.needsAlert = false
            alertsRefused = true
        }
    }

    private func source(_ name:String, found:Bool, enabled:Binding<Bool>, hint:String) -> some View {
        Toggle(isOn:enabled) {
            VStack(alignment:.leading,spacing:4) {
                HStack(spacing:6) {
                    Text(name).font(.headline)
                    Text(found ? "Folder found" : "No folder yet")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(hint).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }.frame(maxWidth:.infinity,alignment:.leading)
        }.toggleStyle(.switch)
            .accessibilityLabel(name)
            .accessibilityHint((found ? "Folder found. " : "No folder yet. ") + hint)
    }
}
