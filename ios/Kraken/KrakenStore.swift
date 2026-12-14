import AuthenticationServices
import Foundation
import Observation

struct Attachment: Identifiable {
    static let countLimit = 8
    static let imageLimit = 10 * 1024 * 1024
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]

    let id = UUID().uuidString.lowercased()
    let name: String
    let data: Data
}

struct SkillReview: Identifiable {
    let id: String
    let skills: [Record]
    let command: Record
}

@MainActor @Observable
final class KrakenStore {
    var address = UserDefaults.standard.string(forKey: "gateway-address") ?? ""
    var projects: [Workspace] = []
    var newChatWorkspace: Workspace?
    private var catalog = ChatCatalog()
    var chats: [Chat] { catalog.chats(in: projects) }
    var hasMoreChats: Bool { projects.contains { catalog.cursor($0.id) != nil } }
    var catalogIncomplete: Bool { projects.contains { catalog.unavailable.contains($0.id) } }
    var selected: Chat?
    private var moveSelection: (original: String, current: String)?
    var transcript = Transcript()
    var models: [Record] = []
    var goal: Record = [:]
    var drafts: [String: String] = [:]
    var attachments: [String: [Attachment]] = [:]
    var skillReview: SkillReview?
    var status = "Sign in to Kraken"
    var error: String?
    var busy = false
    private(set) var stoppingTurn: String?
    var signedIn = false
    private(set) var deviceID: String?
    private(set) var awaitingApproval = false
    private(set) var revokedOrigin: URL?
    var connected = false
    var opening = false
    private(set) var synchronizedChatID: String?

    @ObservationIgnored private let auth = KrakenAuth()
    @ObservationIgnored private var origin: URL?
    @ObservationIgnored private var savedTicket: OwnerTicket?
    @ObservationIgnored private var http = KrakenStore.session()
    @ObservationIgnored private var wire: KrakenWire?
    @ObservationIgnored private var reconnect: Task<Void, Never>?
    @ObservationIgnored private var leaseTask: Task<Void, Never>?
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    @ObservationIgnored private var historyRequest: UUID?
    @ObservationIgnored private var buffered: [Record] = []
    @ObservationIgnored private var active = true

    private static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 10
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    private struct OperationSlot: Hashable {
        let origin: URL
        let chatID: String
        let stop: Bool
    }

    private struct UnconfirmedOperation {
        let wrapper: Record
        var checking = false
        var unknown = false
        var id: String { wrapper.string("operation_id") }
    }

    private var unconfirmed: [OperationSlot: UnconfirmedOperation] = [:]

    private var selectedOperationSlots: [OperationSlot] {
        guard let origin, let selected else { return [] }
        return [false, true].map { OperationSlot(origin: origin, chatID: selected.id, stop: $0) }
    }

    var operationNeedsReview: Bool { selectedOperationSlots.contains { unconfirmed[$0]?.unknown == true } }
    var operationAwaitingReceipt: Bool {
        selectedOperationSlots.contains { slot in
            unconfirmed[slot].map { !$0.unknown && !$0.checking } ?? false
        }
    }

    func acknowledgeUnknownOperations() {
        for slot in selectedOperationSlots where unconfirmed[slot]?.unknown == true {
            unconfirmed.removeValue(forKey: slot)
        }
    }

    var canEdit: Bool {
        connected && !opening && synchronizedChatID != nil &&
        selected?.id == synchronizedChatID && synchronizedChatID == transcript.chat.string("chat_id") &&
        !transcript.chat.flag("read_only")
    }

    func run(_ operation: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { try await operation() }
        catch is CancellationError {}
        catch let failure as ASWebAuthenticationSessionError where failure.code == .canceledLogin {}
        catch { self.error = error.localizedDescription }
    }

    private func gatewayOrigin() throws -> URL {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else {
            throw KrakenFailure("Enter the gateway’s HTTPS address.")
        }
        parts.host = host.lowercased()
        parts.path = ""
        if parts.port == 443 { parts.port = nil }
        guard let normalized = parts.url else { throw KrakenFailure("The gateway address is invalid.") }
        return normalized
    }

