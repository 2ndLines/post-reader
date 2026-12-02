import Foundation
import HTTPTypes
@testable import Networking
import OpenAPIRuntime
import Synchronization
import Testing

final class FakeSession: SessionProviding {
    let state = Mutex<(SessionCredentials?, Int)>((
        SessionCredentials(accessToken: "old", sessionKey: Data(repeating: 7, count: 32)),
        0
    ))

    func current() async -> SessionCredentials? {
        state.withLock { $0.0 }
    }

    func refresh() async throws -> SessionCredentials {
        try await Task.sleep(for: .milliseconds(20))
        return state.withLock { value in
            value.1 += 1
            let fresh = SessionCredentials(accessToken: "new\(value.1)", sessionKey: Data(repeating: 9, count: 32))
            value.0 = fresh
            return fresh
        }
    }

    var refreshCount: Int {
        state.withLock { $0.1 }
    }
}

struct FakeAttest: DeviceAttesting {
    func assertion(for clientData: Data) async throws -> (keyId: String, assertion: String) {
        ("key-1", clientData.base64EncodedString())
    }
}

/// 记录到达「服务端」的请求，并按脚本返回
final class Recorder: Sendable {
    let requests = Mutex<[(HTTPRequest, Data)]>([])
    let respond: @Sendable (HTTPRequest) -> (Int, String)

    init(respond: @escaping @Sendable (HTTPRequest) -> (Int, String) = { _ in (200, "{}") }) {
        self.respond = respond
    }

    func next(_ request: HTTPRequest, _ body: HTTPBody?, _: URL) async throws -> (HTTPResponse, HTTPBody?) {
        let bytes = try await bufferedBody(body)
        requests.withLock { $0.append((request, bytes)) }
        let (status, json) = respond(request)
        var fields = HTTPFields()
        fields[.contentType] = status >= 400 ? "application/problem+json" : "application/json"
        return (HTTPResponse(status: .init(code: status), headerFields: fields), HTTPBody(json))
    }
}

/// 按中间件数组顺序串起来（与 swift-openapi-runtime 的 Client 相同：数组第一个在最外层）
func run(
    _ middlewares: [any ClientMiddleware], _ request: HTTPRequest, body: String?, operationID: String,
    recorder: Recorder
) async throws -> HTTPResponse {
    let base = URL(string: "https://api.example/v1")!
    var next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?) = recorder.next
    for middleware in middlewares.reversed() {
        let inner = next
        next = { try await middleware.intercept($0, body: $1, baseURL: $2, operationID: operationID, next: inner) }
    }
    return try await next(request, body.map { HTTPBody($0) }, base).0
}

func signedRequest(_ method: HTTPRequest.Method, _ path: String, attest: Bool = false) -> HTTPRequest {
    var fields = HTTPFields()
    fields[.xTs] = "0"
    fields[.xNonce] = "x"
    fields[.xSig] = "x"
    if attest {
        fields[.xAttestKeyId] = "x"
        fields[.xAttestAssertion] = "x"
    }
    return HTTPRequest(method: method, scheme: nil, authority: nil, path: path, headerFields: fields)
}

@Suite("HTTP 中间件链（01 §8.2）")
struct MiddlewareTests {
    let now = Date(timeIntervalSince1970: 1_764_144_000)

