import SwiftUI
import PhotosUI
import AVFoundation
import UniformTypeIdentifiers

/// ROI 校准页（免 App Group：校准结果经服务端 HTTP 下发给广播扩展，扩展持久化并热生效）。
/// 流程：相册选横屏游戏截图（或录像截帧）→ 在画面上拖框选手牌区域 → 可切换横条/矩形模式、
/// 数值微调、恢复默认 → 保存并下发。下发后：广播中即时生效；未广播则下次开启发送生效。
struct CalibrationView: View {
    @State private var roi: SenderConfig
    @State private var fetchedInit = false
    @State private var image: UIImage?
    @State private var videoURL: URL?
    @State private var videoDuration: Double = 0
    @State private var frameTime: Double = 0.5
    @State private var sourceName = ""
    @State private var showPicker = false
    @State private var dragStart: CGPoint?
    @State private var dragCur: CGPoint?
    @State private var saveMsg = ""

    init() {
        _roi = State(initialValue: .fixed())
    }

    private static func cfgToConfig(_ cfg: [String: Any]?) -> SenderConfig? {
        guard let cfg = cfg else { return nil }
       func d(_ k: String, _ f: Double) -> Double {
    if let v = cfg[k] as? Double { return v }
    if let v = cfg[k] as? Int { return Double(v) }
    return f
}

func i(_ k: String, _ f: Int) -> Int {
    if let v = cfg[k] as? Int { return v }
    if let v = cfg[k] as? Double { return Int(v) }
    return f
}
        
        return SenderConfig(
            serverUrl: SenderConfig.defaultServerUrl, roomId: SenderConfig.fixedRoomId,
            roiLeft: d("roiLeft", 0.005), roiTop: d("roiTop", 0.80),
            roiRight: d("roiRight", 0.998), roiBottom: d("roiBottom", 1.00),
            maxWidth: i("maxWidth", 1280), quality: i("quality", 75),
            intervalMs: i("intervalMs", 200), stableMs: i("stableMs", 250),
            trim: cfg["trim"] as? String ?? "row"
        )
    }

    var body: some View {
        Form {
            Section(header: Text("1. 选择参考画面（横屏游戏截图/录像）")) {
                Button(sourceName.isEmpty ? "从相册选择截图或录像" : "重新选择（当前：\(sourceName)）") {
                    showPicker = true
                }
                if videoURL != nil && videoDuration > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("录像截帧时间：\(Int(frameTime * 1000))ms")
                            .font(.caption).foregroundColor(.secondary)
                        Slider(value: $frameTime, in: 0...max(0.1, videoDuration - 0.1))
                            .onChange(of: frameTime) { _ in loadVideoFrame() }
                    }
                }
                if image == nil {
                    Text("不选图也可以直接用数值微调当前配置；选图拖框更直观。")
                        .font(.caption).foregroundColor(.secondary)
                }
            }

            if let img = image {
                Section(header: Text("2. 在画面上拖框选手牌区域")) {
                    imageCanvas(img)
                    Text("拖出一个矩形即更新 ROI；横条模式只使用左右边界裁空白，上下边界仍生效（建议框住整条手牌区）。")
                        .font(.caption2).foregroundColor(.secondary)
                }
            }

            Section(header: Text("3. 裁剪模式与数值微调")) {
                Picker("模式", selection: $roi.trim) {
                    Text("横条（麻将/跑得快）").tag("row")
                    Text("矩形（十三张/扇形）").tag("rect")
                }
                .pickerStyle(.segmented)
                stepperRow("左 L", value: $roi.roiLeft)
                stepperRow("上 T", value: $roi.roiTop)
                stepperRow("右 R", value: $roi.roiRight)
                stepperRow("下 B", value: $roi.roiBottom)
                HStack {
                    Button("恢复默认") {
                        roi = .fixed()
                        saveMsg = ""
                    }
                    .foregroundColor(.orange)
                    Spacer()
                    Text("实际生效 ROI: [\(String(format: "%.3f", roi.roiLeft)), \(String(format: "%.3f", roi.roiTop)), \(String(format: "%.3f", roi.roiRight)), \(String(format: "%.3f", roi.roiBottom))]")
                        .font(.caption2).foregroundColor(.secondary)
                }
            }

