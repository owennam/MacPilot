import AppKit
import ApplicationServices
import Foundation
import Network

/// 로컬 웹서버(HTTP + WebSocket). 아이폰 사파리가 접속하면 트랙패드 UI를 내려주고,
/// WebSocket 으로 받은 명령을 `EventInjector` 로 넘긴다.
final class HelperServer: ObservableObject {
    @Published var isRunning = false
    @Published var httpURL = ""
    @Published var ipFallback = ""
    @Published var activeClients = 0
    @Published var accessibilityGranted = false

    // 진단용: 아이폰에서 명령이 실제로 도착하는지 확인
    @Published var commandCount = 0
    @Published var lastCommand = "-"

    let port: UInt16 = 8766   // 8765는 로컬 finance 서버가 사용 중이라 변경

    /// 로컬 접속 토큰(공유 시크릿). URL/QR 에 `?k=…` 로 실린다.
    @Published private(set) var token: String = TokenStore.loadOrCreate()

    private var listener: NWListener?
    private var connections: [ObjectIdentifier: HTTPWebSocketConnection] = [:]
    private var upgradedKeys: Set<ObjectIdentifier> = []
    private var accessibilityTimer: Timer?

    init() {
        resetLog()
        start()
        refreshAccessibility()
        // 권한 상태가 항상 최신으로 보이도록 주기적으로 갱신
        accessibilityTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refreshAccessibility()
        }
    }

    func start() {
        do {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
            let listener = try NWListener(using: .tcp, on: nwPort)

            listener.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self?.isRunning = true
                        self?.updateURL()
                    case .failed, .cancelled:
                        self?.isRunning = false
                    default:
                        break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                DispatchQueue.main.async { self?.accept(connection) }
            }
            listener.start(queue: .global(qos: .userInitiated))
            self.listener = listener
        } catch {
            print("[HelperServer] 리스너 시작 실패(포트 \(port) 사용 중일 수 있음): \(error)")
        }
    }

    private func accept(_ connection: NWConnection) {
        let client = HTTPWebSocketConnection(connection: connection, token: token)
        let key = ObjectIdentifier(client)

        client.onCommand = { [weak self, weak client] command in
            // 덱 동기화 명령은 입력 주입이 아니라 별도 처리
            switch command.t {
            case "getDeck":
                let json = DeckStore.loadString() ?? "null"
                client?.sendText("{\"t\":\"deck\",\"json\":\(json)}")
                return
            case "saveDeck":
                if let json = command.deckJson { DeckStore.save(json) }
                return
            case "getApps":
                // 아이콘 렌더(AppKit)는 main 에서. 최초 1회만 빌드되고 캐시됨.
                DispatchQueue.main.async {
                    client?.sendText("{\"t\":\"apps\",\"list\":\(AppList.json())}")
                }
                return
            default:
                break
            }
            self?.logCommand(command)
            DispatchQueue.main.async {
                self?.commandCount += 1
                self?.lastCommand = command.dir.map { "\(command.t):\($0)" } ?? command.t
            }
            EventInjector.perform(command)
        }
        client.onUpgrade = { [weak self] in
            DispatchQueue.main.async {
                self?.upgradedKeys.insert(key)
                self?.activeClients = self?.upgradedKeys.count ?? 0
            }
        }
        client.onClose = { [weak self] in
            EventInjector.releaseAll()  // 드래그 중 연결이 끊겨도 버튼이 눌린 채 남지 않도록
            DispatchQueue.main.async {
                self?.connections[key] = nil
                self?.upgradedKeys.remove(key)
                self?.activeClients = self?.upgradedKeys.count ?? 0
            }
        }

        connections[key] = client
        client.start()
    }

    private func updateURL() {
        let q = "?k=\(token)"   // 접속 토큰을 URL/QR 에 포함
        // .local 고정 주소 우선 (IP가 바뀌어도 안 변함)
        if let host = NetworkInfo.localHostName() {
            httpURL = "http://\(host):\(port)/\(q)"
        } else if let ip = NetworkInfo.primaryIPv4() {
            httpURL = "http://\(ip):\(port)/\(q)"
        } else {
            httpURL = "http://localhost:\(port)/\(q)"
        }
        // IP 폴백 (mDNS 안 될 때용)
        if let ip = NetworkInfo.primaryIPv4() {
            ipFallback = "또는 http://\(ip):\(port)/\(q)"
        } else {
            ipFallback = ""
        }
    }

    /// 토큰을 재발급한다. 기존 토큰을 알던 모든 기기는 즉시 차단되고, 활성 연결은 끊긴다.
    /// 새 QR/URL 로 다시 접속해야 한다.
    func regenerateToken() {
        token = TokenStore.regenerate()
        // 현재 열린 연결을 모두 종료 → 구 토큰 클라이언트 강제 분리
        for (_, client) in connections { client.close() }
        connections.removeAll()
        upgradedKeys.removeAll()
        activeClients = 0
        EventInjector.releaseAll()
        updateURL()
    }

    // MARK: - 손쉬운 사용(Accessibility) 권한

    func refreshAccessibility() {
        accessibilityGranted = AXIsProcessTrusted()
    }

    func promptAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func copyURL() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(httpURL, forType: .string)
    }

    // MARK: - 진단 로깅 (/tmp/macpilot-cmd.log)

    private let logURL = URL(fileURLWithPath: "/tmp/macpilot-cmd.log")

    private func resetLog() {
        try? "".write(to: logURL, atomically: true, encoding: .utf8)
    }

    /// move/scroll(연속 명령)을 뺀 개별 명령만 파일에 기록 → 디버깅용
    private func logCommand(_ command: InboundCommand) {
        guard command.t != "move", command.t != "scroll" else { return }
        let line = "[\(command.t)] dir=\(command.dir ?? "-") btn=\(command.button ?? "-") key=\(command.keyCode.map(String.init) ?? "-")\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: logURL)
        }
    }
}
