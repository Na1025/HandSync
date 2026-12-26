import Foundation

/// 广播扩展 → App 的状态共享：扩展把状态 JSON 写进 App Group UserDefaults，
/// App 前台每秒轮询显示（扩展进程无 UI，也收不到 App 的回调）。
struct ExtStatus: Codable, Equatable {
    enum Phase: String, Codable {
        case idle, starting, connecting, waitingPeer, live, stopped, error
    }

    var phase: Phase
    var detail: String
    var peerCount: Int
    var framesSent: Int
    var bytesTotal: Int
    var blackStreak: Int
    var lastSendAt: Double     // epoch ms
    var updatedAt: Double      // epoch ms

    static func load() -> ExtStatus {
        let d = SenderConfig.sharedDefaults()?.data(forKey: "extStatus")
        if let d = d, let s = try? JSONDecoder().decode(ExtStatus.self, from: d) { return s }
        return ExtStatus(phase: .idle, detail: "未开始广播", peerCount: 0,
                         framesSent: 0, bytesTotal: 0, blackStreak: 0,
                         lastSendAt: 0, updatedAt: 0)
    }

    static func save(_ s: ExtStatus) {
        var v = s
        v.updatedAt = Date().timeIntervalSince1970 * 1000
        if let d = try? JSONEncoder().encode(v) {
            SenderConfig.sharedDefaults()?.set(d, forKey: "extStatus")
        }
    }
}

/// roi_frame 单条上限与 Android 一致：服务端整条消息限 200KB，客户端先自控
enum RoiLimits {
    static let sendLimitBytes = 140 * 1024
    static let resendSameMs: Double = 2000   // 画面静止时至少每 2s 重发一帧（对端晚进房间拿首帧）
    static let forceSendMs: Double = 700     // 持续变化（提牌/拖动）兜底发送间隔，与 Android ROI_FORCE_SEND_MS 一致
}
