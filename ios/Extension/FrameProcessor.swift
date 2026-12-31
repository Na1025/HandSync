import CoreVideo
import CoreImage
import CoreMedia
import ImageIO
import UniformTypeIdentifiers
import QuartzCore

/// 单帧处理流水线（Android streamRoiFrame 的 iOS 移植，实时行为对齐）：
/// CMSampleBuffer → 裁 ROI（归一化）→ 缩略图变化检测做稳定确认（200~350ms，不过滤提牌/拖动过程）→
/// 裁剪：trim="row" 只裁左右空白（麻将/跑得快）；trim="rect" 四边内容包围盒去透明/纯色背景（十三张/扇形/多排）→
/// 按"整幅 ROI 宽"计算缩放因子（对裁剪图施加同一因子，牌面各帧像素比例恒定，接收端按宽高比等比显示）→
/// JPEG 压缩（超 140KB 降质最低 40，再超限缩 3/4 重压）→ 与上一帧相同且 <2s 跳过。
/// 发送时机：画面安静 ≥ stableMs 立即发；持续变化 ≥ forceSendMs(700ms) 兜底发当前帧；
/// 所有发送受 intervalMs 节流（变化即发，最快 intervalMs 一帧）。
final class FrameProcessor {
    private var config: SenderConfig
    private let ciContext: CIContext
    private let lock = NSLock()                 // 保护 config 与 isBusy（cfg 热更新与采集线程并发）

    private var lastSendMs: Double = 0          // 最近一次发送时间（单调时钟 ms）
    private var lastProcMs: Double = 0          // 最近一次处理时间（采集节流，等价 Android 的 ROI_TICK_MS=100ms tick）
    private var lastJpeg: Data?                 // 上一帧已发 JPEG：完全相同则跳过
    private var lastW = 0, lastH = 0
    private(set) var framesSent = 0
    private(set) var bytesTotal = 0
    private(set) var blackStreak = 0
    private(set) var framesProc = 0            // 诊断：进入 process 的视频帧总数
    private(set) var blackTotal = 0            // 诊断：被黑帧检测拦截的帧总数
    private(set) var lastBW = 0, lastBH = 0    // 诊断：最近一帧的视频分辨率
    private(set) var lastStage = 0              // 诊断：发帧流水线阶段（0 收帧 / 1 render 完成 / 2 编码完成 / 3 已派发送）
    private var lastChangeMs: Double = 0        // 最近一次画面变化时间；0=尚未见过变化（首帧直接按稳定发送）
    private var dirtySinceMs: Double = 0        // 本轮持续变化的起点；>0 表示处于提牌/拖动等连续变化中
    private var lastThumb: [UInt8]?             // 上一帧缩略图（变化检测用）
    /// 编码专用串行队列：ROI 小缓冲的检测/稳定确认/裁剪/JPEG 在此异步执行。
    /// 广播扩展是独立进程，内存 jetsam 上限远低于主 App（iOS 15 约几十 MB）：
    /// isBusy 保证任意时刻最多 1 帧在途，峰值 ≈ 一块 ROI RGBA（约 2MB）+ 一张 JPEG，远离上限。
    private let workQueue = DispatchQueue(label: "handsync.frame", qos: .userInteractive)
    private var isBusy = false                  // 上一帧还在 workQueue 处理中（lock 保护）
    /// 一帧压缩完成后在 workQueue 线程回调（JPEG 已就绪）：SampleHandler 用它发送 roi_frame
    var onSend: ((Data, Int, Int) -> Void)?

    init(config: SenderConfig) {
        self.config = config
        // 关键修复：广播扩展进程不可靠支持 GPU（Metal），真实像素渲染一执行 GPU 管线就触发系统杀扩展
        // （iOS 15 弹「尝试开始无效的直播会话」）。A 包因裁剪坐标 bug render 被短路成零填充、从未真正
        // 执行 GPU 管线，故"零帧稳定"造成了"render 安全"的误判。改用 CPU 软件渲染后整条流水线零 GPU
        // （JPEG/CGContext/缩略图本就是纯 CPU），≤640 宽 ROI 的软件渲染在 4fps 下 CPU 开销可忽略。
        self.ciContext = CIContext(options: [.workingColorSpace: NSNull(), .useSoftwareRenderer: true])
    }

