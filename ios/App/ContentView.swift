import SwiftUI
import Combine
import ReplayKit

/// iOS 发送端主界面：激活码/服务器 → 广播启动按钮 + 实时状态 → ROI 校准 → 直传参数 → 使用说明。
/// 所有配置写入 App Group UserDefaults，广播扩展在 broadcastStarted 时读取一份生效；
/// 广播进行中改参数需停止广播再重新开始才生效（界面有提示）。
struct ContentView: View {
    @State private var config: SenderConfig = SenderConfig.load()
    @State private var status: ExtStatus = ExtStatus.load()
    @Environment(\.scenePhase) private var scenePhase
    private let statusTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private let extBundleId = Bundle.main.bundleIdentifier.map { $0 + ".BroadcastExtension" } ?? ""

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("配对")) {
                    HStack {
                        Text("激活码")
                        Spacer()
                        TextField("6 位数字", text: $config.roomId)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 120)
                    }
                    HStack {
                        Text("服务器")
                        TextField("ws://…", text: $config.serverUrl)
                            .keyboardType(.URL)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .multilineTextAlignment(.trailing)
                            .font(.system(size: 12))
                    }
                }

                Section(header: Text("开始广播")) {
                    HStack(spacing: 16) {
                        BroadcastPickerView(preferredExtension: extBundleId)
                            .frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(statusText).font(.headline)
                            Text(status.detail).font(.caption).foregroundColor(.secondary)
                            if status.framesSent > 0 {
                                Text(String(format: "已发 %d 帧 · 平均 %.0fKB",
                                            status.framesSent,
                                            Double(status.bytesTotal) / Double(max(1, status.framesSent)) / 1024))
                                    .font(.caption2).foregroundColor(.secondary)
                            }
                        }
                    }
                    if status.phase == .error {
                        Text(status.detail).font(.caption).foregroundColor(.red)
                    }
                    if status.blackStreak >= 10 {
                        Text("录屏画面全黑：游戏禁止录屏或选择了“单个 App”，请停止后重选“手机屏幕”")
                            .font(.caption).foregroundColor(.red)
                    }
                }

                Section(header: Text("ROI 校准（相对整屏比例）"),
                        footer: Text("默认与 Android ceshi 配置一致（横屏底部手牌条）。玩十三张/扇形扑克时把 ROI 框住整副手牌区，并在「直传参数」选「矩形」模式。广播开始后改参数需重新开始广播才生效。")) {
                    roiSlider(title: "左", value: $config.roiLeft, other: [config.roiRight])
                    roiSlider(title: "上", value: $config.roiTop, other: [config.roiBottom])
                    roiSlider(title: "右", value: $config.roiRight, other: [config.roiLeft], minOffset: 0.03)
                    roiSlider(title: "下", value: $config.roiBottom, other: [config.roiTop], minOffset: 0.02)
                    Button("恢复默认 (0.005, 0.80, 0.998, 1.00)") {
                        config.roiLeft = 0.005; config.roiTop = 0.80
                        config.roiRight = 0.998; config.roiBottom = 1.00
                        persist()
                    }
                }

                Section(header: Text("直传参数")) {
                    Picker("裁剪模式", selection: $config.trim) {
                        Text("横条·麻将/跑得快").tag("row")
                        Text("矩形·十三张/扇形").tag("rect")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: config.trim) { _ in persist() }
                    Stepper("稳定确认 \(config.stableMs)ms", value: $config.stableMs, in: 200...350, step: 50)
                        .onChange(of: config.stableMs) { _ in persist() }
                    Stepper("最大宽度 \(config.maxWidth)px", value: $config.maxWidth, in: 640...1920, step: 320)
                        .onChange(of: config.maxWidth) { _ in persist() }
                    Stepper("JPEG 质量 \(config.quality)", value: $config.quality, in: 40...90, step: 5)
                        .onChange(of: config.quality) { _ in persist() }
                    Stepper("发送周期 \(config.intervalMs)ms（变化即发）", value: $config.intervalMs, in: 100...1000, step: 50)
                        .onChange(of: config.intervalMs) { _ in persist() }
                }

                Section(header: Text("使用说明")) {
                    Text("""
                    1. 两端填同一个 6 位激活码（Android 接收端先开）。
                    2. 点上方圆形广播按钮 → 系统弹窗选「手牌同步」→ 开始广播。
                    3. 切到游戏横屏游玩，手牌区域会实时传给接收端（自动去空白/纯色背景）。
                    4. 麻将/跑得快用「横条」模式；十三张/扇形扑克把 ROI 框住整副手牌后用「矩形」模式。
                    5. iOS 广播只能手动开始/停止（控制中心红色按钮）；断网自动重连。
                    """)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { status = ExtStatus.load() }
            .onReceive(statusTimer) { _ in
                if scenePhase == .active { status = ExtStatus.load() }
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active { status = ExtStatus.load() }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var statusText: String {
        switch status.phase {
        case .idle: return "未开始广播"
        case .starting: return "启动中…"
        case .connecting: return "连接中…"
        case .waitingPeer: return status.peerCount > 0 ? "已配对" : "已连接 · 等待对方"
        case .live: return "已分析解密完成"
        case .stopped: return "已停止"
        case .error: return "出错了"
        }
    }

    private func roiSlider(title: String, value: Binding<Double>, other: [Double], minOffset: Double = 0) -> some View {
        HStack {
            Text(title).frame(width: 28)
            Slider(value: value, in: 0...1, step: 0.005)
                .onChange(of: value.wrappedValue) { _ in persist() }
            Text(String(format: "%.3f", value.wrappedValue))
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 52, alignment: .trailing)
        }
    }

    private func persist() {
        SenderConfig.save(config)
    }
}
