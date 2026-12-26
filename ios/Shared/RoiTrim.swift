import Foundation

/// ROI 内"有牌横向范围"检测（Android RoiTrim.handSpan 的逐行移植）：
/// 跑得快/扑克越出越少时固定 ROI 两侧留大片空白，按"列灰度标准差"找当前真正有牌的左右边界，
/// 只裁这一段再压缩发送。检测不到牌面（maxStd 过低 / 有效宽不足 3%）返回 nil，调用方整幅发送。
///
/// pixels: 行优先 RGBA8（render(toBitmap:format:.RGBA) 输出），width×height 为 ROI 分辨率。
enum RoiTrim {
    static func handSpan(pixels: [UInt8], width: Int, height: Int, margin: Int = 2) -> Range<Int>? {
        let w = width, h = height
        if w < 16 || h < 8 || pixels.count < w * h * 4 { return nil }
        let step = max(1, h / 48)                       // 行抽样：最多约 48 行，足够稳定
        var sum = [Double](repeating: 0, count: w)
        var sum2 = [Double](repeating: 0, count: w)
        var n = 0
        var y = 0
        while y < h {
            let row = y * w * 4
            for x in 0..<w {
                let o = row + x * 4
                let g = (Double(pixels[o]) * 299 + Double(pixels[o + 1]) * 587 + Double(pixels[o + 2]) * 114) / 1000
                sum[x] += g
                sum2[x] += g * g
            }
            n += 1
            y += step
        }
        var maxStd = 0.0
        var std = [Double](repeating: 0, count: w)
        for x in 0..<w {
            let mean = sum[x] / Double(n)
            let v = sum2[x] / Double(n) - mean * mean
            std[x] = v > 0 ? v.squareRoot() : 0
            if std[x] > maxStd { maxStd = std[x] }
        }
        let absMin = 16.0, rel = 0.30
        if maxStd < absMin { return nil }
        let thr = max(absMin, maxStd * rel)
        var l = 0
        while l < w && std[l] < thr { l += 1 }
        if l == w { return nil }
        var r = w - 1
        while r > l && std[r] < thr { r -= 1 }
        if (r - l + 1) * 100 < w * 3 { return nil }
        return max(0, l - margin)..<min(w, r + 1 + margin)
    }

    /// 变化检测缩略图：ROI 均匀采样 64×≤48 灰度（FrameProcessor 逐帧比对用，成本远低于整幅 JPEG 比较）
    static func thumb(pixels: [UInt8], width: Int, height: Int) -> [UInt8] {
        let w = width, h = height
        let tw = 64, th = min(48, max(1, h))
        var out = [UInt8](repeating: 0, count: tw * th)
        for ty in 0..<th {
            let sy = ty * h / th
            let row = sy * w * 4
            for tx in 0..<tw {
                let sx = tx * w / tw
                let o = row + sx * 4
                out[ty * tw + tx] = UInt8((Int(pixels[o]) * 299 + Int(pixels[o + 1]) * 587 + Int(pixels[o + 2]) * 114) / 1000)
            }
        }
        return out
    }