    @Test("签名：改写占位头，服务端用同一算法验证通过；没有 X-Sig 的请求不签名")
    func signing() async throws {
        let session = FakeSession()
        let recorder = Recorder()
        let chain = MiddlewareChain.make(clientVersion: "0.1.0", session: session, attest: FakeAttest(), now: { now })
        _ = try await run(
            chain,
            signedRequest(.post, "/jobs/abc/cancel?b=2&a=1"),
            body: "{\"x\":1}",
            operationID: "cancelJob",
            recorder: recorder
        )
        let (request, body) = try #require(recorder.requests.withLock { $0.first })
        #expect(request.headerFields[.xTs] == "1764144000000")
        #expect(request.headerFields[.authorization] == "Bearer old")
        #expect(request.headerFields[.xClientVersion] == "0.1.0")
        let sts = RequestSigner.stringToSign(.init(
            method: "POST", path: "/v1/jobs/abc/cancel", query: [("b", "2"), ("a", "1")],
            ts: "1764144000000", nonce: request.headerFields[.xNonce] ?? "", body: body
        ))
        #expect(request.headerFields[.xSig] == RequestSigner.signature(
            key: Data(repeating: 7, count: 32),
            stringToSign: sts
        ))
        #expect(body == Data("{\"x\":1}".utf8))

        _ = try await run(
            chain,
            HTTPRequest(method: .get, scheme: nil, authority: nil, path: "/me"),
            body: nil,
            operationID: "getMe",
            recorder: recorder
        )
        let plain = try #require(recorder.requests.withLock { $0.last?.0 })
        #expect(plain.headerFields[.xSig] == nil)
    }

    @Test("App Attest：断言的 clientData 为 METHOD|PATH|hex(SHA256(body))|X-Ts，X-Ts 与签名相同")
    func attest() async throws {
        let recorder = Recorder()
        let chain = MiddlewareChain.make(
            clientVersion: "0.1.0",
            session: FakeSession(),
            attest: FakeAttest(),
            now: { now }
        )
        _ = try await run(
            chain,
            signedRequest(.post, "/jobs", attest: true),
            body: "{}",
            operationID: "createJob",
            recorder: recorder
        )
        let request = try #require(recorder.requests.withLock { $0.first?.0 })
        #expect(request.headerFields[.xAttestKeyId] == "key-1")
        let clientData = try #require(Data(base64Encoded: request.headerFields[.xAttestAssertion] ?? ""))
        #expect(clientData == AttestClientData.make(
            method: "POST",
            path: "/v1/jobs",
            body: Data("{}".utf8),
            ts: "1764144000000"
        ))
    }

    @Test("AUTH_EXPIRED：刷新后重放一次，重放带新令牌与新签名；并发 5 个请求只刷新一次")
    func refreshSingleFlight() async throws {
        let session = FakeSession()
        let recorder = Recorder { request in
            request.headerFields[.authorization] == "Bearer old"
                ? (401, #"{"code":"AUTH_EXPIRED","traceId":"t","title":"x","status":401}"#)
                : (200, "{}")
        }
        let chain = MiddlewareChain.make(clientVersion: "0.1.0", session: session, attest: FakeAttest(), now: { now })
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0 ..< 5 {
                group.addTask {
                    try await run(
                        chain,
                        signedRequest(.post, "/auth/logout"),
                        body: nil,
                        operationID: "logout",
                        recorder: recorder
                    ).status.code
                }
            }
            for try await status in group {
                #expect(status == 200)
            }
        }
        #expect(session.refreshCount == 1)
        let replays = recorder.requests.withLock { $0.filter { $0.0.headerFields[.authorization] == "Bearer new1" } }
        #expect(replays.count == 5)
    }

    @Test("problem+json 转为 APIError：code、traceId、resetAt、Retry-After")
    func problem() async throws {
        let recorder = Recorder { _ in
            (429, #"{"code":"DAILY_LIMIT","traceId":"t-1","title":"x","status":429,"resetAt":"2026-11-28T00:00:00Z"}"#)
        }
        let chain = MiddlewareChain.make(
            clientVersion: "0.1.0",
            session: FakeSession(),
            attest: FakeAttest(),
            now: { now }
        )
        let error = await #expect(throws: APIError.self) {
            _ = try await run(
                chain,
                HTTPRequest(method: .get, scheme: nil, authority: nil, path: "/me"),
                body: nil,
                operationID: "getMe",
                recorder: recorder
            )
        }
        #expect(error?.code == "DAILY_LIMIT")
        #expect(error?.traceId == "t-1")
        #expect(error?.resetAt == ISO8601DateFormatter().date(from: "2026-11-28T00:00:00Z"))
    }

    @Test("匿名接口不带 Authorization")
    func anonymous() async throws {
        let recorder = Recorder()
        let chain = MiddlewareChain.make(
            clientVersion: "0.1.0",
            session: FakeSession(),
            attest: FakeAttest(),
            now: { now }
        )
        _ = try await run(
            chain,
            HTTPRequest(method: .post, scheme: nil, authority: nil, path: "/auth/email/code"),
            body: "{}",
            operationID: "sendEmailCode",
            recorder: recorder
        )
        #expect(recorder.requests.withLock { $0.first?.0.headerFields[.authorization] } == nil)
    }
}
