import AVFoundation
import AudioToolbox
import WebRTC

/// WebRTC'ye kendi ses girişi/çıkışımızı veren cihaz (AVAudioEngine).
/// Giden ses:  kask mikrofonu -> Apple ses işleme (yankı+gürültü) -> 200 Hz alçak kesici (rüzgâr/motor uğultusu) -> WebRTC
/// Gelen ses:  WebRTC -> RNNoise (yapay zekâ gürültü temizleme) -> EQ (uğultu kes + anlaşılırlık) -> kompresör -> limitörlü yükseltme
/// Müzik: iOS 17+ "gelişmiş kısma" = müzik yalnız biri konuşurken kısılır.
final class EngineAudioDevice: NSObject, RTCAudioDevice {
    private let engine = AVAudioEngine()
    private var sink: AVAudioSinkNode?
    private var source: AVAudioSourceNode?
    private let eq = AVAudioUnitEQ(numberOfBands: 3)
    private let comp = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_DynamicsProcessor,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    private let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))

    private var deliver: RTCAudioDeviceDeliverRecordedDataBlock?
    private var getPlayout: RTCAudioDeviceGetPlayoutDataBlock?
    private weak var adm: RTCAudioDeviceDelegate?

    private var inRate: Double = 48000
    private let outRate: Double = 48000
    private let capacity = 8192
    private let inBuf: UnsafeMutablePointer<Int16>
    private var graphBuilt = false
    private var observer: NSObjectProtocol?

    // Giden ses alçak kesici (biquad, RBJ)
    private var hb0: Float = 1, hb1: Float = 0, hb2: Float = 0, ha1: Float = 0, ha2: Float = 0
    private var hx1: Float = 0, hx2: Float = 0, hy1: Float = 0, hy2: Float = 0

    // Gelen ses RNNoise: 480 örneklik (10 ms) çerçeveler, sabit 10 ms gecikmeli FIFO
    private let frame = 480
    private let rn: OpaquePointer?
    private let rnIn: UnsafeMutablePointer<Float>
    private let rnOut: UnsafeMutablePointer<Float>
    private var rnFill = 0
    private let ringCap = 16384
    private let ring: UnsafeMutablePointer<Float>
    private var ringR = 0, ringW = 0, ringCount = 0
    private let tmp: UnsafeMutablePointer<Int16>

    var log: ((String) -> Void)?
    /// Karşı tarafın sesine eklenen kazanç (dB, 0...24)
    var boostDB: Float = 9 { didSet { applyBoost() } }
    /// Gelen seste yapay zekâ gürültü temizleme
    var denoise = true
    /// Müzik yalnız konuşma varken kısılsın (iOS 17+)
    var duckMusic = true { didSet { if graphBuilt { applyDucking() } } }

    private(set) var isInitialized = false
    private(set) var isPlayoutInitialized = false
    private(set) var isRecordingInitialized = false
    /// Oturum açık (Bağlan ile Kapat arası): motor bu sürece çalışır, yeniden kurulumlar buna bakar.
    private var active = false
    private(set) var isPlaying = false
    private(set) var isRecording = false

    override init() {
        inBuf = UnsafeMutablePointer<Int16>.allocate(capacity: capacity)
        inBuf.initialize(repeating: 0, count: capacity)
        rn = rnnoise_create(nil)
        rnIn = .allocate(capacity: 480); rnIn.initialize(repeating: 0, count: 480)
        rnOut = .allocate(capacity: 480); rnOut.initialize(repeating: 0, count: 480)
        ring = .allocate(capacity: 16384); ring.initialize(repeating: 0, count: 16384)
        tmp = .allocate(capacity: 8192); tmp.initialize(repeating: 0, count: 8192)
        super.init()
        resetRing()
    }
    deinit {
        inBuf.deallocate(); rnIn.deallocate(); rnOut.deallocate(); ring.deallocate(); tmp.deallocate()
        if let rn { rnnoise_destroy(rn) }
    }

    // MARK: RTCAudioDevice özellikleri
    var deviceInputSampleRate: Double { inRate }
    var inputIOBufferDuration: TimeInterval { AVAudioSession.sharedInstance().ioBufferDuration }
    var inputNumberOfChannels: Int { 1 }
    var inputLatency: TimeInterval { AVAudioSession.sharedInstance().inputLatency }
    var deviceOutputSampleRate: Double { outRate }
    var outputIOBufferDuration: TimeInterval { AVAudioSession.sharedInstance().ioBufferDuration }
    var outputNumberOfChannels: Int { 1 }
    var outputLatency: TimeInterval { AVAudioSession.sharedInstance().outputLatency + Double(frame) / outRate }

    func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
        adm = delegate
        deliver = delegate.deliverRecordedData
        getPlayout = delegate.getPlayoutData
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                          object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.adm?.dispatchAsync { self.rebuild(reason: "ayar değişti") }
        }
        isInitialized = true
        return true
    }

    func terminateDevice() -> Bool {
        engine.stop()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        isPlaying = false; isRecording = false; active = false
        isInitialized = false
        return true
    }

    func initializePlayout() -> Bool { isPlayoutInitialized = true; return true }
    func initializeRecording() -> Bool { isRecordingInitialized = true; return true }

    func startPlayout() -> Bool { isPlaying = true; active = true; return ensureRunning() }
    func startRecording() -> Bool { isRecording = true; active = true; return ensureRunning() }

    /// Bağlan'a basılınca (uygulama önde) motoru hemen aç: karşı taraf sonra, telefon cepteyken bağlansa da
    /// mikrofon zaten açık olur. iOS arka planda mikrofonu sıfırdan açtırmaz ('!rec' hatası).
    func prewarm() {
        let work = { [weak self] in
            guard let self else { return }
            self.active = true
            if !self.ensureRunning() { self.log?("Ses motoru önden açılamadı") }
        }
        if let adm { adm.dispatchAsync(work) } else { work() }
    }

    // Hat kapanınca motor DURMAZ: arka planda mikrofon yeniden açılamaz (iOS izin vermez),
    // bu yüzden oturum boyunca motor çalışır, yalnız veri akışı kesilir. Motoru yalnız shutdown() durdurur.
    func stopPlayout() -> Bool { isPlaying = false; return true }
    func stopRecording() -> Bool { isRecording = false; return true }

    var engineRunning: Bool { engine.isRunning }

    /// Ses akmıyorsa (gönderilen paket 0) motoru baştan kur.
    func forceRestart(_ why: String) {
        adm?.dispatchAsync { [weak self] in
            guard let self, self.active else { return }
            self.rebuild(reason: why)
        }
    }

    /// Uygulama "Kapat" dediğinde: motoru hemen durdur (WebRTC'nin geç durdurmasını bekleme).
    func shutdown() {
        isPlaying = false; isRecording = false; active = false
        engine.stop()
    }

    // MARK: Grafik

    private func ensureRunning() -> Bool {
        if !graphBuilt { buildGraph() }
        if engine.isRunning { return true }
        do { engine.prepare(); try engine.start(); return true }
        catch { log?("Ses motoru başlamadı: \(error.localizedDescription)"); return false }
    }

    private func buildGraph() {
        let input = engine.inputNode
        do { try input.setVoiceProcessingEnabled(true) }
        catch { log?("Ses işleme açılamadı: \(error.localizedDescription)") }
        applyDucking()
        connectInput()

        // Çıkış: WebRTC (Int16 mono 48k) -> [RNNoise] -> EQ -> kompresör -> limitör -> mikser
        let srcFmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: outRate, channels: 1, interleaved: true)!
        let src = AVAudioSourceNode(format: srcFmt) { [weak self] _, ts, frames, abl -> OSStatus in
            let b = UnsafeMutableAudioBufferListPointer(abl)
            guard let self, self.isPlaying, let get = self.getPlayout,
                  let first = b.first, let data = first.mData, Int(frames) <= 8192 else {
                for buf in b { if let d = buf.mData { memset(d, 0, Int(buf.mDataByteSize)) } }
                return noErr
            }
            var flags = AudioUnitRenderActionFlags()
            let st = get(&flags, ts, 0, frames, abl)
            self.process(data.assumingMemoryBound(to: Int16.self), Int(frames))
            return st
        }
        source = src
        let f32 = AVAudioFormat(standardFormatWithSampleRate: outRate, channels: 1)!
        engine.attach(src); engine.attach(eq); engine.attach(comp); engine.attach(limiter)
        let hp = eq.bands[0]
        hp.filterType = .highPass; hp.frequency = 220; hp.bypass = false
        let pres = eq.bands[1]
        pres.filterType = .parametric; pres.frequency = 2600; pres.bandwidth = 1.2; pres.gain = 6; pres.bypass = false
        let lp = eq.bands[2]
        lp.filterType = .lowPass; lp.frequency = 7000; lp.bypass = false    // cızırtıyı kes
        engine.connect(src, to: eq, format: f32)
        engine.connect(eq, to: comp, format: f32)
        engine.connect(comp, to: limiter, format: f32)
        engine.connect(limiter, to: engine.mainMixerNode, format: f32)
        setupCompressor()
        applyBoost()
        graphBuilt = true
    }

    /// Alçak heceleri yükseltip bağırışı bastırır: rüzgârın içinde konuşma eşit duyulsun.
    private func setupCompressor() {
        let u = comp.audioUnit
        func set(_ p: Int, _ v: Float) {
            AudioUnitSetParameter(u, AudioUnitParameterID(p), kAudioUnitScope_Global, 0, v, 0)
        }
        set(Int(kDynamicsProcessorParam_Threshold), -32)
        set(Int(kDynamicsProcessorParam_HeadRoom), 6)
        set(Int(kDynamicsProcessorParam_ExpansionRatio), 1)
        set(Int(kDynamicsProcessorParam_AttackTime), 0.003)
        set(Int(kDynamicsProcessorParam_ReleaseTime), 0.12)
        set(Int(kDynamicsProcessorParam_OverallGain), 6)
    }

    /// Gelen ses (Int16 48k): 10 ms çerçevelerle RNNoise, FIFO'dan aynı uzunlukta geri yazılır.
    private func process(_ p: UnsafeMutablePointer<Int16>, _ n: Int) {
        let on = denoise && rn != nil
        for i in 0..<n {
            rnIn[rnFill] = Float(p[i]); rnFill += 1
            if rnFill == frame {
                if on { _ = rnnoise_process_frame(rn, rnOut, rnIn) }
                else { rnOut.update(from: rnIn, count: frame) }
                for j in 0..<frame where ringCount < ringCap {
                    ring[ringW] = rnOut[j]; ringW = (ringW + 1) % ringCap; ringCount += 1
                }
                rnFill = 0
            }
        }
        for i in 0..<n {
            var v: Float = 0
            if ringCount > 0 { v = ring[ringR]; ringR = (ringR + 1) % ringCap; ringCount -= 1 }
            p[i] = Int16(max(-32768, min(32767, v)))
        }
    }

    private func resetRing() {
        ringR = 0; ringW = frame; ringCount = frame; rnFill = 0   // 10 ms sessizlikle başla
        ring.update(repeating: 0, count: ringCap)
    }

    /// Mikrofon -> sink. Donanım hızı değişince (Bluetooth HFP 16k/8k) yeniden bağlanır.
    private func connectInput() {
        let input = engine.inputNode
        if let sink { engine.disconnectNodeInput(sink); engine.detach(sink) }
        let fmt = input.outputFormat(forBus: 0)
        inRate = fmt.sampleRate > 0 ? fmt.sampleRate : 48000
        setHighPass(freq: 200, rate: inRate)
        let s = AVAudioSinkNode { [weak self] ts, frames, abl -> OSStatus in
            guard let self, self.isRecording, let deliver = self.deliver else { return noErr }
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: abl))
            guard let first = list.first, let data = first.mData else { return noErr }
            let src = data.assumingMemoryBound(to: Float.self)
            let stride = max(1, Int(first.mNumberChannels))   // birden çok kanal gelirse ilkini al
            var done = 0
            let total = Int(frames)
            while done < total {
                let n = min(self.capacity, total - done)
                for i in 0..<n {
                    let x = src[(done + i) * stride]
                    let y = self.hb0 * x + self.hb1 * self.hx1 + self.hb2 * self.hx2 - self.ha1 * self.hy1 - self.ha2 * self.hy2
                    self.hx2 = self.hx1; self.hx1 = x; self.hy2 = self.hy1; self.hy1 = y
                    self.inBuf[i] = Int16(max(-1, min(1, y)) * 32767)
                }
                var out = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 1, mDataByteSize: UInt32(n * 2), mData: UnsafeMutableRawPointer(self.inBuf)))
                var flags = AudioUnitRenderActionFlags()
                _ = deliver(&flags, ts, 1, UInt32(n), &out, nil, nil)
                done += n
            }
            return noErr
        }
        sink = s
        engine.attach(s)
        engine.connect(input, to: s, format: fmt)
    }

    /// RBJ 2. derece alçak kesici (12 dB/oktav)
    private func setHighPass(freq: Double, rate: Double) {
        let w = 2 * Double.pi * freq / rate, q = 0.707
        let alpha = sin(w) / (2 * q), c = cos(w), a0 = 1 + alpha
        hb0 = Float((1 + c) / 2 / a0); hb1 = Float(-(1 + c) / a0); hb2 = hb0
        ha1 = Float(-2 * c / a0); ha2 = Float((1 - alpha) / a0)
        hx1 = 0; hx2 = 0; hy1 = 0; hy2 = 0
    }

    private func rebuild(reason: String) {
        let wasRunning = active
        engine.stop()
        if graphBuilt { connectInput() }
        resetRing()
        adm?.notifyAudioInputInterrupted()
        adm?.notifyAudioOutputInterrupted()
        adm?.notifyAudioInputParametersChange()
        adm?.notifyAudioOutputParametersChange()
        if wasRunning { _ = ensureRunning() }
        log?("Ses yeniden kuruldu (\(reason)), giriş \(Int(inRate)) Hz")
    }

    /// Kesinti/rota sonrası dışarıdan çağrılır.
    func restartIfNeeded() {
        adm?.dispatchAsync { [weak self] in
            guard let self, self.active, !self.engine.isRunning else { return }
            self.rebuild(reason: "kesinti sonrası")
        }
    }

    private func applyBoost() {
        AudioUnitSetParameter(limiter.audioUnit, AudioUnitParameterID(kLimiterParam_PreGain),
                              kAudioUnitScope_Global, 0, boostDB, 0)
    }

    private func applyDucking() {
        guard #available(iOS 17.0, *) else { return }
        engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration = duckMusic
            ? AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: true, duckingLevel: .mid)
            : AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
    }
}
