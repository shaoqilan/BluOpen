import Foundation
import Security

struct DoorSettings: Codable, Equatable {
    var notifyUUID = "FB83"

    static func load() -> DoorSettings {
        guard let data = UserDefaults.standard.data(forKey: "door.settings"),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }

    func save() throws {
        UserDefaults.standard.set(try JSONEncoder().encode(self), forKey: "door.settings")
    }

    func validate() throws {
        guard ["FB83", "FB81"].contains(notifyUUID) else {
            throw DoorError.message("请选择 FB83 或 FB81 通知特征值")
        }
    }
}

/// DID 仅保存在本机钥匙串，日志不记录身份数据或加密报文。
enum CredentialStore {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "BluOpen.Door", kSecAttrAccount as String: "did"]
    }

    static func read() throws -> String {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            throw DoorError.message("读取钥匙串失败（\(status)），请解锁设备后重试")
        }
        return value
    }

    static func save(_ value: String) throws {
        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw DoorError.message("保存钥匙串失败：\(status)") }
    }
}
