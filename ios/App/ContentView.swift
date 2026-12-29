import SwiftUI
import ReplayKit

/// iOS 发送端主界面（免 App Group 版）：
/// 激活码/服务器编译进二进制；ROI 可在「ROI 校准」页框选后经服务端下发（扩展热生效）；
/// 状态也经服务端轮询（免 App Group 无法直接回传）。发送流程：
/// 点圆形按钮 → 系统弹窗选「手牌同步」开始广播 → 连接配对后自动 sharing=true 持续发 roi_frame；
/// 「关闭发送」→ 服务端转 cmd{stop} → 扩展立即发 sharing=false 并结束广播 → 接收端隐藏。
struct ContentView: View {
    private let extBundleId = Bundle.main.bundleIdentifier.map { $0 + ".BroadcastExtension" } ?? ""
    @State private var status = ServerAPI.Status()
    @State private var pollTimer: Timer?
    @State private var stopHint = ""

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
                        Text("接收端")
                        Spacer()
                        Text("Android 接收端填同一激活码")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }

                Section(header: Text("发送状态")) {
                    HStack {
                        Circle().fill(statusColor).frame(width: 10, height: 10)
                        Text(statusText).font(.subheadline.weight(.medium))
                        Spacer()
                        if status.sharing {
                            Text("已发 \(status.frames) 帧")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                    if let age = status.lastFrameAgeMs, status.sharing {
                        Text("最近帧 \(age)ms 前 · \(status.lastSize?.first ?? 0)×\(status.lastSize?.last ?? 0)")
                            .font(.caption2).foregroundColor(.secondary)
                    }
                }

                Section(header: Text("开启发送")) {
                    HStack(spacing: 16) {
                        BroadcastPickerView(preferredExtension: extBundleId)
                            .frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("点左侧圆形按钮开启").font(.headline)
                            Text("系统弹窗选「手牌同步」→ 开始广播，配对成功即自动共享")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                    Text("录屏请选「手机屏幕」（选「单个 App」会黑帧）。未点开启不会发送任何画面。")
                        .font(.caption).foregroundColor(.secondary)
                    Text("游戏内屏幕中央有悬浮控制条（开始/停止，可拖动）。注意它会出现在录屏画面里，请拖离底部手牌 ROI 区。")
                        .font(.caption).foregroundColor(.secondary)
                }

                Section(header: Text("关闭发送")) {
                    Button {
                        stopHint = "发送中…"
                        ServerAPI.stop(room: SenderConfig.fixedRoomId) { ok, msg in
                            DispatchQueue.main.async { stopHint = ok ? "已停止，接收端已隐藏" : msg }
                        }
                    } label: {
                        Text("关闭发送 / 停止共享")
                            .frame(maxWidth: .infinity)
                            .foregroundColor(.red)
                    }
                    if !stopHint.isEmpty {
                        Text(stopHint).font(.caption).foregroundColor(.secondary)
                    }
                    Text("停止后立即通知接收端隐藏；也可用控制中心红色按钮结束广播，效果相同。")
                        .font(.caption).foregroundColor(.secondary)
                }

                Section(header: Text("ROI 校准")) {
                    NavigationLink(destination: CalibrationView()) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("手牌区域框选 / 微调").font(.headline)
                            Text("从相册截图或录像截帧框选手牌区域，横条/矩形模式可切换")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
        .onAppear {
            OverlayWindowController.shared.activate()   // 游戏内悬浮控制条 + 后台保活
            startPolling()
        }
        .onDisappear(perform: stopPolling)
    }

    // ---- 状态轮询（经服务端 HTTP；扩展无法直接回传）----

    private var statusText: String {
        if !status.senderOnline { return "未连接（发送端未开启）" }
        if !status.peerOnline { return "广播中 · 等待接收端加入" }
        return status.sharing ? "共享中" : "已配对 · 未共享"
    }

    private var statusColor: Color {
        if !status.senderOnline { return .gray }
        if !status.peerOnline { return .orange }
        return status.sharing ? .green : .blue
    }

    private func startPolling() {
        stopPolling()
        let room = SenderConfig.fixedRoomId
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { _ in
            ServerAPI.status(room: room) { st in
                DispatchQueue.main.async {
                    status = st
                    // 同步驱动悬浮圆钮：扩展上线(广播中)→「停止」，下线→「开始」
                    OverlayVM.shared.broadcasting = st.senderOnline
                }
            }
        }
        pollTimer?.fire()
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }
}
