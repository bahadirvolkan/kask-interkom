import AVFoundation
import AudioToolbox
import WebRTC

/// WebRTC'ye kendi ses girişi/çıkışımızı veren cihaz (AVAudioEngine).
/// - Apple ses işleme (yankı + gürültü bastırma) açık
/// - iOS 17+: öbür uygulamaların sesini (müzik) kısma en aza indirilir
/// - Karşı tarafın sesi: alçak geçiren temizlik + anlaşılırlık EQ + limitörlü yükseltme
final class EngineAudioDevice: NSObject, RTCAudioDevice {
    private let engine = AVAudioEngine()
    private var sink: AVAudioSinkNode?
    private var source: AVAudioSourceNode?
    private let eq = AVAudioUnitEQ(numberOfBands: 2)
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

    var log: ((String) -> Void)?
    /// Karşı tarafın sesine eklenen kazanç (dB, 0...18)
    var boostDB: Float = 9 { didSet { applyBoost() } }

    private(set) var isInitialized = false
    private(set) var isPlayoutInitialized = false
    private(set) var isRecordingInitialized = false
    private(set) var isPlaying = false
    private(set) var isRecording = false

    override init() {
        inBuf = UnsafeMutablePointer<Int16>.allocate(capacity: capacity)
        inBuf.initialize(repeating: 0, count: capacity)
        super.init()
    }
    deinit { inBuf.deallocate() }

    // MARK: RTCAudioDevice özellikleri
    var deviceInputSampleRate: Double { inRate }
    var inputIOBufferDuration: TimeInterval { AVAudioSession.sharedInstance().ioBufferDuration }
    var inputNumberOfChannels: Int { 1 }
    var inputLatency: TimeInterval { AVAudioSession.sharedInstance().inputLatency }
    var deviceOutputSampleRate: Double { outRate }
    var outputIOBufferDuration: TimeInterval { AVAudioSession.sharedInstance().ioBufferDuration }
    var outputNumberOfChannels: Int { 1 }
    var outputLatency: TimeInterval { AVAudioSession.sharedInstance().outputLatency }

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
        isPlaying = false; isRecording = false
        isInitialized = false
        return true
    }

    func initializePlayout() -> Bool { isPlayoutInitialized = true; return true }
    func initializeRecording() -> Bool { isRecordingInitialized = true; return true }

    func startPlayout() -> Bool { isPlaying = true; return ensureRunning() }
    func startRecording() -> Bool { isRecording = true; return ensureRunning() }

    func stopPlayout() -> Bool {
        isPlaying = false
        if !isRecording { engine.stop() }
        return true
    }
    func stopRecording() -> Bool {
        isRecording = false
        if !isPlaying { engine.stop() }
        return true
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
        if #available(iOS 17.0, *) {
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        }
        connectInput()

        // Çıkış: WebRTC (Int16 mono 48k) -> EQ -> limitör -> mikser
        let srcFmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: outRate, channels: 1, interleaved: true)!
        let src = AVAudioSourceNode(format: srcFmt) { [weak self] _, ts, frames, abl -> OSStatus in
            guard let self, self.isPlaying, let get = self.getPlayout else {
                let b = UnsafeMutableAudioBufferListPointer(abl)
                for buf in b { if let d = buf.mData { memset(d, 0, Int(buf.mDataByteSize)) } }
                return noErr
            }
            var flags = AudioUnitRenderActionFlags()
            return get(&flags, ts, 0, frames, abl)
        }
        source = src
        let f32 = AVAudioFormat(standardFormatWithSampleRate: outRate, channels: 1)!
        engine.attach(src); engine.attach(eq); engine.attach(limiter)
        let hp = eq.bands[0]
        hp.filterType = .highPass; hp.frequency = 160; hp.bypass = false
        let pres = eq.bands[1]
        pres.filterType = .parametric; pres.frequency = 2600; pres.bandwidth = 1.2; pres.gain = 5; pres.bypass = false
        engine.connect(src, to: eq, format: f32)
        engine.connect(eq, to: limiter, format: f32)
        engine.connect(limiter, to: engine.mainMixerNode, format: f32)
        applyBoost()
        graphBuilt = true
    }

    /// Mikrofon -> sink. Donanım hızı değişince (Bluetooth HFP 16k/8k) yeniden bağlanır.
    private func connectInput() {
        let input = engine.inputNode
        if let sink { engine.disconnectNodeInput(sink); engine.detach(sink) }
        let fmt = input.outputFormat(forBus: 0)
        inRate = fmt.sampleRate > 0 ? fmt.sampleRate : 48000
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
                    let v = max(-1, min(1, src[(done + i) * stride]))
                    self.inBuf[i] = Int16(v * 32767)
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

    private func rebuild(reason: String) {
        let wasRunning = isPlaying || isRecording
        engine.stop()
        if graphBuilt { connectInput() }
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
            guard let self, self.isPlaying || self.isRecording, !self.engine.isRunning else { return }
            self.rebuild(reason: "kesinti sonrası")
        }
    }

    private func applyBoost() {
        AudioUnitSetParameter(limiter.audioUnit, AudioUnitParameterID(kLimiterParam_PreGain),
                              kAudioUnitScope_Global, 0, boostDB, 0)
    }
}
