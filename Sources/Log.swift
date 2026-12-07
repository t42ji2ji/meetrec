import Foundation

/// 轉錄、下載、雲端服務出錯的經過寫到 ~/Library/Logs/MeetRec/MeetRec.log，事後才查得到原因（Console.app 也看得到）
enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MeetRec/MeetRec.log")
    private static let queue = DispatchQueue(label: "log")

    static func write(_ message: String) {
        let date = Date()
        queue.async {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let line = Data("\(f.string(from: date)) \(message)\n".utf8)
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // 超過 5 MB 換一份，只留上一份
            if let size = try? fm.attributesOfItem(atPath: url.path)[.size] as? Int, size > 5_000_000 {
                let old = url.appendingPathExtension("1")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: url, to: old)
            }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(line)
                try? h.close()
            } else {
                try? line.write(to: url)
            }
        }
    }
}
