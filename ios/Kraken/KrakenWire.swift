import CryptoKit
import Foundation
import OSLog
import SwiftProtobuf

typealias Record = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func string(_ key: String) -> String { self[key] as? String ?? "" }
    func record(_ key: String) -> Record { self[key] as? Record ?? [:] }
    func rows(_ key: String) -> [Record] { self[key] as? [Record] ?? [] }
    func flag(_ key: String) -> Bool { self[key] as? Bool ?? false }
}

struct KrakenFailure: LocalizedError {
    let code: String
    let errorDescription: String?

    init(_ message: String, code: String = "") {
        self.code = code
        errorDescription = message
    }

    static let offline = Self("Kraken lost its connection.", code: "disconnected")
    static let stale = Self("The chat changed. Review the current state before trying again.")
    static let timeout = Self("Kraken is still waiting for the owner. Check the chat before retrying.", code: "timeout")
}

final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class KrakenWire {
    private static let log = Logger(subsystem: "org.example.kraken.alpha", category: "communication")
    private static let loggedOperations: Set<String> = [
        "describe_installation", "identify_frontend", "list_projects", "list_chats", "open_chat", "list_chat_history",
        "list_models", "operation_window", "send", "queue", "steer", "stop", "create_chat", "answer_native_interaction",
    ]
    private static let loggedReplyErrors: Set<String> = [
        "invalid_request", "not_found", "conflict", "unsupported", "unavailable", "outcome_unknown", "internal",
    ]

    private static func recordFailure(_ stage: String, _ reason: String, operation: String = "", id: String = "") {
        let request = id.isEmpty || id.utf8.count > 128 ? "" :
            SHA256.hash(data: Data(id.utf8)).prefix(12).map { String(format: "%02x", Int($0)) }.joined()
        log.error("component=iphone_socket stage=\(stage, privacy: .public) reason=\(reason, privacy: .public) operation=\(operation, privacy: .public) request=\(request, privacy: .public)")
    }

    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private struct Pending {
        let continuation: CheckedContinuation<Record, Error>
        let deadline: Task<Void, Never>
        let operation: String
        let logID: String

        func resolve(_ result: Result<Record, Error>) {
            deadline.cancel()
            continuation.resume(with: result)
        }
    }

    private var replies: [String: Pending] = [:]
    #if KRAKEN_WIRE_SMOKE
    var dropNextOperationReply = false
    private var droppedReplyID: String?
    #endif
    private(set) var closed = false
    private(set) var accessRevoked = false
    var event: ((Record) -> Void)?
    var disconnected: (() -> Void)?

    init(session: URLSession, origin: URL, lease: String, developmentKey: String? = nil) {
        self.session = session
        var components = URLComponents(url: origin.appending(path: "v1/socket"), resolvingAgainstBaseURL: false)!
        components.scheme = origin.scheme == "https" ? "wss" : "ws"
        var request = URLRequest(url: components.url!)
        request.setValue(origin.absoluteString, forHTTPHeaderField: "Origin")
        let authentication = developmentKey.map { "kraken.auth.\($0)" } ?? "kraken.lease.\(lease)"
        request.setValue("kraken.protobuf.v1, \(authentication)", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        if developmentKey == nil, let cookies = session.configuration.httpCookieStorage?.cookies(for: origin) {
            for (name, value) in HTTPCookie.requestHeaderFields(with: cookies) {
                request.setValue(value, forHTTPHeaderField: name)
            }
        }
        #if KRAKEN_WIRE_SMOKE
        if developmentKey == nil { WireSmoke.authorizeFixture(&request) }
        #endif
        socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 512 * 1024
    }

    func start() {
        socket.resume()
        Task { [weak self] in
            guard let self else { return }
            do {
                while !closed {
                    let message = try await socket.receive()
                    do {
                        guard case let .data(bytes) = message else {
                            throw KrakenFailure("The gateway returned an unsupported frame.")
                        }
                        try receive(bytes)
                    } catch {
                        Self.recordFailure("read", "invalid_data")
                        close()
                        return
                    }
                }
            } catch {
                if !closed {
                    accessRevoked = socket.closeCode.rawValue == 4003
                    let reason = (error as? URLError)?.code == .timedOut ? "timeout" : "disconnected"
                    if replies.isEmpty {
                        Self.recordFailure("read", reason)
                    } else {
                        for pending in replies.values {
                            Self.recordFailure("read_reply", reason, operation: pending.operation, id: pending.logID)
                        }
                    }
                    close()
                }
            }
        }
    }

    func call(_ command: Record, id: String = UUID().uuidString, timeout: UInt64 = 15) async throws -> Record {
        let type = command.string("type") == "execute_once" ? command.record("command").string("type") : command.string("type")
        let operation = Self.loggedOperations.contains(type) ? type : "gateway_request"
        let logID = command.string("type") == "execute_once" ? command.string("operation_id") : id
        guard !closed else {
            Self.recordFailure("write_request", "disconnected", operation: operation, id: logID)
            throw KrakenFailure.offline
        }
        #if KRAKEN_WIRE_SMOKE
        if dropNextOperationReply, command.string("type") == "execute_once" {
            dropNextOperationReply = false
            droppedReplyID = id
        }
        #endif
        var frame = Kraken_Sync_V1_Frame()
        frame.version = 1
        frame.requestID = id
        let json = try JSONSerialization.data(withJSONObject: command)
        frame.command = try Google_Protobuf_Struct(jsonUTF8Bytes: json)
        let message = URLSessionWebSocketTask.Message.data(try frame.serializedData())
        return try await withCheckedThrowingContinuation { continuation in
            let deadline = Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard !Task.isCancelled, let pending = self?.replies.removeValue(forKey: id) else { return }
                Self.recordFailure("read_reply", "timeout", operation: operation, id: logID)
                pending.resolve(.failure(KrakenFailure.timeout))
            }
            replies[id] = Pending(continuation: continuation, deadline: deadline, operation: operation, logID: logID)
            Task { [weak self] in
                do { try await self?.socket.send(message) }
                catch {
                    guard let self, !closed else { return }
                    Self.recordFailure("write_request", "write_failed", operation: operation, id: logID)
                    close()
                }
            }

        }
    }

    private func receive(_ bytes: Data) throws {
        let frame = try Kraken_Sync_V1_Frame(serializedBytes: bytes)
        let invalid = KrakenFailure("The gateway returned an unsupported frame.")
        guard frame.version == 1 else { throw invalid }
        switch frame.payload {
        case .event(let payload) where frame.requestID.isEmpty:
            event?(try record(payload))
        case .result(let payload) where !frame.requestID.isEmpty:
            #if KRAKEN_WIRE_SMOKE
            if frame.requestID == droppedReplyID {
                close()
                return
            }
            #endif
            let result = try record(payload)
            replies.removeValue(forKey: frame.requestID)?.resolve(.success(result))
        case .error(let error) where !frame.requestID.isEmpty:
            let pending = replies.removeValue(forKey: frame.requestID)
            let reason = Self.loggedReplyErrors.contains(error.code) ? error.code : "rejected"
            Self.recordFailure("reply", reason, operation: pending?.operation ?? "", id: pending?.logID ?? frame.requestID)
            if error.code == "device_revoked" { accessRevoked = true }
            pending?.resolve(.failure(KrakenFailure(error.message, code: error.code)))
        default:
            throw invalid
        }
    }

    private func record(_ value: Google_Protobuf_Struct) throws -> Record {
        guard let record = try JSONSerialization.jsonObject(with: value.jsonUTF8Data()) as? Record else {
            throw KrakenFailure("The gateway returned an unsupported frame.")
        }
        return record
    }

    func close() {
        guard !closed else { return }
        closed = true
        socket.cancel(with: .goingAway, reason: nil)
        let pending = replies
        replies.removeAll()
        pending.values.forEach { $0.resolve(.failure(KrakenFailure.offline)) }
        disconnected?()
    }
}
