import Foundation

/// 当前登录会话的凭据（存于 Keychain `auth/session`，01 §15.1；由 Commerce 的登录流程写入）
public struct SessionCredentials: Sendable, Equatable {
    public let accessToken: String
    /// k_sess：请求签名的 HMAC 密钥
    public let sessionKey: Data

    public init(accessToken: String, sessionKey: Data) {
        self.accessToken = accessToken
        self.sessionKey = sessionKey
    }
}

/// 中间件读取与刷新会话的接口。refresh() 调用 `/auth/refresh`（带 App Attest），失败时抛错。
public protocol SessionProviding: Sendable {
    func current() async -> SessionCredentials?
    func refresh() async throws -> SessionCredentials
}

/// 设备证明（01 §24.3 DeviceAttesting）：iOS 实现为 App Attest，测试中替换为假实现
public protocol DeviceAttesting: Sendable {
    /// 返回 (keyId, assertion base64)。clientData 按 02 §10.2：`METHOD|PATH|hex(SHA256(rawBody))|X-Ts`
    func assertion(for clientData: Data) async throws -> (keyId: String, assertion: String)
}

/// 刷新单飞（01 §8.2 AuthMiddleware）：并发收到 AUTH_EXPIRED 时只发一次刷新，其余等待同一结果
public actor RefreshCoordinator {
    private let session: any SessionProviding
    private var inFlight: Task<SessionCredentials, any Error>?

    public init(session: any SessionProviding) {
        self.session = session
    }

    public func refresh() async throws -> SessionCredentials {
        if let inFlight {
            return try await inFlight.value
        }
        let task = Task { try await session.refresh() }
        inFlight = task
        defer { inFlight = nil }
        return try await task.value
    }
}
