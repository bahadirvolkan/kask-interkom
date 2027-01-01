import Foundation

/// Yol kaydı: olaylar + her 2 sn ses/ağ özeti. Documents/yol-kaydi.txt, paylaşılabilir.
final class TripLog {
    static let shared = TripLog()
    let url: URL
    private let q = DispatchQueue(label: "triplog")
    private let fmt: DateFormatter

    private init() {
        url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("yol-kaydi.txt")
        fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        // 5 MB'ı geçerse baştan başla
        if let a = try? FileManager.default.attributesOfItem(atPath: url.path), (a[.size] as? Int ?? 0) > 5_000_000 {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func write(_ line: String) {
        let text = "\(fmt.string(from: Date())) \(line)\n"
        q.async {
            guard let data = text.data(using: .utf8) else { return }
            if let h = try? FileHandle(forWritingTo: self.url) {
                h.seekToEndOfFile(); h.write(data); try? h.close()
            } else {
                try? data.write(to: self.url)
            }
        }
    }

    func clear() { q.async { try? FileManager.default.removeItem(at: self.url) } }
}
