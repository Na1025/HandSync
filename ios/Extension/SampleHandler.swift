import ReplayKit
import CoreMedia
import os

/// Broadcast Upload Extension 主类（ReplayKit 2）：游戏内"屏幕共享"时系统独立进程跑这里。
/// 职责：读编译期固定配置（免 App Group：激活码/服务器/ROI 均编译进二进制）→ 连 WebSocket 房间
/// → 每帧裁 ROI 实时直传 roi_frame；结束广播时补发一帧 sharing=false 让对端隐藏（与 Android stopEverything 一致）。
class SampleHandler: RPBroadcastSampleHandler {

    private var client: SyncClient?
    private var processor: FrameProcessor?
    private var config: SenderConfig?
    private var status = ExtStatus.load()

    // MARK: - 生命周期

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        let cfg = SenderConfig.fixed()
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
        setStatus(.starting, detail: "广播已启动，连接服务器…", peers: 0)
        os_log(.default, "broadcast started room=\(roomId, privacy: .public) roi=[\(cfg.roiLeft),\(cfg.roiTop),\(cfg.roiRight),\(cfg.roiBottom)] trim=\(cfg.trim, privacy: .public) stable=\(cfg.stableMs) interval=\(cfg.intervalMs)")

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
        self.client = client
        client.connect(serverUrl: cfg.serverUrl, room: roomId)
        processor = FrameProcessor(config: cfg)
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
