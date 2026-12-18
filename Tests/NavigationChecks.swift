// Standalone. Compile with Activity.swift, Progress.swift, Claude.swift, Outputs.swift and Navigation.swift.
// The test process doubles as a fake server. It never opens a link or calls Codex.
import Foundation

@main
struct NavigationChecks {
    static let id = "f91204d6-f02c-47b4-81be-cf6cc382afe1"

    @MainActor static func main() throws {
        if CommandLine.arguments.dropFirst().first == "app-server" {
            try fakeServer()
            return
        }
        var session = Session(provider: .codex, key: id, title: "", folder: "", start: nil, last: Date(), phase: .finished)
        precondition(Navigation.conversationURL(session)?.absoluteString == "codex://threads/" + id)
        precondition(!Navigation.supportsRead(session))
        session.sourceUnread = true
        session.turnID = id
        precondition(!Navigation.supportsRead(session))
        session.readRevision = "rev"
        session.inboxStamp = 123
        precondition(!Navigation.supportsRead(session))
        var claude = Session(provider: .claude, key: id, title: "", folder: "", start: nil, last: Date(), phase: .finished)
        precondition(Navigation.conversationURL(claude) == nil)
        claude.desktopID = "local_" + id
        precondition(Navigation.conversationURL(claude)?.absoluteString == "claude://claude.ai/epitaxy/local_" + id)
        claude.desktopID = "local_" + id + "?other"
        precondition(Navigation.conversationURL(claude) == nil)

        let executable = URL(fileURLWithPath: CommandLine.arguments[0])
        try CodexReceipt.update(executable: executable, thread: id, revision: "exact")
        for revision in ["conflict", "unread", "malformed"] {
            do {
                try CodexReceipt.update(executable: executable, thread: id, revision: revision)
                fatalError("Accepted an unconfirmed read")
            } catch CodexReceipt.Failure.unconfirmed {}
        }
        print("Navigation and read receipt fixtures passed.")
    }

    static func fakeServer() throws {
        typealias Object = [String: Any]
        func receive(_ method: String) throws -> Object {
            let message = try JSONSerialization.jsonObject(with: Data(readLine()!.utf8)) as! Object
            precondition(message["method"] as? String == method)
            return message["params"] as! Object
        }
        _ = try receive("initialize")
        print(#"{"id":1,"result":{}}"#)
        fflush(stdout)
        _ = try receive("initialized")
        let params = try receive("thread/readState/update")
        precondition(params["threadId"] as? String == id)
        precondition(params["operation"] as? [String:String] == ["type":"read"])
        print(#"{"method":"notification"}"#)
        switch params["expectedRevision"] as? String {
        case "exact": print(#"{"id":2,"result":{"readState":{"revision":"next","firstUnread":null}}}"#)
        case "conflict": print(#"{"id":2,"error":{"code":-32600}}"#)
        case "unread": print(#"{"id":2,"result":{"readState":{"revision":"next","firstUnread":{"type":"threadStart"}}}}"#)
        default: print(#"{"id":2,"result":{"readState":{}}}"#)
        }
        fflush(stdout)
    }
}
