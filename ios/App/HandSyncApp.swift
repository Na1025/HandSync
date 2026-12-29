import SwiftUI
import ReplayKit
import UIKit
import AVFoundation
import os

@main
struct HandSyncApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

/// App 启动后由 ContentView.onAppear 调用 activate()：
/// 1) 建一个高层级 UIWindow（悬浮圆钮：未广播=开始/广播中=停止），默认屏幕左边中间，可拖动；
/// 2) 静音循环播放保活（后台音频模式），保证退到游戏里窗口仍渲染。
/// 全程公开 API（UIWindow/AVAudioSession/AVAudioPlayer），无私有 API、无越狱、无自动点击。
final class OverlayWindowController: NSObject {
    static let shared = OverlayWindowController()
    private(set) var activated = false
    private var window: UIWindow?
    private var player: AVAudioPlayer?

    func activate() {
        guard !activated else { return }
        activated = true
        startKeepAlive()
        setupWindow()
    }

    // ---- 悬浮控制条窗口 ----

    private func setupWindow() {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first else { return }
        let size = CGSize(width: 88, height: 104)
        let screen = scene.screen.bounds
        // 默认屏幕左侧中间（避开底部 ROI 手牌区；录屏会把悬浮钮采进去，可拖动避开）
        let frame = CGRect(x: 24, y: (screen.height - size.height) / 2,
                           width: size.width, height: size.height)
        let w = UIWindow(frame: frame)
        w.windowLevel = .alert + 100
        w.rootViewController = UIHostingController(rootView: OverlayPanelView())
        w.rootViewController?.view.backgroundColor = .clear
        w.isHidden = false
        w.makeKeyAndVisible()
        // 拖动整条悬浮窗（不取消子按钮的点击）
        let pan = UIPanGestureRecognizer(target: self, action: #selector(onPan(_:)))
        pan.cancelsTouchesInView = false
        w.rootViewController?.view.addGestureRecognizer(pan)
        window = w
    }

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        guard let w = window else { return }
        switch g.state {
        case .began, .changed:
            let t = g.translation(in: w)
            w.center = CGPoint(x: w.center.x + t.x, y: w.center.y + t.y)
            g.setTranslation(.zero, in: w)
            // 夹在屏幕内
            let screen = w.screen.bounds
            w.center.x = max(40, min(screen.width - 40, w.center.x))
            w.center.y = max(30, min(screen.height - 30, w.center.y))
        default: break
        }
    }

    // ---- 后台保活（静音循环播放；.mixWithOthers 不抢游戏声音）----

    private func startKeepAlive() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            player = try AVAudioPlayer(contentsOf: Self.silentWav())
            player?.numberOfLoops = -1
            player?.volume = 0.01
            player?.play()
            os_log(.default, "overlay keep-alive audio started")
        } catch {
            os_log(.info, "keep-alive audio failed: \(error.localizedDescription)")
        }
    }

    /// 生成 1 秒静音 WAV（8kHz 单声道 16bit）到临时目录
    private static func silentWav() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hs_silence.wav")
        if !FileManager.default.fileExists(atPath: url.path) {
            let sampleRate = 8000, seconds = 1
            let dataLen = sampleRate * seconds * 2
            var d = Data()
            func s32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
            func s16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
            d.append("RIFF".data(using: .ascii)!); s32(UInt32(36 + dataLen)); d.append("WAVE".data(using: .ascii)!)
            d.append("fmt ".data(using: .ascii)!); s32(16); s16(1); s16(1)
            s32(UInt32(sampleRate)); s32(UInt32(sampleRate * 2)); s16(2); s16(16)
            d.append("data".data(using: .ascii)!); s32(UInt32(dataLen))
            d.append(contentsOf: repeatElement(0, count: dataLen))
            try? d.write(to: url)
        }
        return url
    }
}

/// 悬浮状态（由 ContentView 的 /sender_status 轮询驱动）：
/// broadcasting=true 表示扩展已上线（广播运行中）→ 圆钮切「停止」；false → 圆钮切「开始」。
final class OverlayVM: ObservableObject {
    static let shared = OverlayVM()
    @Published var broadcasting = false
}

/// 悬浮圆钮（代替安卓悬浮球）：
/// 未广播：白底圆 + 系统广播选择器（点它 → 弹系统窗选「手牌同步」→ 开始直播）。
/// 广播中：红底圆「停止」→ ServerAPI /stop → 扩展发 sharing=false 并结束广播，接收端立即隐藏。
struct OverlayPanelView: View {
    @ObservedObject private var vm = OverlayVM.shared
    private let extBundleId = Bundle.main.bundleIdentifier.map { $0 + ".BroadcastExtension" } ?? ""
    @State private var busy = false

    var body: some View {
        VStack(spacing: 4) {
            if vm.broadcasting {
                Button {
                    busy = true
                    ServerAPI.stop(room: SenderConfig.fixedRoomId) { _, _ in
                        DispatchQueue.main.async { busy = false }
                    }
                } label: {
                    ZStack {
                        Circle().fill(Color.red.opacity(0.9)).frame(width: 56, height: 56)
                        Text(busy ? "…" : "停").font(.system(size: 20, weight: .bold))
                            .foregroundColor(.white)
                    }
                }
                .buttonStyle(.plain)
            } else {
                ZStack {
                    Circle().fill(Color.white.opacity(0.92)).frame(width: 56, height: 56)
                    BroadcastPickerView(preferredExtension: extBundleId)
                        .frame(width: 44, height: 44)
                }
            }
            Text(vm.broadcasting ? "发送中" : "开始发送")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.white)
                .shadow(color: .black, radius: 2)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 30).fill(Color.black.opacity(0.5)))
    }
}

/// 系统屏幕广播启动按钮（RPSystemBroadcastPickerView 包装）：
/// 点击后弹系统录屏选择器，选本 App → 开始广播（扩展进程随之启动，与 App 生命周期无关）。
struct BroadcastPickerView: UIViewRepresentable {
    var preferredExtension: String

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(frame: .zero)
        v.preferredExtension = preferredExtension   // BroadcastExtension 的 bundleId
        v.showsMicrophoneButton = false
        return v
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
