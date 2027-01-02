import SwiftUI
import CoreImage.CIFilterBuiltins
import AVFoundation

@main
struct BaSeInterkomApp: App {
    @StateObject private var ic = Intercom()
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(ic)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    // baseinterkom://oda/<kod>  ya da  ...?oda=<kod>
                    var code = url.pathComponents.last ?? ""
                    if let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                        .first(where: { $0.name == "oda" })?.value { code = q }
                    if url.host == "oda", code == "/" || code.isEmpty { return }
                    let clean = Intercom.clean(code)
                    guard clean.count >= 3 else { return }
                    if ic.phase != .idle { ic.stop() }
                    ic.start(room: clean)
                }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var ic: Intercom
    @State private var roomText = UserDefaults.standard.string(forKey: "room") ?? Intercom.randomRoom()
    private let orange = Color(red: 1, green: 0.54, blue: 0)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("BaSe İnterkom").font(.title2.bold()).padding(.top, 8)
                if ic.phase == .idle { setup } else { live }
                logView
            }
            .padding(18)
        }
        .background(Color(white: 0.07).ignoresSafeArea())
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Oda kodu (iki telefonda aynı)").font(.footnote).foregroundStyle(.secondary)
            HStack {
                TextField("oda", text: $roomText)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .font(.title3.monospaced()).padding(12)
                    .background(Color(white: 0.13)).clipShape(RoundedRectangle(cornerRadius: 10))
                Button { roomText = Intercom.randomRoom() } label: {
                    Image(systemName: "shuffle").font(.title3).padding(12)
                        .background(Color(white: 0.18)).clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
            qr(for: Intercom.clean(roomText))
            Text("Öbür telefon bu QR'ı kamerayla okutsun, uygulama o odayla açılır.")
                .font(.footnote).foregroundStyle(.secondary)
            big("Bağlan", color: Color(red: 0.18, green: 0.49, blue: 0.2)) { ic.start(room: roomText) }
            ShareLink(item: TripLog.shared.url) {
                Text("Yol kaydını paylaş").font(.callout).frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background(Color(white: 0.13)).foregroundStyle(.white).clipShape(RoundedRectangle(cornerRadius: 12))
            }
            Text("Önce kaskı telefona Bluetooth ile bağla. Bağlandıktan sonra ana ekrana dönebilir, müzik açabilir, telefonu kilitleyebilirsin.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var live: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ic.status).font(.system(size: 28, weight: .heavy))
                .foregroundStyle(ic.phase == .connected ? .green : ic.phase == .broken ? .red : orange)
                .frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 8)
            Text("Oda: \(ic.room)").font(.callout.monospaced()).frame(maxWidth: .infinity)
            meter("Benim mikrofonum", ic.localLevel)
            meter("Karşı taraf", ic.remoteLevel)
            Text(ic.route).font(.footnote.monospaced()).foregroundStyle(.secondary)
            if !ic.netInfo.isEmpty { Text(ic.netInfo).font(.footnote.monospaced()).foregroundStyle(.secondary) }
            VStack(alignment: .leading, spacing: 4) {
                Text("Karşı tarafın sesi: +\(Int(ic.boost)) dB").font(.caption).foregroundStyle(.secondary)
                Slider(value: $ic.boost, in: 0...24, step: 3)
            }
            Toggle("Gürültü temizleyici (karşı tarafın rüzgârı/motoru)", isOn: $ic.denoise).font(.callout).tint(orange)
            Toggle("Konuşurken müziği kıs", isOn: $ic.duckMusic).font(.callout).tint(orange)
            Button {
                AVCaptureDevice.showSystemUserInterface(.microphoneModes)
            } label: {
                Text("Mikrofon modu: \(Self.micMode())  ›  Ses Yalıtımı seç").font(.callout)
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background(Color(white: 0.13)).foregroundStyle(.white).clipShape(RoundedRectangle(cornerRadius: 12))
            }
            big(ic.speaker ? "Hoparlör: AÇIK" : "Hoparlör: kapalı", color: ic.speaker ? Color(red: 0.13, green: 0.19, blue: 0.29) : Color(white: 0.2)) { ic.speaker.toggle() }
            big(ic.muted ? "Sesi aç" : "Sessize al", color: ic.muted ? .red : Color(white: 0.2)) { ic.muted.toggle() }
            if ic.phase != .connected { qr(for: ic.room) }
            ShareLink(item: TripLog.shared.url) {
                Text("Yol kaydını paylaş").font(.callout.bold()).frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(Color(white: 0.16)).foregroundStyle(.white).clipShape(RoundedRectangle(cornerRadius: 12))
            }
            big("Kapat", color: Color(red: 0.35, green: 0.12, blue: 0.12)) { ic.stop() }
        }
    }

    private var logView: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(ic.log.prefix(25).enumerated()), id: \.offset) { _, l in
                Text(l).font(.caption2.monospaced()).foregroundStyle(Color(white: 0.45))
            }
        }.padding(.top, 10)
    }

    private func big(_ title: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.title3.bold()).frame(maxWidth: .infinity).padding(.vertical, 18)
                .background(color).foregroundStyle(.white).clipShape(RoundedRectangle(cornerRadius: 14))
        }
    }

    private func meter(_ title: String, _ v: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color(white: 0.15))
                    Capsule().fill(Color.green).frame(width: g.size.width * min(1, sqrt(v) * 1.3))
                }
            }.frame(height: 12)
        }
    }

    @ViewBuilder private func qr(for code: String) -> some View {
        if code.count >= 3, let img = Self.qrImage("baseinterkom://oda/\(code)") {
            Image(uiImage: img).interpolation(.none).resizable().scaledToFit()
                .frame(width: 180, height: 180).padding(10).background(.white)
                .clipShape(RoundedRectangle(cornerRadius: 10)).frame(maxWidth: .infinity)
        }
    }

    static func micMode() -> String {
        switch AVCaptureDevice.activeMicrophoneMode {
        case .voiceIsolation: return "Ses Yalıtımı"
        case .wideSpectrum: return "Geniş Spektrum"
        default: return "Standart"
        }
    }

    static func qrImage(_ s: String) -> UIImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(s.utf8); f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