    func signIn() async throws {
        let normalized = try gatewayOrigin()
        let ticket = try await auth.signIn(origin: normalized, http: http)
        address = normalized.absoluteString
        UserDefaults.standard.set(address, forKey: "gateway-address")
        origin = normalized
        revokedOrigin = nil
        signedIn = true
        remember(ticket, at: normalized)
        connect()
    }

    private func remember(_ ticket: OwnerTicket, at origin: URL) {
        guard ticket != savedTicket else { return }
        do {
            try ticket.save(at: origin)
            savedTicket = ticket
        } catch {
            if self.error == nil, savedTicket == nil { self.error = error.localizedDescription }
        }
    }

    private func restoreSession() {
        guard !signedIn, !busy, revokedOrigin == nil, let origin = try? gatewayOrigin(),
              let ticket = try? OwnerTicket.load(at: origin),
              let cookie = ticket.cookie(at: origin) else { return }
        http.configuration.httpCookieStorage?.setCookie(cookie)
        savedTicket = ticket
        self.origin = origin
        signedIn = true
    }

    func signOut() async {
        guard let origin else { return }
        do { try OwnerTicket.remove(at: origin) }
        catch {
            self.error = error.localizedDescription
            return
        }
        let prior = http
        forgetSession()
        _ = try? await prior.data(from: origin.appending(path: "oauth2/sign_out"))
        prior.invalidateAndCancel()
    }

    private func forgetSession() {
        disconnect()
        signedIn = false
        awaitingApproval = false
        deviceID = nil
        origin = nil
        savedTicket = nil
        http = Self.session()
        selected = nil
        moveSelection = nil
        newChatWorkspace = nil
        projects = []
        catalog = ChatCatalog()
        transcript = Transcript()
        models = []
        goal = [:]
        drafts = [:]
        attachments = [:]
        unconfirmed.removeAll()
        stoppingTurn = nil
        status = "Sign in to Kraken"
    }

    private func revokeAccess(at origin: URL) {
        guard self.origin == origin else { return }
        revokedOrigin = origin
        #if !KRAKEN_WIRE_SMOKE
        try? OwnerTicket.remove(at: origin)
        #endif
        let prior = http
        forgetSession()
        prior.invalidateAndCancel()
        error = nil
    }

    func requestNewApproval() throws {
        guard let revokedOrigin, try gatewayOrigin() == revokedOrigin else {
            throw KrakenFailure("Enter the original gateway address to reset this iPhone’s device ID.")
        }
        try KrakenAuth.removeRevokedKey(at: revokedOrigin)
        self.revokedOrigin = nil
    }

    func checkApproval() {
        guard awaitingApproval else { return }
        awaitingApproval = false
        connect()
    }

    func sceneActive(_ active: Bool) {
        self.active = active
        if active {
            restoreSession()
            connect()
        } else {
            disconnect()
        }
    }

    private func expireSession(_ error: Error, at origin: URL) {
        try? OwnerTicket.remove(at: origin)
        let prior = http
        forgetSession()
        prior.invalidateAndCancel()
        self.error = error.localizedDescription
    }

    private func disconnect() {
        reconnect?.cancel()
        reconnect = nil
        leaseTask?.cancel()
        leaseTask = nil
        detailTask?.cancel()
        detailTask = nil
        historyRequest = nil
        let previous = wire
        wire = nil
        previous?.close()
        connected = false
        synchronizedChatID = nil
        opening = false
        skillReview = nil
        buffered.removeAll()
    }

    func connect() {
        guard active, signedIn, !awaitingApproval, wire == nil, reconnect == nil, let origin else { return }
        status = "Connecting…"
        reconnect = Task { [weak self] in
            guard let self else { return }
            var delay = 1
            while !Task.isCancelled, active, signedIn {
                do {
                    try await openConnection(origin)
                    break
                } catch {
                    guard !Task.isCancelled else { return }
                    let prior = wire
                    wire = nil
                    prior?.close()
                    leaseTask?.cancel()
                    leaseTask = nil
                    connected = false
                    synchronizedChatID = nil
                    opening = false
                    switch (error as? KrakenFailure)?.code {
                    case "device_pending":
                        awaitingApproval = true
                        status = "Waiting for device approval"
                        reconnect = nil
                        return
                    case "device_revoked":
                        revokeAccess(at: origin)
                        return
                    case "sign_in":
                        expireSession(error, at: origin)
                        return
                    default: break
                    }
                    status = "Reconnecting…"
                    try? await Task.sleep(for: .seconds(delay))
                    delay = min(delay * 2, 8)
                }
            }
            if !Task.isCancelled { reconnect = nil }
        }
    }

