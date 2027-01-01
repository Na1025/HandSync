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
    private var rawSender: RawFrameSender?      // raw 直传模式：扩展零图像处理，YUV 分块直发服务端（终局方案）
    private var config: SenderConfig?
    private var status = ExtStatus.load()
    private var lastDbgMs: Double = 0           // 诊断上报节流（约 3s 一条）
    private var lastDbgSent = -1                // 上次上报时的已发帧数（变化即立即上报，标记死亡前阶段）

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
        let proc = FrameProcessor(config: cfg)
        // 压缩完成回调（workQueue 线程）：SendRoiFrame 内部自带串行队列，线程安全
        proc.onSend = { [weak self] jpeg, w, h in
            self?.client?.sendRoiFrame(jpeg: jpeg, width: w, height: h, sharing: true)
        }
        // 阶段探针：瞬发一条 dbg（几十字节），死亡环节精确到 render/编码/派发
        proc.onStage = { [weak self] in
            guard let self = self, let p = self.processor else { return }
            self.client?.sendDbg(proc: p.framesProc, black: p.blackTotal,
                                 blackStreak: p.blackStreak, sent: p.framesSent,
                                 bw: p.lastBW, bh: p.lastBH, stage: p.lastStage)
        }
        processor = proc
        // raw 直传模式（终局方案）：扩展只做 memcpy 级 ROI 字节搬运，拼块与 YUV→JPEG 全在服务端
        // ios_sender 模块完成，服务端转出 roi_frame 与安卓协议完全一致（安卓接收端零改动）。
        // 扩展内任何真实图像处理（渲染/编码）已被分段通电证实会触发系统终止广播，raw 全部绕开。
        let raw = RawFrameSender(config: cfg)
        raw.onChunk = { [weak self] obj in
            self?.client?.sendRawJson(obj)
        }
        rawSender = raw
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
            rawSender = nil
            // ReplayKit 只有 finishBroadcastWithError 这一个结束接口；用用户主动停止的文案
            finishBroadcastWithError(NSError(domain: "handsync", code: 0,
                                             userInfo: [NSLocalizedDescriptionKey: "已停止共享"]))
            return
        }
        if type == "cfg", let cfg = SenderConfig.fromServerCfg(obj) {
            SenderConfig.saveOverride(cfg)
            processor?.update(config: cfg)
            rawSender?.update(config: cfg)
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
        rawSender = nil
    }

    // MARK: - 视频帧

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        // 只处理视频帧；系统可能同时回调音频（.audioApp = App 音频 / .audio = 麦克风），与手牌 ROI 无关，直接忽略
        guard sampleBufferType == .video else { return }
        // 诊断上报（约 3s 一条；sent 变化时立即一条）放在就绪检查**之前**：即使帧送到了未完成启动的
        // 实例也能在服务端 diag 留痕，proc=-2 标记"收到视频帧但本实例未就绪"。stage 标记发帧流水线
        // 阶段（0=收到帧 1=render 完成 2=JPEG 编码完成 3=已派发送）：扩展若被系统杀死，弹窗前最后
        // 一条 diag 的 stage 直接指认死亡环节；首帧发送成功立即上报，保证至少一条 stage=3。
        let nowDbg = CACurrentMediaTime() * 1000
        let mode = config?.diagMode ?? "raw"
        let raw = mode == "raw"
        // 诊断按模式取对应计数器（sent 变化即上报，弹窗前最后一条 diag 精确指认死亡前阶段）：
        // raw→RawFrameSender（stage: 0=收到帧 1=YUV 读取完成 3=分块已派发送）；诊断模式→FrameProcessor 原语义
        let sentNow = raw ? (rawSender?.framesSent ?? -1) : (processor?.framesSent ?? -1)
        if sentNow != lastDbgSent || nowDbg - lastDbgMs > 3000 {
            lastDbgMs = nowDbg
            lastDbgSent = sentNow
            if raw, let r = rawSender {
                client?.sendDbg(proc: r.framesProc, black: 0, blackStreak: 0,
                                sent: r.framesSent, bw: r.lastW, bh: r.lastH, stage: r.lastStage)
            } else if !raw, let p = processor {
                client?.sendDbg(proc: p.framesProc, black: p.blackTotal,
                                blackStreak: p.blackStreak, sent: p.framesSent,
                                bw: p.lastBW, bh: p.lastBH, stage: p.lastStage)
            } else {
                client?.sendDbg(proc: -2, black: -1, blackStreak: -1, sent: -1, bw: -1, bh: -1)
            }
        }
        // raw 直传：扩展零处理直发，不经过 FrameProcessor（其渲染/编码路径已证实触发系统终止广播）；
        // 节流与 ROI 字节搬运都在 RawFrameSender.handle 内（memcpy 级 <2ms）
        if raw {
            rawSender?.handle(sampleBuffer)
            return
        }
        guard let processor = processor else { return }
        // 节流前置检查：窗口未开直接丢弃（广播最高 60fps，先挡掉再谈压缩）
        guard processor.shouldProcess() else { return }
        // 回调线程只做像素深拷贝立即返回（<3ms）；压缩/JPEG 在扩展自有串行队列异步执行，
        // 上一帧未处理完则丢弃新帧。旧版在此线程同步跑完整流水线，回调阻塞导致系统样本队列
        // 几秒内堆积 → 系统判「无法实时处理」终止广播（弹「尝试开始无效的直播会话」）。
        processor.accept(sampleBuffer)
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
