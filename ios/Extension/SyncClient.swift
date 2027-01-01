import Foundation
import os
import QuartzCore

/// 公网 WebSocket 客户端（Android SyncClient 的 iOS 移植，跑在广播扩展进程内）：
/// join 房间、双层心跳（业务 JSON ping + URLSession 协议 ping）、指数退避自动重连、sendRoiFrame 直传。
final class SyncClient: NSObject {
    enum Phase { case connecting, connected, reconnecting, stopped }

    var onStatus: ((Phase, String, Int) -> Void)?      // (阶段, 详情, 对端数)
    /// 服务端下发的 cfg（ROI 校准）/ cmd（stop 停止命令）等控制消息
    var onCommand: (([String: Any]) -> Void)?

    private let queue = DispatchQueue(label: "handsync.sync")
    private var session: URLSession!
    private var task: URLSessionWebSocketTask?
    private var url: String = ""
    private var roomId: String = ""
    private let senderId: String
    private var stopped = true
    private var attempt = 0
    private var heartbeatTimer: DispatchSourceTimer?
    private var pingTimer: DispatchSourceTimer?
    private var reconnectWork: DispatchWorkItem?
    private var lastRoiDropLog = 0.0
    private(set) var sendErr = 0            // roi_frame 发送回调报错累计（dbg 的 err 字段）
    private(set) var dropNoTask = 0         // 未连接时丢弃的 roi_frame 数（dbg 的 noTask 字段）
    private var lastRealDbgMs: Double = 0    // 最近一次真实帧计数 dbg 的时间（存活基线避免盖掉真实计数）
    private(set) var reconnects = 0          // 断线重连累计次数（诊断：alive 基线 dbg 的 black 哨兵 = -(reconnects+1)）

    init(senderId: String) {
        self.senderId = senderId
        super.init()
        session = URLSession(configuration: .default, delegate: nil, delegateQueue: nil)
    }

