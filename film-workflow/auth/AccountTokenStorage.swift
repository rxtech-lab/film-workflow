import Foundation
import RxAuthSwift
import Security

/// Keep RxAuthSwift 1.3.1's service, accounts and encoding, but avoid its
/// delete-then-add window when signing in again or rotating tokens.
nonisolated final class AccountTokenStorage: TokenStorageProtocol {
    private let serviceName: String
    private let storage: KeychainTokenStorage

    init(serviceName: String) {
        self.serviceName = serviceName
        storage = KeychainTokenStorage(serviceName: serviceName)
    }

    func saveAccessToken(_ token: String) throws { try save(token, account: "access_token") }
    func saveRefreshToken(_ token: String) throws { try save(token, account: "refresh_token") }
    func saveExpiresAt(_ date: Date) throws {
        try save(String(date.timeIntervalSince1970), account: "expires_at")
    }

    func getAccessToken() -> String? { storage.getAccessToken() }
    func getRefreshToken() -> String? { storage.getRefreshToken() }
    func getExpiresAt() -> Date? { storage.getExpiresAt() }
    func isTokenExpired() -> Bool { storage.isTokenExpired() }
    func deleteAccessToken() throws { try storage.deleteAccessToken() }
    func deleteRefreshToken() throws { try storage.deleteRefreshToken() }
    func clearAll() throws { try storage.clearAll() }

    private func save(_ value: String, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
        ]
        let data = Data(value.utf8)
        var item = query
        item[kSecValueData as String] = data
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let changes = [kSecValueData as String: data]
            status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        }
        guard status == errSecSuccess else { throw RxAuthSwift.KeychainError.saveFailed(status) }
    }
}
