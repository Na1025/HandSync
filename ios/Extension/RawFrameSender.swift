import CoreVideo
import CoreMedia
import Foundation
import QuartzCore

/// iOS 发送端终局方案（raw 直传）：扩展只做"搬运工"——按 ROI 读 YUV420SP 原始字节、分块直发。
/// 零 CoreImage / 零 ImageIO / 零 CGContext / 零裁剪 / 零检测 / 零编码。
/// 分段通电证实：扩展进程里任何真实图像处理（软渲染、本地 JPEG 编码）都会触发系统终止广播
/// （「尝试开始无效的直播会话」弹窗），唯一稳定过的 A 包恰好从未触达这些 API。
/// raw 模式把扩展工作量压到 memcpy + WS 发送；ROI 裁剪、色彩转换、JPEG 编码全部由服务端
/// ios_sender 模块完成，服务端转出的 roi_frame 与安卓协议完全一致（安卓接收端零改动）。
final class RawFrameSender {
    /// 每块字节数：base64 后 ~55KB JSON，远低于服务端 200KB 上限
    /// （历史上 40KB 级 roi_frame 消息已证实能发出且有 5 秒存活记录，故不取更大块）
    static let chunkBytes = 40_000
    /// 发送节流（ms）：与 intervalMs 同语义，4fps
    static let minIntervalMs = 200

    private let lock = NSLock()
    private var cfg: SenderConfig
    private var lastMs: Double = 0
    private var frameId: UInt64 = 0
    private(set) var framesProc = 0          // 进入 handle 的视频帧总数（dbg 的 proc）
    private(set) var framesSent = 0          // 完成分块派发的帧数（dbg 的 sent）
    private(set) var lastW = 0, lastH = 0    // 最近一帧视频分辨率（dbg 的 bw/bh）
    private(set) var lastStage = 0           // 0=收到帧 1=YUV 读取完成 3=分块已派发送
    /// 每块一条 JSON dict（SampleHandler → client.sendRawJson → 服务端 yuv_chunk）
    var onChunk: (([String: Any]) -> Void)?

    init(config: SenderConfig) {
        self.cfg = config
    }

    /// cfg 热更新（服务端下发时调用，ROI 变化立即生效）
    func update(config: SenderConfig) {
        lock.lock(); cfg = config; lock.unlock()
    }

    /// ReplayKit 回调线程入口：节流 → 锁 buffer → ROI 逐行拷贝 Y/CbCr 平面 → 分块回调。
    /// 全程 memcpy 级操作（ROI 888×384 ≈ 511KB 拷贝 <2ms），无任何图像框架调用。
    func handle(_ sampleBuffer: CMSampleBuffer) {
        framesProc += 1
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = CACurrentMediaTime() * 1000
        lock.lock()
        if now - lastMs < Double(Self.minIntervalMs) { lock.unlock(); return }
        let c = cfg
        lock.unlock()

        let bw = CVPixelBufferGetWidth(pb)
        let bh = CVPixelBufferGetHeight(pb)
        lastW = bw
        lastH = bh
        let x0 = max(0, min(bw - 1, Int((c.roiLeft * Double(bw)).rounded())))
        let x1 = max(x0 + 1, min(bw, Int((c.roiRight * Double(bw)).rounded())))
        let y0 = max(0, min(bh - 1, Int((c.roiTop * Double(bh)).rounded())))
        let y1 = max(y0 + 1, min(bh, Int((c.roiBottom * Double(bh)).rounded())))
        let roiW = x1 - x0, roiH = y1 - y0
        guard roiW >= 16, roiH >= 8, roiW * roiH <= 4_000_000 else { return }

        // 只支持 4:2:0 双平面（420v/420f，ReplayKit 固定输出）；其他格式放弃本帧
        let t = CVPixelBufferGetPixelFormatType(pb)
        guard t == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
           || t == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return }

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self)
        else { return }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)

        // Y 平面：ROI 逐行拷贝（服务端按 w=h=roiW/roiH 平铺解码）
        var yuv = [UInt8]()
        yuv.reserveCapacity(roiW * roiH * 3 / 2)
        for row in y0..<y1 {
            let p = yBase + row * yStride + x0
            yuv.append(contentsOf: UnsafeBufferPointer(start: p, count: roiW))
        }
        // CbCr 交错平面：半分辨率逐行拷贝（行内偏移按字节 ×2 对齐到 ROI 起始列）
        let cw = roiW / 2, ch = roiH / 2
        for row in 0..<ch {
            let p = cBase + (y0 / 2 + row) * cStride + (x0 / 2) * 2
            yuv.append(contentsOf: UnsafeBufferPointer(start: p, count: cw * 2))
        }

        lastStage = 1
        lock.lock()
        lastMs = now
        frameId &+= 1
        let fid = Int(frameId)
        lock.unlock()

        // 分块派发（每块 base64 后 ~55KB；服务端按 fid 拼齐后转 JPEG 转发）
        let total = (yuv.count + Self.chunkBytes - 1) / Self.chunkBytes
        var off = 0
        for i in 0..<total {
            let n = min(Self.chunkBytes, yuv.count - off)
            let piece = Data(yuv[off..<(off + n)])
            off += n
            onChunk?([
                "type": "yuv_chunk",
                "fid": fid,
                "idx": i,
                "total": total,
                "w": roiW,
                "h": roiH,
                "data": piece.base64EncodedString(),
            ])
        }
        lastStage = 3
        framesSent += 1
    }
}
