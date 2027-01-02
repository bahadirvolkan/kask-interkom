import Foundation
import AVFoundation
import WebRTC
import Network
import UIKit

/// İki telefon arasında açık ses hattı. Aynı oda adı = otomatik eşleşme (A bekler, B arar).
final class Intercom: NSObject, ObservableObject {
    enum Phase { case idle, waiting, connecting, connected, broken }

    @Published var phase: Phase = .idle
    @Published var status = "Hazır"
    @Published var muted = false { didSet { localTrack?.isEnabled = !muted } }
    @Published var speaker = false { didSet { applySpeaker() } }
    @Published var route = ""
    @Published var localLevel: Double = 0
    @Published var remoteLevel: Double = 0
    @Published var log: [String] = []
    @Published var room = ""
    @Published var netInfo = ""
    /// Karşı tarafın sesine ek kazanç (dB)
    @Published var boost: Double = UserDefaults.standard.object(forKey: "boost") as? Double ?? 9 {
        didSet { audioDevice.boostDB = Float(boost); UserDefaults.standard.set(boost, forKey: "boost") }
    }
    /// Gelen seste yapay zekâ gürültü temizleme (RNNoise)
    @Published var denoise: Bool = UserDefaults.standard.object(forKey: "denoise") as? Bool ?? true {
        didSet { audioDevice.denoise = denoise; UserDefaults.standard.set(denoise, forKey: "denoise") }
    }
    /// Müzik yalnız konuşma varken kısılsın
    @Published var duckMusic: Bool = UserDefaults.standard.object(forKey: "duckMusic") as? Bool ?? true {
        didSet { audioDevice.duckMusic = duckMusic; UserDefaults.standard.set(duckMusic, forKey: "duckMusic") }
    }

    static let prefix = "kaskik-v1-"

    private let factory: RTCPeerConnectionFactory
    private let audioDevice = EngineAudioDevice()
    private var signal: PeerSignal?
    private var pc: RTCPeerConnection?
    private var localTrack: RTCAudioTrack?
    private var connectionId = ""
    private var partnerId = ""
    private var pendingCandidates: [RTCIceCandidate] = []
    private var remoteSet = false
    private var role = "a"
    private var running = false
    private var missCount = 0
    private var retryWork: DispatchWorkItem?
    private var answerTimeout: DispatchWorkItem?
    private var dropWork: DispatchWorkItem?
    private var statsTimer: Timer?
    // yol kaydı için 2 sn pencere
    private var tick = 0
    private var peakLoc = 0.0, peakRem = 0.0
    private var prev: [String: Double] = [:]
    private var tokens: [String: String] = [:]      // id -> sabit token: yeniden bağlanınca ID-TAKEN olmaz
    private var keepAlive: AVAudioPlayer?
    private let pathMonitor = NWPathMonitor()
    private var lastPath = ""
    private var lossPct: Double?
    private var codecLogged = false
    private var zeroSent = 0, zeroRecv = 0
    private var jbNow: Int?

    private let iceServers = [
        RTCIceServer(urlStrings: ["stun:stun.l.google.com:19302", "stun:stun1.l.google.com:19302"]),
        RTCIceServer(urlStrings: ["stun:stun.cloudflare.com:3478"]),
        RTCIceServer(urlStrings: ["turn:openrelay.metered.ca:80", "turn:openrelay.metered.ca:443",
                                  "turns:openrelay.metered.ca:443?transport=tcp"],
                     username: "openrelayproject", credential: "openrelayproject"),
    ]

