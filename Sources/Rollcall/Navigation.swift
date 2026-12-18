import AppKit
import Darwin

@MainActor
enum Navigation {
    // Claude Desktop gives a session its own local_ ID. The CLI UUID isn't interchangeable.
    static func conversationURL(_ session: Session) -> URL? {
        switch session.provider {
        case .codex:
            guard UUID(uuidString: session.key) != nil, session.key.utf8.count == 36 else { return nil }
            return URL(string: "codex://threads/\(session.key)")
        case .claude:
            guard let id = session.desktopID, id.hasPrefix("local_"), id.utf8.count == 42,
                  UUID(uuidString: String(id.dropFirst(6))) != nil else { return nil }
            return URL(string: "claude://claude.ai/epitaxy/\(id)")
        }
    }

    private static func destination(_ session: Session) -> URL? {
        let bundleID = session.provider == .codex ? "com.openai.codex" : "com.anthropic.claudefordesktop"
        guard let url = conversationURL(session),
              let handler = NSWorkspace.shared.urlForApplication(toOpen: url),
              Bundle(url: handler)?.bundleIdentifier == bundleID else { return nil }
        return url
    }

    static func supportsOpen(_ session: Session) -> Bool { destination(session) != nil }

    static func open(_ session: Session) -> String? {
        guard let url = destination(session), NSWorkspace.shared.open(url) else {
            return "Couldn’t open this conversation in \(session.provider.rawValue)."
        }
        return nil
    }

    private static let codex = URL(fileURLWithPath:
        "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")

    static func supportsRead(_ session: Session) -> Bool {
        // CodexReader only supplies a revision for the displayed turn. Automation inbox
        // receipts are separate from thread receipts and have no corresponding RPC.
        session.provider == .codex && !session.isAutomation && session.inboxStamp == nil &&
            session.sourceUnread == true && session.readRevision?.isEmpty == false &&
            session.turnID?.isEmpty == false && conversationURL(session) != nil &&
            FileManager.default.isExecutableFile(atPath: codex.path)
    }

    static func markRead(_ session: Session) async -> String? {
        guard supportsRead(session), let revision = session.readRevision else {
            return "Codex can’t confirm this update. Refresh Rollcall."
        }
        let executable = codex, id = session.key
        return await Task.detached(priority: .userInitiated) {
            do {
                try CodexReceipt.update(executable: executable, thread: id, revision: revision)
                return nil
            } catch {
                return "Codex didn’t confirm the read receipt. Refresh and check for new activity."
            }
        }.value
    }
}

// A single user action starts a short-lived local app-server. Never retry with a
// newer revision. It could acknowledge a result the user hasn't seen yet.
enum CodexReceipt {
    enum Failure: Error { case unconfirmed }
    typealias Object = [String: Any]

    static func update(executable: URL, thread: String, revision: String) throws {
        let server = Process(), input = Pipe(), output = Pipe()
        server.executableURL = executable
        server.arguments = ["app-server", "--listen", "stdio://"]
        server.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        server.standardInput = input
        server.standardOutput = output
        server.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        try server.run()
        defer {
            try? writer.close()
            try? reader.close()
            if server.isRunning { server.terminate() }
        }

        func send(_ method: String, _ params: Object, id: Int? = nil) throws {
            var message: Object = ["jsonrpc": "2.0", "method": method, "params": params]
            if let id { message["id"] = id }
            var line = try JSONSerialization.data(withJSONObject: message)
            line.append(10)
            try writer.write(contentsOf: line)
        }

        var buffer = Data()
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        func response(_ id: Int) throws -> Object {
            while ProcessInfo.processInfo.systemUptime < deadline {
                if let end = buffer.firstIndex(of: 10) {
                    let line = buffer[..<end]
                    buffer.removeSubrange(...end)
                    guard let reply = try JSONSerialization.jsonObject(with: line) as? Object,
                          reply["id"] as? Int == id, reply["method"] == nil else { continue }
                    guard reply["error"] == nil, let result = reply["result"] as? Object else {
                        throw Failure.unconfirmed
                    }
                    return result
                }
                var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
                guard poll(&fd, 1, Int32(remaining * 1000)) > 0,
                      buffer.count < 1_048_576 else { throw Failure.unconfirmed }
                // Read only the available bytes. The server waits for the next request.
                var data = [UInt8](repeating: 0, count: 8192)
                let count = Darwin.read(reader.fileDescriptor, &data, data.count)
                guard count > 0 else { throw Failure.unconfirmed }
                buffer.append(data, count: count)
            }
            throw Failure.unconfirmed
        }

        try send("initialize", ["clientInfo": ["name": "rollcall", "version": "1"],
                                "capabilities": ["experimentalApi": true]], id: 1)
        _ = try response(1)
        try send("initialized", [:])
        try send("thread/readState/update", ["threadId": thread, "expectedRevision": revision,
                                             "operation": ["type": "read"]], id: 2)
        guard let state = try response(2)["readState"] as? Object,
              let confirmed = state["revision"] as? String, !confirmed.isEmpty,
              state["firstUnread"] == nil || state["firstUnread"] is NSNull else {
            throw Failure.unconfirmed
        }
    }
}
