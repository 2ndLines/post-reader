import Foundation

/// WebSocket 连接的最小接口（URLSessionWebSocketTask 的实现见 URLSessionWebSocket；测试中替换为脚本化的假连接）
public protocol WebSocketConnection: Sendable {
    func send(_ text: String) async throws
    /// 连接关闭或出错时抛错
    func receive() async throws -> String
    func close()
}

public protocol WebSocketConnecting: Sendable {
    func connect(to url: URL) async throws -> any WebSocketConnection
}

/// hello 的签名要素（P3-SRV-02 Q1：按 `GET /v1/stream`、空查询串、空请求体计算）
public enum StreamHello {
    public static func make(credentials: SessionCredentials, now: Date) -> String {
        let ts = millis(now)
        let nonce = RequestSigner.makeNonce()
        let sts = RequestSigner.stringToSign(.init(
            method: "GET",
            path: "/v1/stream",
            query: [],
            ts: ts,
            nonce: nonce,
            body: Data()
        ))
        let message: [String: Any] = [
            "t": "hello", "accessToken": credentials.accessToken, "protocol": 1,
            "ts": Int64(ts) ?? 0, "nonce": nonce,
            "sig": RequestSigner.signature(key: credentials.sessionKey, stringToSign: sts),
        ]
        let data = (try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])) ?? Data()
        return String(bytes: data, encoding: .utf8) ?? ""
    }
}

/// 下行事件：只解出路由需要的字段，原文交给上层按契约解码（未知 t 照样交出，由上层忽略，00 §3.1 兼容规则）
public struct JobEvent: Sendable, Equatable {
    public let type: String
    public let jobId: String
    public let seq: Int
    public let raw: String
}

/// 01 §8.3 的重连退避：0.5 s → 1 s → 2 s …，上限 15 s
public enum StreamBackoff {
    public static func delay(attempt: Int) -> Duration {
        let ms = min(500 * (1 << min(attempt, 10)), 15000)
        return .milliseconds(ms)
    }
}

/// 任务事件流（01 §8.3）。一个连接复用多个任务；断线后退避重连，并对每个未完成的任务发 resume(jobId, lastSeq)；
/// 收到 reconnect 时等待 afterMs 后重连；按 seq 去重。消费方取消迭代即退订。
public actor JobStreamClient {
    private let url: URL
    private let connector: any WebSocketConnecting
    private let session: any SessionProviding
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void

    private var connection: (any WebSocketConnection)?
    private var subscribers: [String: AsyncThrowingStream<JobEvent, any Error>.Continuation] = [:]
    private var lastSeq: [String: Int] = [:]
    private var runTask: Task<Void, Never>?
    private var attempt = 0

    public init(
        url: URL,
        connector: any WebSocketConnecting,
        session: any SessionProviding,
        now: @escaping @Sendable () -> Date = Date.init,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.url = url
        self.connector = connector
        self.session = session
        self.now = now
        self.sleep = sleep
    }

    /// 订阅某任务的事件；同一任务重复订阅时替换旧的订阅
    public func events(jobId: String) -> AsyncThrowingStream<JobEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream<JobEvent, any Error>.makeStream()
        subscribers[jobId]?.finish()
        subscribers[jobId] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(jobId) }
        }
        if let connection {
            Task { try? await self.sendSubscribe(jobId, on: connection) }
        } else if runTask == nil {
            runTask = Task { await self.run() }
        }
        return stream
    }

    /// 播放位置（节流由调用方负责：每 5 s 或切换单元时一次）
    public func progress(jobId: String, unitId: String, offsetMs: Int) async throws {
        try await sendJSON(["t": "progress", "jobId": jobId, "unitId": unitId, "offsetMs": offsetMs])
    }

    public func seek(jobId: String, unitId: String) async throws {
        try await sendJSON(["t": "seek", "jobId": jobId, "unitId": unitId])
    }

    public func cancel(jobId: String) async throws {
        try await sendJSON(["t": "cancel", "jobId": jobId])
    }

    public func shutdown() {
        runTask?.cancel()
        runTask = nil
        connection?.close()
        connection = nil
        for continuation in subscribers.values {
            continuation.finish()
        }
        subscribers.removeAll()
    }

    private func unsubscribe(_ jobId: String) {
        subscribers[jobId] = nil
        if subscribers.isEmpty {
            // 01 §8.3 写的是「空闲 30 s 后断开」；无订阅时立即断开，下一次订阅再连（P4-IOS-04 Q4）
            runTask?.cancel()
            runTask = nil
            connection?.close()
            connection = nil
        }
    }

    private func sendJSON(_ object: [String: Any]) async throws {
        guard let connection else { throw URLError(.notConnectedToInternet) }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try await connection.send(String(bytes: data, encoding: .utf8) ?? "")
    }

    private func sendSubscribe(_ jobId: String, on connection: any WebSocketConnection) async throws {
        var message: [String: Any] = ["jobId": jobId]
        if let seq = lastSeq[jobId] {
            message["t"] = "resume"
            message["lastSeq"] = seq
        } else {
            message["t"] = "subscribe"
        }
        let data = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
        try await connection.send(String(bytes: data, encoding: .utf8) ?? "")
    }

    private func run() async {
        while !Task.isCancelled, !subscribers.isEmpty {
            var reconnectAfter: Duration?
            do {
                guard let credentials = await session.current() else { throw URLError(.userAuthenticationRequired) }
                let connection = try await connector.connect(to: url)
                self.connection = connection
                try await connection.send(StreamHello.make(credentials: credentials, now: now()))
                for jobId in subscribers.keys {
                    try await sendSubscribe(jobId, on: connection)
                }
                attempt = 0
                reconnectAfter = try await receiveLoop(connection)
            } catch {
                // 断线：退避后重连
            }
            connection?.close()
            connection = nil
            if Task.isCancelled || subscribers.isEmpty {
                break
            }
            let delay = reconnectAfter ?? StreamBackoff.delay(attempt: attempt)
            if reconnectAfter == nil {
                attempt += 1
            }
            try? await sleep(delay)
        }
        runTask = nil
    }

    /// 返回 reconnect 指定的等待时间；连接断开时抛错
    private func receiveLoop(_ connection: any WebSocketConnection) async throws -> Duration? {
        while !Task.isCancelled {
            let text = try await connection.receive()
            guard let data = text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = object["t"] as? String
            else { continue }
            if type == "reconnect" {
                return .milliseconds((object["afterMs"] as? Int) ?? 1000)
            }
            guard let jobId = object["jobId"] as? String, let seq = object["seq"] as? Int else { continue }
            if let last = lastSeq[jobId], seq <= last {
                continue
            }
            lastSeq[jobId] = seq
            subscribers[jobId]?.yield(JobEvent(type: type, jobId: jobId, seq: seq, raw: text))
        }
        return nil
    }
}

/// URLSessionWebSocketTask 实现
public struct URLSessionWebSocket: WebSocketConnecting {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func connect(to url: URL) async throws -> any WebSocketConnection {
        let task = session.webSocketTask(with: url)
        task.resume()
        return Connection(task: task)
    }

    struct Connection: WebSocketConnection {
        let task: URLSessionWebSocketTask

        func send(_ text: String) async throws {
            try await task.send(.string(text))
        }

        func receive() async throws -> String {
            switch try await task.receive() {
            case let .string(text): text
            case let .data(data): String(bytes: data, encoding: .utf8) ?? ""
            @unknown default: ""
            }
        }

        func close() {
            task.cancel(with: .normalClosure, reason: nil)
        }
    }
}
