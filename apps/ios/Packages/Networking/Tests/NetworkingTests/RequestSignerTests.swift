import Foundation
@testable import Networking
import Testing

/// 与服务端共用的签名黄金向量（packages/contracts/vectors/request-signature.json，独立 Python 实现生成）
struct SignatureVectors: Decodable {
    struct Vector: Decodable, CustomTestStringConvertible {
        let name: String
        let method: String
        let path: String
        let query: [[String]]
        let ts: String
        let nonce: String
        let body: String
        let expectedCanonicalQuery: String
        let expectedStringToSign: String
        let expectedSig: String
        var testDescription: String {
            name
        }
    }

    let keyHex: String
    let vectors: [Vector]

    enum CodingKeys: String, CodingKey {
        case keyHex = "key_hex"
        case vectors
    }

    /// 本文件位于 <仓库>/apps/ios/Packages/Networking/Tests/NetworkingTests/，向上 7 级是仓库根目录
    static let loaded: SignatureVectors? = {
        let root = (0 ..< 7).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        let url = root.appendingPathComponent("packages/contracts/vectors/request-signature.json")
        return try? JSONDecoder().decode(SignatureVectors.self, from: Data(contentsOf: url))
    }()

    var key: Data {
        var data = Data()
        var index = keyHex.startIndex
        while index < keyHex.endIndex {
            let next = keyHex.index(index, offsetBy: 2)
            data.append(UInt8(keyHex[index ..< next], radix: 16) ?? 0)
            index = next
        }
        return data
    }
}

@Suite("请求签名（与服务端共用黄金向量）")
struct RequestSignerTests {
    @Test("向量文件可读且非空（读取失败不能变成 0 条用例）")
    func vectorsLoaded() throws {
        let vectors = try #require(SignatureVectors.loaded)
        #expect(vectors.vectors.count >= 6)
    }

    @Test("规范化查询串、待签串与签名逐字一致", arguments: SignatureVectors.loaded?.vectors ?? [])
    func vector(_ vector: SignatureVectors.Vector) throws {
        let key = try #require(SignatureVectors.loaded).key
        let pairs = vector.query.map { ($0[0], $0[1]) }
        #expect(RequestSigner.canonicalQuery(pairs) == vector.expectedCanonicalQuery)
        let sts = RequestSigner.stringToSign(.init(
            method: vector.method, path: vector.path, query: pairs, ts: vector.ts, nonce: vector.nonce,
            body: Data(vector.body.utf8)
        ))
        #expect(sts == vector.expectedStringToSign)
        #expect(RequestSigner.signature(key: key, stringToSign: sts) == vector.expectedSig)
    }

    @Test("从 URL 取查询参数：只做百分号解码，+ 保留为字面字符")
    func queryParsing() throws {
        let url = try #require(URL(string: "https://x.example/v1/a?b=1+2&a=%E4%B8%AD&c"))
        let pairs = RequestSigner.queryPairs(of: url)
        #expect(pairs.map(\.0) == ["b", "a", "c"])
        #expect(pairs.map(\.1) == ["1+2", "中", ""])
    }

    @Test("nonce 为 32 位十六进制且每次不同")
    func nonce() {
        let a = RequestSigner.makeNonce()
        #expect(a.count == 32)
        #expect(a != RequestSigner.makeNonce())
    }
}

@Suite("区域端点")
struct RegionEndpointTests {
    @Test("从 Info.plist 读取：本地主机用明文，其余用 TLS；缺项返回 nil")
    func fromInfo() {
        let local = RegionEndpoint.fromInfoDictionary(["HomeRegion": "intl", "APIHostIntl": "localhost:3000"])
        #expect(local?.apiBase.absoluteString == "http://localhost:3000/v1")
        #expect(local?.wsURL.absoluteString == "ws://localhost:3000/v1/stream")
        let cn = RegionEndpoint.fromInfoDictionary(["HomeRegion": "cn", "APIHostCN": "api.cn.example"])
        #expect(cn?.apiBase.absoluteString == "https://api.cn.example/v1")
        #expect(RegionEndpoint.fromInfoDictionary(["HomeRegion": "eu"]) == nil)
    }
}
