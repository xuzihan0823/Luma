import LumaCore
import Foundation
import Security

protocol TranslationKeyStore: Sendable {
    func loadAPIKey(for account: TranslationKeyAccount) throws -> String?
    func saveAPIKey(_ value: String?, for account: TranslationKeyAccount) throws
}

struct KeychainStore: TranslationKeyStore {
    private static let serviceName = "com.clipforge.screenshot.translation"

    private func query(for account: TranslationKeyAccount) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.serviceName,
            kSecAttrAccount as String: account.name
        ]
    }

    func loadAPIKey(for account: TranslationKeyAccount) throws -> String? {
        var query = query(for: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else {
            throw TranslationError.failed(L10n.text("无法读取钥匙串中的 API Key，请检查访问权限后重试。"))
        }
        return value
    }

    func saveAPIKey(_ value: String?, for account: TranslationKeyAccount) throws {
        let query = query(for: account)
        guard let value else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw TranslationError.failed(L10n.text("无法删除钥匙串中的 API Key。"))
            }
            return
        }

        let data = Data(value.utf8)
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data
        ]
        var status = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw TranslationError.failed(L10n.text("无法将 API Key 写入钥匙串。"))
        }
    }
}
