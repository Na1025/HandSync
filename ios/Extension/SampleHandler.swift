import ReplayKit
import CoreMedia
import os

/// Broadcast Upload Extension 主类（ReplayKit 2）：游戏内"屏幕共享"时系统独立进程跑这里。
/// 职责：生效配置 = 主 App 校准下发（进程内持久化覆盖）→ 无则编译期常量 → 连 WebSocket 房间
/// → 每帧裁 ROI 实时直传 roi_frame（sharing=true）；接收服务端下发的 cfg（ROI 热更新）与
/// cmd{stop}（立即发 sharing=false 并结束广播，对应主 App「关闭发送」）；结束广播时补发一帧
/// sharing=false 让对端隐藏（与 Android stopEverything 一致）。
class SampleHandler: RPBroadcastSampleHandler {

    private var client: SyncClient?
    private var processor: FrameProcessor?
    private var config: SenderConfig?
    private var status = ExtStatus.load()
    private var lastDbgMs: Double = 0           // 诊断上报节流（约 3s 一条）

    // MARK: - 生命周期

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        // 实际生效配置：主 App 校准下发的覆盖配置（扩展进程内持久化）优先，无则用编译期常量
        let cfg = SenderConfig.active()
        config = cfg
        guard cfg.roiValid else {
            setStatus(.error, detail: "ROI 配置无效（编译期常量错误）", peers: 0)
            finishBroadcastWithError(NSError(domain: "handsync", code: 1,
                                             userInfo: [NSLocalizedDescriptionKey: "ROI 配置无效，请检查编译期常量"]))
            return
        }
        let roomId = cfg.roomId.trimmingCharacters(in: .whitespaces)
        guard roomId.count == 6, roomId.allSatisfy(\.isNumber) else {
            setStatus(.error, detail: "激活码未内置（6 位数字），请检查 fixedRoomId 常量", peers: 0)
            finishBroadcastWithError(NSError(domain: "handsync", code: 2,
                                             userInfo: [NSLocalizedDescriptionKey: "编译期激活码无效，请检查 fixedRoomId"]))
            return
        }
        let src = SenderConfig.loadOverride() != nil ? "calibrated" : "default"
        setStatus(.starting, detail: "广播已启动，连接服务器…", peers: 0)
        os_log(.default, "broadcast started src=\(src, privacy: .public) room=\(roomId, privacy: .public) roi=[\(cfg.roiLeft),\(cfg.roiTop),\(cfg.roiRight),\(cfg.roiBottom)] trim=\(cfg.trim, privacy: .public) stable=\(cfg.stableMs) interval=\(cfg.intervalMs)")