    private func nowMs() -> Double { CACurrentMediaTime() * 1000 }

    /// 热更新配置（ROI 校准下发时调用）：保留累计计数，重置稳定确认状态让下一帧按新 ROI 处理
    func update(config: SenderConfig) {
        lock.lock(); defer { lock.unlock() }
        self.config = config
        lastThumb = nil
        lastChangeMs = 0
        dirtySinceMs = 0
        lastJpeg = nil
        blackStreak = 0
    }

    // ---- ReplayKit 回调线程入口：只做统计 + ROI 渲染成小缓冲（A 包同款成本，≤15ms）----
    /// 弹窗根因：广播扩展独立进程的内存上限（jetsam，约几十 MB）远低于主 App。旧版真正发帧时
    /// 在回调线程全屏深拷贝（1080p≈10MB）并排队整条流水线，几秒内内存逼近上限 → 扩展被系统强杀
    /// → iOS 15 弹「尝试开始无效的直播会话」。A 包 render 全零被黑帧检测提前拦下，从未进入重路径
    /// （render 本身跑在回调线程且长期稳定，故回调线程 render 是安全成本）。
    /// 现方案：直接在回调线程把 ROI 区渲染进小缓冲（系统 pixelBuffer 只在本线程使用、不持有、
    /// 不做全屏拷贝）；isBusy 限 1 帧在途；黑帧/稳定确认/裁剪/JPEG 全部在 workQueue 异步执行。
    func accept(_ sampleBuffer: CMSampleBuffer) {
        lastProcMs = nowMs()     // 采集节流（shouldProcess 100ms tick）；发送节流在流水线内
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        framesProc += 1
        lastBW = CVPixelBufferGetWidth(pixelBuffer)
        lastBH = CVPixelBufferGetHeight(pixelBuffer)
        // 上一帧还在处理中：丢弃本帧（实时流旧帧无价值，且保证峰值内存恒定不累积）
        lock.lock()
        if isBusy { lock.unlock(); return }
        let c = config
        lock.unlock()

        let bw = CVPixelBufferGetWidth(pixelBuffer)
        let bh = CVPixelBufferGetHeight(pixelBuffer)

        // ROI 像素区（归一化 → 像素，夹到画面内）
        let x0 = max(0, min(bw - 1, Int((c.roiLeft * Double(bw)).rounded())))
        let x1 = max(x0 + 1, min(bw, Int((c.roiRight * Double(bw)).rounded())))
        let y0 = max(0, min(bh - 1, Int((c.roiTop * Double(bh)).rounded())))
        let y1 = max(y0 + 1, min(bh, Int((c.roiBottom * Double(bh)).rounded())))
        let roiW = x1 - x0, roiH = y1 - y0
        // 病态 ROI 防御（校准误框全屏/服务端下发异常值）：ROI 源区超 400 万像素直接拒帧
        guard roiW >= 16, roiH >= 8, roiW * roiH <= 4_000_000 else { return }
        lastStage = 0

        // 裁 ROI 并渲染成 RGBA8 小缓冲（CIImage 接管所有像素格式/色彩空间的差异）。
        // 关键：先平移到原点再裁剪——cropped(to:) 保留原坐标偏移，若直接以 (0,0) bounds 渲染
        // 会与图像区域不重叠，得到全零像素（被黑帧检测拦截 → frames 永远 0）。
        // 诊断版：渲染时直接缩到 ≤640 宽（单帧缓冲 ≈200KB），CPU 端大缓冲彻底消失，
        // 把"扩展资源压力（内存/CPU/GPU）"假设推到极限来验证。
        let scale = min(1.0, 640.0 / Double(roiW))
        let outW = max(1, Int((Double(roiW) * scale).rounded()))
        let outH = max(1, Int((Double(roiH) * scale).rounded()))
        let ci = CIImage(cvPixelBuffer: pixelBuffer)
            .transformed(by: CGAffineTransform(translationX: -CGFloat(x0), y: -CGFloat(y0)))
            .cropped(to: CGRect(x: 0, y: 0, width: CGFloat(roiW), height: CGFloat(roiH)))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale)))
        var rgba = [UInt8](repeating: 0, count: outW * outH * 4)
        ciContext.render(ci, toBitmap: &rgba, rowBytes: outW * 4,
                         bounds: CGRect(x: 0, y: 0, width: CGFloat(outW), height: CGFloat(outH)),
                         format: .RGBA8, colorSpace: nil)
        lastStage = 1

        let now0 = nowMs()
        lock.lock(); isBusy = true; lock.unlock()
        workQueue.async { [weak self, rgba] in
            guard let self = self else { return }
            self.processFrame(rgba: rgba, roiW: outW, roiH: outH, now0: now0, cfg: c)
            self.markFree()
        }
    }

    /// 释放"1 帧在途"占用（workQueue 线程在单帧处理完后调用）
    private func markFree() {
        lock.lock(); isBusy = false; lock.unlock()
    }

    /// 单帧流水线后半段（workQueue 串行执行；输入已是 ROI 小缓冲，无系统缓冲引用）
    private func processFrame(rgba: [UInt8], roiW: Int, roiH: Int, now0: Double, cfg c: SenderConfig) {
        autoreleasepool {
            // 黑帧检测：连续全黑（游戏禁录/内容不可见），本帧不发
            if RoiTrim.isBlack(pixels: rgba, width: roiW, height: roiH) {
                blackStreak += 1
                blackTotal += 1
                return
            }
            blackStreak = 0

            // ---- 稳定确认（缩略图变化检测；不过滤提牌/拖动过程，只控制"何时发"）----
            let thumb = RoiTrim.thumb(pixels: rgba, width: roiW, height: roiH)
            var changed = false
            if let prev = lastThumb {
                var diff = 0
                for i in 0..<thumb.count where abs(Int(thumb[i]) - Int(prev[i])) > 2 { diff += 1 }
                changed = Double(diff) / Double(thumb.count) > 0.02
            }
            if changed {
                // 距上次记录的变化已超过 stableMs+100：刚从稳定进入新一轮连续变化（提牌开始）
                if lastChangeMs > 0 && now0 - lastChangeMs >= Double(c.stableMs) + 100 {
                    dirtySinceMs = now0
                }
                lastChangeMs = now0
            }
            lastThumb = thumb
            // 发送门：安静 ≥ stableMs 立即发（稳定确认）；持续变化 ≥ forceSendMs 兜底发当前帧，
            // 保证提牌/拖动过程持续可见、不长时间等待。首帧（lastChangeMs==0）直接按稳定发送。
            let stable = lastChangeMs == 0 || now0 - lastChangeMs >= Double(c.stableMs)
            let forced = dirtySinceMs > 0 && now0 - dirtySinceMs >= RoiLimits.forceSendMs
            guard stable || forced else { return }
            // 所有发送统一受 intervalMs 节流（与 Android 一致：变化即发，最快 intervalMs 一帧）
            if now0 - lastSendMs < Double(c.intervalMs) { return }

            // ---- 裁剪：trim="row" 横条只裁左右空白（高度不变，麻将/跑得快）；
            // trim="rect" 四边内容包围盒去透明/纯色背景（十三张/扇形/多排）；检测不到内容则整幅发送 ----
            var cropL = 0, cropR = roiW
            var cropT = 0, cropB = roiH
            if c.isRectTrim {
                if let r = RoiTrim.contentRect(pixels: rgba, width: roiW, height: roiH) {
                    cropL = r.l; cropR = r.r; cropT = r.t; cropB = r.b
                }
            } else if let span = RoiTrim.handSpan(pixels: rgba, width: roiW, height: roiH) {
                if span.lowerBound > 0 || span.upperBound < roiW {
                    cropL = span.lowerBound
                    cropR = span.upperBound
                }
            }
            let cropW = cropR - cropL, cropH = cropB - cropT
            guard cropW >= 16, cropH >= 8 else { return }

            // 缩放因子按"整幅 ROI 宽"计算并对裁剪图施加同一因子：牌面像素比例各帧恒定，
            // 裁剪只改变画幅、不缩放牌面；接收端按帧的实际宽高比等比显示（与 Android 一致）
            let factor = min(1.0, Double(c.maxWidth) / Double(roiW))
            let dstW = max(1, Int((Double(cropW) * factor).rounded()))
            let dstH = max(1, Int((Double(roiH) * factor).rounded()))

            // 裁剪子区 → CGImage → 缩放绘制 → JPEG
            guard let src = rgbaCGImage(rgba, width: roiW, height: roiH, x: cropL, y: cropT, w: cropW, h: cropH),
                  let jpeg = encodeJPEG(src, dstW: dstW, dstH: dstH, quality: c.quality) else { return }
            lastStage = 2   // JPEG 编码成功（若死于编码环节，diag.stage 停在 1）

            // 与 Android 一致：完全相同且 <2s → 跳过不重发；≥2s → 心跳重发（对端晚进房间/重连拿首帧）
            let now = nowMs()
            if jpeg == lastJpeg && now - lastSendMs < RoiLimits.resendSameMs { return }
            if jpeg.count > RoiLimits.sendLimitBytes { return }   // 降到底仍超限：丢帧
            lastJpeg = jpeg
            lastW = dstW; lastH = dstH
            lastSendMs = now
            if dirtySinceMs > 0 { dirtySinceMs = now }   // 兜底帧已发：重置连续变化计时，700ms 后可再兜底
            framesSent += 1
            bytesTotal += jpeg.count
            lastStage = 3   // 已派发送（若死于发送环节，diag.stage 停在 2）
            onSend?(jpeg, dstW, dstH)
        }
    }

    /// 采集节流检查：诊断版处理节奏上限 4fps（250ms），把重活频率压到最低验证资源假设；
    /// 发送节流（intervalMs）在 process 内做。
    func shouldProcess() -> Bool {
        nowMs() - lastProcMs >= 250
    }

    // ---- 源 CGImage：从 RGBA8 大图里取 [x, x+w) × [y, y+h) 子区（行内连续，行间引用原 buffer 步长） ----
    /// CGContext+makeImage()：makeImage 会拷贝位图数据，无生命周期风险。
    private func rgbaCGImage(_ px: [UInt8], width: Int, height: Int, x: Int, y: Int, w: Int, h: Int) -> CGImage? {
        guard w > 0, h > 0, x >= 0, y >= 0, x + w <= width, y + h <= height else { return nil }
        var row = [UInt8](repeating: 0, count: w * h * 4)
        for r in 0..<h {
            let srcOff = ((r + y) * width + x) * 4
            let dstOff = r * w * 4
            row.replaceSubrange(dstOff..<(dstOff + w * 4), with: px[srcOff..<(srcOff + w * 4)])
        }
        let ctx = CGContext(data: &row, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        return ctx?.makeImage()
    }

    /// 缩放（双线性）→ JPEG 压缩，超限降级策略与 Android streamRoiFrame 完全一致：
    /// 质量从调用方传入的配置值起，每超一次 -15 最低 40；仍超限且宽 >640 时缩 3/4 后按 q=40 重压。
    private func encodeJPEG(_ src: CGImage, dstW: Int, dstH: Int, quality q: Int) -> Data? {
        var img = src
        if src.width != dstW || src.height != dstH {
            guard let ctx = CGContext(data: nil, width: dstW, height: dstH, bitsPerComponent: 8,
                                      bytesPerRow: dstW * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.interpolationQuality = .medium
            ctx.draw(src, in: CGRect(x: 0, y: 0, width: CGFloat(dstW), height: CGFloat(dstH)))
            img = ctx.makeImage() ?? src
        }

        var quality = Double(q)
        var current = img
        while true {
            guard let out = jpegData(current, quality: quality) else { return nil }
            if out.count <= RoiLimits.sendLimitBytes { return out }
            if quality > 40 {
                quality -= 15
            } else if current.width > 640 {
                // 等比缩 3/4（相对当前位图，与 Android 一致）后按 q=40 重压
                let nw = max(1, current.width * 3 / 4)
                let nh = max(1, current.height * nw / current.width)
                guard let ctx = CGContext(data: nil, width: nw, height: nh, bitsPerComponent: 8,
                                          bytesPerRow: nw * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
                ctx.interpolationQuality = .medium
                ctx.draw(current, in: CGRect(x: 0, y: 0, width: CGFloat(nw), height: CGFloat(nh)))
                current = ctx.makeImage() ?? current
                quality = 40
            } else {
                return out   // 已降到底仍超限：交给上层统一丢弃
            }
        }
    }

    private func jpegData(_ image: CGImage, quality: Double) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}
