import CryptoKit
import Foundation

/// 请求签名（02 §10.3；与服务端 apps/server/src/platform/crypto/request-signature.ts 逐字一致，
/// 两侧共用 packages/contracts/vectors/request-signature.json）。受保护路径。
///
///   string_to_sign = METHOD \n PATH \n CANONICAL_QUERY \n X-Ts \n X-Nonce \n hex(SHA256(rawBody))
///   X-Sig = base64url(HMAC-SHA256(k_sess, string_to_sign))，无填充
public enum RequestSigner {
    /// RFC 3986 非保留字符
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    private static func encode(_ value: String) -> String {
        // 只保留非保留字符，其余按 UTF-8 百分号编码（大写十六进制）
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    /// 按 Unicode 码点比较（与服务端一致；Swift 的 String 比较按字素与规范等价，不能直接用）
    private static func codePointLess(_ a: String, _ b: String) -> Bool {
        a.unicodeScalars.map(\.value).lexicographicallyPrecedes(b.unicodeScalars.map(\.value))
    }

    /// 键值对已是解码后的形式
    public static func canonicalQuery(_ pairs: [(String, String)]) -> String {
        pairs
            .sorted { lhs, rhs in
                lhs.0 == rhs.0 ? codePointLess(lhs.1, rhs.1) : codePointLess(lhs.0, rhs.0)
            }
            .map { "\(encode($0.0))=\(encode($0.1))" }
            .joined(separator: "&")
    }

    /// 从 URL 取查询参数：只做百分号解码，`+` 不当作空格（与服务端 parseQueryPairs 一致）
    public static func queryPairs(of url: URL) -> [(String, String)] {
        guard let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery,
              !query.isEmpty
        else { return [] }
        return query.split(separator: "&", omittingEmptySubsequences: true).map { part in
            let pieces = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(pieces[0]).removingPercentEncoding ?? String(pieces[0])
            let rawValue = pieces.count > 1 ? String(pieces[1]) : ""
            return (key, rawValue.removingPercentEncoding ?? rawValue)
        }
    }

    /// 待签的请求要素（query 为解码后的键值对）
    public struct Parts: Sendable {
        public var method: String
        public var path: String
        public var query: [(String, String)]
        public var ts: String
        public var nonce: String
        public var body: Data

        public init(method: String, path: String, query: [(String, String)], ts: String, nonce: String, body: Data) {
            self.method = method
            self.path = path
            self.query = query
            self.ts = ts
            self.nonce = nonce
            self.body = body
        }
    }

    public static func stringToSign(_ parts: Parts) -> String {
        let bodyHash = SHA256.hash(data: parts.body).map { String(format: "%02x", $0) }.joined()
        return [parts.method.uppercased(), parts.path, canonicalQuery(parts.query), parts.ts, parts.nonce, bodyHash]
            .joined(separator: "\n")
    }

    public static func signature(key: Data, stringToSign: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(stringToSign.utf8), using: SymmetricKey(data: key))
        return Data(mac).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// 16 字节随机数的十六进制
    public static func makeNonce() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0 ..< 16).map { _ in String(format: "%02x", UInt8.random(in: 0 ... 255, using: &generator)) }.joined()
    }
}
