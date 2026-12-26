import Foundation

/// 发送端配置（App 写入 / Broadcast 扩展读取，经 App Group UserDefaults 共享）。
/// 参数与 Android ceshi profile 一致：roiRect=(0.005,0.80,0.998,1.00)、maxWidth=1280、q=75、interval=200ms。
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

    init(serverUrl: String, roomId: String, roiLeft: Double, roiTop: Double,
         roiRight: Double, roiBottom: Double, maxWidth: Int, quality: Int,
         intervalMs: Int, stableMs: Int = 250, trim: String = "row") {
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
    }

    var isRectTrim: Bool { trim == "rect" }

    private enum CodingKeys: String, CodingKey {
        case serverUrl, roomId, roiLeft, roiTop, roiRight, roiBottom
        case maxWidth, quality, intervalMs, stableMs, trim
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
    }

    static let appGroupId = "group.com.test.handsync"
    static let defaultsKey = "senderConfig"

    static let defaultServerUrl = "ws://146.56.235.162:8080/ws"

    /// 与 Android assets/profiles/ceshi.json 对齐的默认值
    static func makeDefault() -> SenderConfig {
        SenderConfig(
            serverUrl: defaultServerUrl,
            roomId: "",
            roiLeft: 0.005, roiTop: 0.80, roiRight: 0.998, roiBottom: 1.00,
            maxWidth: 1280, quality: 75, intervalMs: 200
        )
    }

    var roiValid: Bool {
        roiLeft >= 0 && roiTop >= 0 && roiRight <= 1 && roiBottom <= 1 &&
            (roiRight - roiLeft) > 0.02 && (roiBottom - roiTop) > 0.01
    }

    // ---- App Group 存取（扩展与 App 都用这一份） ----

    static func load() -> SenderConfig {
        guard let d = sharedDefaults()?.data(forKey: defaultsKey) else { return .makeDefault() }
        return (try? JSONDecoder().decode(SenderConfig.self, from: d)) ?? .makeDefault()
    }

    static func save(_ c: SenderConfig) {
        guard let d = try? JSONEncoder().encode(c) else { return }
        sharedDefaults()?.set(d, forKey: defaultsKey)
    }

    /// senderId：首次生成 UUID 后固定（与 Android 的 senderId 语义一致）
    static func senderId() -> String {
        let d = sharedDefaults()
        if let s = d?.string(forKey: "senderId"), !s.isEmpty { return s }
        let s = UUID().uuidString
        d?.set(s, forKey: "senderId")
        return s
    }

    static func sharedDefaults() -> UserDefaults? {
        UserDefaults(suiteName: appGroupId)
    }
}
