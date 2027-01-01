import Foundation

/// 发送端配置。免 App Group 版：主 App 与广播扩展是两个隔离沙盒，无法共享 UserDefaults，
/// 因此激活码/服务器/ROI/直传参数全部**编译进扩展二进制**（`fixed()` 返回的常量）；
/// 主 App 只做展示与拉起广播，不再写入配置。参数与 Android ceshi profile 一致：
/// roiRect=(0.005,0.80,0.998,1.00)、maxWidth=1280、q=75、interval=200ms。
struct SenderConfig: Codable, Equatable {
    var serverUrl: String
    var roomId: String          // 6 位激活码（房间号）
    var roiLeft: Double
    var roiTop: Double
    var roiRight: Double
    var roiBottom: Double
    var maxWidth: Int
    var quality: Int            // JPEG 质量 40-90
    var intervalMs: Int         // 最小发送周期（画面变化即发，最快不超过该周期）
    var stableMs: Int           // 稳定确认：画面安静 ≥ 该值立即发送（200~350ms，与 Android ROI_STABLE_MS 对齐）
    var trim: String            // 裁剪模式："row"=横条只裁左右（麻将/跑得快）；"rect"=四边去背景（十三张/扇形/多排）
    var diagMode: String = "raw"    // 诊断/直传模式（随覆盖配置持久化：广播一开始即按目标模式跑，无过渡期污染）

    init(serverUrl: String, roomId: String, roiLeft: Double, roiTop: Double,
         roiRight: Double, roiBottom: Double, maxWidth: Int, quality: Int,
         intervalMs: Int, stableMs: Int = 250, trim: String = "row",
         diagMode: String = "raw") {
        self.serverUrl = serverUrl
        self.roomId = roomId
        self.roiLeft = roiLeft
        self.roiTop = roiTop
        self.roiRight = roiRight
        self.roiBottom = roiBottom
        self.maxWidth = maxWidth
        self.quality = quality
        self.intervalMs = intervalMs
        self.stableMs = stableMs
        self.trim = trim == "rect" ? "rect" : "row"
        self.diagMode = SenderConfig.validMode(diagMode)
    }

    var isRectTrim: Bool { trim == "rect" }

    private enum CodingKeys: String, CodingKey {
        case serverUrl, roomId, roiLeft, roiTop, roiRight, roiBottom
        case maxWidth, quality, intervalMs, stableMs, trim, diagMode
    }

