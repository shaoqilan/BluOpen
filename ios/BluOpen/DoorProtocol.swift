import Foundation
import CommonCrypto

enum DoorError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

/// 对照原 App 的 operate/h.java、b/e.java 和 lib/b/i.java。
enum DoorProtocol {
    static func key(type: UInt8) -> [UInt8] {
        let start = min(Int(type), 240)
        return (start..<(start + 16)).map { value in
            var a = value
            var x = 7
            var result = 0
            while a != 0 {
                if a & 1 != 0 { result ^= x }
                x = (x << 1) ^ (x & 0x80 != 0 ? 0x11B : 0)
                a >>= 1
            }
            return UInt8(result & 0xFF)
        }
    }

    static func packet(keyType: UInt8, frameType: UInt8, unitID: Int32, did: String) throws -> Data {
        let identity = Array(did.utf8)
        guard identity.count == 8 else {
            throw DoorError.message("DID 必须正好为 8 个 UTF-8 字节，请使用已有授权数据")
        }
        let number = UInt32(bitPattern: unitID)
        let plain = (0..<4).map { UInt8(truncatingIfNeeded: number >> ($0 * 8)) }
            + identity + [UInt8](repeating: 0, count: 4)
        let derived = key(type: keyType)
        var encrypted = [UInt8](repeating: 0, count: 16)
        var written = 0
        let status = derived.withUnsafeBytes { keyBytes in
            plain.withUnsafeBytes { plainBytes in
                encrypted.withUnsafeMutableBytes { output in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode), keyBytes.baseAddress, 16, nil,
                            plainBytes.baseAddress, 16, output.baseAddress, 16, &written)
                }
            }
        }
        guard status == kCCSuccess, written == 16 else {
            throw DoorError.message("开门指令加密失败：\(status)")
        }
        return Data([0xAA, frameType] + encrypted + [0, 0])
    }
}
