import Foundation

/// 主 App ↔ 服务端 HTTP 接口（免 App Group 的替代通道）：
/// 状态轮询 /sender_status、ROI 配置下发 /push_cfg、关闭发送 /stop。
/// 服务端收到后经 WebSocket 转给广播扩展；Android 接收端忽略这些消息类型，不受影响。
enum ServerAPI {
    struct Status {
        var senderOnline: Bool = false
        var peerOnline: Bool = false
        var sharing: Bool = false
        var frames: Int = 0
        var bytes: Int = 0
        var lastFrameAgeMs: Int?
        var lastSize: [Int]?
        var cfg: [String: Any]?
        var diag: [String: Any]?
    }

    /// ws://host:port/ws → http://host:port
    static var httpBase: String {
        let raw = SenderConfig.fixed().serverUrl
        if raw.lowercased().hasPrefix("ws://") {
            let rest = String(raw.dropFirst(5))
            return rest.hasSuffix("/ws") ? "http://" + String(rest.dropLast(3)) : "http://" + rest
        }
        if raw.lowercased().hasPrefix("wss://") {
            let rest = String(raw.dropFirst(6))
            return rest.hasSuffix("/ws") ? "https://" + String(rest.dropLast(3)) : "https://" + rest
        }
        return raw
    }

    private static func request(_ path: String, method: String = "GET", body: [String: Any]? = nil,
                                completion: @escaping (Data?) -> Void) {
        guard let url = URL(string: httpBase + path) else { completion(nil); return }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.httpMethod = method
        if let body = body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        URLSession.shared.dataTask(with: req) { data, _, _ in completion(data) }.resume()
    }

    /// 轮询发送端状态（1~2s 一次）
    static func status(room: String, completion: @escaping (Status) -> Void) {
        request("/sender_status?room=\(room)") { data in
            var st = Status()
            if let data = data,
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                st.senderOnline = obj["senderOnline"] as? Bool ?? false
                st.peerOnline = obj["peerOnline"] as? Bool ?? false
                st.sharing = obj["sharing"] as? Bool ?? false
                st.frames = obj["frames"] as? Int ?? 0
                st.bytes = obj["bytes"] as? Int ?? 0
                st.lastFrameAgeMs = obj["lastFrameAgeMs"] as? Int
                st.lastSize = obj["lastSize"] as? [Int]
                st.cfg = obj["cfg"] as? [String: Any]
                st.diag = obj["diag"] as? [String: Any]
            }
            completion(st)
        }
    }

    /// 下发 ROI 校准配置；delivered=true 表示发送端在线已实时收到（广播中即时生效）
    static func pushConfig(room: String, cfg: SenderConfig, completion: @escaping (Bool, String) -> Void) {
        let body: [String: Any] = [
            "roiLeft": cfg.roiLeft, "roiTop": cfg.roiTop,
            "roiRight": cfg.roiRight, "roiBottom": cfg.roiBottom,
            "trim": cfg.trim, "maxWidth": cfg.maxWidth, "quality": cfg.quality,
            "intervalMs": cfg.intervalMs, "stableMs": cfg.stableMs,
        ]
        request("/push_cfg?room=\(room)", method: "POST", body: body) { data in
            if let data = data,
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               obj["ok"] as? Bool == true {
                let delivered = obj["delivered"] as? Bool ?? false
                completion(true, delivered ? "已下发，发送端已实时生效" : "已下发到服务器，发送端开启后生效")
            } else {
                completion(false, "下发失败：检查网络与服务器")
            }
        }
    }

    /// 关闭发送：服务端转 cmd{stop} 给扩展 → 扩展立即发 sharing=false 并结束广播
    static func stop(room: String, completion: @escaping (Bool, String) -> Void) {
        request("/stop?room=\(room)", method: "POST", body: [:]) { data in
            if let data = data,
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               obj["ok"] as? Bool == true {
                completion(true, "已发送停止命令")
            } else {
                completion(false, "发送端不在线（可能已停止）")
            }
        }
    }
}
