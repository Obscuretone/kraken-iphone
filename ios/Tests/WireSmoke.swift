import Foundation

@main
struct WireSmoke {
    @MainActor
    static func main() async throws {
        precondition(KrakenAuth.deviceID(String(repeating: "a", count: 64)) == "ffe054fe7ae0cb6dc65c3af9b61d5209")
        if CommandLine.arguments[1] == "--enrollment" {
            try await verifyEnrollment(origin: URL(string: CommandLine.arguments[2])!,
                                       root: CommandLine.arguments[3], gateway: CommandLine.arguments[4])
            return
        }
        verifySharedCatalog()
        try verifyPagedToolCalls()
        let origin = URL(string: CommandLine.arguments[1])!
        let key = CommandLine.arguments[2]
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
        func connect() -> KrakenWire {
            let wire = KrakenWire(session: session, origin: origin, lease: "", developmentKey: key)
            wire.start()
            return wire
        }
        let wire = connect()
        _ = try await wire.call(["type": "identify_frontend", "identity": ["key": key, "name": "iPhone test"]])
        do {
            _ = try await wire.call(["type": "unsupported_fixture_command"])
            preconditionFailure("The gateway should return an error frame for an unsupported command.")
        } catch let error as KrakenFailure {
            precondition(error.code == "unsupported")
        }
        let projects = try await wire.call(["type": "list_projects"])
        let projectID = projects.rows("projects").first!.string("project_id")
        let chats = try await wire.call(["type": "list_chats", "project_id": projectID])
        let chatID = chats.rows("chats").first!.string("chat_id")

        func snapshot(_ wire: KrakenWire) async throws -> Transcript {
            let reply = try await wire.call(["type": "open_chat", "chat_id": chatID, "after": NSNull()])
            return try Transcript(snapshot: reply.record("sync"), through: reply.record("through"), prior: Transcript())
        }

        var transcript = try await snapshot(wire)
        let prompt = "Kraken iPhone protocol fixture"
        var events: [Record] = []
        wire.event = { events.append($0) }
        let window = try await wire.call(["type": "operation_window"])
        let operation: Record = [
            "type": "execute_once", "window": window.string("window"),
            "operation_id": UUID().uuidString.lowercased(),
            "command": ["type": "send", "chat_id": chatID, "text": prompt],
        ]
        let first = try await wire.call(operation)
        let duplicate = try await wire.call(operation)
        precondition(first.string("turn_id") == duplicate.string("turn_id"))
        for _ in 0..<50 {
            if events.contains(where: { $0.record("update").record("turn").string("status") == "completed" }) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        precondition(!events.isEmpty)
        for event in events { precondition(transcript.apply(event)) }
        precondition(transcript.turn.string("status") == "completed")
        precondition(transcript.items.filter { $0.kind == "user" && $0.text == prompt }.count == 1)
        precondition(transcript.apply(events[0]))
        var gap = events.last!
        gap["position"] = ["stream_id": transcript.stream, "sequence": transcript.sequence + 2]
        precondition(!transcript.apply(gap))
        wire.close()

        let reconnected = connect()
        let reopened = try await snapshot(reconnected)
        precondition(reopened.items.filter { $0.kind == "user" && $0.text == prompt }.count == 1)
        precondition(reopened.items.contains { $0.kind == "assistant" })
        reconnected.close()
        let store = KrakenStore()
        let chat = Chat(chats.rows("chats").first!)
        let lostReply = connect()
        let identity: Record = ["type": "identify_frontend", "identity": ["key": key, "name": "iPhone test"]]
        _ = try await lostReply.call(identity)
        try await store.attachSmoke(lostReply, origin: origin, chat: chat)
        let storePrompt = "Kraken Store lost a successful send reply"
        store.drafts[chat.id] = storePrompt
        lostReply.dropNextOperationReply = true
        do {
            try await store.send("send")
            preconditionFailure("Expected the acknowledged send reply to be dropped.")
        } catch let failure as KrakenFailure {
            precondition(failure.code == "disconnected")
        }
        precondition(store.operationAwaitingReceipt)
        precondition(store.drafts[chat.id] == storePrompt)

        let replacement = connect()
        _ = try await replacement.call(identity)
        try await store.attachSmoke(replacement, origin: origin, chat: chat)
        precondition(!store.operationAwaitingReceipt && !store.operationNeedsReview)
        precondition(store.drafts[chat.id] == nil)
        let afterReceipt = try await snapshot(replacement)
        precondition(afterReceipt.items.filter { $0.kind == "user" && $0.text == storePrompt }.count == 1)
        let missing = Chat(["chat_id": "missing-fixture-chat", "project_id": chat.project])
        do {
            try await store.openChat(missing)
            preconditionFailure("Expected opening the missing chat to fail.")
        } catch is KrakenFailure {}
        precondition(store.synchronizedChatID == nil && !store.canEdit)
        try await store.openChat(chat)
        precondition(store.synchronizedChatID == chat.id && store.canEdit)
        replacement.close()
        print("KrakenStore reconciled a lost accepted reply after reconnect and submitted the prompt once.")
        print("Swift Protobuf client passed error replies, catalog, live events, idempotent send, gap detection and reconnect snapshot.")
    }

    static let deviceKey = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()

    // Only the temporary SwiftPM smoke target compiles this mock of the local
    // authentication proxy. No browser, remote gateway, session cookie or Keychain.
    static func authorizeFixture(_ request: inout URLRequest) {
        precondition(CommandLine.arguments[1] == "--enrollment" && request.url?.host == "127.0.0.1")
        let key = try! String(contentsOfFile: CommandLine.arguments[3] + "/key", encoding: .utf8)
        request.setValue(key, forHTTPHeaderField: "X-Kraken-Proxy-Key")
        request.setValue("owner-fixture", forHTTPHeaderField: "X-Kraken-Subject")
        request.setValue("https://kraken.example.test", forHTTPHeaderField: "Origin")
    }

    @MainActor
    static func verifyEnrollment(origin: URL, root: String, gateway: String) async throws {
        let store = KrakenStore()
        func wait(_ label: String, for predicate: () -> Bool) async throws {
            for _ in 0..<180 {
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw KrakenFailure("Timed out during " + label + ". Store status " + store.status)
        }
        func manage(_ action: String, id: String) throws {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: gateway)
            task.arguments = ["devices", root + "/state", action, id] + (action == "approve" ? ["Fixture phone"] : [])
            task.standardOutput = FileHandle.nullDevice
            try task.run()
            task.waitUntilExit()
            precondition(task.terminationStatus == 0)
        }
        store.beginHostedSmoke(at: origin)
        try await wait("first approval") { store.awaitingApproval }
        precondition(store.signedIn && !store.connected && store.projects.isEmpty && store.chats.isEmpty)
        let id = KrakenAuth.deviceID(deviceKey)
        precondition(store.deviceID == id)
        try manage("approve", id: id)
        store.checkApproval()
        try await wait("approved catalog") { store.connected && !store.chats.isEmpty }
        let chat = store.chats[0]
        try await store.openChat(chat)
        store.drafts[chat.id] = "Temporary private draft"
        precondition(store.selected != nil && !store.transcript.chat.isEmpty)
        try manage("disown", id: id)
        try await wait("revocation") { store.revokedOrigin == origin && !store.signedIn }
        precondition(store.selected == nil && store.drafts.isEmpty && store.projects.isEmpty)
        precondition(!store.connected && store.chats.isEmpty && store.transcript.chat.isEmpty)
        store.beginHostedSmoke(at: origin)
        try await wait("refusing the old key") { !store.signedIn && !store.awaitingApproval }
        precondition(!store.connected && store.projects.isEmpty)
        print("Swift owner session required device approval, opened the chat, cleared its transcript and draft on disown, and rejected the revoked identity.")
    }

    static func verifySharedCatalog() {
        let mac = Workspace(["project_id": "mac", "title": "Mac"])
        let station = Workspace(["project_id": "station", "title": "Station"])
        let projects = [mac, station]
        func chat(_ id: String, _ workspace: Workspace, _ state: String) -> Chat {
            Chat(["chat_id": id, "project_id": workspace.id, "title": "The same chat",
                  "read_only": state != "local", "execution": ["key": "stable-key", "state": state]])
        }
        let old = chat("original", mac, "released")
        let destination = chat("destination", station, "local")
        var catalog = ChatCatalog()
        catalog.update([old], in: mac.id, next: nil, append: false)
        catalog.update([], in: station.id, next: "next-page", append: false)
        precondition(catalog.currentOwner(of: old, in: projects) == old)
        precondition(catalog.cursor(station.id) == "next-page")
        catalog.update([destination], in: station.id, next: nil, append: true)
        precondition(catalog.chats(in: projects) == [destination])
        precondition(catalog.currentOwner(of: old, in: projects) == destination)
        catalog.failed(station.id)
        precondition(catalog.chats(in: projects) == [old, destination])
        precondition(catalog.currentOwner(of: old, in: projects) == old)
        let returned = chat("original", mac, "local")
        let released = chat("destination", station, "released")
        catalog.update([returned], in: mac.id, next: nil, append: false)
        catalog.update([released], in: station.id, next: nil, append: false)
        precondition(catalog.currentOwner(of: destination, in: projects) == returned)
        let competing = chat("competing", mac, "local")
        catalog.update([returned, competing], in: mac.id, next: nil, append: false)
        precondition(catalog.chats(in: projects) == [returned, competing, released])
        precondition(catalog.currentOwner(of: destination, in: projects) == released)
    }

    static func verifyPagedToolCalls() throws {
        let prompt: Record = ["item_id": "prompt", "kind": "user", "text": "Check the build"]
        let calls: [Record] = (1...11).flatMap { index -> [Record] in
            let id = "call-\(index)"
            let resultID = String(format: "%064x", index)
            return [
                ["item_id": id, "kind": "tool", "text": "tool_\(index)\nargs", "tool_call_id": id],
                ["item_id": resultID, "kind": "tool_result", "text": "first…", "tool_call_id": id],
            ]
        }
        let snapshot: Record = ["type": "snapshot", "chat": ["chat_id": "fixture"],
                                "items": Array(calls.suffix(6)), "transcript_truncated": true]
        var view = try Transcript(snapshot: snapshot, through: ["stream_id": "initial", "sequence": 0], prior: Transcript())
        precondition(view.displayRows.count == 3 && view.needsRecentHistory)

        var recent = Array(calls.suffix(14))
        recent[recent.count - 1]["text"] = "first"
        let continuation: Record = ["item_id": "\(recent.last!.string("item_id")):1", "kind": "tool_result",
                                    "text": " and second", "tool_call_id": "call-11"]
        view.prepend(["items": recent + [continuation], "next_cursor": "older"])
        precondition(view.needsRecentHistory)
        view.prepend(["items": [prompt] + Array(calls.prefix(8))])

        let rows = view.displayRows.filter { $0.entry.kind == "tool" }
        precondition(rows.map { $0.entry.toolContent.name } == (1...11).map { "tool_\($0)" })
        precondition(rows.last?.results.map(\.text) == ["first and second"])
        precondition(!view.needsRecentHistory)
        let refreshed = try Transcript(snapshot: snapshot, through: ["stream_id": "refresh", "sequence": 0], prior: view)
        precondition(refreshed.displayRows.filter { $0.entry.kind == "tool" }.count == 11)
    }
}
