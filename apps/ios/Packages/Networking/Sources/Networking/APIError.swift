import Foundation

/// 服务端错误（problem+json，02 §12）。客户端只按 code 分支处理，不解析 detail 文本。
public struct APIError: Error, Equatable, Sendable {
    public let status: Int
    /// 契约中的 ErrorCode 原值；未知值保留原文，由上层按通用错误处理
    public let code: String
    public let traceId: String?
    /// DAILY_LIMIT 时的重置时间
    public let resetAt: Date?
    /// RATE_LIMITED 时的 Retry-After（秒）
    public let retryAfter: Int?

    public init(status: Int, code: String, traceId: String? = nil, resetAt: Date? = nil, retryAfter: Int? = nil) {
        self.status = status
        self.code = code
        self.traceId = traceId
        self.resetAt = resetAt
        self.retryAfter = retryAfter
    }

    static func decode(status: Int, body: Data, retryAfter: Int?) -> APIError {
        struct Problem: Decodable {
            let code: String?
            let traceId: String?
            let resetAt: String?
        }
        let problem = try? JSONDecoder().decode(Problem.self, from: body)
        let resetAt = problem?.resetAt.flatMap { ISO8601DateFormatter().date(from: $0) }
        return APIError(
            status: status, code: problem?.code ?? "INTERNAL", traceId: problem?.traceId,
            resetAt: resetAt, retryAfter: retryAfter
        )
    }
}