    /// 旧版本配置 JSON 缺 stableMs/trim 时补默认值，避免整份解码失败丢配置
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        serverUrl = try c.decodeIfPresent(String.self, forKey: .serverUrl) ?? SenderConfig.defaultServerUrl
        roomId = try c.decodeIfPresent(String.self, forKey: .roomId) ?? ""
        roiLeft = try c.decodeIfPresent(Double.self, forKey: .roiLeft) ?? 0.005
        roiTop = try c.decodeIfPresent(Double.self, forKey: .roiTop) ?? 0.80
        roiRight = try c.decodeIfPresent(Double.self, forKey: .roiRight) ?? 0.998
        roiBottom = try c.decodeIfPresent(Double.self, forKey: .roiBottom) ?? 1.00
        maxWidth = try c.decodeIfPresent(Int.self, forKey: .maxWidth) ?? 1280
        quality = try c.decodeIfPresent(Int.self, forKey: .quality) ?? 75
        intervalMs = try c.decodeIfPresent(Int.self, forKey: .intervalMs) ?? 200
        stableMs = try c.decodeIfPresent(Int.self, forKey: .stableMs) ?? 250
        trim = (try c.decodeIfPresent(String.self, forKey: .trim)) == "rect" ? "rect" : "row"
        diagMode = SenderConfig.validMode(try c.decodeIfPresent(String.self, forKey: .diagMode) ?? "raw")
    }

    /// 免 App Group 方案：激活码编译进二进制（换码改这一行重新出包即可）
    static let fixedRoomId = "237102"
    static let defaultsKey = "senderConfig"
    static let overrideKey = "roiOverride"      // ROI 校准下发后的覆盖配置（扩展进程内持久化）
    static let clientToken = "ios"              // join 时的角色标识：服务端据此识别 iOS 发送端（下发 cfg/stop）

    static let defaultServerUrl = "ws://146.56.235.162:8080/ws"

    /// 编译期固定配置（广播扩展 broadcastStarted 时直接使用，不读存储）
    static func fixed() -> SenderConfig {
        .makeDefault()
    }

    /// 与 Android assets/profiles/ceshi.json 对齐的默认值
    static func makeDefault() -> SenderConfig {
        SenderConfig(
            serverUrl: defaultServerUrl,
            roomId: fixedRoomId,
            roiLeft: 0.005, roiTop: 0.80, roiRight: 0.998, roiBottom: 1.00,
            maxWidth: 1280, quality: 75, intervalMs: 200
        )
    }

    // ---- ROI 校准覆盖（免 App Group：主 App 经服务端 HTTP 下发 → 扩展收到后存这里）----
    /// 实际生效配置：校准覆盖优先，无覆盖回落编译期常量
    static func active() -> SenderConfig {
        loadOverride() ?? .fixed()
    }

    /// 扩展进程内持久化校准配置（重启广播/杀进程后仍生效）
    static func saveOverride(_ c: SenderConfig) {
        guard let d = try? JSONEncoder().encode(c) else { return }
        sharedDefaults()?.set(d, forKey: overrideKey)
    }

    static func loadOverride() -> SenderConfig? {
        guard let d = sharedDefaults()?.data(forKey: overrideKey) else { return nil }
        guard var c = try? JSONDecoder().decode(SenderConfig.self, from: d) else { return nil }
        // 消毒：已证实触发系统终止广播的路径（render=CIContext 渲染；yuv/full=直读+本地 JPEG 编码）
        // 在设备上的旧残留一律回落 raw 直传，防止新包装机后启动即死（远程推送救不了启动期死亡）。
        // idle/send/bigsend/render 仅诊断复测时经服务端显式下发保留。
        switch c.diagMode {
        case "idle", "send", "bigsend", "render": break
        default: c.diagMode = "raw"
        }
        return c
    }

    /// 恢复默认：删除覆盖配置
    static func clearOverride() {
        sharedDefaults()?.removeObject(forKey: overrideKey)
    }

    /// 远程诊断模式白名单：非法值一律回落 raw=终局直传路径（扩展零图像处理）
    static func validMode(_ m: String) -> String {
        switch m {
        case "idle", "render", "yuv", "encode", "send", "bigsend", "full", "raw": return m
        default: return "raw"
        }
    }

    /// 由服务端下发的 cfg 消息构造配置（roomId/serverUrl 沿用编译期常量，防篡改）
    static func fromServerCfg(_ obj: [String: Any]) -> SenderConfig? {
        func d(_ key: String, _ dflt: Double) -> Double { obj[key] as? Double ?? (obj[key] as? Int).flatMap(Double.init) ?? dflt }
        func i(_ key: String, _ dflt: Int) -> Int { obj[key] as? Int ?? (obj[key] as? Double).flatMap(Int.init) ?? dflt }
        let c = SenderConfig(
            serverUrl: defaultServerUrl,
            roomId: fixedRoomId,
            roiLeft: d("roiLeft", 0.005), roiTop: d("roiTop", 0.80),
            roiRight: d("roiRight", 0.998), roiBottom: d("roiBottom", 1.00),
            maxWidth: i("maxWidth", 1280), quality: i("quality", 75),
            intervalMs: i("intervalMs", 200), stableMs: i("stableMs", 250),
            trim: obj["trim"] as? String ?? "row",
            diagMode: validMode(obj["mode"] as? String ?? "raw")
        )
        return c.roiValid ? c : nil
    }

    var roiValid: Bool {
        roiLeft >= 0 && roiTop >= 0 && roiRight <= 1 && roiBottom <= 1 &&
            (roiRight - roiLeft) > 0.02 && (roiBottom - roiTop) > 0.01
    }

    // ---- 进程内存取（免 App Group：App 与扩展各存各的，互不可见）----
    // 扩展进程用它持久化 senderId（同一安装保持不变）；senderConfig 已由 fixed() 取代

    static func load() -> SenderConfig {
        guard let d = sharedDefaults()?.data(forKey: defaultsKey) else { return .fixed() }
        return (try? JSONDecoder().decode(SenderConfig.self, from: d)) ?? .fixed()
    }

    static func save(_ c: SenderConfig) {
        guard let d = try? JSONEncoder().encode(c) else { return }
        sharedDefaults()?.set(d, forKey: defaultsKey)
    }

    /// senderId：首次生成 UUID 后固定（与 Android 的 senderId 语义一致；扩展进程内持久化）
    static func senderId() -> String {
        let d = sharedDefaults()
        if let s = d?.string(forKey: "senderId"), !s.isEmpty { return s }
        let s = UUID().uuidString
        d?.set(s, forKey: "senderId")
        return s
    }

    static func sharedDefaults() -> UserDefaults? {
        // 免 App Group：改用进程自己的标准 UserDefaults（各自沙盒内持久化）
        UserDefaults.standard
    }
}
