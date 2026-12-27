import SwiftUI
import ReplayKit

/// iOS 发送端主界面（免 App Group 版）：
/// 激活码/服务器/ROI/直传参数全部编译进广播扩展二进制，主 App 无法向扩展传配置（沙盒隔离），
/// 因此界面只负责展示固定配置与拉起系统广播选择器；扩展也回传不了状态，
/// 广播中的连接/发送情况请在 Android 接收端上确认。
struct ContentView: View {
    private let extBundleId = Bundle.main.bundleIdentifier.map { $0 + ".BroadcastExtension" } ?? ""

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("配对（已内置，无需填写）")) {
                    HStack {
                        Text("激活码")
                        Spacer()
                        Text(SenderConfig.fixedRoomId)
                            .font(.system(size: 20, weight: .semibold, design: .monospaced))
                            .foregroundColor(.blue)
                    }
                    HStack {
                        Text("服务器")
                        Spacer()
                        Text("默认（已内置）")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Section(header: Text("开始广播")) {
                    HStack(spacing: 16) {
                        BroadcastPickerView(preferredExtension: extBundleId)
                            .frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("点左侧圆形按钮开始").font(.headline)
                            Text("系统弹窗选「手牌同步」→ 开始广播")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                    Text("录屏请选「手机屏幕」（选「单个 App」会黑帧）；停止用控制中心红色按钮。广播是否成功以 Android 接收端画面为准。")
                        .font(.caption).foregroundColor(.secondary)
                }

                Section(header: Text("使用说明")) {
                    Text("""
                    1. Android 接收端填同一激活码 \(SenderConfig.fixedRoomId)（建议先开）。
                    2. 点上方圆形广播按钮 → 系统弹窗选「手牌同步」→ 开始广播。
                    3. 切到游戏横屏游玩，手牌区域会实时传给接收端（自动去空白/纯色背景）。
                    4. ROI 与直传参数已内置（横条模式，与 Android ceshi 配置一致）；
                       换激活码/改参数需改源码重新出包。
                    5. 断网自动重连；每次广播用同一 senderId。
                    """)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
    }
}