    override init() {
        // RED: her paket bir önceki sesi de taşır, tek paket kaybı tamamen kurtarılır
        RTCInitFieldTrialDictionary(["WebRTC-Audio-Red-For-Opus": "Enabled"])
        RTCInitializeSSL()
        factory = RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(),
                                           decoderFactory: RTCDefaultVideoDecoderFactory(),
                                           audioDevice: audioDevice)
        super.init()
        audioDevice.boostDB = Float(boost)
        audioDevice.denoise = denoise
        audioDevice.duckMusic = duckMusic
        audioDevice.log = { [weak self] m in DispatchQueue.main.async { self?.add(m) } }
        NotificationCenter.default.addObserver(self, selector: #selector(routeChanged),
                                               name: AVAudioSession.routeChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted(_:)),
                                               name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        updateRoute()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let desc = path.status == .satisfied ? path.availableInterfaces.map { "\($0.type)" }.joined(separator: ",") : "yok"
            DispatchQueue.main.async { self?.networkChanged(desc) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "net"))
    }

    private func networkChanged(_ desc: String) {
        guard desc != lastPath else { return }
        let first = lastPath.isEmpty
        lastPath = desc
        guard running, !first else { return }
        add("Ağ değişti: \(desc)")
        if desc != "yok" { reconnectSignal(after: 0.3) }
    }

    // MARK: Arka planda uyanık kalma: sessiz ses döngüsü (hat kurulu değilken de uygulama uyumasın)

    private func startKeepAlive() {
        guard keepAlive == nil else { keepAlive?.play(); return }
        let rate = 8000, n = rate   // 1 sn sessizlik, 16-bit mono WAV
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + n * 2)); d.append("WAVEfmt ".data(using: .ascii)!)
        u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(UInt32(n * 2)); d.append(Data(count: n * 2))
        do {
            let p = try AVAudioPlayer(data: d)
            p.numberOfLoops = -1; p.volume = 0.01
            p.prepareToPlay(); p.play()
            keepAlive = p
        } catch { add("Keepalive: \(error.localizedDescription)") }
    }

    private func stopKeepAlive() { keepAlive?.stop(); keepAlive = nil }

    // MARK: Ses oturumu: arka plan + müzikle karışma + Bluetooth kulaklık

    private func activateAudio() {
        let s = AVAudioSession.sharedInstance()
        do {
            try s.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .mixWithOthers, .defaultToSpeaker])   // kask yoksa ahize değil alt hoparlör
            try s.setPreferredIOBufferDuration(0.01)
            try s.setActive(true)
        } catch { add("Ses oturumu: \(error.localizedDescription)") }
        applySpeaker()
    }

    /// Hoparlör açık: her zaman alttaki hoparlör. Kapalı: kask bağlıysa kask, değilse alt hoparlör.
    func applySpeaker() {
        do { try AVAudioSession.sharedInstance().overrideOutputAudioPort(speaker ? .speaker : .none) }
        catch { add("Hoparlör: \(error.localizedDescription)") }
        updateRoute()
    }

    @objc private func routeChanged(_ n: Notification) {
        let reason = (n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
        DispatchQueue.main.async {
            if reason == .oldDeviceUnavailable, self.running {
                self.add("Kask/kulaklık ayrıldı, ses alt hoparlöre")
                self.applySpeaker()
            }
            self.updateRoute()
        }
    }

    /// Uygulamaya dönünce: kesinti bitti bildirimi hiç gelmemiş olabilir, sesi garantiye al.
    @objc private func becameActive() {
        guard running else { return }
        activateAudio()
        keepAlive?.play()
        audioDevice.restartIfNeeded()
    }

    @objc private func interrupted(_ n: Notification) {
        guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        DispatchQueue.main.async {
            if type == .began { self.add("Ses kesintisi başladı") }
            else { self.add("Ses kesintisi bitti, ses yeniden açılıyor"); if self.running { self.activateAudio(); self.keepAlive?.play(); self.audioDevice.restartIfNeeded() } }
        }
    }

    private func updateRoute() {
        let r = AVAudioSession.sharedInstance().currentRoute
        let inp = r.inputs.map { $0.portName }.joined(separator: ", ")
        let out = r.outputs.map { $0.portName }.joined(separator: ", ")
        let newRoute = "Mikrofon: \(inp.isEmpty ? "-" : inp)\nÇıkış: \(out.isEmpty ? "-" : out)"
        if newRoute != route { TripLog.shared.write("ROTA giriş=\(inp) çıkış=\(out)") }
        route = newRoute
    }

    // MARK: Başlat / durdur

    static func clean(_ s: String) -> String {
        String(s.lowercased().filter { ("a"..."z").contains(String($0)) || ("0"..."9").contains(String($0)) || $0 == "-" })
    }

    static func randomRoom() -> String {
        let chars = Array("abcdefghjkmnpqrstuvwxyz23456789")
        return "base-" + String((0..<6).map { _ in chars.randomElement()! })
    }

    func start(room raw: String) {
        let r = Intercom.clean(raw)
        guard r.count >= 3 else { status = "En az 3 harf/rakam oda adı"; return }
        room = r
        UserDefaults.standard.set(r, forKey: "room")
        AVAudioSession.sharedInstance().requestRecordPermission { ok in
            DispatchQueue.main.async {
                guard ok else { self.status = "Mikrofon izni yok. Ayarlar > BaSe İnterkom"; return }
                self.running = true
                self.activateAudio()
                self.audioDevice.prewarm()
                self.startKeepAlive()
                self.startStats()
                self.connect(as: "a")
            }
        }
    }

    /// Ses oturumunu bırak: Instagram vb. kendi normal çıkışına (hoparlör) döner.
    private func releaseSession(attempt: Int) {
        let s = AVAudioSession.sharedInstance()
        try? s.overrideOutputAudioPort(.none)
        do {
            try s.setActive(false, options: .notifyOthersOnDeactivation)
            TripLog.shared.write("OLAY ses oturumu bırakıldı")
        } catch {
            guard attempt < 4, !running else { add("Ses oturumu bırakılamadı: \(error.localizedDescription)"); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, !self.running else { return }
                self.releaseSession(attempt: attempt + 1)
            }
        }
    }

    func stop() {
        running = false
        retryWork?.cancel(); answerTimeout?.cancel(); dropWork?.cancel(); signalWork?.cancel()
        statsTimer?.invalidate(); statsTimer = nil
        closePC()
        signal?.close(); signal = nil
        stopKeepAlive()
        tokens.removeAll()
        audioDevice.shutdown()      // motor durmadan oturum kapanmaz, öbür uygulamalar ahizede kalır
        releaseSession(attempt: 0)
        netInfo = ""
        phase = .idle; status = "Kapatıldı"
        localLevel = 0; remoteLevel = 0
        add("Kapatıldı")
    }

    private func retry(after sec: Double, _ block: @escaping () -> Void) {
        retryWork?.cancel()
        let w = DispatchWorkItem { [weak self] in if self?.running == true { block() } }
        retryWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + sec, execute: w)
    }

    // MARK: Sinyal

    private func connect(as wantRole: String) {
        guard running else { return }
        retryWork?.cancel()
        signal?.close()
        closePC()
        role = wantRole
        missCount = 0
        phase = .connecting; status = "Sunucuya bağlanıyor…"
        openSignal()
    }

    private func token(for id: String) -> String {
        if let t = tokens[id] { return t }
        let t = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
        tokens[id] = t
        return t
    }

    /// Sinyal sunucusuna (yeniden) bağlan. Ses hattına dokunmaz.
    private var signalWork: DispatchWorkItem?
    private func reconnectSignal(after sec: Double) {
        guard running else { return }
        signalWork?.cancel()
        let w = DispatchWorkItem { [weak self] in if self?.running == true { self?.openSignal() } }
        signalWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + sec, execute: w)
    }

    private func openSignal() {
        signalWork?.cancel()
        signal?.close()
        let id = Intercom.prefix + room + "-" + role
        let sig = PeerSignal(id: id, token: token(for: id))
        signal = sig
        sig.onOpen = { [weak self] in
            guard let self, self.signal === sig else { return }
            self.add("Sunucu OK, rol: \(self.role.uppercased())")
            if self.phase == .connected { return }          // hat zaten açık, sadece sinyal tazelendi
            if self.role == "a" { self.phase = .waiting; self.status = "Karşı taraf bekleniyor…" }
            else { self.call() }
        }
        sig.onIdTaken = { [weak self] in
            guard let self, self.signal === sig else { return }
            self.add("ID dolu (\(self.role))")
            if self.role == "a" { self.connect(as: "b") }
            else { self.retry(after: 2 + Double.random(in: 0...1)) { self.connect(as: "a") } }
        }
        sig.onClose = { [weak self] why in
            guard let self, self.signal === sig else { return }
            self.add("Sunucu koptu: \(why)")
            self.reconnectSignal(after: 1.5)
        }
        sig.onMessage = { [weak self] msg in
            guard let self, self.signal === sig else { return }
            self.handle(msg)
        }
        sig.connect()
    }

    private func handle(_ msg: [String: Any]) {
        let type = msg["type"] as? String ?? ""
        let src = msg["src"] as? String ?? ""
        let payload = msg["payload"] as? [String: Any] ?? [:]
        switch type {
        case "OFFER":
            guard let sdp = (payload["sdp"] as? [String: Any])?["sdp"] as? String else { return }
            add("Gelen arama")
            closePC()
            partnerId = src
            connectionId = payload["connectionId"] as? String ?? "mc_\(UUID().uuidString.prefix(8))"
            guard let pc = makePC() else { return }
            pc.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: sdp)) { [weak self] err in
                guard let self else { return }
                if let err { DispatchQueue.main.async { self.add("Offer hata: \(err.localizedDescription)") }; return }
                DispatchQueue.main.async { self.remoteSet = true; self.flushCandidates() }
                pc.answer(for: self.mediaConstraints()) { raw, err in
                    guard let raw else { DispatchQueue.main.async { self.add("Answer hata: \(err?.localizedDescription ?? "?")") }; return }
                    self.setLocal(pc, raw) { answer in
                        DispatchQueue.main.async {
                            self.add("SDP: " + (answer.sdp.components(separatedBy: "\r\n").first { $0.hasPrefix("m=audio") } ?? "-"))
                            self.signal?.send(["type": "ANSWER", "dst": src, "payload": [
                                "sdp": ["type": "answer", "sdp": answer.sdp],
                                "type": "media", "connectionId": self.connectionId, "browser": "ios"]])
                        }
                    }
                }
            }
        case "ANSWER":
            guard src == partnerId, let sdp = (payload["sdp"] as? [String: Any])?["sdp"] as? String, let pc else { return }
            answerTimeout?.cancel()
            pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp)) { [weak self] err in
                DispatchQueue.main.async {
                    if let err { self?.add("Answer set hata: \(err.localizedDescription)"); return }
                    self?.remoteSet = true; self?.flushCandidates()
                }
            }
        case "CANDIDATE":
            guard src == partnerId, let c = payload["candidate"] as? [String: Any],
                  let cand = c["candidate"] as? String else { return }
            let ice = RTCIceCandidate(sdp: cand, sdpMLineIndex: Int32(c["sdpMLineIndex"] as? Int ?? 0),
                                      sdpMid: c["sdpMid"] as? String)
            if remoteSet, let pc { pc.add(ice) { _ in } } else { pendingCandidates.append(ice) }
        case "EXPIRE":
            // Aradığımız A çevrimdışı
            guard role == "b" else { return }
            answerTimeout?.cancel()
            missCount += 1
            add("Karşı taraf yok (\(missCount))")
            if missCount >= 3 { retry(after: 0.5 + Double.random(in: 0...1.5)) { self.connect(as: "a") } }
            else { retry(after: 2.5) { self.call() } }
        case "LEAVE":
            if src == partnerId { hangUp("karşı taraf ayrıldı") }
        default: break
        }
    }

    private func flushCandidates() {
        guard let pc else { return }
        pendingCandidates.forEach { pc.add($0) { _ in } }
        pendingCandidates.removeAll()
    }

    private func mediaConstraints() -> RTCMediaConstraints {
        RTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveAudio": "true", "OfferToReceiveVideo": "false"],
                            optionalConstraints: nil)
    }

    private func call() {
        guard running, role == "b" else { return }
        closePC()
        phase = .connecting; status = "Karşı tarafa bağlanıyor…"
        partnerId = Intercom.prefix + room + "-a"
        connectionId = "mc_" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10)).lowercased()
        guard let pc = makePC() else { return }
        pc.offer(for: mediaConstraints()) { [weak self] raw, err in
            guard let self, let raw else { return }
            self.setLocal(pc, raw) { offer in
                DispatchQueue.main.async {
                    self.add("SDP: " + (offer.sdp.components(separatedBy: "\r\n").first { $0.hasPrefix("m=audio") } ?? "-"))
                    self.signal?.send(["type": "OFFER", "dst": self.partnerId, "payload": [
                        "sdp": ["type": "offer", "sdp": offer.sdp],
                        "type": "media", "connectionId": self.connectionId, "browser": "ios", "metadata": NSNull()]])
                }
            }
        }
        let t = DispatchWorkItem { [weak self] in
            guard let self, self.running, self.phase != .connected, self.role == "b" else { return }
            self.add("Cevap gelmedi, tekrar")
            self.call()
        }
        answerTimeout = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: t)
    }

    // MARK: Peer connection

    private func makePC() -> RTCPeerConnection? {
        let config = RTCConfiguration()
        config.iceServers = iceServers
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually
        config.audioJitterBufferMaxPackets = 20      // ~0,4 sn üst sınır: 01-02 yol kaydı 1 sn sınırda tampon 0,5 sn+ şişti, ağ kaybı ~0
        config.audioJitterBufferFastAccelerate = true
        let cons = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: ["DtlsSrtpKeyAgreement": "true"])
        guard let pc = factory.peerConnection(with: config, constraints: cons, delegate: self) else {
            add("PeerConnection açılamadı"); return nil
        }
        let audioCons = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: [
            "googEchoCancellation": "false", "googNoiseSuppression": "false", "googAutoGainControl": "false",
            "googHighpassFilter": "true"])
        let track = factory.audioTrack(with: factory.audioSource(with: audioCons), trackId: "audio0")
        track.isEnabled = !muted
        pc.add(track, streamIds: ["stream0"])
        localTrack = track
        codecLogged = false; lossPct = nil
        prev = [:]; zeroSent = 0; zeroRecv = 0
        remoteSet = false
        pendingCandidates.removeAll()
        self.pc = pc
        return pc
    }

    /// Ayarlı SDP'yi uygula; kabul edilmezse orijinaliyle devam et (hat asla bu yüzden kurulamaz olmasın).
    private func setLocal(_ pc: RTCPeerConnection, _ raw: RTCSessionDescription, done: @escaping (RTCSessionDescription) -> Void) {
        let tuned = RTCSessionDescription(type: raw.type, sdp: Intercom.tuneOpus(raw.sdp))
        pc.setLocalDescription(tuned) { [weak self] err in
            guard let err else { done(tuned); return }
            DispatchQueue.main.async { self?.add("SDP ayarı reddedildi (\(err.localizedDescription)), orijinal kullanılıyor") }
            pc.setLocalDescription(raw) { err2 in
                if let err2 { DispatchQueue.main.async { self?.add("SDP hata: \(err2.localizedDescription)") }; return }
                done(raw)
            }
        }
    }

    /// Opus: hat içi hata düzeltme (FEC) açık, susunca paket kesme (DTX) kapalı, 40 kbps üst sınır.
    static func tuneOpus(_ sdp: String) -> String {
        var lines = sdp.components(separatedBy: "\r\n")
        // RED (yedekli Opus): m=audio satırında en başa al -> her paket bir önceki sesi de taşır
        if let red = lines.lazy.compactMap({ l -> String? in
            guard l.hasPrefix("a=rtpmap:"), l.lowercased().contains(" red/48000") else { return nil }
            return String(l.dropFirst(9).prefix(while: { $0 != " " }))
        }).first, let mi = lines.firstIndex(where: { $0.hasPrefix("m=audio") }) {
            var f = lines[mi].split(separator: " ").map(String.init)
            if f.count > 3, let k = f[3...].firstIndex(of: red), k != 3 { f.remove(at: k); f.insert(red, at: 3); lines[mi] = f.joined(separator: " ") }
        }
        guard let pt = lines.lazy.compactMap({ l -> String? in
            guard l.hasPrefix("a=rtpmap:"), l.lowercased().contains(" opus/48000") else { return nil }
            return String(l.dropFirst(9).prefix(while: { $0 != " " }))
        }).first else { return sdp }
        let want = ["useinbandfec": "1", "usedtx": "0", "maxaveragebitrate": "40000", "minptime": "10"]
        if let i = lines.firstIndex(where: { $0.hasPrefix("a=fmtp:\(pt) ") }) {
            var params: [(String, String)] = lines[i].dropFirst("a=fmtp:\(pt) ".count).split(separator: ";").map {
                let kv = $0.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                return (kv[0], kv.count > 1 ? kv[1] : "")
            }
            for (k, v) in want {
                if let j = params.firstIndex(where: { $0.0 == k }) { params[j].1 = v } else { params.append((k, v)) }
            }
            lines[i] = "a=fmtp:\(pt) " + params.map { "\($0.0)=\($0.1)" }.joined(separator: ";")
        } else if let i = lines.firstIndex(where: { $0.hasPrefix("a=rtpmap:\(pt) ") }) {
            lines.insert("a=fmtp:\(pt) " + want.map { "\($0.key)=\($0.value)" }.joined(separator: ";"), at: i + 1)
        }
        return lines.joined(separator: "\r\n")
    }

    private func closePC() {
        dropWork?.cancel()
        pc?.close(); pc = nil
        localTrack = nil
        remoteSet = false
    }

    private func hangUp(_ why: String) {
        guard running else { return }
        add("Hat kapandı: \(why)")
        closePC()
        remoteLevel = 0
        if role == "b" { phase = .broken; status = "Hat koptu, yeniden bağlanıyor…"; retry(after: 0.8) { self.call() } }
        else { phase = .waiting; status = "Karşı taraf bekleniyor…" }
    }

    // MARK: Ses seviyesi (istatistik)

    private func startStats() {
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, let pc = self.pc else { return }
            pc.statistics { report in
                var loc = 0.0, rem = 0.0
                var rtt: Double?, localCand = "", jbDelay = 0.0, jbCount = 0.0, lost = 0.0, recv = 0.0
                var concealed = 0.0, samples = 0.0, flushes = 0.0, sent = 0.0, codecIn = "", codecOut = ""
                let all = report.statistics
                for s in all.values {
                    let v = s.values
                    let num = { (k: String) in (v[k] as? NSNumber)?.doubleValue ?? 0 }
                    if s.type == "media-source" { loc = max(loc, num("audioLevel")) }
                    if s.type == "inbound-rtp" {
                        rem = max(rem, num("audioLevel"))
                        jbDelay = num("jitterBufferDelay"); jbCount = num("jitterBufferEmittedCount")
                        lost = num("packetsLost"); recv = num("packetsReceived")
                        concealed = num("concealedSamples"); samples = num("totalSamplesReceived")
                        flushes = num("jitterBufferFlushes")
                        codecIn = v["codecId"] as? String ?? ""
                    }
                    if s.type == "outbound-rtp" { sent = num("packetsSent"); codecOut = v["codecId"] as? String ?? "" }
                    if s.type == "candidate-pair", (v["nominated"] as? NSNumber)?.boolValue == true,
                       (v["state"] as? String) == "succeeded" {
                        if let r = v["currentRoundTripTime"] as? NSNumber { rtt = r.doubleValue }
                        localCand = v["localCandidateId"] as? String ?? ""
                    }
                }
                let ctype = (all[localCand]?.values["candidateType"] as? String) ?? ""
                var parts: [String] = []
                if let rtt { parts.append("gidiş-dönüş \(Int(rtt * 1000)) ms") }
                if !ctype.isEmpty { parts.append(ctype == "relay" ? "aktarma sunucusu" : "doğrudan") }
                let codecName = { (id: String) -> String in
                    guard let c = all[id]?.values else { return "?" }
                    let mime = (c["mimeType"] as? String ?? "?").replacingOccurrences(of: "audio/", with: "")
                    return mime + ((c["sdpFmtpLine"] as? String).map { " [\($0)]" } ?? "")
                }
                let codecs = codecIn.isEmpty ? nil : "giden \(codecName(codecOut)) · gelen \(codecName(codecIn))"
                DispatchQueue.main.async {
                    if !self.codecLogged, let codecs { self.codecLogged = true; self.add("Codec: \(codecs)") }
                    if let j = self.jbNow { parts.append("tampon \(j) ms") }
                    if let l = self.lossPct { parts.append(String(format: "kayıp %%%.0f (2 sn)", l)) }
                    self.localLevel = loc; self.remoteLevel = rem
                    self.netInfo = parts.joined(separator: " · ")
                    self.peakLoc = max(self.peakLoc, loc); self.peakRem = max(self.peakRem, rem)
                    self.tick += 1
                    if self.tick % 4 == 0 {
                        let cur = ["recv": recv, "lost": lost, "conc": concealed, "samp": samples, "sent": sent,
                                   "jbd": jbDelay, "jbc": jbCount]
                        let d = { (k: String) in (cur[k] ?? 0) - (self.prev[k] ?? 0) }
                        let concPct = d("samp") > 0 ? d("conc") / d("samp") * 100 : 0
                        self.lossPct = d("recv") + d("lost") > 0 ? max(0, d("lost")) / (d("recv") + max(0, d("lost"))) * 100 : nil
                        TripLog.shared.write(String(format:
                            "STAT faz=%@ gönd=%.0f al=%.0f kayıp=%.0f gizlenen=%%%.0f flush=%.0f rtt=%@ tampon=%@ mic=%.2f karşı=%.2f %@",
                            "\(self.phase)", d("sent"), d("recv"), d("lost"), concPct, flushes,
                            rtt.map { "\(Int($0 * 1000))" } ?? "-",
                            d("jbc") > 0 ? "\(Int(d("jbd") / d("jbc") * 1000))" : "-",
                            self.peakLoc, self.peakRem, ctype))
                        self.prev = cur
                        self.jbNow = d("jbc") > 0 ? Int(d("jbd") / d("jbc") * 1000) : nil
                        self.watchdog(sent: d("sent"), recv: d("recv"))
                        self.peakLoc = 0; self.peakRem = 0
                    }
                }
            }
        }
    }

    /// Bağlı görünüp ses akmıyorsa kendiliğinden onar.
    private func watchdog(sent: Double, recv: Double) {
        guard running, phase == .connected else { zeroSent = 0; zeroRecv = 0; return }
        zeroSent = sent <= 0 ? zeroSent + 1 : 0
        zeroRecv = recv <= 0 ? zeroRecv + 1 : 0
        if zeroSent == 2 {
            add("Mikrofon akmıyor (motor \(audioDevice.engineRunning ? "açık" : "kapalı")), ses yeniden kuruluyor")
            activateAudio()
            audioDevice.forceRestart("gönderim durdu")
        }
        if zeroRecv >= 3 {
            zeroRecv = 0
            add("Karşıdan ses gelmiyor, hat yenileniyor")
            if !partnerId.isEmpty { signal?.send(["type": "LEAVE", "dst": partnerId]) }
            hangUp("ses gelmiyor")
        }
    }

    func add(_ line: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        log.insert("\(f.string(from: Date())) \(line)", at: 0)
        TripLog.shared.write("OLAY \(line)")
        if log.count > 60 { log.removeLast() }
    }
}

