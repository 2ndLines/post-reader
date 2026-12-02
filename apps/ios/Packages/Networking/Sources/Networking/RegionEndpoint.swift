import Foundation

/// 区域端点（01 §8.1）。D1 默认方案下由 xcconfig 固定（Info.plist 的 HomeRegion、APIHostIntl、APIHostCN）。
public struct RegionEndpoint: Sendable, Equatable {
    public enum Region: String, Sendable { case cn, intl }

    public let region: Region
    public let apiBase: URL
    public let wsURL: URL

    public init(region: Region, host: String, secure: Bool = true) {
        self.region = region
        let http = secure ? "https" : "http"
        let ws = secure ? "wss" : "ws"
        // host 来自 xcconfig，格式在构建时确定；不合法属于构建配置错误
        apiBase = URL(string: "\(http)://\(host)/v1")! // swiftlint:disable:this force_unwrapping
        wsURL = URL(string: "\(ws)://\(host)/v1/stream")! // swiftlint:disable:this force_unwrapping
    }

    /// 从 Info.plist 读取；本地后端（localhost）用明文 http / ws，其余一律 TLS
    public static func fromInfoDictionary(_ info: [String: Any]) -> RegionEndpoint? {
        guard let raw = info["HomeRegion"] as? String, let region = Region(rawValue: raw),
              let host = info[region == .cn ? "APIHostCN" : "APIHostIntl"] as? String, !host.isEmpty
        else { return nil }
        let local = host.hasPrefix("localhost") || host.hasPrefix("127.0.0.1")
        return RegionEndpoint(region: region, host: host, secure: !local)
    }
}
