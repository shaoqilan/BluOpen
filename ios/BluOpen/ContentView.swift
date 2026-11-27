import SwiftUI

@MainActor
struct ContentView: View {
    @StateObject private var controller = BluetoothDoorController.shared
    @State private var showSettings = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    VStack(spacing: 12) {
                        Text(controller.settings.name.isEmpty ? "选择你的门禁，轻触即可开门" : controller.settings.name)
                            .font(.subheadline).foregroundStyle(.secondary)
                        Button {
                            Task {
                                do { try await controller.openDoor() }
                                catch { controller.log(error.localizedDescription); errorMessage = error.localizedDescription }
                            }
                        } label: {
                            VStack(spacing: 16) {
                                if controller.isOpening { ProgressView().tint(.white).scaleEffect(1.6) }
                                else { Image(systemName: "door.left.hand.open").font(.system(size: 48)) }
                                Text(controller.isOpening ? "正在开门…" : "一键开门").font(.title2.bold())
                            }
                            .frame(width: 208, height: 208)
                            .foregroundStyle(.white)
                            .background(controller.isOpening ? Color.gray : Color.accentColor, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(controller.isOpening)
                        Text(controller.status).font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).accessibilityIdentifier("doorStatus")
                    }.padding(.vertical, 16)

                    Button {
                        controller.toggleScan()
                    } label: {
                        Label(controller.isScanning ? "停止扫描" : "扫描周围蓝牙设备", systemImage: controller.isScanning ? "stop.circle" : "dot.radiowaves.left.and.right")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered).disabled(controller.isOpening)

                    if !controller.devices.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("扫描结果 · 点击选择门禁").font(.headline)
                            ForEach(controller.devices) { device in
                                Button {
                                    do { try controller.select(device); showSettings = true }
                                    catch { errorMessage = error.localizedDescription }
                                } label: {
                                    HStack(alignment: .top) {
                                        Image(systemName: device.candidate ? "door.left.hand.closed" : "antenna.radiowaves.left.and.right")
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(device.name).font(.subheadline.bold())
                                            Text(device.candidate ? "疑似门禁 · \(device.rssi) dBm" : "BLE 设备 · \(device.rssi) dBm")
                                                .font(.caption).foregroundStyle(.secondary)
                                            Text(device.id.uuidString).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                                            if let ad = device.advertisement {
                                                Text("类型 \(String(format: "%02X", ad.frameType)) · 单元 \(ad.unitID.map(String.init) ?? "未知")")
                                                    .font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer(minLength: 0)
                                        if controller.settings.peripheralID == device.id.uuidString {
                                            Image(systemName: "checkmark.circle.fill")
                                        }
                                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.plain).background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                                .disabled(controller.isOpening)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("运行日志").font(.headline)
                            Spacer()
                            Button("清空") { controller.clearLogs() }.font(.caption)
                        }
                        if controller.logs.isEmpty {
                            Text("扫描、连接及开门结果将显示在这里")
                                .font(.footnote).foregroundStyle(.secondary).padding(.vertical, 16)
                        }
                        ForEach(controller.logs.reversed()) { entry in
                            HStack(alignment: .top, spacing: 8) {
                                Text(entry.date, format: .dateTime.hour().minute().second()).foregroundStyle(.secondary)
                                Text(entry.message).frame(maxWidth: .infinity, alignment: .leading)
                            }.font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        }
                    }.padding(16).background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                }.padding(20)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("BluOpen")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("门禁设置").disabled(controller.isOpening)
                }
            }
            .sheet(isPresented: $showSettings) { DoorSettingsView(controller: controller) }
            .alert("开门提示", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("知道了", role: .cancel) { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
        }
    }
}

@MainActor
struct DoorSettingsView: View {
    @ObservedObject var controller: BluetoothDoorController
    @Environment(\.dismiss) private var dismiss
    @State private var draft = DoorSettings()
    @State private var did = ""
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("目标设备") {
                    Text(draft.name.isEmpty ? "请返回首页扫描并选择门禁" : draft.name)
                    if !draft.peripheralID.isEmpty {
                        Text(draft.peripheralID).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                Section {
                    SecureField("DID（8 个 UTF-8 字节）", text: $did)
                    TextField("单元 ID（十进制 Int32）", text: $draft.unitID)
                    TextField("密钥索引 KeyType（如 01）", text: $draft.keyType)
                    TextField("帧类型 FrameType（如 41）", text: $draft.frameType)
                    Picker("通知特征值", selection: $draft.notifyUUID) {
                        Text("FB83 · 原 App").tag("FB83")
                        Text("FB81 · 参考程序").tag("FB81")
                    }
                } header: { Text("开门参数") } footer: {
                    Text("广播可解析时自动填写单元 ID、密钥索引和帧类型；请核对。DID 使用你已有的授权值，并保存在本机钥匙串。")
                }
                .textInputAutocapitalization(.never).autocorrectionDisabled()

                Section("快捷指令与自动化") {
                    Text("保存后，在系统“快捷指令”中搜索 BluOpen 的“一键开门”动作，可添加至个人自动化、Siri 或操作按钮。")
                    Text("当前动作会打开 App 完成扫描和连接；请先解锁 iPhone。首次使用需要在 App 内允许蓝牙权限。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let errorMessage { Section { Text(errorMessage).foregroundStyle(.red) } }
            }
            .navigationTitle("门禁设置").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do {
                            guard !controller.isOpening else { throw DoorError.message("请等待本次开门结束") }
                            _ = try draft.makePacket(did: did)
                            try CredentialStore.save(did)
                            try draft.save()
                            controller.settings = draft
                            controller.log("门禁设置已保存")
                            dismiss()
                        } catch { errorMessage = error.localizedDescription }
                    }
                }
            }
            .onAppear {
                draft = controller.settings
                do { did = try CredentialStore.read() }
                catch { errorMessage = error.localizedDescription }
            }
        }
    }
}
