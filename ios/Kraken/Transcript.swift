import Foundation

struct Entry: Identifiable {
    let id: String
    let kind: String
    let tool: String
    var text: String

    init(_ record: Record) {
        id = record.string("item_id")
        kind = record.string("kind")
        tool = record.string("tool_call_id")
        text = record.string("text")
    }

    var toolContent: (name: String, details: String) {
        let lines = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let name = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (name.isEmpty ? "Tool call" : name, lines.count == 2 ? String(lines[1]) : "")
    }

    private var historyItemID: String? {
        // The gateway appends :1, :2, etc. to the ID of a split history item.
        let parts = id.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, parts[0].utf8.count == 64, let index = Int(parts[1]), index > 0 else { return nil }
        return String(parts[0])
    }

    static func reassembleHistory(_ parts: [Entry]) -> [Entry] {
        var entries: [Entry] = []
        for part in parts {
            if let id = part.historyItemID {
                if entries.last?.id == id { entries[entries.count - 1].text += part.text }
            } else {
                entries.append(part)
            }
        }
        return entries
    }

    var browserCompletionTitle: String? {
        let prefix = "::browser-complete{title="
        guard kind == "assistant", text.hasPrefix(prefix), text.utf8.count <= 256,
              let end = text.lastIndex(where: { !$0.isWhitespace }), text[end] == "}" else { return nil }
        let payload = text[..<end].dropFirst(prefix.count)
        guard let title = (try? JSONSerialization.jsonObject(
            with: Data(payload.utf8), options: .fragmentsAllowed
        )) as? String,
            !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !title.unicodeScalars.contains(where: { $0.value < 32 || (127...159).contains($0.value) }) else { return nil }
        return title
    }

}

struct TranscriptRow: Identifiable {
    let entry: Entry
    var results: [Entry] = []
    var id: String { entry.id }
}

struct Transcript {
    var chat: Record = [:]
    var turn: Record = [:]
    var items: [Entry] = []
    var history: [Entry] = []
    var approvals: [Record] = []
    var interaction: Record = [:]
    var queue: [Record] = []
    var model: Record = [:]
    var plan = ""
    var hasEarlier = false
    var historyCursor: String?
    private(set) var stream = ""
    private(set) var sequence = 0

    init() {}

    init(snapshot: Record, through: Record, prior: Transcript) throws {
        guard snapshot.string("type") == "snapshot", let sequence = through["sequence"] as? Int,
              !through.string("stream_id").isEmpty else {
            throw KrakenFailure("The owner did not send a chat snapshot.")
        }
        stream = through.string("stream_id")
        self.sequence = sequence
        chat = snapshot.record("chat")
        turn = snapshot.record("turn")
        items = snapshot.rows("items").map(Entry.init)
        approvals = snapshot.rows("pending_approvals")
        interaction = snapshot.record("native_interaction")
        queue = snapshot.rows("queue")
        model = snapshot.record("model")
        plan = snapshot.string("plan")
        hasEarlier = snapshot.flag("transcript_truncated")
        let priorIDs = Set(prior.items.map(\.id))
        if chat.string("chat_id") == prior.chat.string("chat_id"),
           items.contains(where: { priorIDs.contains($0.id) }) {
            history = prior.history
            historyCursor = prior.historyCursor
            hasEarlier = prior.history.isEmpty ? hasEarlier : prior.hasEarlier
        }
    }

    var allItems: [Entry] {
        let archive = Entry.reassembleHistory(history)
        let livePositions = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard items.isEmpty || archive.contains(where: { livePositions[$0.id] != nil }) else { return items }

        var merged: [Entry] = []
        var nextLive = items.startIndex
        for saved in archive {
            guard let position = livePositions[saved.id] else {
                merged.append(saved)
                continue
            }
            guard position >= nextLive else { continue }
            merged.append(contentsOf: items[nextLive..<position])
            let live = items[position]
            let hasFullText = live.text.last == "…" && saved.text.hasPrefix(live.text.dropLast())
            merged.append(hasFullText ? saved : live)
            nextLive = position + 1
        }
        merged.append(contentsOf: items[nextLive...])
        return merged
    }

    var needsRecentHistory: Bool {
        guard hasEarlier else { return false }
        return allItems.lazy.filter { $0.kind == "user" }.prefix(2).count < 2
    }

    var displayRows: [TranscriptRow] {
        var rows: [TranscriptRow] = []
        var calls: [String: Int] = [:]
        for entry in allItems {
            if !entry.tool.isEmpty, entry.kind == "tool_result", let index = calls[entry.tool] {
                rows[index].results.append(entry)
            } else {
                if !entry.tool.isEmpty, entry.kind == "tool" { calls[entry.tool] = rows.count }
                rows.append(TranscriptRow(entry: entry))
            }
        }
        return rows
    }

    mutating func prepend(_ page: Record) {
        var seen = Set(history.map(\.id))
        history = page.rows("items").map(Entry.init).filter { seen.insert($0.id).inserted } + history
        historyCursor = page["next_cursor"] as? String
        hasEarlier = historyCursor != nil
    }

    mutating func apply(_ event: Record) -> Bool {
        let position = event.record("position")
        guard position.string("stream_id") == stream, let next = position["sequence"] as? Int else { return false }
        if next <= sequence { return true }
        guard next == sequence + 1 else { return false }
        let update = event.record("update")
        switch update.string("type") {
        case "item_upserted":
            let item = Entry(update.record("item"))
            if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = item }
            else { items.append(item) }
        case "text_delta":
            guard let index = items.firstIndex(where: { $0.id == update.string("item_id") }) else { return false }
            items[index].text += update.string("append")
        case "chat_title_changed": chat["title"] = update.string("title")
        case "chat_execution_changed":
            chat["read_only"] = update.flag("read_only")
            chat["execution"] = update.record("execution")
        case "turn_changed": turn = update.record("turn")
        case "native_interaction_changed": interaction = update.record("interaction")
        case "approval_requested":
            let approval = update.record("approval")
            approvals.removeAll { $0.string("approval_id") == approval.string("approval_id") }
            approvals.append(approval)
        case "approval_resolved": approvals.removeAll { $0.string("approval_id") == update.string("approval_id") }
        case "model_changed": model = update.record("model")
        case "queue_changed": queue = update.rows("queue")
        case "plan_changed": plan = update.string("plan")
        default: break
        }
        sequence = next
        return true
    }
}
