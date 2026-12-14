struct Workspace: Identifiable, Hashable, Sendable {
    let id: String
    let title: String

    init(_ row: Record) {
        id = row.string("project_id")
        title = row.string("title")
    }
}

struct Chat: Identifiable, Hashable, Sendable {
    let id: String
    let project: String
    let title: String
    let executionKey: String
    let executionState: String
    let readOnly: Bool

    init(_ row: Record) {
        id = row.string("chat_id")
        project = row.string("project_id")
        title = row.string("title")
        executionKey = row.record("execution").string("key")
        executionState = row.record("execution").string("state")
        readOnly = row.flag("read_only")
    }
}

struct ChatCatalog {
    private var pages: [String: [Chat]] = [:]
    private var cursors: [String: String] = [:]
    private(set) var unavailable: Set<String> = []

    func cursor(_ project: String) -> String? { cursors[project] }

    mutating func update(_ chats: [Chat], in project: String, next: String?, append: Bool) {
        var ids = Set<String>()
        pages[project] = ((append ? pages[project, default: []] : []) + chats).filter {
            $0.project == project && ids.insert($0.id).inserted
        }
        cursors[project] = next
        unavailable.remove(project)
    }

    mutating func failed(_ project: String) { unavailable.insert(project) }

    mutating func add(_ chat: Chat) {
        if pages[chat.project, default: []].contains(where: { $0.id == chat.id }) { return }
        pages[chat.project, default: []].insert(chat, at: 0)
    }

    func chats(in projects: [Workspace]) -> [Chat] {
        let rows = projects.flatMap { pages[$0.id, default: []] }
        let owners = ownersByKey(in: rows, projects: projects)
        return rows.filter { chat in
            chat.executionState != "released" || owners[chat.executionKey]?.count != 1
        }
    }

    func currentOwner(of chat: Chat, in projects: [Workspace]) -> Chat {
        let rows = projects.flatMap { pages[$0.id, default: []] }
        let current = rows.first { $0.id == chat.id } ?? chat
        if current.executionState == "released",
           let owners = ownersByKey(in: rows, projects: projects)[current.executionKey],
           owners.count == 1, let owner = owners.first {
            return owner
        }
        return current
    }

    private func ownersByKey(in rows: [Chat], projects: [Workspace]) -> [String: [Chat]] {
        guard projects.allSatisfy({ pages[$0.id] != nil && !unavailable.contains($0.id) }) else {
            return [:]
        }
        return Dictionary(grouping: rows.filter {
            !$0.executionKey.isEmpty && $0.executionState == "local" && !$0.readOnly
        }, by: \.executionKey)
    }
}