    private func sessionStatus(_ origin: URL, lease: String? = nil) async throws -> Int {
        var request = URLRequest(url: origin.appending(path: "session"), timeoutInterval: 4)
        if let lease {
            request.httpMethod = "POST"
            request.setValue(lease, forHTTPHeaderField: "X-Kraken-Socket-Lease")
            request.setValue(origin.absoluteString, forHTTPHeaderField: "Origin")
        }
        #if KRAKEN_WIRE_SMOKE
        WireSmoke.authorizeFixture(&request)
        #endif
        let session = http
        let (_, response) = try await session.data(for: request)
        try Task.checkCancellation()
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if lease == nil && (status == 401 || status == 403) {
            throw KrakenFailure("Your owner session expired. Sign in again.", code: "sign_in")
        }
        if status == 204, let ticket = OwnerTicket.current(in: session, at: origin) {
            remember(ticket, at: origin)
        }
        return status
    }

    private func openConnection(_ origin: URL) async throws {
        guard try await sessionStatus(origin) == 204 else { throw KrakenFailure.offline }
        try Task.checkCancellation()
        let lease = UUID().uuidString.lowercased()
        let connection = KrakenWire(session: http, origin: origin, lease: lease)
        wire = connection
        connection.event = { [weak self] in self?.receive($0) }
        connection.disconnected = { [weak self, weak connection] in
            guard let self, wire === connection else { return }
            if connection?.accessRevoked == true {
                revokeAccess(at: origin)
                return
            }
            wire = nil
            connected = false
            synchronizedChatID = nil
            opening = false
            skillReview = nil
            leaseTask?.cancel()
            leaseTask = nil
            detailTask?.cancel()
            detailTask = nil
            historyRequest = nil
            connect()
        }
        connection.start()
        leaseTask = Task { [weak self, weak connection] in
            var renewal = WorkspaceLease()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(renewal.delay))
                guard !Task.isCancelled, let self, let connection, wire === connection else { return }
                let status = try? await sessionStatus(origin, lease: lease)
                guard !Task.isCancelled, wire === connection else { return }
                if !renewal.shouldRenewAgain(status: status) {
                    // A lease can disappear while the login is valid. Reconnect through
                    // the ordinary GET and device check before enabling chat commands.
                    connection.close()
                    return
                }
            }
        }
        #if KRAKEN_WIRE_SMOKE
        let key = WireSmoke.deviceKey
        #else
        let key = try KrakenAuth.frontendKey(at: origin)
        #endif
        deviceID = KrakenAuth.deviceID(key)
        _ = try await connection.call(["type": "identify_frontend", "identity": ["key": key, "name": "Kraken for iPhone"]])
        let response = try await connection.call(["type": "list_projects"])
        guard wire === connection else { throw KrakenFailure.offline }
        projects = response.rows("projects").map(Workspace.init)
        newChatWorkspace = projects.first { $0.id == newChatWorkspace?.id }
            ?? projects.first { $0.id == "laptop" } ?? projects.first
        try await listChats()
        if let selected {
            do { try await openChat(selected) }
            catch {
                guard wire === connection else { throw error }
                self.error = error.localizedDescription
            }
        }
        guard wire === connection else { throw KrakenFailure.offline }
        status = "Connected"
        connected = true
        Task { await reconcileOperations() }
        detailTask = Task { [weak self, weak connection] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self, let connection, wire === connection else { return }
                if let selected { await readGoal(selected, connection: connection) }
            }
        }
    }

    private enum CatalogPage: Sendable {
        case loaded(String, [Chat], String?)
        case unavailable(String)
    }

    func listChats(more: Bool = false) async throws {
        guard let wire else { throw KrakenFailure.offline }
        let requests = projects.compactMap { project -> (String, String?)? in
            let next = more ? catalog.cursor(project.id) : nil
            return more && next == nil ? nil : (project.id, next)
        }
        await withTaskGroup(of: CatalogPage.self) { group in
            for (project, next) in requests {
                group.addTask { @MainActor in
                    do {
                        let response = try await wire.call([
                            "type": "list_chats", "project_id": project, "cursor": next as Any? ?? NSNull(),
                        ])
                        return .loaded(project, response.rows("chats").map(Chat.init), response["next_cursor"] as? String)
                    } catch { return .unavailable(project) }
                }
            }
            for await page in group {
                guard self.wire === wire else { group.cancelAll(); return }
                switch page {
                case let .loaded(project, chats, next): catalog.update(chats, in: project, next: next, append: more)
                case let .unavailable(project): catalog.failed(project)
                }
            }
        }
        guard self.wire === wire else { throw KrakenFailure.offline }
    }

    func isViewing(_ chat: Chat) -> Bool {
        selected?.id == chat.id || selected?.id == catalog.currentOwner(of: chat, in: projects).id ||
        (moveSelection?.original == chat.id && moveSelection?.current == selected?.id)
    }

    func chatMove(_ type: String, values: Record = [:]) async throws -> Record {
        guard let wire, let selected, connected, !opening, synchronizedChatID == selected.id,
              selected.id == transcript.chat.string("chat_id") else { throw KrakenFailure.stale }
        var command = values
        command["type"] = type
        command["chat_id"] = selected.id
        let response = try await wire.call(command, timeout: 90)
        guard self.wire === wire, self.selected?.id == selected.id else { throw KrakenFailure.stale }
        return response
    }

    func confirmChatMove(_ review: Record, from navigationChat: Chat) async throws {
        let source = Chat(transcript.chat)
        let result = try await chatMove("confirm_chat_move", values: ["review_id": review.string("review_id")])
        let key = result.string("execution_key")
        let chat = Chat(["chat_id": result.string("chat_id"), "project_id": result.string("project_id"),
                         "title": source.title, "execution": ["key": key, "state": "local"]])
        guard !chat.id.isEmpty, chat.id != source.id, !key.isEmpty, key == source.executionKey,
              projects.contains(where: { $0.id == chat.project }) else { throw KrakenFailure.stale }
        try await openChat(source, destination: chat)
        guard selected?.id == chat.id, transcript.chat.string("chat_id") == chat.id else {
            throw KrakenFailure.stale
        }
        moveSelection = (navigationChat.id, chat.id)
        try? await listChats()
        catalog.add(Chat(transcript.chat))
    }

    func openChat(_ requested: Chat, destination: Chat? = nil) async throws {
        guard let wire else { throw KrakenFailure.offline }
        let chat = destination ?? catalog.currentOwner(of: requested, in: projects)
        let switchingOwner = chat.id != requested.id
        let previousChat = selected
        let previousTranscript = transcript
        let previousModels = models
        let previousGoal = goal
        if selected?.id != chat.id {
            transcript = Transcript()
            models = []
            goal = [:]
        }
        selected = chat
        synchronizedChatID = nil
        historyRequest = nil
        opening = true
        buffered = []
        var synchronized = false
        defer {
            if self.wire === wire, selected?.id == chat.id {
                if switchingOwner && !synchronized {
                    selected = previousChat
                    transcript = previousTranscript
                    models = previousModels
                    goal = previousGoal
                }
                opening = false
            }
        }
        for _ in 0..<3 {
            let response = try await wire.call(["type": "open_chat", "chat_id": chat.id, "after": NSNull()])
            guard self.wire === wire, selected?.id == chat.id else { return }
            let prior = transcript
            let snapshot = response.record("sync")
            guard snapshot.record("chat").string("chat_id") == chat.id else { throw KrakenFailure.stale }
            if switchingOwner {
                let opened = Chat(snapshot.record("chat"))
                guard opened.id == chat.id, opened.project == chat.project,
                      opened.executionKey == chat.executionKey, opened.executionState == "local", !opened.readOnly else {
                    throw KrakenFailure.stale
                }
            }
            transcript = try Transcript(snapshot: snapshot, through: response.record("through"), prior: prior)
            let pending = buffered
            buffered = []
            if pending.allSatisfy({ transcript.apply($0) }) {
                synchronized = true
                break
            }
        }
        opening = false
        guard synchronized else {
            wire.close()
            throw KrakenFailure("The transcript changed while it was loading.")
        }
        synchronizedChatID = chat.id
        if switchingOwner {
            if drafts[chat.id, default: ""].isEmpty { drafts[chat.id] = drafts.removeValue(forKey: requested.id) }
            if attachments[chat.id, default: []].isEmpty { attachments[chat.id] = attachments.removeValue(forKey: requested.id) }
        }
        await readGoal(chat, connection: wire)
        if connected, self.wire === wire, selected?.id == chat.id {
            Task { await reconcileOperations() }
        }
    }

    #if KRAKEN_WIRE_SMOKE
    func beginHostedSmoke(at origin: URL) {
        precondition(origin.scheme == "http" && origin.host == "127.0.0.1")
        self.origin = origin
        signedIn = true
        connect()
    }

    func attachSmoke(_ connection: KrakenWire, origin: URL, chat: Chat) async throws {
        wire?.close()
        wire = connection
        self.origin = origin
        connected = false
        connection.event = { [weak self] in self?.receive($0) }
        connection.disconnected = { [weak self, weak connection] in
            guard let self, wire === connection else { return }
            wire = nil
            connected = false
            synchronizedChatID = nil
        }
        try await openChat(chat)
        connected = true
        await reconcileOperations()
    }
    #endif

    private func receive(_ event: Record) {
        guard event.string("chat_id") == selected?.id else { return }
        if opening {
            if buffered.count < 128 { buffered.append(event) }
            return
        }
        guard !transcript.apply(event), let selected else { return }
        opening = true
        synchronizedChatID = nil
        Task {
            do { try await openChat(selected) }
            catch { self.error = error.localizedDescription }
        }
    }

    private func readGoal(_ chat: Chat, connection: KrakenWire) async {
        if let reply = try? await connection.call(["type": "read_goal", "chat_id": chat.id]),
           wire === connection, selected?.id == chat.id { goal = reply.record("goal") }
    }

    func older() async throws {
        guard let selected else { return }
        _ = try await loadHistoryPage(for: selected.id)
    }

    func fillRecentHistory(for chatID: String) async {
        while !Task.isCancelled && transcript.needsRecentHistory {
            guard (try? await loadHistoryPage(for: chatID)) == true else { return }
        }
    }

    private func loadHistoryPage(for chatID: String) async throws -> Bool {
        guard let wire, selected?.id == chatID, transcript.chat.string("chat_id") == chatID,
              transcript.hasEarlier, historyRequest == nil else { return false }
        let request = UUID()
        historyRequest = request
        defer { if historyRequest == request { historyRequest = nil } }
        let stream = transcript.stream
        let cursor = transcript.historyCursor
        let response = try await wire.call(["type": "list_chat_history", "chat_id": chatID,
                                            "before": (cursor as Any? ?? NSNull())])
        try Task.checkCancellation()
        guard historyRequest == request, self.wire === wire, selected?.id == chatID,
              transcript.stream == stream, transcript.historyCursor == cursor else { return false }
        transcript.prepend(response)
        return transcript.historyCursor != cursor
    }

    func create(vendor: String) async throws -> Chat {
        guard let wire, let workspace = newChatWorkspace else { throw KrakenFailure.offline }
        let reply = try await wire.call(["type": "create_chat", "project_id": workspace.id, "vendor": vendor])
        let chat = Chat(["chat_id": reply.string("chat_id"), "project_id": workspace.id, "title": "New chat"])
        try await openChat(chat)
        catalog.add(chat)
        return chat
    }

    func readModels() async throws {
        guard let wire, let selected else { throw KrakenFailure.offline }
        let response = try await wire.call(["type": "list_models", "chat_id": selected.id])
        if self.wire === wire, self.selected?.id == selected.id { models = response.rows("models") }
    }

    @discardableResult
    func action(_ command: Record, replaySafe: Bool = false) async throws -> Record {
        guard let wire, let selected, canEdit else { throw KrakenFailure.stale }
        var command = command
        command["chat_id"] = selected.id
        if !replaySafe { return try await wire.call(command) }
        guard let origin else { throw KrakenFailure.offline }
        let slot = OperationSlot(origin: origin, chatID: selected.id, stop: command.string("type") == "stop")
        guard unconfirmed[slot] == nil else {
            throw KrakenFailure("Check the earlier action before sending another.")
        }
        let reply = try await wire.call(["type": "operation_window"])
        guard self.wire === wire, self.origin == origin, self.selected?.id == selected.id, canEdit,
              unconfirmed[slot] == nil, !reply.string("window").isEmpty else { throw KrakenFailure.stale }
        let operation: Record = ["type": "execute_once", "window": reply.string("window"),
                                 "operation_id": UUID().uuidString.lowercased(), "command": command]
        unconfirmed[slot] = UnconfirmedOperation(wrapper: operation)
        return try await checkOperation(slot, connection: wire)
    }

    private func checkOperation(_ slot: OperationSlot, connection: KrakenWire) async throws -> Record {
        guard var operation = unconfirmed[slot], !operation.unknown, !operation.checking,
              self.origin == slot.origin, selected?.id == slot.chatID,
              synchronizedChatID == slot.chatID, wire === connection else { throw KrakenFailure.stale }
        operation.checking = true
        unconfirmed[slot] = operation
        defer {
            if unconfirmed[slot]?.id == operation.id { unconfirmed[slot]?.checking = false }
        }
        do {
            let reply = try await connection.call(operation.wrapper, timeout: 30)
            unconfirmed.removeValue(forKey: slot)
            let command = operation.wrapper.record("command")
            if ["send", "submit_reviewed_skills"].contains(command.string("type")), self.origin == slot.origin {
                clearSubmittedDraft(command, chatID: slot.chatID)
            }
            return reply
        } catch {
            if let failure = error as? KrakenFailure {
                switch failure.code {
                case "outcome_unknown":
                    unconfirmed[slot]?.unknown = true
                case "timeout", "disconnected", "sign_in":
                    break
                // A changed subscription cannot confirm the receipt. Try it on
                // the next synchronized view of the original chat.
                case "conflict" where selected?.id != slot.chatID || opening || wire !== connection:
                    break
                default:
                    unconfirmed.removeValue(forKey: slot)
                }
            }
            throw error
        }
    }

    func reconcileOperations() async {
        guard let wire else { return }
        for slot in selectedOperationSlots {
            guard let operation = unconfirmed[slot], !operation.checking, !operation.unknown else { continue }
            do { _ = try await checkOperation(slot, connection: wire) }
            catch let failure as KrakenFailure where ["disconnected", "timeout", "outcome_unknown"].contains(failure.code) {}
            catch {
                if selected?.id == slot.chatID, self.wire === wire { self.error = error.localizedDescription }
            }
        }
    }

    func stop(chatID: String, turnID: String) async {
        guard canEdit, selected?.id == chatID, transcript.turn.string("status") == "running",
              !turnID.isEmpty, transcript.turn.string("turn_id") == turnID, stoppingTurn != turnID else { return }
        stoppingTurn = turnID
        error = nil
        defer { if stoppingTurn == turnID { stoppingTurn = nil } }
        do { _ = try await action(["type": "stop", "turn_id": turnID], replaySafe: true) }
        catch {
            if selected?.id == chatID && transcript.turn.string("turn_id") == turnID {
                self.error = error.localizedDescription
            }
        }
    }

    private func attachmentSpace(adding count: Int, chatID: String) throws -> Int {
        guard selected?.id == chatID else { throw KrakenFailure.stale }
        let files = attachments[chatID, default: []]
        guard files.count + count <= Attachment.countLimit else { throw KrakenFailure("Choose up to eight attachments.") }
        return 32 * 1024 * 1024 - files.reduce(0) { $0 + $1.data.count }
    }

    func addPhotos(_ photos: [Attachment], chatID: String) throws {
        let remaining = try attachmentSpace(adding: photos.count, chatID: chatID)
        guard photos.allSatisfy({ $0.data.count <= Attachment.imageLimit }),
              photos.reduce(0, { $0 + $1.data.count }) <= remaining else {
            throw KrakenFailure("Choose photos up to 32 MiB total and 10 MiB per image.")
        }
        attachments[chatID, default: []].append(contentsOf: photos)
    }

    func addFiles(_ urls: [URL], chatID: String) throws {
        var remaining = try attachmentSpace(adding: urls.count, chatID: chatID)
        var files = attachments[chatID, default: []]
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var readError: NSError?
            var result: Result<Data, Error>?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &readError) { local in
                result = Result {
                    let attributes = try local.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    let limit = Attachment.imageExtensions.contains(local.pathExtension.lowercased())
                        ? min(remaining, Attachment.imageLimit) : remaining
                    guard attributes.isRegularFile == true, let size = attributes.fileSize, size <= limit else {
                        throw KrakenFailure("Choose regular files up to 32 MiB total and 10 MiB per image.")
                    }
                    let handle = try FileHandle(forReadingFrom: local)
                    defer { try? handle.close() }
                    let data = try handle.read(upToCount: limit + 1) ?? Data()
                    guard data.count <= limit else { throw KrakenFailure("The attachment exceeds the size limit.") }
                    return data
                }
            }
            if let readError { throw readError }
            guard let result else { throw KrakenFailure("Kraken could not open the attachment.") }
            let data = try result.get()
            remaining -= data.count
            files.append(Attachment(name: url.lastPathComponent, data: data))
        }
        attachments[chatID] = files
    }

    func send(_ kind: String) async throws {
        guard let wire, let selected, canEdit, transcript.interaction.isEmpty else { throw KrakenFailure.stale }
        guard selectedOperationSlots.first.flatMap({ unconfirmed[$0] }) == nil else {
            throw KrakenFailure("Check the earlier action before sending another.")
        }
        let text = drafts[selected.id, default: ""]
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 8192 else {
            throw KrakenFailure("Enter a prompt up to 8 KiB.")
        }
        let turn = transcript.turn.string("turn_id")
        let files = attachments[selected.id, default: []]
        if !files.isEmpty {
            _ = try await wire.call(["type": "begin_attachments", "chat_id": selected.id])
            let size = 24 * 1024
            for file in files {
                for offset in stride(from: 0, to: max(1, file.data.count), by: size) {
                    let chunk = file.data[offset..<min(file.data.count, offset + size)]
                    _ = try await wire.call(["type": "upload_attachment", "chat_id": selected.id,
                                             "id": file.id, "name": file.name, "size": file.data.count,
                                             "offset": offset, "data": chunk.base64EncodedString()])
                }
            }
        }
        guard self.wire === wire, self.selected?.id == selected.id,
              transcript.turn.string("turn_id") == turn, transcript.interaction.isEmpty,
              (transcript.turn.string("status") == "running") == (kind != "send") else { throw KrakenFailure.stale }
        var command: Record = ["type": kind, "text": text, "attachments": files.map(\.id)]
        if kind == "steer" { command["turn_id"] = turn }
        if selected.id.split(separator: ":").dropFirst(2).first == "codex", text.range(of: #"\$[A-Za-z0-9_:-]{1,100}"#, options: .regularExpression) != nil {
            var reviewAction: Record = ["type": kind]
            if kind != "send" { reviewAction["turn_id"] = turn }
            let review = try await action(["type": "review_native_skills", "text": text,
                                           "action": reviewAction, "attachments": files.map(\.id)])
            command["type"] = "submit_reviewed_skills"
            command["challenge"] = review.string("challenge")
            let skills = review.rows("skills")
            if !skills.isEmpty {
                skillReview = SkillReview(id: review.string("challenge"), skills: skills, command: command)
                return
            }
            command["answers"] = [] as [Record]
        }
        try await submit(command, chatID: selected.id)
    }

    private func submit(_ command: Record, chatID: String) async throws {
        let kind = command.string("type")
        let replaySafe = ["send", "submit_reviewed_skills"].contains(kind)
        _ = try await action(command, replaySafe: replaySafe)
        if !replaySafe { clearSubmittedDraft(command, chatID: chatID) }
    }

    private func clearSubmittedDraft(_ command: Record, chatID: String) {
        if drafts[chatID] == command.string("text") { drafts[chatID] = nil }
        if attachments[chatID]?.map(\.id) == command["attachments"] as? [String] { attachments[chatID] = nil }
    }

    func submitReview(_ review: SkillReview, choices: [Int: String]) async throws {
        guard let selected, skillReview?.id == review.id else { throw KrakenFailure.stale }
        var command = review.command
        command["answers"] = choices.map { ["id": $0.key, "choice": $0.value] }
        skillReview = nil
        try await submit(command, chatID: selected.id)
    }

    func cancelReview() async {
        guard let review = skillReview else { return }
        skillReview = nil
        _ = try? await action(["type": "cancel_skill_review", "challenge": review.id])
    }
}
