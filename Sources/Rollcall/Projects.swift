import Foundation

/// Look for Task Master at known working directories, their parents, and workspace folders.
/// Watch for new boards without recursively walking home or indexing unrelated files.
final class Projects {
    let suffix = "/.taskmaster/tasks/tasks.json"
    private let root: URL
    lazy var bases = ["personal projects","Projects","Developer","Control Center","src","code","work"]
        .map { self.root.appendingPathComponent($0).path }.filter { fm.fileExists(atPath:$0) }
    private var tracked = Set<String>()
    private var lastScan = Date.distantPast
    private var cached = [String:(Date,[Checklist])]()
    var unreadable = 0
    init(root:URL = home) {
        self.root = root
    }
    private func children(_ path: String) -> [String] {
        guard let files = try? fm.contentsOfDirectory(at:URL(fileURLWithPath:path), includingPropertiesForKeys:[.isDirectoryKey,.isSymbolicLinkKey], options:[.skipsHiddenFiles,.skipsPackageDescendants]) else { return [] }
        return files.compactMap { f in
            guard !["vendor","node_modules","dist","build","DerivedData"].contains(f.lastPathComponent),
                !["app","photoslibrary","bundle","framework"].contains(f.pathExtension),
                let v = try? f.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey]),
                v.isDirectory == true, v.isSymbolicLink != true else { return nil }
            return f.path
        }
    }
    func read(now:Date, changes:Set<String>, sites:[String], codex:CodexReader?, force:Bool) -> [Checklist] {
        var folders = sites + (UserDefaults.standard.stringArray(forKey:"extraFolders") ?? [])
        if force || now.timeIntervalSince(lastScan) > 120 {
            if let codex { folders += (try? codex.roots()) ?? [] }
            for base in bases {
                let first = children(base)
                folders += [base] + first + first.flatMap(children)
            }
            lastScan = now
        }
        for file in changes where file.hasSuffix(suffix) { tracked.insert(file) }
        var candidates = Set<String>()
        for path in folders where path.hasPrefix("/") && !path.hasPrefix("/Volumes/") {
            var dir = URL(fileURLWithPath:path).standardizedFileURL
            while dir.path.hasPrefix(home.path+"/") {
                if !candidates.insert(dir.path).inserted { break }
                dir.deleteLastPathComponent()
            }
            if !path.hasPrefix(home.path+"/") { candidates.insert(path) }
        }
        for dir in candidates where !tracked.contains(dir + suffix) && fm.fileExists(atPath:dir + suffix) {
            tracked.insert(dir + suffix)
        }
        unreadable = 0
        var all = [Checklist]()
        for file in tracked {
            let date = modified(URL(fileURLWithPath:file))
            if date == .distantPast { cached[file] = nil; continue }
            if force || cached[file]?.0 != date || changes.contains(file) {
                guard let boards = try? Checklist.read(file) else { cached[file] = nil; unreadable += 1; continue }
                cached[file] = (date,boards)
            }
            all += cached[file]?.1 ?? []
        }
        return all.sorted { $0.updated == $1.updated ? $0.name < $1.name : $0.updated > $1.updated }
    }
}
