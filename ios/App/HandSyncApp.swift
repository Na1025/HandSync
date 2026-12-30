import SwiftUI

@main
struct HandSyncApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

// 历史教训（防回归）：旧版游戏内悬浮控制条里放了 RPSystemBroadcastPickerView（系统广播选择器），
// 并按 senderOnline 双态切换布局——广播启动 1~2s 后扩展连上服务器、主 App 轮询到在线即切换布局，
// 选择器被销毁，系统立即判定「尝试开始无效的直播会话」中止广播（A 包静态布局正常，B 包起弹窗）。
// 现主 App 不持有任何系统广播选择器，也无悬浮窗与后台保活音频：
// 启动广播 = 控制中心长按「录屏」选「手牌同步」；停止 = 控制中心红色按钮或 App 内「关闭发送」。
// 广播扩展是独立进程，主 App 是否存活/在前台都不影响发帧。