    func connect(serverUrl: String, room: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.url = serverUrl.trimmingCharacters(in: .whitespaces)
            self.roomId = room.trimmingCharacters(in: .whitespaces)
            self.stopped = false
            self.attempt = 0
            self.openSocket()
        }
    }

    func disconnect() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.stopped = true
            self.teardownTimers()
            self.reconnectWork?.cancel()
            self.reconnectWork = nil
            self.closeSocket(code: 1000, reason: "client exit")
            self.onStatus?(.stopped, "未连接", 0)
        }
    }

    /// ROI 直传帧：{"type":"roi_frame","senderId","sharing","image","width","height","ts"}
    /// sharing=false 时 image 为空串（对端隐藏）；未上线直接丢帧（实时流旧帧无意义，与 Android 一致）。
    func sendRoiFrame(jpeg: Data, width: Int, height: Int, sharing: Bool) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let task = self.task else { self.dropNoTask += 1; return }
            let obj: [String: Any] = [
                "type": "roi_frame",
                "senderId": self.senderId,
                "sharing": sharing,
                "image": (sharing && !jpeg.isEmpty) ? jpeg.base64EncodedString() : "",
                "width": width,
                "height": height,
                "ts": Int64(Date().timeIntervalSince1970 * 1000),
            ]
            guard JSONSerialization.isValidJSONObject(obj),
                  let data = try? JSONSerialization.data(withJSONObject: obj),
                  let text = String(data: data, encoding: .utf8) else { return }
            task.send(.string(text)) { [weak self] err in
                if let err = err, let self = self {
                    self.sendErr += 1
                    let now = CACurrentMediaTime() * 1000
                    if now - self.lastRoiDropLog > 1000 {
                        self.lastRoiDropLog = now
                        os_log(.info, "roi_frame send failed: \(err.localizedDescription)（丢帧）")
                    }
                }
            }
        }
    }

    /// 通用 JSON 文本帧发送（raw 直传模式的 yuv_chunk 分块走这里）；未连接直接丢弃（实时流旧块无意义）
    func sendRawJson(_ obj: [String: Any]) {
        queue.async { [weak self] in
            guard let self = self, let task = self.task else { return }
            guard JSONSerialization.isValidJSONObject(obj),
                  let data = try? JSONSerialization.data(withJSONObject: obj),
                  let text = String(data: data, encoding: .utf8) else { return }
            task.send(.string(text)) { _ in }
        }
    }

    /// 诊断上报（约 3s 一条）：服务端存进 sender_status 的 diag，curl 可见，用于无 Mac 调试扩展链路。
    /// proc>=0 为真实计数（来自视频帧回调）；proc<0 为基线哨兵：-3=join 确认后的启动基线，-1=心跳存活基线，-2=收到帧但实例未就绪（SampleHandler 上报）。
    func sendDbg(proc: Int, black: Int, blackStreak: Int, sent: Int, bw: Int, bh: Int, stage: Int = -1) {
        queue.async { [weak self] in
            guard let self = self, let task = self.task else { return }
            if proc >= 0 { self.lastRealDbgMs = CACurrentMediaTime() * 1000 }
            let obj: [String: Any] = [
                "type": "dbg", "senderId": self.senderId,
                "proc": proc, "black": black, "blackStreak": blackStreak,
                "sent": sent, "bw": bw, "bh": bh, "stage": stage,
                "err": self.sendErr, "noTask": self.dropNoTask,
                "ts": Int64(Date().timeIntervalSince1970 * 1000),
            ]
            guard JSONSerialization.isValidJSONObject(obj),
                  let data = try? JSONSerialization.data(withJSONObject: obj),
                  let text = String(data: data, encoding: .utf8) else { return }
            task.send(.string(text), completionHandler: { _ in })
        }
    }

    // ------------------------------------------------------------ 内部实现

    private func openSocket() {
        if stopped { return }
        reconnectWork?.cancel(); reconnectWork = nil
        closeSocket(code: 1000, reason: "superseded")
        onStatus?(attempt == 0 ? .connecting : .reconnecting, attempt == 0 ? "连接中…" : "重连中…", 0)
        guard let u = URL(string: url) else {
            onStatus?(.stopped, "服务器地址无效", 0)
            return
        }
        let t = session.webSocketTask(with: u)
        task = t
        t.resume()
        receiveLoop(t)
        t.send(.string(joinJson())) { [weak self, weak t] err in
            guard let self = self else { return }
            self.queue.async {
                if err == nil && t === self.task {
                    self.attempt = 0
                    self.onStatus?(.connected, "已连接 · 等待对方加入", 0)
                    self.startTimers()
                }
            }
        }
    }

    private func joinJson() -> String {
        // clientToken=ios：服务端据此识别 iOS 发送端（ROI 下发 / 停止命令 / 状态查询都定向给它）
        let obj: [String: Any] = ["type": "join", "roomId": roomId, "senderId": senderId,
                                  "clientToken": SenderConfig.clientToken]
        let d = try? JSONSerialization.data(withJSONObject: obj)
        return String(data: d ?? Data(), encoding: .utf8) ?? "{}"
    }

    /// 服务端只会推 joined/peer_joined/peer_left/pong/state/roi_frame/error；发送端只关心配对数与错误
    private func receiveLoop(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self, weak t] result in
            guard let self = self, let t = t else { return }
            switch result {
            case .failure(let err):
                self.queue.async {
                    guard t === self.task, !self.stopped else { return }
                    os_log(.info, "ws failure: \(err.localizedDescription)")
                    self.scheduleReconnect("连接断开，重连中…")
                }
            case .success(let msg):
                if case .string(let text) = msg { self.queue.async { self.handle(text) } }
                self.receiveLoop(t)
            }
        }
    }

    private func handle(_ text: String) {
        guard !stopped,
              let d = text.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let type = obj["type"] as? String else { return }
        let peers = obj["peerCount"] as? Int ?? 0
        switch type {
        case "joined":
            onStatus?(.connected, peers > 0 ? "已连接 · 已配对" : "已连接 · 等待对方加入", peers)
        case "peer_joined":
            onStatus?(.connected, "已连接 · 已配对", max(peers, 1))
        case "peer_left":
            onStatus?(.connected, "已连接 · 对方已离开", peers)
        case "error":
            let code = obj["code"] as? String ?? "?"
            let msg = obj["message"] as? String ?? ""
            os_log(.info, "server error: \(code) \(msg)")
            onStatus?(.reconnecting, "服务端错误 \(code)：\(msg)", 0)
            // ROOM_FULL / TOKEN_INVALID 等：按普通断线退避重连（房间 2 人满时服务端直接拒绝）
        case "cfg", "cmd":
            // cfg=ROI 校准配置下发；cmd{action:"stop"}=主 App 的「关闭发送」命令
            onCommand?(obj)
        default:
            break   // pong / state / 对端 roi_frame：忽略
        }
    }

    private func startTimers() {
        teardownTimers()
        // 启动基线（proc=-3）：join 确认后立即上报一条，证明"dbg 链路 + 连接实例"通畅，与视频帧是否到达解耦
        sendAliveDbg(proc: -3)
        heartbeatTimer = timer(every: 20) { [weak self] in
            guard let self = self, let t = self.task else { return }
            let obj: [String: Any] = ["type": "ping", "ts": Int64(Date().timeIntervalSince1970 * 1000)]
            if let d = try? JSONSerialization.data(withJSONObject: obj),
               let s = String(data: d, encoding: .utf8) {
                t.send(.string(s)) { _ in }
            }
            // 存活基线（proc=-1）：无帧时也持续上报，证明"连接活着但该实例没见到任何视频帧"；
            // 有帧时 processSampleBuffer 的 3s 真实计数会覆盖它（10s 内上报过真实计数则跳过，避免来回覆盖）
            if CACurrentMediaTime() * 1000 - self.lastRealDbgMs > 10000 {
                self.sendAliveDbg(proc: -1)
            }
        }
        pingTimer = timer(every: 20) { [weak self] in
            guard let self = self, let t = self.task else { return }
            t.sendPing(pongReceiveHandler: { _ in })
        }
    }

    /// 基线哨兵 dbg（不带真实帧计数）：black 用负数哨兵 -(断线重连次数+1)，
    /// 真实 black 计数恒 ≥0 不会冲突；curl diag 里 black=-1 表示没断过线，-4 表示断过 3 次。
    /// 掉线排查：接收端"掉线"只会由 iOS 连接断开（socket 断/被踢）触发，此计数直接量化断线频率。
    private func sendAliveDbg(proc: Int) {
        sendDbg(proc: proc, black: -(reconnects + 1), blackStreak: -1, sent: -1, bw: -1, bh: -1)
    }

    private func timer(every seconds: Int, _ block: @escaping () -> Void) -> DispatchSourceTimer {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .seconds(seconds), repeating: .seconds(seconds))
        t.setEventHandler(handler: block)
        t.resume()
        return t
    }

    private func teardownTimers() {
        heartbeatTimer?.cancel(); heartbeatTimer = nil
        pingTimer?.cancel(); pingTimer = nil
    }

    private func scheduleReconnect(_ detail: String) {
        if stopped { return }
        reconnects += 1   // 断线计数：随下一条基线 dbg 上报（black 哨兵 = -(reconnects+1)）
        let delay = min(15.0, pow(2.0, Double(attempt)))
        attempt = min(attempt + 1, 6)
        onStatus?(.reconnecting, detail, 0)
        let work = DispatchWorkItem { [weak self] in self?.reconnectWork = nil; self?.openSocket() }
        reconnectWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func closeSocket(code: UInt16, reason: String) {
        // URLSessionWebSocketTask.CloseCode 的 init(rawValue:) 返回 Optional，这里映射到合法枚举
        let cc: URLSessionWebSocketTask.CloseCode = code == 1000 ? .normalClosure : .goingAway
        task?.cancel(with: cc, reason: reason.data(using: .utf8))
        task = nil
    }
}
