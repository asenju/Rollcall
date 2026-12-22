import SwiftUI
import Carbon

@main @MainActor final class Rollcall: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let feed = Feed()
    private let panel = NSPopover()
    private var icon: NSStatusItem!
    private var reader: Monitor!
    private let threadExport = ThreadExport()
    private var shortcut: EventHotKeyRef?
    private var shortcutHandler: EventHandlerRef?
    static func main() {
        let app = NSApplication.shared
        let delegate = Rollcall()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
    func applicationDidFinishLaunching(_ notification:Notification) {
        icon = NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
        icon.autosaveName = "Rollcall"
        if let button = icon.button {
            button.image = NSImage(systemSymbolName:"checkmark.circle",accessibilityDescription:"Rollcall")
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize:12,weight:.medium)
            button.title = " …"
            button.target = self
            button.action = #selector(toggle)
            button.setAccessibilityLabel("Rollcall")
        }
        feed.visibilityChanged = { [weak self] in self?.updateIcon(); self?.updateExport() }
        feed.startWatching = { [weak self] in self?.startWatching() }
        feed.checkReadState = { [weak self] in self?.reader?.checkReadState() }
        feed.refresh = { [weak self] in
            guard let self, let reader, !feed.refreshing else { return }
            feed.refreshing = true
            reader.refresh { [weak self] in
                self?.feed.refreshedAt = Date()
                self?.feed.refreshing = false
            }
        }
        feed.expansionChanged = { [weak self] ids in self?.reader?.setExpanded(ids) }
        feed.addFolder = { [weak self] in self?.pick(exclude:false) }
        feed.excludeFolder = { [weak self] in self?.pick(exclude:true) }
        feed.configure = { [weak self] old in
            guard let self, let reader else { return }
            let p = feed.options
            reader.configure(p)
            if old.shortcut != p.shortcut { configureShortcut() }
            if old.width != p.width || old.height != p.height || old.theme != p.theme { resize() }
            updateIcon()
            updateExport()
            if old.showProjects != p.showProjects || old.showClaude != p.showClaude || old.showCodex != p.showCodex ||
                old.staleMinutes != p.staleMinutes || old.hideAutomations != p.hideAutomations || old.excluded != p.excluded {
                reader.refresh()
            }
        }
        panel.delegate = self
        panel.behavior = .transient
        panel.animates = false
        let host = NSHostingController(rootView:Panel(feed:feed))
        host.sizingOptions = []
        panel.contentViewController = host
        resize()
        if feed.setup == .firstRun {
            icon.button?.title = ""
            DispatchQueue.main.async { [weak self] in
                guard let self, !panel.isShown, feed.setup == .firstRun else { return }
                toggle()
            }
        } else { startWatching() }
    }
    private func startWatching() {
        guard reader == nil, feed.setup != .firstRun else { return }
        reader = Monitor { [weak self] snapshot in
            self?.feed.accept(snapshot)
            self?.updateIcon()
            self?.updateExport()
        }
        configureShortcut()
        reader.configure(feed.options)
        reader.start(visible:panel.isShown)
    }
    private func resize() {
        let screen = (icon.button?.window?.screen ?? NSScreen.main)?.visibleFrame.size ?? NSSize(width:900,height:700)
        let size = NSSize(width:min(CGFloat(feed.options.width),screen.width-24),
                          height:min(CGFloat(feed.options.height),screen.height-48))
        panel.appearance = feed.options.appearance
        panel.contentViewController?.view.setFrameSize(size)
        panel.contentSize = size
    }
    private func configureShortcut() {
        if let shortcut { UnregisterEventHotKey(shortcut); self.shortcut = nil }
        guard feed.options.shortcut else { return }
        if shortcutHandler == nil {
            var spec = EventTypeSpec(eventClass:OSType(kEventClassKeyboard),eventKind:UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _,_,_ in
                DispatchQueue.main.async { (NSApp.delegate as? Rollcall)?.toggle() }
                return noErr
            },1,&spec,nil,&shortcutHandler)
        }
        let id = EventHotKeyID(signature:0x54574154,id:1)
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_T),UInt32(controlKey | optionKey),id,GetApplicationEventTarget(),0,&shortcut)
        if status != noErr || shortcutHandler == nil {
            DispatchQueue.main.async { [weak self] in
                self?.feed.options.shortcut = false
                self?.feed.error = "The shortcut is unavailable. Check your other keyboard shortcuts."
            }
        }
    }
    private func updateExport() {
        guard let report = feed.report else { return }
        threadExport.update(report,on:feed.options.exportThreads ?? false)
    }
    private func updateIcon() {
        guard let s = feed.report else { return }
        let active = s.live.count, waiting = s.inputCount
        let bySource = Provider.allCases.map { p in "\(s.live.filter { $0.provider == p }.count) \(p.rawValue)" }
        var symbol = NSImage(systemSymbolName:"checkmark.circle",accessibilityDescription:"Rollcall")
        let suffix = s.warnings.isEmpty && !s.sessions.contains(where:\.needsAttention) ? "" : " !"
        let count:String
        switch feed.options.menu {
        case "Icon only": count = ""
        case "Needs you count": count = " \(waiting)"
        case "By provider": count = " " + bySource.joined(separator:" · ") + suffix
        case "Progress ring":
            let tasks = s.live.flatMap { $0.progress?.tasks.filter(\.inScope) ?? [] }
            let percent = Int((100 * Double(tasks.filter { $0.status == "done" }.count) / Double(max(1,tasks.count))).rounded())
            if !tasks.isEmpty {
                let ring = NSImage(size:NSSize(width:17,height:17),flipped:false) { _ in
                    NSColor.black.withAlphaComponent(0.24).setStroke()
                    let track = NSBezierPath(ovalIn:NSRect(x:2,y:2,width:13,height:13))
                    track.lineWidth = 2.25
                    track.stroke()
                    if percent > 0 {
                        NSColor.black.setStroke()
                        let line = NSBezierPath()
                        line.lineWidth = 2.25
                        line.lineCapStyle = .round
                        line.appendArc(withCenter:NSPoint(x:8.5,y:8.5),radius:6.5,startAngle:90,
                            endAngle:90-CGFloat(percent)*3.6,clockwise:true)
                        line.stroke()
                    }
                    return true
                }
                ring.isTemplate = true
                symbol = ring
            }
            count = tasks.isEmpty ? suffix : " \(percent)%" + suffix
        default: count = " \(active)" + suffix
        }
        if icon.button?.title != count { icon.button?.title = count }
        icon.button?.image = symbol
        icon.button?.toolTip = "Rollcall · " + s.nowSummary
    }
    func popoverWillShow(_ notification:Notification) { reader?.setVisible(true) }
    func popoverDidShow(_ notification:Notification) { feed.panelVisible = true }
    func popoverWillClose(_ notification:Notification) { feed.panelVisible = false }
    func popoverDidClose(_ notification:Notification) { reader?.setVisible(false) }
    @objc private func toggle() {
        guard let button = icon.button else { return }
        if panel.isShown { panel.performClose(nil); return }
        if feed.setup == .review { feed.setup = nil }
        feed.settings = false
        feed.tab = feed.options.firstTab
        show(button)
    }
    private func show(_ button:NSStatusBarButton) {
        resize()
        panel.show(relativeTo:button.bounds,of:button,preferredEdge:.minY)
        panel.contentViewController?.view.window?.makeKey()
    }
    func applicationShouldHandleReopen(_ sender:NSApplication, hasVisibleWindows flag:Bool) -> Bool {
        if icon != nil && !panel.isShown { toggle() }
        return true
    }
    private func pick(exclude:Bool) {
        panel.performClose(nil)
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = false
        picker.allowsMultipleSelection = true
        picker.prompt = exclude ? "Exclude" : "Watch"
        picker.message = exclude ? "Hide threads and checklists under these folders." : "Choose the project folder containing .taskmaster/tasks/tasks.json. Skip this if you only want progress for individual threads."
        NSApp.activate()
        if picker.runModal() == .OK {
            var paths = Set(exclude ? feed.options.excluded : UserDefaults.standard.stringArray(forKey:"extraFolders") ?? [])
            for folder in picker.urls { paths.insert(folder.path) }
            if exclude { feed.options.excluded = paths.sorted() }
            else {
                UserDefaults.standard.set(paths.sorted(), forKey:"extraFolders")
                reader.refresh()
            }
        }
        if !panel.isShown, let button = icon.button { show(button) }
    }
}
