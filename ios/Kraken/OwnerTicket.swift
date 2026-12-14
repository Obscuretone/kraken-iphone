import Foundation
import Security

struct OwnerTicket: Codable, Equatable {
    private static let names = ["__Host-kraken_owner_ticket", "__Host-kraken_ntka"]
    private let name: String
    private let value: String
    private let expires: Date?

    static func current(in session: URLSession, at origin: URL) -> Self? {
        guard let host = origin.host, let cookies = session.configuration.httpCookieStorage?.cookies(for: origin) else {
            return nil
        }
        for name in names {
            if let cookie = cookies.first(where: {
                $0.name == name && $0.domain == host && $0.path == "/" && $0.isSecure && $0.isHTTPOnly
            }) {
                return Self(name: cookie.name, value: cookie.value, expires: cookie.expiresDate)
            }
        }
        return nil
    }

    func cookie(at origin: URL) -> HTTPCookie? {
        guard origin.scheme == "https", Self.names.contains(name), expires.map({ $0 > Date() }) ?? true,
              !value.isEmpty, value.utf8.allSatisfy({
                  (0x21...0x7e).contains($0) && ![0x22, 0x2c, 0x3b, 0x5c].contains($0)
              }) else { return nil }
        return HTTPCookie.cookies(withResponseHeaderFields: [
            "Set-Cookie": "\(name)=\(value); Path=/; Secure; HttpOnly; SameSite=Lax",
        ], for: origin).first
    }

    static func load(at origin: URL) throws -> Self? {
        var query = keychainQuery(at: origin)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw keychainError }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save(at origin: URL) throws {
        let query = Self.keychainQuery(at: origin)
        let data = try JSONEncoder().encode(self)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecValueData as String] = data
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw Self.keychainError }
        } else if status != errSecSuccess {
            throw Self.keychainError
        }
    }

    static func remove(at origin: URL) throws {
        let status = SecItemDelete(keychainQuery(at: origin) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw keychainError }
    }

    private static func keychainQuery(at origin: URL) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "org.example.kraken.alpha.owner-ticket",
            kSecAttrAccount as String: origin.absoluteString,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    private static var keychainError: KrakenFailure {
        KrakenFailure("Kraken could not access its saved sign-in.")
    }
}
