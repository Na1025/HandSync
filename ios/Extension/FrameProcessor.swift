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
    /// CIContext 延迟创建（分段通电诊断结论）：软渲染上下文/渲染本身在广播扩展进程里必触发系统杀扩展
    /// （A 包零 CoreImage 真实触达=永远稳定；所有真实渲染的包必死）。默认路径（full/yuv）直读像素，
    /// 全程零 CoreImage；只有显式推 mode=render 复测时才首次创建。
    private lazy var ciContext: CIContext = CIContext(options: [.workingColorSpace: NSNull(), .useSoftwareRenderer: true])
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
    /// 阶段探针（诊断）：render 完成/编码完成/已派发送三个瞬间各回调一次，SampleHandler 立即上报 dbg。
    /// 死亡多发生在头几帧内，3s 心跳粒度不够指认环节；探针消息几十字节，4fps 下流量可忽略。
    var onStage: (() -> Void)?

    init(config: SenderConfig) {
        self.config = config
        // 注意：这里不创建 CIContext（lazy 属性，默认路径永不触达）——
        // 分段通电证实广播扩展进程里 CoreImage 渲染必触发系统杀扩展，启动期必须零 CoreImage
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

    // ---- ReplayKit 回调线程入口：统计 + ROI 像素直读成小缓冲 ----
    /// 根因（分段通电证实）：广播扩展进程里 CoreImage 渲染（含 useSoftwareRenderer 软渲染）必触发
    /// 系统终止广播（弹「尝试开始无效的直播会话」）。A 包因裁剪坐标 bug 渲染输出全零、从未真实触达
    /// CoreImage 光栅化，故永远稳定。默认路径改为直读 CVPixelBuffer 内存（BT.601 转换，纯 CPU），
    /// 启动期与运行期全程零 CoreImage；isBusy 限 1 帧在途，检测/裁剪/JPEG 在 workQueue 异步执行。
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
        // 诊断模式 idle：只计数不进流水线（基线——若 idle 也死，元凶在采集/系统层而非处理流水线）
        if c.diagMode == "idle" { return }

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

        // ---- 远程分段通电诊断分流（mode 由服务端 cfg 热下发，切模式无需重装广播）----
        if c.diagMode == "send" || c.diagMode == "bigsend" {
            // 不渲染不编码：周期发预制假 JPEG，走真实 onSend→sendRoiFrame 发送路径
            sendFakeFrame(big: c.diagMode == "bigsend")
            return
        }
        if c.diagMode == "yuv" {
            // 完全绕过 CIContext：直接读像素转 RGBA 后进完整下游（检测/裁剪/编码/发送）。
            // render 元凶情形的预置修复候选；若 yuv 活而 full 死，即坐实 CIContext。
            guard let yuv = renderDirect(pixelBuffer: pixelBuffer, x0: x0, y0: y0, roiW: roiW, roiH: roiH)
            else { return }
            let now0 = nowMs()
            lock.lock(); isBusy = true; lock.unlock()
            workQueue.async { [weak self, yuv] in
                guard let self = self else { return }
                self.processFrame(rgba: yuv.rgba, roiW: yuv.w, roiH: yuv.h, now0: now0, cfg: c)
                self.markFree()
            }
            return
        }

        if c.diagMode == "render" {
            // 仅诊断复测：CIContext 渲染已被证实是死亡元凶（A 包零真实触达=永远稳定；所有真实
            // 渲染的包必死，启动即渲染则首帧即死）。ciContext 为 lazy：只有此分支首次触达才创建，
            // 默认路径启动期零 CoreImage。
            // 关键：先平移到原点再裁剪——cropped(to:) 保留原坐标偏移，若直接以 (0,0) bounds 渲染
            // 会与图像区域不重叠，得到全零像素（被黑帧检测拦截 → frames 永远 0）。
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
            onStage?()   // 探针：render 已完成（若死于 render 内部，diag.stage 停在 0）
            return
        }

        // full/yuv（正式默认路径）：绕过 CoreImage，直接读像素转 RGBA 后进完整下游
        // （检测/稳定确认/裁剪/JPEG/发送，全部纯 CPU，与稳定包的下游完全一致）
        guard let yuv = renderDirect(pixelBuffer: pixelBuffer, x0: x0, y0: y0, roiW: roiW, roiH: roiH)
        else { return }
        let now0 = nowMs()
        lock.lock(); isBusy = true; lock.unlock()
        workQueue.async { [weak self, yuv] in
            guard let self = self else { return }
            self.processFrame(rgba: yuv.rgba, roiW: yuv.w, roiH: yuv.h, now0: now0, cfg: c)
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
            onStage?()      // 探针：编码已完成（若死于编码内部，diag.stage 停在 1）
            if c.diagMode == "encode" { return }   // 诊断：只测编码路径（含检测/裁剪），不派发送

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
            onStage?()      // 探针：已派发送（若死在其后的 WS 发送窗口，diag.stage=3）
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

    // ==== 远程分段通电诊断（mode 由服务端 cfg 热下发；full=正常全流程，不受以下代码影响）====
    // 判读表：idle 死=采集/系统层；render 死=CIContext；encode 死=检测/裁剪/编码；
    // send 死=任意 WS 消息；send 活+bigsend 死=大消息；yuv 活+full 死=坐实 CIContext，yuv 即修复。

    /// send/bigsend 模式：每 2s 发一张预制假 JPEG（真实 onSend→sendRoiFrame 路径，其余全跳过）
    private var fakeSmall: Data?
    private var fakeBig: Data?
    private var lastFakeMs: Double = 0

    private func sendFakeFrame(big: Bool) {
        let now = nowMs()
        guard now - lastFakeMs >= 2000 else { return }
        lastFakeMs = now
        if big, fakeBig == nil { fakeBig = makeFakeJpeg(width: 640, height: 640, targetKB: 170) }
        if !big, fakeSmall == nil { fakeSmall = makeFakeJpeg(width: 64, height: 64, targetKB: 3) }
        guard let jpeg = big ? fakeBig : fakeSmall else { return }
        framesSent += 1
        lastStage = 3   // 已派发送（与正常模式语义一致，diag 可见）
        onStage?()
        onSend?(jpeg, big ? 640 : 64, big ? 640 : 64)
    }

    /// 生成体量逼近目标 KB 的 JPEG（伪噪声无真实内容；按设备编码器实际输出自适应尺寸/质量）
    private func makeFakeJpeg(width: Int, height: Int, targetKB: Int) -> Data? {
        var w = width, h = height
        var q: Double = 80
        var best: Data?
        for _ in 0..<6 {
            var px = [UInt8](repeating: 0, count: w * h * 4)
            for y in 0..<h {
                for x in 0..<w {
                    let v = UInt8(truncatingIfNeeded: ((x &* 7919) &+ (y &* 104729)) >> 5)
                    let off = (y * w + x) * 4
                    px[off] = v; px[off + 1] = v; px[off + 2] = v; px[off + 3] = 255
                }
            }
            guard let img = rgbaCGImage(px, width: w, height: h, x: 0, y: 0, w: w, h: h),
                  let jpeg = jpegData(img, quality: q) else { return best }
            best = jpeg
            let hi = (targetKB + targetKB / 4) * 1024
            let lo = (targetKB * 3 / 4) * 1024
            if jpeg.count >= lo && jpeg.count <= hi { return jpeg }
            if jpeg.count > hi {
                if q > 40 { q -= 15 } else { w = max(64, w * 3 / 4); h = max(64, h * 3 / 4) }
            } else {
                w = min(1280, w * 3 / 2); h = min(1280, h * 3 / 2)
            }
        }
        return best
    }

    /// yuv 模式：完全绕过 CIContext，直接读 CVPixelBuffer 内存做 YUV→RGBA（BT.601 video-range）。
    /// 支持 420v/420f 双平面（plane0=Y、plane1=交错 CbCr）与 32BGRA；最近邻采样缩到 ≤640 宽，
    /// 输出规模与 render 模式一致（成本可比）。只在采集回调线程即读即释放，不跨线程持有系统缓冲。
    private func renderDirect(pixelBuffer: CVPixelBuffer, x0: Int, y0: Int, roiW: Int, roiH: Int)
        -> (rgba: [UInt8], w: Int, h: Int)? {
        let scale = min(1.0, 640.0 / Double(roiW))
        let outW = max(1, Int((Double(roiW) * scale).rounded()))
        let outH = max(1, Int((Double(roiH) * scale).rounded()))
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let maxSy = y0 + roiH - 1
        let maxSx = x0 + roiW - 1
        var rgba = [UInt8](repeating: 0, count: outW * outH * 4)
        if fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
            guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
                  let cBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else { return nil }
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let cStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            let chromaH = max(0, CVPixelBufferGetHeightOfPlane(pixelBuffer, 1) - 1)
            let chromaW = max(0, CVPixelBufferGetWidthOfPlane(pixelBuffer, 1) - 1)
            let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
            let cPtr = cBase.assumingMemoryBound(to: UInt8.self)
            for oy in 0..<outH {
                let sy = min(y0 + Int((Double(oy) / scale).rounded()), maxSy)
                let cy = min(sy / 2, chromaH)
                for ox in 0..<outW {
                    let sx = min(x0 + Int((Double(ox) / scale).rounded()), maxSx)
                    let ci = min(sx / 2, chromaW)
                    let yy = (Int(yPtr[sy * yStride + sx]) - 16) * 1192 / 1000
                    let co = cy * cStride + ci * 2
                    let cb = Int(cPtr[co]) - 128
                    let cr = Int(cPtr[co + 1]) - 128
                    let o = (oy * outW + ox) * 4
                    rgba[o] = UInt8(max(0, min(255, yy + 1596 * cr / 1000)))
                    rgba[o + 1] = UInt8(max(0, min(255, yy - 391 * cb / 1000 - 813 * cr / 1000)))
                    rgba[o + 2] = UInt8(max(0, min(255, yy + 2018 * cb / 1000)))
                    rgba[o + 3] = 255
                }
            }
            return (rgba, outW, outH)
        }
        if fmt == kCVPixelFormatType_32BGRA {
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for oy in 0..<outH {
                let sy = min(y0 + Int((Double(oy) / scale).rounded()), maxSy)
                for ox in 0..<outW {
                    let sx = min(x0 + Int((Double(ox) / scale).rounded()), maxSx)
                    let s = sy * stride + sx * 4
                    let o = (oy * outW + ox) * 4
                    rgba[o] = ptr[s + 2]        // BGRA 字节序 → RGBA
                    rgba[o + 1] = ptr[s + 1]
                    rgba[o + 2] = ptr[s]
                    rgba[o + 3] = 255
                }
            }
            return (rgba, outW, outH)
        }
        return nil
    }
}