extension Intercom: RTCPeerConnectionDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        DispatchQueue.main.async {
            guard peerConnection === self.pc else { return }
            self.signal?.send(["type": "CANDIDATE", "dst": self.partnerId, "payload": [
                "candidate": ["candidate": candidate.sdp, "sdpMLineIndex": candidate.sdpMLineIndex,
                              "sdpMid": candidate.sdpMid ?? "0"],
                "type": "media", "connectionId": self.connectionId]])
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        DispatchQueue.main.async {
            guard peerConnection === self.pc else { return }
            let names: [RTCIceConnectionState: String] = [.new: "new", .checking: "checking", .connected: "connected",
                .completed: "completed", .failed: "failed", .disconnected: "disconnected", .closed: "closed"]
            self.add("ICE: \(names[newState] ?? "?")")
            self.dropWork?.cancel()
            switch newState {
            case .connected, .completed:
                self.answerTimeout?.cancel()
                self.missCount = 0
                self.phase = .connected; self.status = "BAĞLI"
                self.updateRoute()
            case .failed:
                self.hangUp("ICE failed")
            case .disconnected:
                self.phase = .broken; self.status = "Sinyal zayıf…"
                let w = DispatchWorkItem { [weak self] in self?.hangUp("ICE disconnected") }
                self.dropWork = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: w)
            default: break
            }
        }
    }
}