        let senderId = SenderConfig.senderId()
        let client = SyncClient(senderId: senderId)
        client.onStatus = { [weak self] phase, detail, peers in
            guard let self = self else { return }
            switch phase {
            case .connected: self.setStatus(.waitingPeer, detail: detail, peers: peers)
            case .connecting, .reconnecting: self.setStatus(.connecting, detail: detail, peers: peers)
            case .stopped: self.setStatus(.idle, detail: detail, peers: peers)
            }
        }
        client.onCommand = { [weak self] obj in
            self?.handleCommand(obj)
        }
        self.client = client
        client.connect(serverUrl: cfg.serverUrl, room: roomId)
        processor = FrameProcessor(config: cfg)
    }

    /// 服务端下发的控制消息：cfg=ROI 校准（热生效）；cmd{action:"stop"}=主 App「关闭发送」
    private func handleCommand(_ obj: [String: Any]) {
        guard let type = obj["type"] as? String else { return }
        if type == "cmd" && (obj["action"] as? String) == "stop" {
            os_log(.default, "stop command received -> sending sharing=false and finishing broadcast")
            client?.sendRoiFrame(jpeg: Data(), width: 0, height: 0, sharing: false)
            setStatus(.stopped, detail: "已停止（主 App 关闭发送）", peers: 0)
            client?.disconnect()
            client = nil
            processor = nil
            // ReplayKit 只有 finishBroadcastWithError 这一个结束接口；用用户主动停止的文案
            finishBroadcastWithError(NSError(domain: "handsync", code: 0,
                                             userInfo: [NSLocalizedDescriptionKey: "已停止共享"]))
            return
        }
        if type == "cfg", let cfg = SenderConfig.fromServerCfg(obj) {
            SenderConfig.saveOverride(cfg)
            processor?.update(config: cfg)
            config = cfg
            os_log(.default, "cfg applied roi=[\(cfg.roiLeft),\(cfg.roiTop),\(cfg.roiRight),\(cfg.roiBottom)] trim=\(cfg.trim, privacy: .public) q=\(cfg.quality)")
            setStatus(.live, detail: "配置已更新 roi=[\(cfg.roiLeft),\(cfg.roiTop),\(cfg.roiRight),\(cfg.roiBottom)] \(cfg.isRectTrim ? "矩形" : "横条")", peers: status.peerCount)
        } else if type == "cfg" {
            os_log(.info, "cfg rejected: invalid roi values")
        }
    }

    override func broadcastPaused() {}
    override func broadcastResumed() {}

    override func broadcastFinished() {
        // 结束广播：补发 sharing=false 空帧让接收端立刻隐藏，再断开
        client?.sendRoiFrame(jpeg: Data(), width: 0, height: 0, sharing: false)
        setStatus(.stopped, detail: "广播已结束", peers: 0)
        client?.disconnect()
        client = nil
        processor = nil
    }

    // MARK: - 视频帧

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        // 只处理视频帧；系统可能同时回调音频（.audioApp = App 音频 / .audio = 麦克风），与手牌 ROI 无关，直接忽略
        guard sampleBufferType == .video else { return }
        // 诊断上报（约 3s 一条）放在就绪检查**之前**：即使帧送到了未完成启动的实例也能在服务端 diag 留痕，
        // proc=-2 标记"收到视频帧但本实例 processor/client 未就绪"（区分"系统没喂帧"与"帧送错了实例"）
        let nowDbg = CACurrentMediaTime() * 1000
        if nowDbg - lastDbgMs > 3000 {
            lastDbgMs = nowDbg
            if let p = processor {
                client?.sendDbg(proc: p.framesProc, black: p.blackTotal,
                                blackStreak: p.blackStreak, sent: p.framesSent,
                                bw: p.lastBW, bh: p.lastBH)
            } else {
                client?.sendDbg(proc: -2, black: -1, blackStreak: -1, sent: -1, bw: -1, bh: -1)
            }
        }
        guard let processor = processor, let client = client else { return }
        // 节流前置检查：窗口未开直接丢弃（广播最高 60fps，先挡掉再谈压缩）
        guard processor.shouldProcess() else { return }
        if let (jpeg, w, h) = processor.process(sampleBuffer) {
            client.sendRoiFrame(jpeg: jpeg, width: w, height: h, sharing: true)
            let s = ExtStatus(phase: .live, detail: "直传中 · 已配对", peerCount: max(status.peerCount, 1),
                              framesSent: processor.framesSent, bytesTotal: processor.bytesTotal,
                              blackStreak: processor.blackStreak,
                              lastSendAt: Date().timeIntervalSince1970 * 1000, updatedAt: 0)
            // 状态写盘限频：有帧就随帧更新（本身 ≤5fps），黑帧/断线由其它路径更新
            if s.phase != status.phase || s.framesSent - status.framesSent >= 5 ||
                Date().timeIntervalSince1970 * 1000 - status.updatedAt > 2000 {
                status = s
                ExtStatus.save(s)
            }
            if processor.blackStreak == 10 {
                setStatus(.error, detail: "录屏画面全黑：游戏禁止录屏，或选择了“单个 App”。请停止广播后重选“手机屏幕”", peers: status.peerCount)
            }
        } else if processor.blackStreak > 0 && processor.blackStreak % 5 == 0 {
            status.blackStreak = processor.blackStreak
            ExtStatus.save(status)
        }
    }

    // MARK: - 状态

    private func setStatus(_ phase: ExtStatus.Phase, detail: String, peers: Int) {
        let s = ExtStatus(phase: phase, detail: detail, peerCount: peers,
                          framesSent: processor?.framesSent ?? status.framesSent,
                          bytesTotal: processor?.bytesTotal ?? status.bytesTotal,
                          blackStreak: processor?.blackStreak ?? status.blackStreak,
                          lastSendAt: status.lastSendAt, updatedAt: 0)
        status = s
        ExtStatus.save(s)
    }
}
