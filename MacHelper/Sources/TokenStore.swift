import Foundation
import Security

/// 로컬 접속 토큰(공유 시크릿)을 생성·영속화한다.
/// 위치: ~/Library/Application Support/MacPilot/token.txt
///
/// 토큰은 QR/URL 에 `?k=…` 로 실려 나가는 LAN 한정 시크릿이다(화면에 노출되는 값이므로
/// DeckStore 와 동일하게 Application Support 평문 파일에 저장해도 위험도가 낮다).
/// 폰은 최초 1회 QR 스캔으로 토큰을 받아 localStorage 에 캐시한다.
enum TokenStore {
    private static var fileURL: URL {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacPilot", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("token.txt")
    }

    /// 저장된 토큰을 읽고, 없으면 새로 만들어 저장한 뒤 반환한다.
    static func loadOrCreate() -> String {
        if let data = try? Data(contentsOf: fileURL),
           let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            return token
        }
        return regenerate()
    }

    /// 새 토큰을 생성해 저장하고 반환한다(기존 토큰 무효화).
    @discardableResult
    static func regenerate() -> String {
        let token = randomHex(byteCount: 8)   // 16 hex chars
        try? token.data(using: .utf8)?.write(to: fileURL, options: .atomic)
        return token
    }

    /// 암호학적 난수 → 소문자 hex 문자열.
    private static func randomHex(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        if SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes) != errSecSuccess {
            // 폴백: SecRandom 실패 시에도 빈 토큰은 만들지 않는다.
            for i in 0..<byteCount { bytes[i] = UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
