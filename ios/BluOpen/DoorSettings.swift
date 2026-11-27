import Foundation
import Security

struct DoorSettings: Codable, Equatable {
    var peripheralID = ""
    var name = ""
    var unitID = ""
    var keyType = ""
    var frameType = "41"
    var notifyUUID = "FB83"

    static func load() -> DoorSettings {
        guard let data = UserDefaults.standard.data(forKey: "door.settings"),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }

    func save() throws {
        UserDefaults.standard.set(try JSONEncoder().encode(self), forKey: "door.settings")
    }

    func makePacket(did: String) throws -> Data {
        guard UUID(uuidString: peripheralID) != nil else {
            throw DoorError.message("请先扫描并选择目标门禁")
        }
        guard let unit = Int32(unitID), let key = UInt8(keyType, radix: 16),
              let frame = UInt8(frameType, radix: 16) else {
            throw DoorError.message("请填写有效的单元 ID、密钥索引和帧类型（十六进制）")
        }
        return try DoorProtocol.packet(keyType: key, frameType: frame, unitID: unit, did: did)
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
