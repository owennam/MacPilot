import CryptoKit
import Foundation
import Network

/// 단일 TCP 연결을 받아 (1) 정적 파일 HTTP 응답 또는 (2) WebSocket 업그레이드를
/// 처리하는 미니 서버 커넥션. 외부 의존성 없이 직접 프레이밍을 구현한다.
///
/// 흐름: HTTP 헤더 수신 → `/` 등 GET 이면 정적 파일 응답 후 종료,
///       `Upgrade: websocket` 이면 101 핸드셰이크 후 텍스트 프레임을 명령으로 디코드.
final class HTTPWebSocketConnection {
    private let connection: NWConnection
    private let token: String
    private var buffer = [UInt8]()
    private var didUpgrade = false
    private var closing = false

    var onCommand: ((InboundCommand) -> Void)?
    var onUpgrade: (() -> Void)?
    var onClose: (() -> Void)?

    init(connection: NWConnection, token: String) {
        self.connection = connection
        self.token = token
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.onClose?()
            default:
                break
            }
        }
        connection.start(queue: .global(qos: .userInitiated))
        receiveLoop()
    }

    // MARK: - 수신 루프

    private func receiveLoop() {
        if closing { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(contentsOf: data)
                self.process()
            }
            if isComplete || error != nil {
                self.connection.cancel()
                return
            }
            self.receiveLoop()
        }
    }

    private func process() {
        if didUpgrade {
            parseFrames()
        } else if let headerEnd = indexOfCRLFCRLF(buffer) {
            let headerBytes = Array(buffer[0..<headerEnd])
            buffer.removeFirst(headerEnd + 4)
            if let request = String(bytes: headerBytes, encoding: .utf8) {
                handleRequest(request)
            } else {
                closeNow()
            }
        }
    }

    // MARK: - HTTP

    private func handleRequest(_ request: String) {
        let lines = request.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { closeNow(); return }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { closeNow(); return }
        let path = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        // 인증: 쿼리 `?k=…` 또는 쿠키 `mp_token` 중 하나가 서버 토큰과 일치해야 한다.
        let provided = Self.queryValue("k", in: path) ?? Self.cookieValue("mp_token", in: headers["cookie"])
        let authed = Self.constantTimeEquals(provided, token)

        if headers["upgrade"]?.lowercased().contains("websocket") == true,
           let key = headers["sec-websocket-key"] {
            guard authed else { sendSimple(status: "401 Unauthorized", body: "invalid or missing token"); return }
            performHandshake(key: key)
        } else {
            serveStatic(path: path, authed: authed)
        }
    }

    private func performHandshake(key: String) {
        let magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data((key + magic).utf8))
        let accept = Data(digest).base64EncodedString()
        let response = """
        HTTP/1.1 101 Switching Protocols\r
        Upgrade: websocket\r
        Connection: Upgrade\r
        Sec-WebSocket-Accept: \(accept)\r
        \r

        """
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
        didUpgrade = true
        onUpgrade?()
        parseFrames() // 버퍼에 남은 프레임 즉시 처리
    }

    private func serveStatic(path: String, authed: Bool) {
        guard authed else { sendUnauthorizedPage(); return }

        let clean = path.split(separator: "?").first.map(String.init) ?? path
        let asset: (name: String, ext: String, mime: String)?
        switch clean {
        case "/", "/index.html": asset = ("index", "html", "text/html; charset=utf-8")
        case "/app.js":          asset = ("app", "js", "application/javascript; charset=utf-8")
        case "/style.css":       asset = ("style", "css", "text/css; charset=utf-8")
        case "/logo.png", "/favicon.ico", "/apple-touch-icon.png", "/apple-touch-icon-precomposed.png":
                                 asset = ("logo", "png", "image/png")
        case "/logo-mark.png":   asset = ("logo-mark", "png", "image/png")
        case "/logo-mark-dark.png": asset = ("logo-mark-dark", "png", "image/png")
        default:                 asset = nil
        }

        guard let asset,
              let url = Bundle.main.url(forResource: asset.name, withExtension: asset.ext),
              let body = try? Data(contentsOf: url)
        else { sendSimple(status: "404 Not Found", body: "Not Found"); return }

        // 유효 토큰으로 접속한 기기에는 쿠키를 심어 새로고침/하위 리소스 요청에도 인증이 유지되게 한다.
        let head = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: \(asset.mime)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Set-Cookie: mp_token=\(token); Path=/; Max-Age=31536000; HttpOnly; SameSite=Lax\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n"
        var response = Data(head.utf8)
        response.append(body)
        closing = true
        connection.send(content: response, completion: .contentProcessed { [weak self] _ in
            self?.connection.cancel()
        })
    }

    /// 토큰 없이 접속한 브라우저에 안내 페이지(401)를 보낸다. 외부 리소스를 참조하지 않는다.
    private func sendUnauthorizedPage() {
        let html = """
        <!doctype html><meta charset=utf-8>
        <meta name=viewport content="width=device-width,initial-scale=1">
        <title>MacPilot — 인증 필요</title>
        <body style="font-family:-apple-system,system-ui,sans-serif;background:#111;color:#eee;display:flex;min-height:100vh;align-items:center;justify-content:center;margin:0;text-align:center;padding:24px">
        <div><h2 style="margin:0 0 8px">🔒 접근 권한이 없습니다</h2>
        <p style="color:#aaa;line-height:1.5">맥 메뉴바의 MacPilot 아이콘을 열어<br><b>QR 코드를 스캔</b>하거나 표시된 URL로 접속하세요.</p></div>
        </body>
        """
        let head = "HTTP/1.1 401 Unauthorized\r\n"
            + "Content-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(html.utf8.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n"
        closing = true
        connection.send(content: Data((head + html).utf8), completion: .contentProcessed { [weak self] _ in
            self?.connection.cancel()
        })
    }

    private func sendSimple(status: String, body: String) {
        let head = "HTTP/1.1 \(status)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        closing = true
        connection.send(content: Data((head + body).utf8), completion: .contentProcessed { [weak self] _ in
            self?.connection.cancel()
        })
    }

    private func closeNow() {
        closing = true
        connection.cancel()
    }

    /// 외부(서버)에서 강제로 연결을 끊는다. 토큰 재발급 시 구 클라이언트 분리에 사용.
    func close() {
        if didUpgrade { sendFrame(opcode: 0x8, payload: Data()) }  // WebSocket close 프레임
        closeNow()
    }

    // MARK: - WebSocket 프레임

    private func parseFrames() {
        while let frame = nextFrame() {
            switch frame.opcode {
            case 0x1: // text
                if let command = try? JSONDecoder().decode(InboundCommand.self, from: frame.payload) {
                    onCommand?(command)
                }
            case 0x8: // close
                sendFrame(opcode: 0x8, payload: Data())
                closeNow()
                return
            case 0x9: // ping → pong
                sendFrame(opcode: 0xA, payload: frame.payload)
            default:
                break
            }
        }
    }

    /// 버퍼 맨 앞에서 완성된 프레임 하나를 떼어낸다. 미완성이면 nil.
    private func nextFrame() -> (opcode: UInt8, payload: Data)? {
        let b = buffer
        guard b.count >= 2 else { return nil }

        let opcode = b[0] & 0x0F
        let masked = (b[1] & 0x80) != 0
        var length = Int(b[1] & 0x7F)
        var index = 2

        if length == 126 {
            guard b.count >= 4 else { return nil }
            length = (Int(b[2]) << 8) | Int(b[3])
            index = 4
        } else if length == 127 {
            guard b.count >= 10 else { return nil }
            var value = 0
            for i in 2..<10 { value = (value << 8) | Int(b[i]) }
            length = value
            index = 10
        }

        var maskKey = [UInt8](repeating: 0, count: 4)
        if masked {
            guard b.count >= index + 4 else { return nil }
            for i in 0..<4 { maskKey[i] = b[index + i] }
            index += 4
        }

        guard b.count >= index + length else { return nil }
        var payload = Array(b[index..<index + length])
        if masked {
            for i in 0..<length { payload[i] ^= maskKey[i % 4] }
        }
        buffer.removeFirst(index + length)
        return (opcode, Data(payload))
    }

    /// 서버 → 클라이언트로 텍스트 메시지 전송 (덱 동기화용)
    func sendText(_ string: String) {
        sendFrame(opcode: 0x1, payload: Data(string.utf8))
    }

    private func sendFrame(opcode: UInt8, payload: Data) {
        var frame: [UInt8] = [0x80 | opcode]
        let n = payload.count
        if n < 126 {
            frame.append(UInt8(n))
        } else if n < 65536 {
            frame.append(126)
            frame.append(UInt8((n >> 8) & 0xff))
            frame.append(UInt8(n & 0xff))
        } else {
            frame.append(127)
            for i in (0..<8).reversed() { frame.append(UInt8((n >> (8 * i)) & 0xff)) }
        }
        var data = Data(frame)
        data.append(payload)
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    // MARK: - 유틸

    /// 요청 경로(`/ws?k=abc&x=1`)의 쿼리스트링에서 name 값을 꺼낸다.
    private static func queryValue(_ name: String, in path: String) -> String? {
        guard let q = path.split(separator: "?", maxSplits: 1).dropFirst().first else { return nil }
        for pair in q.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.first.map(String.init) == name else { continue }
            let raw = kv.count > 1 ? String(kv[1]) : ""
            return raw.removingPercentEncoding ?? raw
        }
        return nil
    }

    /// Cookie 헤더(`a=1; mp_token=abc`)에서 name 값을 꺼낸다.
    private static func cookieValue(_ name: String, in header: String?) -> String? {
        guard let header else { return nil }
        for part in header.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2,
                  kv[0].trimmingCharacters(in: .whitespaces) == name else { continue }
            return kv[1].trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// 타이밍 공격을 피하기 위한 상수시간 비교. 빈 토큰/불일치는 false.
    private static func constantTimeEquals(_ a: String?, _ b: String) -> Bool {
        guard let a, !b.isEmpty else { return false }
        let lhs = Array(a.utf8), rhs = Array(b.utf8)
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<rhs.count { diff |= lhs[i] ^ rhs[i] }
        return diff == 0
    }

    private func indexOfCRLFCRLF(_ b: [UInt8]) -> Int? {
        guard b.count >= 4 else { return nil }
        var i = 0
        while i <= b.count - 4 {
            if b[i] == 13, b[i + 1] == 10, b[i + 2] == 13, b[i + 3] == 10 { return i }
            i += 1
        }
        return nil
    }
}
