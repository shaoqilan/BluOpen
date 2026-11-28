import AppIntents

struct OpenDoorIntent: AppIntent {
    static var title: LocalizedStringResource = "一键开门"
    static var description = IntentDescription("自动扫描附近门禁，首台立即开门，其余按信号强度依次执行。")
    // 面向 iOS 16+ 的兼容入口；前台执行也支持未广播服务 UUID 的旧门禁。
    static var openAppWhenRun: Bool = true
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            let summary = try await BluetoothDoorController.shared.openDoor()
            return .result(dialog: IntentDialog(stringLiteral: summary))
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
