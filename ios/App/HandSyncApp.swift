import SwiftUI
import ReplayKit

@main
struct HandSyncApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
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
