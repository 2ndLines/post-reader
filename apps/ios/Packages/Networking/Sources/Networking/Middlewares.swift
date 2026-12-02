import CryptoKit
import Foundation
import HTTPTypes
import OpenAPIRuntime

/// HTTP 中间件链（01 §8.2）。挂到生成的 Client 上的顺序：
/// ClientVersion → Auth → Signing → Attest → Retry → Problem（Idempotency-Key 是契约中的必填头，由调用方传入，见 P4-IOS-04 Q2）。
/// 签名与证明按请求是否带契约声明的头（X-Sig、X-Attest-Assertion）决定，调用方对这些头传占位值，由中间件改写。
public enum MiddlewareChain {
    public static func make(
        clientVersion: String,
        session: any SessionProviding,
        attest: any DeviceAttesting,
        now: @escaping @Sendable () -> Date = Date.init
    ) -> [any ClientMiddleware] {
        let refresher = RefreshCoordinator(session: session)
        return [
            ClientVersionMiddleware(version: clientVersion),
            AuthMiddleware(session: session, refresher: refresher),
            SigningMiddleware(session: session, now: now),
            AttestMiddleware(attest: attest, now: now),
            RetryMiddleware(),
            ProblemMiddleware(),
        ]
    }
}

extension HTTPField.Name {
    static let xClientVersion = Self("X-Client-Version")! // swiftlint:disable:this force_unwrapping
    static let xTs = Self("X-Ts")! // swiftlint:disable:this force_unwrapping
    static let xNonce = Self("X-Nonce")! // swiftlint:disable:this force_unwrapping
    static let xSig = Self("X-Sig")! // swiftlint:disable:this force_unwrapping
    static let xAttestKeyId = Self("X-Attest-Key-Id")! // swiftlint:disable:this force_unwrapping
    static let xAttestAssertion = Self("X-Attest-Assertion")! // swiftlint:disable:this force_unwrapping
}

/// 请求体最多缓冲 1 MiB（签名、证明与重放都需要原始字节；POST /jobs 的上限远小于此）
let maxBufferedBody = 1 << 20

func bufferedBody(_ body: HTTPBody?) async throws -> Data {
    guard let body else { return Data() }
    return try await Data(collecting: body, upTo: maxBufferedBody)
}

func millis(_ date: Date) -> String {
    String(Int64((date.timeIntervalSince1970 * 1000).rounded(.down)))
}

/// 1：版本头与语言；426 CLIENT_TOO_OLD 由 ProblemMiddleware 转为 APIError，VersionGate 订阅（§22.5）
struct ClientVersionMiddleware: ClientMiddleware {
    let version: String

    func intercept(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID _: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var request = request
        request.headerFields[.xClientVersion] = version
        request.headerFields[.acceptLanguage] = Locale.preferredLanguages.prefix(3).joined(separator: ", ")
        return try await next(request, body, baseURL)
    }
}

/// 2：Bearer 令牌；收到 401 AUTH_EXPIRED 时单飞刷新后重放一次（重放会重新签名与证明）
struct AuthMiddleware: ClientMiddleware {
    /// 不带访问令牌的接口（02 §4.2 鉴权列为「无」、refresh token 或 Apple JWS）
    static let anonymous: Set = [
        "signInWithApple", "sendEmailCode", "verifyEmailCode", "refreshSession",
        "appStoreNotification", "healthz", "readyz",
    ]
    let session: any SessionProviding
    let refresher: RefreshCoordinator

    func intercept(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        guard !Self.anonymous.contains(operationID) else {
            return try await next(request, body, baseURL)
        }
        let bytes = try await bufferedBody(body)
        func send(_ token: String?) async throws -> (HTTPResponse, HTTPBody?) {
            var request = request
            if let token {
                request.headerFields[.authorization] = "Bearer \(token)"
            }
            return try await next(request, body == nil ? nil : HTTPBody(bytes), baseURL)
        }
        // ProblemMiddleware 在内层：AUTH_EXPIRED 以 APIError 抛出
        do {
            return try await send(session.current()?.accessToken)
        } catch let error as APIError where error.code == "AUTH_EXPIRED" {
            let refreshed = try await refresher.refresh()
            return try await send(refreshed.accessToken)
        }
    }
}

