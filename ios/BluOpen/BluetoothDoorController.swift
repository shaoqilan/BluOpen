import Foundation
import CoreBluetooth
import Combine

struct DoorLog: Identifiable {
    let id = UUID()
    let date = Date()
    let message: String
}

/// 所有回调在主队列执行；扫描持续进行，开门事务按队列串行执行。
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
    private var targetName = ""
    private var retiring: Set<UUID> = []
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var continuation: CheckedContinuation<String, Error>?
    private var deadline: Task<Void, Never>?
    private var timeoutID: UUID?
    private var scanDeadline: Task<Void, Never>?
    private var packet: Data?
    private var operationID: UUID?
    private var operationDID = ""
    private var operationNotifyID = CBUUID(string: "FB83")
    private var queue = DoorOpenQueue()
    private var total = 0
    private var confirmed = 0
    private var scanFinished = false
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

    func toggleScan() {
        guard !isOpening else { return }
        if isScanning { stopScan(); return }
        devices.removeAll()
        peripherals.removeAll()
        isScanning = true
        status = "正在扫描周围设备"
        switch central.state {
        case .poweredOn: startDiagnosticScan()
        case .unknown, .resetting: log("等待蓝牙初始化")
        default: isScanning = false; reportBluetoothState()
        }
    }

    private func stopScan() {
        central.stopScan()
        scanDeadline?.cancel()
        scanDeadline = nil
        isScanning = false
        if !isOpening { status = "扫描已停止，共 \(devices.count) 个设备" }
    }

    private func startDiagnosticScan() {
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        log("开始测试扫描（15 秒），不会发送开门指令")
        scanDeadline?.cancel()
        scanDeadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
            self?.stopScan()
        }
    }

    /// 第一台门禁立即执行；其余设备按等待队列中的最新信号强度依次处理。
    func openDoor() async throws -> String {
        guard !Task.isCancelled else { throw CancellationError() }
        guard !isOpening, retiring.isEmpty else { throw DoorError.message("蓝牙操作尚未结束，请稍后重试") }
        let did = try CredentialStore.read()
        guard did.utf8.count == 8 else { throw DoorError.message("请在设置中填写 8 个 UTF-8 字节的 DID") }
        try settings.validate()
        stopScan()
        devices.removeAll()
        peripherals.removeAll()
        queue = DoorOpenQueue()
        total = 0
        confirmed = 0
        scanFinished = false
        operationDID = did
        operationNotifyID = CBUUID(string: settings.notifyUUID)
        isOpening = true
        let requestID = UUID()
        operationID = requestID
        phase = .waitingForBluetooth
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (pending: CheckedContinuation<String, Error>) in
                continuation = pending
                if Task.isCancelled { finishBatch(.failure(CancellationError())); return }
                armTimeout(seconds: 10) { [weak self] in
                    self?.finishBatch(.failure(DoorError.message("蓝牙初始化超时，请稍后重试")))
                }
                if central.state == .poweredOn { startOpeningScan() }
                else if central.state != .unknown && central.state != .resetting {
                    finishBatch(.failure(DoorError.message(bluetoothStateMessage)))
                }
            }
        }, onCancel: {
            Task { @MainActor in
                guard self.operationID == requestID else { return }
                self.finishBatch(.failure(CancellationError()))
            }
        })
    }

    private func startOpeningScan() {
        guard phase == .waitingForBluetooth else { return }
        cancelTimeout()
        phase = .searching
        isScanning = true
        status = "正在扫描门禁，发现后立即开门"
        log("开始自动扫描（8 秒），首台立即执行，其余按信号强度排队")
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        scanDeadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
            guard let self, self.isOpening else { return }
            self.stopScan()
            self.scanFinished = true
            self.log("自动扫描结束，继续处理已发现的门禁队列")
            self.processNext()
        }
    }

    private func processNext() {
        guard isOpening, target == nil else { return }
        while let device = queue.next() {
            total += 1
            guard let peripheral = peripherals[device.id], let advertisement = device.advertisement else {
                log("跳过无法连接的门禁：\(device.name)")
                continue
            }
            do { packet = try advertisement.makePacket(did: operationDID) }
            catch { log("跳过门禁：\(device.name)，\(error.localizedDescription)"); continue }
            target = peripheral
            targetName = device.name
            peripheral.delegate = self
            phase = .connecting
            status = "正在处理第 \(total) 台：\(device.name)"
            log("第 \(total) 台：\(device.name)，RSSI \(device.rssi)，开始连接")
            armTimeout(seconds: 20) { [weak self] in
                self?.finishTarget(.failure(DoorError.message("连接或服务发现超时")))
            }
            // 保持扫描，让后续发现的设备加入队列；不等待收集窗口。
            if peripheral.state == .connected { discover(peripheral) }
            else { central.connect(peripheral) }
            return
        }
        phase = .searching
        if !scanFinished { status = "继续扫描其他门禁，已确认 \(confirmed) 台"; return }
        if total == 0 {
            finishBatch(.failure(DoorError.message("未扫描到参数完整的兼容门禁；请靠近门禁后重试")))
        } else if confirmed == 0 {
            finishBatch(.failure(DoorError.message("已尝试 \(total) 台门禁，均未收到开门确认；请查看日志")))
        } else {
            finishBatch(.success("已处理 \(total) 台门禁，\(confirmed) 台确认开门，\(total - confirmed) 台未确认"))
        }
    }

    private func discover(_ peripheral: CBPeripheral) {
        phase = .discovering
        peripheral.discoverServices([Self.serviceID])
    }

    private func cancelTimeout() {
        deadline?.cancel()
        deadline = nil
        timeoutID = nil
    }

    private func armTimeout(seconds: UInt64, action: @escaping @MainActor () -> Void) {
        cancelTimeout()
        let id = UUID()
        timeoutID = id
        deadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
            guard self?.timeoutID == id else { return }
            action()
        }
    }

    private func releaseTarget() {
        cancelTimeout()
        let previous = target
        target = nil
        previous?.delegate = nil
        if let peripheral = previous, peripheral.state != .disconnected {
            retiring.insert(peripheral.identifier)
            central.cancelPeripheralConnection(peripheral)
        }
        writeCharacteristic = nil
        notifyCharacteristic = nil
        packet = nil
    }

    private func finishTarget(_ result: Result<Void, Error>) {
        guard isOpening, target != nil else { return }
        switch result {
        case .success:
            confirmed += 1
            log("\(targetName)：收到 AOPEN OK，门禁已确认指令")
        case .failure(let error):
            log("\(targetName)：\(error.localizedDescription)，继续下一台")
        }
        releaseTarget()
        processNext()
    }

    private func finishBatch(_ result: Result<String, Error>) {
        guard let pending = continuation else { return }
        continuation = nil
        stopScan()
        releaseTarget()
        phase = .idle
        operationID = nil
        operationDID = ""
        queue = DoorOpenQueue()
        isOpening = false
        switch result {
        case .success(let summary): status = summary; log(summary)
        case .failure(let error): status = error.localizedDescription; log("开门结束：\(status)")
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

    private func reportBluetoothState() { status = bluetoothStateMessage; log(status) }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            if isOpening { startOpeningScan() }
            else if isScanning { startDiagnosticScan() }
            else { status = "蓝牙已就绪" }
        } else if central.state != .unknown {
            // 蓝牙重置时同样中止本轮，防止使用失效的外设或排队事务。
            if isOpening { finishBatch(.failure(DoorError.message(bluetoothStateMessage))) }
            else { stopScan(); reportBluetoothState() }
            retiring.removeAll()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard isScanning else { return }
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? "未命名设备"
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]
        let parsed = serviceData.compactMap { uuid, payload -> DoorAdvertisement? in
            guard uuid.data.count == 16 else { return nil }
            return DoorAdvertisement.parse([0x21] + Array(uuid.data.reversed()) + Array(payload))
        }.sorted { $0.canOpen && !$1.canOpen }.first
        let candidate = parsed != nil || services.contains(Self.serviceID) || name.localizedCaseInsensitiveContains("Oeasy")
        peripherals[peripheral.identifier] = peripheral
        let previous = devices.first(where: { $0.id == peripheral.identifier })
        // 扫描响应可能不携带 Service Data，保留本轮此前已解析出的完整参数。
        let advertisement = parsed?.canOpen == true ? parsed : (previous?.advertisement ?? parsed)
        let device = ScanDevice(id: peripheral.identifier, name: name, rssi: RSSI.intValue,
                                candidate: candidate || previous?.candidate == true, advertisement: advertisement)
        if let index = devices.firstIndex(where: { $0.id == device.id }) { devices[index] = device }
        else {
            devices.append(device)
            log("发现\(device.candidate ? "疑似门禁" : " BLE 设备")：\(name)，RSSI \(RSSI)")
            if isOpening, device.candidate, advertisement?.canOpen != true {
                log("\(name)：广播参数不完整，暂不发送指令")
            }
        }
        devices.sort {
            if $0.candidate != $1.candidate { return $0.candidate }
            let left = $0.rssi == 127 ? Int.min : $0.rssi
            let right = $1.rssi == 127 ? Int.min : $1.rssi
            return left > right
        }
        if isOpening {
            queue.update(device)
            processNext()
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === target, phase == .connecting else { return }
        log("\(targetName)：连接成功，发现 FB80 服务")
        discover(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        retiring.remove(peripheral.identifier)
        guard peripheral === target else { return }
        finishTarget(.failure(error ?? DoorError.message("无法连接门禁")))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        retiring.remove(peripheral.identifier)
        guard peripheral === target else { return }
        finishTarget(.failure(error ?? DoorError.message("门禁在确认开门前断开连接")))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === target, phase == .discovering else { return }
        if let error { finishTarget(.failure(error)); return }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceID }) else {
            finishTarget(.failure(DoorError.message("设备没有 FB80 门禁服务"))); return
        }
        peripheral.discoverCharacteristics([Self.writeID, operationNotifyID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === target, phase == .discovering else { return }
        if let error { finishTarget(.failure(error)); return }
        let chars = service.characteristics ?? []
        guard let writer = chars.first(where: { $0.uuid == Self.writeID }),
              writer.properties.contains(.writeWithoutResponse),
              let notifier = chars.first(where: { $0.uuid == operationNotifyID }),
              notifier.properties.contains(.notify) || notifier.properties.contains(.indicate) else {
            finishTarget(.failure(DoorError.message("写入或通知特征不支持，请核对通知设置"))); return
        }
        writeCharacteristic = writer
        notifyCharacteristic = notifier
        phase = .subscribing
        log("\(targetName)：订阅 \(operationNotifyID.uuidString)，订阅成功后立即发送")
        peripheral.setNotifyValue(true, for: notifier)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === target, characteristic === notifyCharacteristic, phase == .subscribing else { return }
        if let error { finishTarget(.failure(error)); return }
        guard characteristic.isNotifying else {
            finishTarget(.failure(DoorError.message("通知订阅失败，未发送开门指令"))); return
        }
        phase = .readyToWrite
        sendIfReady(peripheral)
    }

    private func sendIfReady(_ peripheral: CBPeripheral) {
        guard phase == .readyToWrite, let writer = writeCharacteristic, let packet else { return }
        guard peripheral.canSendWriteWithoutResponse else { return }
        guard peripheral.maximumWriteValueLength(for: .withoutResponse) >= packet.count else {
            finishTarget(.failure(DoorError.message("门禁不支持 20 字节写入"))); return
        }
        phase = .awaitingReply
        status = "第 \(total) 台已发送，等待门禁确认"
        armTimeout(seconds: 4) { [weak self] in
            self?.finishTarget(.failure(DoorError.message("未收到确认，指令可能已执行，请现场确认")))
        }
        peripheral.writeValue(packet, for: writer, type: .withoutResponse)
        log("\(targetName)：已发送 20 字节指令，等待 AOPEN OK")
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard peripheral === target else { return }
        sendIfReady(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === target, characteristic === notifyCharacteristic, phase == .awaitingReply else { return }
        if let error { finishTarget(.failure(error)); return }
        if characteristic.value == Data("AOPEN OK".utf8) { finishTarget(.success(())) }
        else { finishTarget(.failure(DoorError.message("收到非成功回包，门禁未确认开门"))) }
    }
}
