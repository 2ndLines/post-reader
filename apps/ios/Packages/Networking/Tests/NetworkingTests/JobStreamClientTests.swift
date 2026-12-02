import Foundation
@testable import Networking
import Synchronization
import Testing

/// 脚本化的假 WebSocket：记录上行，测试可推送下行或断开
final class FakeSocket: WebSocketConnection {
    let sent = Mutex<[String]>([])
    /// (待下发的消息, 是否已断开)
    private let inbox = Mutex<([String], Bool)>(([], false))

    func push(_ text: String) {
        inbox.withLock { $0.0.append(text) }
    }

    func drop() {
        inbox.withLock { $0.1 = true }
    }

    func send(_ text: String) async throws {
        sent.withLock { $0.append(text) }
    }

    func receive() async throws -> String {
        while true {
            let next: String?? = inbox.withLock { state in
                if !state.0.isEmpty {
                    return .some(state.0.removeFirst())
                }
                return state.1 ? .some(nil) : nil
            }
            switch next {
            case let .some(.some(text)): return text
            case .some(.none): throw URLError(.networkConnectionLost)
            case .none: try await Task.sleep(for: .milliseconds(2))
            }
        }
    }

    func close() {
        drop()
    }

    func messages() -> [[String: Any]] {
        sent.withLock { $0 }.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }
}

final class FakeConnector: WebSocketConnecting {
    let sockets = Mutex<[FakeSocket]>([])

    func connect(to _: URL) async throws -> any WebSocketConnection {
        let socket = FakeSocket()
        sockets.withLock { $0.append(socket) }
        return socket
    }

    func socket(_ index: Int) async throws -> FakeSocket {
        for _ in 0 ..< 200 {
            if let socket = sockets.withLock({ $0.count > index ? $0[index] : nil }) {
                return socket
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw URLError(.timedOut)
    }
}

func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0 ..< 400 where !condition() {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(condition())
}

@Suite("JobStreamClient（01 §8.3）")
struct JobStreamClientTests {
    let url = URL(string: "wss://api.example/v1/stream")!

    @Test("先发带签名的 hello，再 subscribe；按 seq 去重后交给订阅方")
    func helloSubscribeDedup() async throws {
        let connector = FakeConnector()
        let client = JobStreamClient(url: url, connector: connector, session: FakeSession(), sleep: { _ in })
        let stream = await client.events(jobId: "j1")
        let socket = try await connector.socket(0)
        try await waitUntil { socket.messages().count >= 2 }
        let hello = socket.messages()[0]
        #expect(hello["t"] as? String == "hello")
        #expect(hello["accessToken"] as? String == "old")
        let sts = RequestSigner.stringToSign(.init(
            method: "GET", path: "/v1/stream", query: [], ts: String(hello["ts"] as? Int ?? 0),
            nonce: hello["nonce"] as? String ?? "", body: Data()
        ))
        #expect(hello["sig"] as? String == RequestSigner.signature(
            key: Data(repeating: 7, count: 32),
            stringToSign: sts
        ))
        #expect(socket.messages()[1]["t"] as? String == "subscribe")

        socket.push(#"{"t":"job.accepted","jobId":"j1","seq":1,"branch":"same_lang","expectedUnits":3}"#)
        socket.push(#"{"t":"job.accepted","jobId":"j1","seq":1,"branch":"same_lang","expectedUnits":3}"#)
        socket.push(#"{"t":"job.completed","jobId":"j1","seq":2,"totalDurationMs":1}"#)
        var seqs: [Int] = []
        for try await event in stream {
            seqs.append(event.seq)
            if seqs.count == 2 {
                break
            }
        }
        #expect(seqs == [1, 2])
        await client.shutdown()
    }

    @Test("断线后退避重连，并对未完成任务发 resume(lastSeq)")
    func resumeAfterDrop() async throws {
        let connector = FakeConnector()
        let delays = Mutex<[Duration]>([])
        let client = JobStreamClient(
            url: url,
            connector: connector,
            session: FakeSession(),
            sleep: { d in delays.withLock { $0.append(d) } }
        )
        let stream = await client.events(jobId: "j1")
        let first = try await connector.socket(0)
        first.push(#"{"t":"quota.update","jobId":"j1","seq":4,"remainingMc":10}"#)
        var iterator = stream.makeAsyncIterator()
        #expect(try await iterator.next()?.seq == 4)
        first.drop()
        let second = try await connector.socket(1)
        try await waitUntil { second.messages().count >= 2 }
        let resume = second.messages()[1]
        #expect(resume["t"] as? String == "resume")
        #expect(resume["lastSeq"] as? Int == 4)
        #expect(delays.withLock { $0 } == [.milliseconds(500)])
        await client.shutdown()
    }

    @Test("收到 reconnect：按 afterMs 等待后重连")
    func reconnect() async throws {
        let connector = FakeConnector()
        let delays = Mutex<[Duration]>([])
        let client = JobStreamClient(
            url: url,
            connector: connector,
            session: FakeSession(),
            sleep: { d in delays.withLock { $0.append(d) } }
        )
        // 订阅方持有流；流被释放即退订（不再重连）
        let stream = await client.events(jobId: "j1")
        let first = try await connector.socket(0)
        first.push(#"{"t":"reconnect","afterMs":1200}"#)
        _ = try await connector.socket(1)
        #expect(delays.withLock { $0 } == [.milliseconds(1200)])
        await client.shutdown()
        withExtendedLifetime(stream) {}
    }

    @Test("上行 progress、seek、cancel 的格式")
    func upstream() async throws {
        let connector = FakeConnector()
        let client = JobStreamClient(url: url, connector: connector, session: FakeSession(), sleep: { _ in })
        let stream = await client.events(jobId: "j1")
        let socket = try await connector.socket(0)
        try await waitUntil { socket.messages().count >= 2 }
        try await client.progress(jobId: "j1", unitId: "c1", offsetMs: 1500)
        try await client.seek(jobId: "j1", unitId: "c3")
        try await client.cancel(jobId: "j1")
        let tail = socket.messages().suffix(3)
        #expect(tail.map { $0["t"] as? String } == ["progress", "seek", "cancel"])
        #expect(tail.first?["offsetMs"] as? Int == 1500)
        await client.shutdown()
        withExtendedLifetime(stream) {}
    }

    @Test("退避：0.5 s 起每次翻倍，上限 15 s")
    func backoff() {
        #expect((0 ..< 8).map(StreamBackoff.delay) == [500, 1000, 2000, 4000, 8000, 15000, 15000, 15000]
            .map { .milliseconds($0) })
    }

    @Test("订阅方释放流即退订：连接关闭，不再重连")
    func unsubscribeOnRelease() async throws {
        let connector = FakeConnector()
        let client = JobStreamClient(url: url, connector: connector, session: FakeSession(), sleep: { _ in })
        do {
            let stream = await client.events(jobId: "j1")
            _ = try await connector.socket(0)
            withExtendedLifetime(stream) {}
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(connector.sockets.withLock { $0.count } == 1)
    }
}
