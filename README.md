# BluOpen

面向 iPhone 的蓝牙一键开门 App，最低 iOS 16。首页提供一键开门、蓝牙测试扫描和运行日志，右上角只配置明文显示的 DID 和通知特征值。

## 打开与运行

在 Mac 的 Xcode 16 或更新版本中打开 `ios/BluOpen.xcodeproj`，选择 BluOpen target，在 Signing & Capabilities 中选择开发团队并改为自己的 Bundle Identifier，连接 iPhone 后运行。扫描和开门需要真机，首次运行允许蓝牙权限。

1. 在设置中填入已有授权 DID，选择通知特征值（默认 FB83，需要时切换 FB81）。DID 明文显示，仍保存在本机钥匙串。
2. 靠近门禁，点击一键开门。App 自动扫描，发现第一台广播参数完整的门禁后立即连接，订阅通知成功就发送开门指令，不等待收集窗口。
3. 扫描持续 8 秒；执行期间发现的其他门禁加入等待队列，每次选择队列中最新 RSSI 最强的设备。尚未发现的设备无法参与此前排序；同一设备本轮只处理一次。成功或失败均继续处理后续门禁。
4. 扫描结束后继续处理已排队的设备，日志显示每台连接、发送和确认结果，最终汇总已处理、确认及未确认数量。
5. 首页的独立扫描按钮仅用于测试，扫描持续 15 秒，不发送开门指令，也不需要选择目标设备。

| 参数 | 说明 |
| --- | --- |
| DID | 唯一需要输入的授权身份值，严格要求 8 个 UTF-8 字节；设置中明文显示，保存在本机钥匙串 |
| 单元 ID | 每台门禁从广播自动解析为 Int32，使用原 App `c/a/a.e()` 的 UnitId，非门禁设备序号 |
| KeyType | 每台门禁从广播自动解析，原 App `f16835a`，用于 AES 密钥索引 |
| FrameType | 每台门禁从广播自动解析，原 App `f16836b`；支持参数完整的 A/B/E 类型自动开门 |
| 通知特征 | 默认 FB83，与原 App 一致；参考 C# 程序使用 FB81，可手动切换 |

## 快捷指令与个人自动化

在 App 配置并成功测试后，打开 iOS“快捷指令”，新建快捷指令，搜索 BluOpen，添加“一键开门”动作。可将这个动作添加到个人自动化，或绑定支持机型的操作按钮；支持 Siri 短语“使用 BluOpen 开门”。

当前 Intent 会打开 App，在前台完成 BLE 操作，要求本机解锁。自动化是否立即运行还取决于触发器及系统设置；本工程不承诺锁屏下静默开门。前台扫描可兼容没有广播 FB80 服务 UUID 的旧设备。未启用后台常驻扫描或后台自动开门。

实现使用 [App Intents](https://developer.apple.com/documentation/appintents/appintent)、[本机解锁策略](https://developer.apple.com/documentation/appintents/intentauthenticationpolicy/requireslocaldeviceauthentication) 和 [CoreBluetooth 广播 Service Data](https://developer.apple.com/documentation/corebluetooth/cbadvertisementdataservicedatakey)。

## 协议依据与实现边界

协议参考“1号社区”原 App 和相关示例代码，没有包含住户资料或真实凭据。

- `app/src/main/java/com/oecommunity/accesscontrol/strategy/operate/h.java`：先订阅通知再发送，严格匹配 ASCII `AOPEN OK`；原始明文为单元 ID 小端 4 字节 + DID 8 字节 + 4 字节零。
- `app/src/main/java/com/oecommunity/accesscontrol/c/a/a.java`：确认 `e()` 返回 UnitId，`f16835a` 为密钥索引，`f16836b` 为帧类型。参考 C# 代码把密钥索引和帧类型合并，不适用于所有广播。
- `app/src/main/java/com/oecommunity/accesscontrol/b/e.java`：20 字节帧以及 A/B/C/E 广播解析；本工程 iOS 帧头使用 AA。
- `app/src/main/java/com/oecommunity/lib/b/i.java`：索引截顶 240，从原 App 固定 256 字节表取 16 字节密钥，AES-128/ECB/NoPadding。已解析表内引用的 13 个混淆常量；整表 SHA-256 为 `ee0310f0dcb9c2e67967aad1aca2694f9248514a58c19b4a7142010eb1631da5`。参考 C# 使用的 GF(0x11B) 生成法与原表不符，不能直接套用。
- `BleOpen/AccessControlGattClient.cs` 及一致性报告：服务 FB80、写入 FB83、对照通知 FB81 的差异。

iOS 不提供 Android 的完整原始广播。本工程仅对 128 位 Service Data 重建 `0x21 + UUID 小端字节 + payload` 后解析，并做边界检查。无法获得完整单元 ID 和 KeyType 的广播（包括 C 类）会显示在扫描列表，但不会进入自动开门队列；日志提示跳过，参数不再提供手填。仅名称或服务匹配不能触发指令，连接后还需 FB80 服务和写入/通知特征校验。后续扫描响应缺少 Service Data 时，会保留本轮此前已解析出的参数。

每台设备连接和服务发现阶段最多等待 20 秒，发送后另等待最多 4 秒确认；不自动重发，避免丢失回包时重复触发。无响应写入成功仅代表指令已提交，只有收到 `AOPEN OK` 才计入确认数量；它表示门禁协议确认，物理门锁效果需现场核对。单台超时或失败会断开连接并处理下一台；本轮全部结束才汇总结果，至少一台确认则返回成功（同时说明未确认数量），全部未确认则返回失败。蓝牙关闭、重置或任务取消时终止整轮；并发点击或快捷指令不会产生重复事务。

## 检查

在任意支持 Python 3 的环境执行结构检查：

```sh
python tools/validate_project.py
```

在 Mac 上执行协议测试（设备名替换为已安装的 iPhone 模拟器）：

```sh
xcodebuild test -project ios/BluOpen.xcodeproj -scheme BluOpen \
  -destination 'platform=iOS Simulator,name=iPhone 16' CODE_SIGNING_ALLOWED=NO
```

测试覆盖独立 .NET AES 固定向量、字节序、DID 长度、KeyType/FrameType 分离、密钥索引截顶、异常广播、首台即时出队、后续 RSSI 排序、去重、不完整广播排除、逐设备组包和旧配置兼容。工程生成器为 `tools/generate_xcode_project.py`，新增 Swift 文件后可重新运行，再执行结构校验。

## GitHub 打包与交付

仅用户明确要求打包时，才提交、推送并手动运行 [Package BluOpen IPA](https://github.com/shaoqilan/BluOpen/actions/workflows/ios-package.yml)。工作流没有 push 触发器。

GitHub 的 macOS runner 先执行结构检查和模拟器协议测试，再编译 iPhone Release 包，将 `Payload/BluOpen.app` 封装为未签名 `BluOpen.ipa`，并上传 `BluOpen-ipa` Artifact（含 SHA-256 和构建提交信息）。未签名 IPA 需要用户自行签名后安装。

打包完成后，核对本次提交及运行结果，下载并校验 IPA，再交付到用户在当前会话中指定的目录。个人输出路径不写入仓库，通过下载脚本的 `--destination` 参数在运行时传入。
