import AuthenticationServices
import CryptoKit
import Foundation
import Security
#if canImport(UIKit)
import UIKit
#endif

@MainActor
final class KrakenAuth: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var webSession: ASWebAuthenticationSession?

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if canImport(UIKit)
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
        #else
        ASPresentationAnchor()
        #endif
    }

    func signIn(origin: URL, http: URLSession) async throws -> OwnerTicket {
        let state = try Self.random().base64URL
        let verifier = try Self.random().base64URL
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        var start = URLComponents(url: origin.appending(path: "oauth2/start"), resolvingAgainstBaseURL: false)!
        start.queryItems = [URLQueryItem(name: "rd", value: "/native/authorize?state=\(state)&challenge=\(challenge)")]
        defer { webSession = nil }
        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            let authentication = ASWebAuthenticationSession(url: start.url!, callbackURLScheme: "kraken-ios") { url, error in
                if let url { continuation.resume(returning: url) }
                else { continuation.resume(throwing: error ?? KrakenFailure("Sign-in did not finish.")) }
            }
            authentication.presentationContextProvider = self
            webSession = authentication
            if !authentication.start() {
                continuation.resume(throwing: KrakenFailure("Could not open ntka sign-in."))
            }
        }
        let query = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard callback.scheme == "kraken-ios", callback.host == "sign-in", query.count == 2,
              query.first(where: { $0.name == "state" })?.value == state,
              let code = query.first(where: { $0.name == "code" })?.value, UUID(uuidString: code) != nil else {
            throw KrakenFailure("Kraken could not verify the sign-in response.")
        }
        var request = URLRequest(url: origin.appending(path: "native/exchange"))
        request.httpMethod = "POST"
        request.setValue(code, forHTTPHeaderField: "X-Kraken-Native-Code")
        request.setValue(verifier, forHTTPHeaderField: "X-Kraken-Native-Verifier")
        let (_, response) = try await http.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 204,
              let ticket = OwnerTicket.current(in: http, at: origin) else {
            throw KrakenFailure("Kraken could not establish an owner session.")
        }
        return ticket
    }

    static func deviceID(_ key: String) -> String {
        Data(SHA256.hash(data: Data(key.utf8)).prefix(16)).hex
    }

    // A gateway only ever sees its own enrollment secret. Existing, pre-enrollment
    // frontend identities were shared between gateways and must never be reused.
    private static func identityQuery(_ origin: URL) -> Record {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "org.example.kraken.alpha",
            kSecAttrAccount as String: "enrolled-v2:" + origin.absoluteString,
        ]
    }

    static func removeRevokedKey(at origin: URL) throws {
        let status = SecItemDelete(identityQuery(origin) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KrakenFailure("Could not reset the revoked device identity.")
        }
    }

    static func frontendKey(at origin: URL) throws -> String {
        let query = identityQuery(origin)
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { _, new in new } as CFDictionary, &result)
        if status == errSecSuccess, let bytes = result as? Data, bytes.count == 32 { return bytes.hex }
        guard status == errSecItemNotFound else { throw KrakenFailure("Kraken could not read its device identity.") }
        let bytes = try random()
        let saved = SecItemAdd(query.merging([
            kSecValueData as String: bytes,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]) { _, new in new } as CFDictionary, nil)
        guard saved == errSecSuccess else { throw KrakenFailure("Kraken could not save its device identity.") }
        return bytes.hex
    }

    private static func random() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw KrakenFailure("Kraken could not generate a sign-in challenge.")
        }
        return Data(bytes)
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
