import Foundation

/// PeerJS bulut sunucusu (0.peerjs.com) ile konuşan küçük sinyal istemcisi.
/// Web sürümüyle aynı protokol: OPEN / ID-TAKEN / OFFER / ANSWER / CANDIDATE / EXPIRE / LEAVE.
final class PeerSignal {
    var onOpen: (() -> Void)?
    var onIdTaken: (() -> Void)?
    var onMessage: (([String: Any]) -> Void)?
    var onClose: ((String) -> Void)?

    let id: String
    let token: String
    private var task: URLSessionWebSocketTask?
    private let session = URLSession(configuration: .default)
    private var heartbeat: Timer?
    private var closed = false

    init(id: String, token: String) { self.id = id; self.token = token }

    func connect() {
        let url = URL(string: "wss://0.peerjs.com/peerjs?key=peerjs&id=\(id)&token=\(token)&version=1.5.4")!
        task = session.webSocketTask(with: url)
        task?.resume()
        receive()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            guard let self, !self.closed else { return }
            self.send(["type": "HEARTBEAT"])
            self.task?.sendPing { err in
                if let err { DispatchQueue.main.async { self.finish("ping: \(err.localizedDescription)") } }
            }
        }
    }

    private func receive() {
        task?.receive { [weak self] result in
            guard let self, !self.closed else { return }
            switch result {
            case .success(let msg):
                var text: String?
                switch msg {
                case .string(let s): text = s
                case .data(let d): text = String(data: d, encoding: .utf8)
                @unknown default: break
                }
                if let text, let data = text.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    DispatchQueue.main.async { self.handle(obj) }
                }
                self.receive()
            case .failure(let err):
                DispatchQueue.main.async { self.finish("ws: \(err.localizedDescription)") }
            }
        }
    }

    private func handle(_ obj: [String: Any]) {
        let type = obj["type"] as? String ?? ""
        switch type {
        case "OPEN": onOpen?()
        case "ID-TAKEN": onIdTaken?()
        case "ERROR":
            let msg = (obj["payload"] as? [String: Any])?["msg"] as? String ?? "?"
            finish("sunucu: \(msg)")
        default: onMessage?(obj)
        }
    }

    func send(_ obj: [String: Any]) {
        guard !closed, let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(s)) { _ in }
    }

    private func finish(_ why: String) {
        guard !closed else { return }
        close()
        onClose?(why)
    }

    func close() {
        closed = true
        heartbeat?.invalidate(); heartbeat = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }
}
