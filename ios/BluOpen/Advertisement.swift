import Foundation

struct DoorAdvertisement: Equatable {
    let frameType: UInt8
    let keyType: UInt8?
    let unitID: Int32?
    let deviceNumber: UInt16?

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