/// 3：请求签名（02 §10.3）
struct SigningMiddleware: ClientMiddleware {
    let session: any SessionProviding
    let now: @Sendable () -> Date

    func intercept(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID _: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        guard request.headerFields[.xSig] != nil, let credentials = await session.current() else {
            return try await next(request, body, baseURL)
        }
        let bytes = try await bufferedBody(body)
        var request = request
        let url = fullURL(baseURL: baseURL, request: request)
        let ts = millis(now())
        let nonce = RequestSigner.makeNonce()
        let sts = RequestSigner.stringToSign(.init(
            method: request.method.rawValue, path: url.path, query: RequestSigner.queryPairs(of: url),
            ts: ts, nonce: nonce, body: bytes
        ))
        request.headerFields[.xTs] = ts
        request.headerFields[.xNonce] = nonce
        request.headerFields[.xSig] = RequestSigner.signature(key: credentials.sessionKey, stringToSign: sts)
        return try await next(request, body == nil ? nil : HTTPBody(bytes), baseURL)
    }
}

/// 4：App Attest 断言（02 §10.2）：clientData = METHOD|PATH|hex(SHA256(rawBody))|X-Ts；X-Ts 与签名共用
struct AttestMiddleware: ClientMiddleware {
    let attest: any DeviceAttesting
    let now: @Sendable () -> Date

    func intercept(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID _: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        guard request.headerFields[.xAttestAssertion] != nil else {
            return try await next(request, body, baseURL)
        }
        let bytes = try await bufferedBody(body)
        var request = request
        let ts = request.headerFields[.xTs].flatMap { $0.allSatisfy(\.isNumber) && !$0.isEmpty ? $0 : nil }
            ?? millis(now())
        request.headerFields[.xTs] = ts
        let path = fullURL(baseURL: baseURL, request: request).path
        let clientData = AttestClientData.make(method: request.method.rawValue, path: path, body: bytes, ts: ts)
        let (keyId, assertion) = try await attest.assertion(for: clientData)
        request.headerFields[.xAttestKeyId] = keyId
        request.headerFields[.xAttestAssertion] = assertion
        return try await next(request, body == nil ? nil : HTTPBody(bytes), baseURL)
    }
}

public enum AttestClientData {
    public static func make(method: String, path: String, body: Data, ts: String) -> Data {
        let hash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        return Data("\(method.uppercased())|\(path)|\(hash)|\(ts)".utf8)
    }
}

/// 6：只对幂等方法（GET）与网络错误重试，指数退避，最多 2 次（01 §8.2）。POST /jobs 依靠幂等键由上层重试。
struct RetryMiddleware: ClientMiddleware {
    var maxRetries = 2
    var baseDelay: Duration = .milliseconds(300)

    func intercept(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID _: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        guard request.method == .get else {
            return try await next(request, body, baseURL)
        }
        var attempt = 0
        while true {
            do {
                return try await next(request, body, baseURL)
            } catch let error as URLError where attempt < maxRetries {
                _ = error
                attempt += 1
                try await Task.sleep(for: baseDelay * (1 << (attempt - 1)))
            }
        }
    }
}

/// 7：problem+json → APIError（客户端只按 code 分支处理）
struct ProblemMiddleware: ClientMiddleware {
    func intercept(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID _: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let (response, responseBody) = try await next(request, body, baseURL)
        guard response.status.code >= 400,
              response.headerFields[.contentType]?.hasPrefix("application/problem+json") == true
        else { return (response, responseBody) }
        let data = try await bufferedBody(responseBody)
        let retryAfter = response.headerFields[.retryAfter].flatMap { Int($0) }
        throw APIError.decode(status: response.status.code, body: data, retryAfter: retryAfter)
    }
}

func fullURL(baseURL: URL, request: HTTPRequest) -> URL {
    let path = request.path ?? ""
    return URL(string: baseURL.absoluteString + path) ?? baseURL
}