            Section {
                Button {
                    save()
                } label: {
                    Text("保存并下发到发送端")
                       .font(.system(size: 17, weight: .semibold))
                }
                if !saveMsg.isEmpty {
                    Text(saveMsg).font(.caption).foregroundColor(.secondary)
                }
                Text("下发后广播中即时生效；若广播未开启，下次点「开启发送」后生效。激活码 \(SenderConfig.fixedRoomId)。")
                    .font(.caption2).foregroundColor(.secondary)
            }
        }
        .navigationTitle("ROI 校准")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // 进入页面时拉取服务端当前生效的配置（只拉一次，避免覆盖用户正在编辑的值）
            guard !fetchedInit else { return }
            fetchedInit = true
            ServerAPI.status(room: SenderConfig.fixedRoomId) { st in
                if let c = Self.cfgToConfig(st.cfg) {
                    DispatchQueue.main.async { roi = c }
                }
            }
        }
        .sheet(isPresented: $showPicker) {
            MediaPicker(onImage: { img in
                image = img
                videoURL = nil
                videoDuration = 0
                sourceName = "图片"
                saveMsg = ""
            }, onVideo: { url, dur in
                videoURL = url
                videoDuration = dur
                frameTime = min(0.5, max(0, dur - 0.1))
                sourceName = "录像"
                saveMsg = ""
                loadVideoFrame()
            })
        }
    }

    // ---- 画面 + 拖框 ----

    @ViewBuilder
    private func imageCanvas(_ img: UIImage) -> some View {
        let w = UIScreen.main.bounds.width - 32
        let h = max(80, w * img.size.height / max(1, img.size.width))
        ZStack {
            Image(uiImage: img)
                .resizable()
                .frame(width: w, height: h)
            roiOverlay(width: w, height: h)
        }
        .frame(width: w, height: h)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 4)
            .onChanged { g in
                if dragStart == nil { dragStart = g.startLocation }
                dragCur = g.location
            }
            .onEnded { _ in
                commitDrag(width: w, height: h)
            })
    }

    @ViewBuilder
    private func roiOverlay(width w: CGFloat, height h: CGFloat) -> some View {
        let rect = activeRect(width: w, height: h)
        Rectangle()
            .stroke(Color.blue, lineWidth: 2)
            .background(Color.blue.opacity(0.12))
            .frame(width: max(2, rect.width), height: max(2, rect.height))
            .position(x: rect.midX, y: rect.midY)
    }

    private func activeRect(width w: CGFloat, height h: CGFloat) -> CGRect {
        if let s = dragStart, let c = dragCur {
            return CGRect(x: min(s.x, c.x), y: min(s.y, c.y),
                          width: abs(c.x - s.x), height: abs(c.y - s.y))
        }
        return CGRect(x: roi.roiLeft * w, y: roi.roiTop * h,
                      width: (roi.roiRight - roi.roiLeft) * w,
                      height: (roi.roiBottom - roi.roiTop) * h)
    }

    private func commitDrag(width w: CGFloat, height h: CGFloat) {
        defer { dragStart = nil; dragCur = nil }
        guard let s = dragStart, let c = dragCur else { return }
        let rect = CGRect(x: min(s.x, c.x), y: min(s.y, c.y),
                          width: abs(c.x - s.x), height: abs(c.y - s.y))
        guard rect.width > 8, rect.height > 8 else { return }   // 误触（太小的框不生效）
        func clamp01(_ v: CGFloat) -> Double { max(0, min(1, Double(v))) }
        roi.roiLeft = clamp01(rect.minX / w)
        roi.roiRight = clamp01(rect.maxX / w)
        roi.roiTop = clamp01(rect.minY / h)
        roi.roiBottom = clamp01(rect.maxY / h)
        if roi.roiRight - roi.roiLeft < 0.02 || roi.roiBottom - roi.roiTop < 0.01 {
            saveMsg = "框太小：左右差需 >0.02、上下差需 >0.01"
        }
    }

    // ---- 录像截帧 ----

    private func loadVideoFrame() {
        guard let url = videoURL else { return }
        let t = frameTime
        DispatchQueue.global(qos: .userInitiated).async {
            let gen = AVAssetImageGenerator(asset: AVAsset(url: url))
            gen.appliesPreferredTrackTransform = true
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)
            if let cg = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil) {
                DispatchQueue.main.async { image = UIImage(cgImage: cg) }
            }
        }
    }

    // ---- 微调 / 保存 ----

    private func stepperRow(_ label: String, value: Binding<Double>) -> some View {
        HStack(spacing: 12) {
            Text(label).font(.caption).frame(width: 40, alignment: .leading)
            Button("−") { value.wrappedValue = max(0, ((value.wrappedValue - 0.005) * 1000).rounded() / 1000) }
                .frame(width: 36, height: 28).background(Color(.systemGray5)).cornerRadius(6)
            Text(String(format: "%.3f", value.wrappedValue))
                .font(.system(size: 14, design: .monospaced)).frame(width: 64)
            Button("+") { value.wrappedValue = min(1, ((value.wrappedValue + 0.005) * 1000).rounded() / 1000) }
                .frame(width: 36, height: 28).background(Color(.systemGray5)).cornerRadius(6)
            Spacer()
        }
        .buttonStyle(.plain)
    }

    private func save() {
        var c = roi
        c.trim = roi.trim
        guard c.roiValid else {
            saveMsg = "ROI 无效：左右差需 >0.02、上下差需 >0.01，且都在 0~1 内"
            return
        }
        saveMsg = "下发中…"
        ServerAPI.pushConfig(room: SenderConfig.fixedRoomId, cfg: c) { ok, msg in
            DispatchQueue.main.async { saveMsg = ok ? msg + "（重新开启发送后确定生效）" : msg }
        }
    }
}

// ---- 相册选择（PHPicker 走系统进程，无需相册权限，合规）----

struct MediaPicker: UIViewControllerRepresentable {
    let onImage: (UIImage) -> Void
    let onVideo: (URL, Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var cfg = PHPickerConfiguration()
        cfg.filter = .any(of: [.images, .videos])
        cfg.selectionLimit = 1
        let p = PHPickerViewController(configuration: cfg)
        p.delegate = context.coordinator
        return p
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: MediaPicker
        init(_ parent: MediaPicker) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let item = results.first?.itemProvider else { return }
            if item.canLoadObject(ofClass: UIImage.self) {
                item.loadObject(ofClass: UIImage.self) { obj, _ in
                    guard let img = obj as? UIImage else { return }
                    DispatchQueue.main.async { self.parent.onImage(img) }
                }
            } else if item.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                item.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, _ in
                    guard let src = url else { return }
                    let tmp = FileManager.default.temporaryDirectory
                        .appendingPathComponent("hs_\(Int(Date().timeIntervalSince1970))_\(src.lastPathComponent)")
                    try? FileManager.default.removeItem(at: tmp)
                    try? FileManager.default.copyItem(at: src, to: tmp)
                    let dur = CMTimeGetSeconds(AVAsset(url: tmp).duration)
                    DispatchQueue.main.async { self.parent.onVideo(tmp, max(0.2, dur)) }
                }
            }
        }
    }
}