    /// 内容包围盒（四边去背景，十三张/扇形/多排 ROI 用，Android RoiTrim.contentRect 同源移植）：
    /// 按"列/行灰度标准差"找真正有牌的上下左右边界，四周透明/纯色/均匀背景只裁边、不裁牌，
    /// 等比取子区域，不缩放不变形。行边界仅在可分辨时裁（纹理背景整幅都有 std 时自然退化为不裁），
    /// 边界向外按 4px 对齐（只多裁背景绝不裁牌）防逐帧抖动；内容宽/高不足 3% 时该方向不裁。
    /// 返回 (l, r, t, b)：右/下为开区间，已含余量并夹到边界；列方向检测不到内容返回 nil（整幅发送）。
    static func contentRect(pixels: [UInt8], width: Int, height: Int, margin: Int = 3)
        -> (l: Int, r: Int, t: Int, b: Int)? {
        let w = width, h = height
        if w < 16 || h < 16 || pixels.count < w * h * 4 { return nil }
        // 列统计：抽 ≤48 行（与 handSpan 相同）
        let rowStep = max(1, h / 48)
        var cSum = [Double](repeating: 0, count: w)
        var cSum2 = [Double](repeating: 0, count: w)
        var n = 0
        var y = 0
        while y < h {
            let row = y * w * 4
            for x in 0..<w {
                let o = row + x * 4
                let g = (Double(pixels[o]) * 299 + Double(pixels[o + 1]) * 587 + Double(pixels[o + 2]) * 114) / 1000
                cSum[x] += g
                cSum2[x] += g * g
            }
            n += 1
            y += rowStep
        }
        // 行统计：抽 ≤64 列扫全部行
        let colStep = max(1, w / 64)
        let nrc = (w + colStep - 1) / colStep
        var rSum = [Double](repeating: 0, count: h)
        var rSum2 = [Double](repeating: 0, count: h)
        for yy in 0..<h {
            let row = yy * w * 4
            var x = 0
            while x < w {
                let o = row + x * 4
                let g = (Double(pixels[o]) * 299 + Double(pixels[o + 1]) * 587 + Double(pixels[o + 2]) * 114) / 1000
                rSum[yy] += g
                rSum2[yy] += g * g
                x += colStep
            }
        }
        let absMin = 16.0, rel = 0.30
        var cStd = [Double](repeating: 0, count: w)
        var cMax = 0.0
        for x in 0..<w {
            let mean = cSum[x] / Double(n)
            let v = cSum2[x] / Double(n) - mean * mean
            cStd[x] = v > 0 ? v.squareRoot() : 0
            if cStd[x] > cMax { cMax = cStd[x] }
        }
        if cMax < absMin { return nil }
        let thr = max(absMin, cMax * rel)
        var l = 0
        while l < w && cStd[l] < thr { l += 1 }
        if l == w { return nil }
        var r = w - 1
        while r > l && cStd[r] < thr { r -= 1 }
        if (r - l + 1) * 100 < w * 3 { return nil }
        var t = 0
        var b = h
        var rStd = [Double](repeating: 0, count: h)
        var rMax = 0.0
        for yy in 0..<h {
            let mean = rSum[yy] / Double(nrc)
            let v = rSum2[yy] / Double(nrc) - mean * mean
            rStd[yy] = v > 0 ? v.squareRoot() : 0
            if rStd[yy] > rMax { rMax = rStd[yy] }
        }
        if rMax >= absMin {
            let rThr = max(absMin, rMax * rel)
            var tt = 0
            while tt < h && rStd[tt] < rThr { tt += 1 }
            var bb = h - 1
            while bb > tt && rStd[bb] < rThr { bb -= 1 }
            if (bb - tt + 1) * 100 >= h * 3 {
                t = tt
                b = bb + 1
            }
        }
        // 边界向外对齐 4px（只多裁背景绝不裁牌）+ 余量 + 夹取
        l -= l % 4
        if (r + 1) % 4 != 0 { r += 4 - (r + 1) % 4 }
        if b < h {
            t -= t % 4
            if b % 4 != 0 { b += 4 - b % 4 }
        }
        return (max(0, l - margin), min(w, r + 1 + margin), max(0, t - 2), min(h, b + 2))
    }

    /// 粗判全黑帧：抽样像素亮度全部≈0（录屏被系统加密/黑屏时输出全黑帧），与 Android isBitmapBlack 一致
    static func isBlack(pixels: [UInt8], width: Int, height: Int) -> Bool {
        let w = width, h = height
        if w <= 0 || h <= 0 || pixels.count < w * h * 4 { return false }
        let step = max(1, min(w, h) / 24)
        var sampled = 0
        var y = 0
        while y < h {
            let row = y * w * 4
            var x = 0
            while x < w {
                let o = row + x * 4
                if Int(pixels[o]) + Int(pixels[o + 1]) + Int(pixels[o + 2]) > 24 { return false }
                sampled += 1
                x += step
            }
            y += step
        }
        return sampled > 0
    }
}
