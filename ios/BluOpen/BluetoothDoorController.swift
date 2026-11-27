import Foundation
import CoreBluetooth
import Combine

struct ScanDevice: Identifiable {
    let id: UUID
    var name: String
    var rssi: Int
    var candidate: Bool
    var advertisement: DoorAdvertisement?
}

struct DoorLog: Identifiable {
    let id = UUID()
    let date = Date()
    let message: String
}

/// 所有状态和 CoreBluetooth 回调都在主队列处理，一次只允许一个开门事务。
@MainActor
final class BluetoothDoorController: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let shared = BluetoothDoorController()
    static let serviceID = CBUUID(string: "FB80")
    private static let writeID = CBUUID(string: "FB83")

    @Published private(set) var devices: [ScanDevice] = []
    @Published private(set) var logs: [DoorLog] = []
    @Published private(set) var isScanning = false
    @Published private(set) var isOpening = false
    @Published private(set) var status = "准备就绪"
    @Published var settings = DoorSettings.load()

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var target: CBPeripheral?
    private var retiring: Set<UUID> = []
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var continuation: CheckedContinuation<Void, Error>?
    private var deadline: Task<Void, Never>?
    private var scanDeadline: Task<Void, Never>?
    private var packet: Data?
    private var operationSettings: DoorSettings?
    private var operationID: UUID?
    private enum Phase { case idle, waitingForBluetooth, searching, connecting, discovering, subscribing, readyToWrite, awaitingReply }
    private var phase = Phase.idle

    private override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func log(_ message: String) {
        logs.append(DoorLog(message: message))
        if logs.count > 300 { logs.removeFirst(logs.count - 300) }
    }

    func clearLogs() { logs.removeAll() }

    func select(_ device: ScanDevice) throws {
        guard !isOpening else { throw DoorError.message("请等待本次开门结束") }
        var updated = settings
        updated.peripheralID = device.id.uuidString
        updated.name = device.name
        // 换设备时清除旧广播参数，避免把上一个门禁的编号带到新目标。
        updated.unitID = device.advertisement?.unitID.map(String.init) ?? ""
        updated.keyType = device.advertisement?.keyType.map { String(format: "%02X", $0) } ?? ""
        updated.frameType = device.advertisement.map { String(format: "%02X", $0.frameType) } ?? "41"
        try updated.save()
        settings = updated
        log("已选择目标：\(device.name)，请在设置中核对授权参数")
    }

    func toggleScan() {
        guard !isOpening else { return }
        if isScanning { stopScan(); return }
        devices.removeAll()
        isScanning = true
        status = "正在扫描周围设备"
        switch central.state {
        case .poweredOn: startDiagnosticScan()
        case .unknown, .resetting: log("等待蓝牙初始化")
        default: isScanning = false; reportBluetoothState()
        }
    }

    func stopScan() {
        central.stopScan()
        scanDeadline?.cancel()
        scanDeadline = nil
        isScanning = false
        if !isOpening { status = "扫描已停止，共 \(devices.count) 个设备" }
    }

    private func startDiagnosticScan() {
        // 测试扫描不过滤服务，以便看到没有广播 FB80 的门禁及其他 BLE 设备。
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        log("开始扫描（15 秒），列表中的“疑似门禁”仅为广播特征匹配")
        scanDeadline?.cancel()
        scanDeadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
            self?.stopScan()
        }
    }

    func openDoor() async throws {
        guard !Task.isCancelled else { throw CancellationError() }
        guard !isOpening, retiring.isEmpty else { throw DoorError.message("蓝牙操作尚未结束，请稍后重试") }
        let config = settings
        let bytes = try config.makePacket(did: CredentialStore.read())
        stopScan()
        isOpening = true
        let requestID = UUID()
        operationID = requestID
        packet = bytes
        operationSettings = config
        phase = .waitingForBluetooth
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (pending: CheckedContinuation<Void, Error>) in
                continuation = pending
                if Task.isCancelled { finish(.failure(CancellationError())); return }
                log("开始开门：\(config.name)")
                armTimeout(seconds: 20, message: "连接或服务发现超时，请靠近门禁后重试")
                if central.state == .poweredOn { findTarget() }
                else if central.state != .unknown && central.state != .resetting {
                    finish(.failure(DoorError.message(bluetoothStateMessage)))
                }
            }
        }, onCancel: {
            Task { @MainActor in
                guard self.operationID == requestID else { return }
                self.finish(.failure(CancellationError()))
            }
        })
    }

    private func findTarget() {
        guard phase == .waitingForBluetooth, let rawID = operationSettings?.peripheralID,
              let id = UUID(uuidString: rawID) else { return }
        if let peripheral = central.retrievePeripherals(withIdentifiers: [id]).first {
            connect(peripheral)
        } else {
            phase = .searching
            status = "正在寻找目标门禁"
            central.scanForPeripherals(withServices: nil)
        }
    }

    private func connect(_ peripheral: CBPeripheral) {
        central.stopScan()
        target = peripheral
        peripheral.delegate = self
        phase = .connecting
        status = "正在连接门禁"
        log("连接目标设备")
        if peripheral.state == .connected { discover(peripheral) }
        else { central.connect(peripheral) }
    }

    private func discover(_ peripheral: CBPeripheral) {
        phase = .discovering
        status = "正在发现门禁服务"
        peripheral.discoverServices([Self.serviceID])
    }

    private func armTimeout(seconds: UInt64, message: String) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
            self?.finish(.failure(DoorError.message(message)))
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let pending = continuation else { return }
        continuation = nil
        deadline?.cancel()
        deadline = nil
        central.stopScan()
        let oldTarget = target
        target = nil
        oldTarget?.delegate = nil
        if let peripheral = oldTarget, peripheral.state != .disconnected {
            retiring.insert(peripheral.identifier)
            central.cancelPeripheralConnection(peripheral)
        }
        phase = .idle
        packet = nil
        operationSettings = nil
        operationID = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        isOpening = false
        switch result {
        case .success: status = "门禁已确认开门"; log("收到 AOPEN OK：门禁已确认指令")
        case .failure(let error): status = error.localizedDescription; log("开门结束：\(error.localizedDescription)")
        }
        pending.resume(with: result)
    }

    private var bluetoothStateMessage: String {
        switch central.state {
        case .poweredOff: return "请打开系统蓝牙"
        case .unauthorized: return "蓝牙权限未授权，请前往系统设置允许 BluOpen 使用蓝牙"
        case .unsupported: return "当前设备不支持 BLE，请使用 iPhone 真机"
        default: return "蓝牙尚未就绪，请稍后重试"
        }
    }

    private func reportBluetoothState() {
        status = bluetoothStateMessage
        log(status)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            if isOpening { findTarget() }
            else if isScanning { startDiagnosticScan() }
            else { status = "蓝牙已就绪" }
        } else if central.state != .unknown && central.state != .resetting {
            if isOpening { finish(.failure(DoorError.message(bluetoothStateMessage))) }
            else { stopScan(); reportBluetoothState() }
            retiring.removeAll()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? "未命名设备"
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]
        let parsed = serviceData.compactMap { uuid, payload -> DoorAdvertisement? in
            // AD 类型 0x21 为 128 位 Service Data；短 UUID 数据不套用该布局。
            guard uuid.data.count == 16 else { return nil }
            return DoorAdvertisement.parse([0x21] + Array(uuid.data.reversed()) + Array(payload))
        }.first
        let candidate = parsed != nil || services.contains(Self.serviceID) || name.localizedCaseInsensitiveContains("Oeasy")
        peripherals[peripheral.identifier] = peripheral
        if isScanning {
            let device = ScanDevice(id: peripheral.identifier, name: name, rssi: RSSI.intValue,
                                    candidate: candidate, advertisement: parsed)
            if let index = devices.firstIndex(where: { $0.id == device.id }) { devices[index] = device }
            else {
                devices.append(device)
                log("发现\(candidate ? "疑似门禁" : " BLE 设备")：\(name)，RSSI \(RSSI)")
            }
            devices.sort { $0.candidate != $1.candidate ? $0.candidate : $0.rssi > $1.rssi }
        }
        if phase == .searching, peripheral.identifier.uuidString == operationSettings?.peripheralID {
            connect(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === target, phase == .connecting else { return }
        log("连接成功，发现 FB80 服务")
        discover(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        retiring.remove(peripheral.identifier)
        guard peripheral === target else { return }
        finish(.failure(error ?? DoorError.message("无法连接目标门禁")))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        retiring.remove(peripheral.identifier)
        guard peripheral === target else { return }
        finish(.failure(error ?? DoorError.message("门禁在确认开门前断开连接")))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === target, phase == .discovering else { return }
        if let error { finish(.failure(error)); return }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceID }) else {
            finish(.failure(DoorError.message("目标没有 FB80 门禁服务"))); return
        }
        peripheral.discoverCharacteristics([Self.writeID, CBUUID(string: "FB81")], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === target, phase == .discovering else { return }
        if let error { finish(.failure(error)); return }
        let chars = service.characteristics ?? []
        let notifyID = CBUUID(string: operationSettings?.notifyUUID ?? "FB83")
        guard let writer = chars.first(where: { $0.uuid == Self.writeID }),
              writer.properties.contains(.writeWithoutResponse),
              let notifier = chars.first(where: { $0.uuid == notifyID }),
              notifier.properties.contains(.notify) || notifier.properties.contains(.indicate) else {
            finish(.failure(DoorError.message("写入或通知特征不支持；请检查 FB83 / FB81 通知配置"))); return
        }
        writeCharacteristic = writer
        notifyCharacteristic = notifier
        phase = .subscribing
        status = "正在订阅门禁回包"
        log("订阅 \(notifyID.uuidString)，等待订阅成功后发送")
        peripheral.setNotifyValue(true, for: notifier)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === target, characteristic === notifyCharacteristic, phase == .subscribing else { return }
        if let error { finish(.failure(error)); return }
        guard characteristic.isNotifying else {
            finish(.failure(DoorError.message("通知订阅失败，未发送开门指令"))); return
        }
        phase = .readyToWrite
        sendIfReady(peripheral)
    }

    private func sendIfReady(_ peripheral: CBPeripheral) {
        guard phase == .readyToWrite, let writer = writeCharacteristic, let packet else { return }
        guard peripheral.canSendWriteWithoutResponse else { return }
        guard peripheral.maximumWriteValueLength(for: .withoutResponse) >= packet.count else {
            finish(.failure(DoorError.message("门禁不支持 20 字节写入"))); return
        }
        phase = .awaitingReply
        status = "指令已发送，等待门禁确认"
        armTimeout(seconds: 4, message: "未收到开门确认；指令可能已执行，请现场确认后再操作")
        peripheral.writeValue(packet, for: writer, type: .withoutResponse)
        log("已发送 20 字节开门指令，等待 AOPEN OK")
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard peripheral === target else { return }
        sendIfReady(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === target, characteristic === notifyCharacteristic, phase == .awaitingReply else { return }
        if let error { finish(.failure(error)); return }
        if characteristic.value == Data("AOPEN OK".utf8) { finish(.success(())) }
        else { finish(.failure(DoorError.message("收到非成功回包，门禁未确认开门"))) }
    }
}
