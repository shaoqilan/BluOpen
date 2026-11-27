import AppIntents

struct OpenDoorIntent: AppIntent {
    static var title: LocalizedStringResource = "一键开门"
    static var description = IntentDescription("连接已配置的蓝牙门禁，并等待开门确认。")
    // 面向 iOS 16+ 的兼容入口；前台执行也支持未广播服务 UUID 的旧门禁。
    static var openAppWhenRun: Bool = true
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            try await BluetoothDoorController.shared.openDoor()
            return .result(dialog: "门禁已确认开门")
        } catch {
            BluetoothDoorController.shared.log("快捷指令：\(error.localizedDescription)")
            throw error
        }
    }
}

struct BluOpenShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenDoorIntent(), phrases: ["使用\(.applicationName)开门"],
                    shortTitle: "一键开门", systemImageName: "door.left.hand.open")
    }
}
