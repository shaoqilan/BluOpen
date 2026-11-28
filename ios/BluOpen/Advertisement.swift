import Foundation

struct ScanDevice: Identifiable {
    let id: UUID
    var name: String
    var rssi: Int
    var candidate: Bool
    var advertisement: DoorAdvertisement?
}

/// 等待队列按最新 RSSI 选取下一台设备；发现第一台时无需等待其他设备。
struct DoorOpenQueue {
    private var waiting: [UUID: ScanDevice] = [:]
    private var attempted: Set<UUID> = []

    mutating func update(_ device: ScanDevice) {
        guard !attempted.contains(device.id), device.advertisement?.canOpen == true else { return }
        waiting[device.id] = device
    }

    mutating func next() -> ScanDevice? {
        let ordered = waiting.values.sorted { left, right in
            // CoreBluetooth 用 127 表示 RSSI 不可用，不能排在真实信号之前。
            let leftSignal = left.rssi == 127 ? Int.min : left.rssi
            let rightSignal = right.rssi == 127 ? Int.min : right.rssi
            if leftSignal != rightSignal { return leftSignal > rightSignal }
            return left.id.uuidString < right.id.uuidString
        }
        guard let device = ordered.first else { return nil }
        waiting.removeValue(forKey: device.id)
        attempted.insert(device.id)
        return device
    }
}

struct DoorAdvertisement: Equatable {
    let frameType: UInt8
    let keyType: UInt8?
    let unitID: Int32?
    let deviceNumber: UInt16?

    var canOpen: Bool {
        return keyType != nil && unitID != nil && [0x41, 0x42, 0x45].contains(frameType)
    }

    func makePacket(did: String) throws -> Data {
        guard canOpen, let keyType, let unitID else {
            throw DoorError.message("门禁广播缺少开门参数，已跳过")
        }
        return try DoorProtocol.packet(keyType: keyType, frameType: frameType, unitID: unitID, did: did)
    }

    /// CoreBluetooth 不提供 Android 原始 AD 包；传入重建的 [0x21 + UUID小端字节 + service data]。
    static func parse(_ block: [UInt8]) -> Self? {
        guard block.count >= 3, block.first == 0x21, let type = block.last,
              [0x41, 0x42, 0x43, 0x45].contains(type) else { return nil }
        if type == 0x43 { return Self(frameType: type, keyType: nil, unitID: nil, deviceNumber: nil) }
        let n = block.count
        let minimum = type == 0x42 ? 12 : 10
        guard n >= minimum else { return nil }
        let unit = (0..<4).reduce(UInt32(0)) { $0 | UInt32(block[n - 6 + $1]) << ($1 * 8) }
        let device: UInt16
        let key: UInt8
        if type == 0x42 {
            device = UInt16(block[n - 9]) | UInt16(block[n - 8]) << 8
            key = block[n - 11]
        } else {
            device = UInt16(block[n - 8])
            key = block[n - 9]
        }
        return Self(frameType: type, keyType: key, unitID: Int32(bitPattern: unit), deviceNumber: device)
    }
}
