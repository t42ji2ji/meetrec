import AVFoundation
import Foundation

/// 錄音資料夾的內容與操作：列出錄音、排隊轉逐字稿（含進度）、匯入、改名、刪除。畫面只透過這裡動檔案。
/// 一場錄音一個資料夾：<folder>/<標題>/<標題>.m4a（＋ .srt、.txt、隱藏的逐字稿 json）。
/// 使用者自己開的分類資料夾多一層：<folder>/<分類>/<標題>/…；根目錄底下沒有音檔的資料夾就是分類。
@MainActor
final class Library: ObservableObject {
    static let shared = Library()
    nonisolated static let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music/會議錄音")
    let folder = Library.root

    struct Recording: Identifiable, Hashable {
        /// 音檔
        let url: URL
        let date: Date
        let duration: Double // 秒
        var id: URL { url }
        /// 這場錄音的資料夾
        var folder: URL { url.deletingLastPathComponent() }
        var title: String { folder.lastPathComponent }
        /// 放在哪個分類資料夾；直接在根目錄是 nil
        var group: String? {
            let parent = folder.deletingLastPathComponent()
            return parent.standardizedFileURL == Library.root.standardizedFileURL ? nil : parent.lastPathComponent
        }
        /// 資料夾開頭的「2026-10-12 10-10 」：留在檔名裡 Finder 才照時間排，畫面上日期另外有顯示，所以只顯示 name
        var datePrefix: String? { title.prefixMatch(of: #/\d{4}-\d{2}-\d{2} \d{2}-\d{2} /#).map { String($0.output) } }
        var name: String {
            guard let p = datePrefix, title.count > p.count else { return title }
            return String(title.dropFirst(p.count))
        }
    }

    enum Status: Equatable {
        case queued
        case transcribing(Double, remaining: TimeInterval?) // 0...1；剩下的秒數算得出來才有
        case failed(String)
    }

    /// 正在錄的那一場（AppDelegate 每秒更新）
    struct Live: Equatable {
        let title: String
        let elapsed: TimeInterval
        let paused: Bool
        let problem: String?
    }

    /// 新的在前；不含正在錄的 .aac
    @Published private(set) var recordings: [Recording] = []
    /// 分類資料夾的名稱，照名稱排；空的也列
    @Published private(set) var groups: [String] = []
    /// 沒有 entry＝閒置
    @Published private(set) var status: [URL: Status] = [:]
    @Published var live: Live?
    /// 錄音中的暫停／繼續、停止並存檔（AppDelegate 設定）
    var toggleLivePause: () -> Void = {}
    var stopLive: () -> Void = {}
    /// 主動開始錄音：有瀏覽器在開會就錄它，沒有就只錄麥克風（AppDelegate 設定）
    var startLive: () -> Void = {}
    /// 有逐字稿存檔就 +1（轉錄完成、手動修正），畫面靠它重新讀逐字稿
    @Published private(set) var revision = 0
    /// 每次逐字稿轉完（主執行緒）
    var onTranscribed: ((URL, Result<Transcript, Error>) -> Void)?
    /// 正在錄的檔案，清單要排除
    var recordingFile: URL? { didSet { reload() } }

    /// 錄音資料夾裡當成這場錄音的檔案。AVFoundation 能播的影片直接留著，播放時看得到畫面
    nonisolated private static let audioTypes: Set = ["m4a", "aac", "mp3", "wav", "aiff", "aif", "caf", "flac", "mp4", "mov", "m4v"]
    private var watcher: DispatchSourceFileSystemObject?
    /// 每個分類資料夾各一個，裡面有變動也要重新整理
    private var groupWatchers: [String: DispatchSourceFileSystemObject] = [:]

    private init() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        reload()
        // 資料夾有變動（Finder 裡改名、刪檔、新錄音）就重新整理
        watcher = watch(folder)
    }

    private func watch(_ dir: URL) -> DispatchSourceFileSystemObject {
        let fd = open(dir.path, O_EVTONLY)
        let w = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        w.setEventHandler { [weak self] in self?.reload() }
        w.setCancelHandler { close(fd) }
        w.resume()
        return w
    }

    func reload() {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
        // 直接放在根目錄的音檔（舊版錄音、從 Finder 丟進來的）搬進自己的資料夾
        for url in entries where Self.audioTypes.contains(url.pathExtension.lowercased()) {
            Self.adopt(url, into: folder)
        }
        let live = recordingFile?.standardizedFileURL
        let known = Dictionary(uniqueKeysWithValues: recordings.map { ($0.url, $0) })
        func subdirs(_ dir: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        }
        // 優先跟資料夾同名的音檔
        func audio(in dir: URL) -> URL? {
            ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
                .filter { Self.audioTypes.contains($0.pathExtension.lowercased()) }
                .sorted { a, _ in a.deletingPathExtension().lastPathComponent == dir.lastPathComponent }
                .first
        }
        var found: [URL] = []
        var groupDirs: [URL] = []
        for dir in subdirs(folder) {
            if let a = audio(in: dir) {
                found.append(a)
            } else {
                groupDirs.append(dir)
                found += subdirs(dir).compactMap(audio)
            }
        }
        groups = groupDirs.map(\.lastPathComponent).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        for name in groupWatchers.keys where !groups.contains(name) { groupWatchers.removeValue(forKey: name)?.cancel() }
        for dir in groupDirs where groupWatchers[dir.lastPathComponent] == nil { groupWatchers[dir.lastPathComponent] = watch(dir) }
        recordings = found
            .filter { $0.standardizedFileURL != live }
            .map { url in
                if let r = known[url] { return r }
                let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return Recording(url: url, date: date, duration: Self.duration(url))
            }
            .sorted { $0.date > $1.date }
    }

    private static func duration(_ url: URL) -> Double {
        guard let f = try? AVAudioFile(forReading: url) else { return 0 }
        return Double(f.length) / f.fileFormat.sampleRate
    }

    func transcript(for r: Recording) -> Transcript? { Transcript.load(for: r.url) }

    /// 手動修正後存檔（同時更新 srt/txt）
    func save(_ t: Transcript, for r: Recording) throws {
        try t.save(for: r.url)
        revision += 1
    }

    /// 排進轉錄佇列；已在排或在轉就忽略
    func transcribe(_ url: URL, engine: Transcriber.Engine? = nil) {
        if let s = status[url], !isFailed(s) { return }
        status[url] = .queued
        let engine = engine ?? .current
        Transcriber.queue.async {
            let started = Date()
            Log.write("transcribe start: \(url.lastPathComponent) (\(Int(Self.duration(url)))s, \(engine))")
            // 輪到了就算在轉：解碼、VAD、載入模型要一陣子才有第一個進度，不然長的檔案會一直顯示排隊中
            DispatchQueue.main.async { self.status[url] = .transcribing(0, remaining: nil) }
            // 速度從第一個進度開始算：前面解碼、找說話段落只做一次，算進去會把剩下的時間估太多
            nonisolated(unsafe) var first: (at: Date, p: Double)?
            let result = Result {
                try Transcriber.transcribe(url, engine: engine) { p in
                    DispatchQueue.main.async {
                        let now = Date()
                        let f = first ?? (now, p)
                        first = f
                        let elapsed = now.timeIntervalSince(f.at)
                        let remaining = elapsed >= 10 && p - f.p >= 0.02 ? elapsed * (1 - p) / (p - f.p) : nil
                        self.status[url] = .transcribing(p, remaining: remaining)
                    }
                }
            }
            switch result {
            case .success: Log.write("transcribe done: \(url.lastPathComponent) in \(Int(Date().timeIntervalSince(started)))s")
            case .failure(let e): Log.write("transcribe failed: \(url.lastPathComponent) after \(Int(Date().timeIntervalSince(started)))s — \(e)")
            }
            DispatchQueue.main.async {
                switch result {
                case .success:
                    self.status[url] = nil
                    self.revision += 1
                case .failure(let e):
                    self.status[url] = .failed("\(e)")
                    // 額度用完：時間到了自動接著轉（轉好的段落已經存著）
                    if let limited = e as? CloudTranscriber.RateLimited {
                        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, limited.resumeAt.timeIntervalSinceNow)) {
                            if let s = self.status[url], self.isFailed(s) { self.transcribe(url, engine: engine) }
                        }
                    }
                }
                self.onTranscribed?(url, result)
            }
        }
    }

    private func isFailed(_ s: Status) -> Bool {
        if case .failed = s { return true }
        return false
    }

    /// 根目錄的音檔連同同名的 srt、txt、逐字稿搬進新資料夾
    nonisolated private static func adopt(_ audio: URL, into root: URL) {
        guard let dest = try? Recorder.newURL(in: root, name: audio.deletingPathExtension().lastPathComponent)
            .deletingPathExtension().appendingPathExtension(audio.pathExtension) else { return }
        for (from, to) in zip(related(audio), related(dest)) where FileManager.default.fileExists(atPath: from.path) {
            try? FileManager.default.moveItem(at: from, to: to)
        }
    }

    /// 複製進錄音資料夾（自己一個資料夾）後轉逐字稿；mp4、mov 照原檔留著，其他 AVFoundation 能讀的格式抽出聲音轉成 m4a。
    /// moving：來源是暫存檔（網址下載的），搬過去或轉完就刪
    func importFiles(_ urls: [URL], moving: Bool = false) {
        let root = folder
        for src in urls {
            DispatchQueue.global().async {
                let ext = src.pathExtension.lowercased()
                let playable = Self.audioTypes.contains(ext)
                do {
                    let dest = try Recorder.newURL(in: root, name: src.deletingPathExtension().lastPathComponent)
                        .deletingPathExtension().appendingPathExtension(playable ? ext : "m4a")
                    if playable && moving {
                        try FileManager.default.moveItem(at: src, to: dest)
                    } else if playable {
                        try FileManager.default.copyItem(at: src, to: dest)
                    } else {
                        try Media.convertToM4A(src, to: dest)
                        if moving { try? FileManager.default.removeItem(at: src) }
                    }
                    DispatchQueue.main.async {
                        self.reload()
                        self.transcribe(dest)
                    }
                } catch {
                    Log.write("import failed: \(src.lastPathComponent) — \(error)")
                    DispatchQueue.main.async { self.onTranscribed?(src, .failure(error)) }
                }
            }
        }
    }

    /// 改名：資料夾和裡面的音檔、逐字稿、srt、txt 一起改。回傳新的音檔位置
    @discardableResult
    func rename(_ r: Recording, to title: String) throws -> URL {
        try rename(audio: r.url, to: title)
    }

    @discardableResult
    func rename(audio: URL, to title: String) throws -> URL {
        let title = title.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let oldFolder = audio.deletingLastPathComponent()
        let newFolder = oldFolder.deletingLastPathComponent().appendingPathComponent(title)
        guard !title.isEmpty, newFolder.lastPathComponent != oldFolder.lastPathComponent else { return audio }
        let fm = FileManager.default
        guard !fm.fileExists(atPath: newFolder.path) else { throw LibraryError.nameTaken(title) }
        try fm.moveItem(at: oldFolder, to: newFolder)
        let moved = newFolder.appendingPathComponent(audio.lastPathComponent)
        let dest = newFolder.appendingPathComponent(title).appendingPathExtension(audio.pathExtension)
        for (from, to) in zip(Self.related(moved), Self.related(dest)) where fm.fileExists(atPath: from.path) {
            try fm.moveItem(at: from, to: to)
        }
        if let s = status.removeValue(forKey: audio) { status[dest] = s }
        reload()
        return dest
    }

    /// 搬進分類資料夾；group nil＝搬回根目錄。回傳新的音檔位置
    @discardableResult
    func move(_ r: Recording, to group: String?) throws -> URL {
        guard group != r.group else { return r.url }
        let parent = group.map { folder.appendingPathComponent($0) } ?? folder
        let newFolder = parent.appendingPathComponent(r.title)
        guard !FileManager.default.fileExists(atPath: newFolder.path) else { throw LibraryError.nameTaken(r.name) }
        try FileManager.default.moveItem(at: r.folder, to: newFolder)
        let dest = newFolder.appendingPathComponent(r.url.lastPathComponent)
        if let s = status.removeValue(forKey: r.url) { status[dest] = s }
        reload()
        return dest
    }

    /// 開新的分類資料夾；同名就加編號。回傳實際的名稱
    @discardableResult
    func createGroup(_ name: String) throws -> String {
        let name = Self.clean(name)
        var candidate = name.isEmpty ? L("新資料夾", "New Folder") : name
        let base = candidate
        var n = 2
        while FileManager.default.fileExists(atPath: folder.appendingPathComponent(candidate).path) {
            candidate = "\(base) \(n)"
            n += 1
        }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(candidate), withIntermediateDirectories: false)
        reload()
        return candidate
    }

    /// 回傳新的名稱（沒改就是原本的）
    @discardableResult
    func renameGroup(_ group: String, to name: String) throws -> String {
        let name = Self.clean(name)
        guard !name.isEmpty, name != group else { return group }
        let dest = folder.appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: dest.path) else { throw LibraryError.nameTaken(name) }
        let inside = recordings.filter { $0.group == group }
        try FileManager.default.moveItem(at: folder.appendingPathComponent(group), to: dest)
        for r in inside {
            if let s = status.removeValue(forKey: r.url) {
                status[dest.appendingPathComponent(r.title).appendingPathComponent(r.url.lastPathComponent)] = s
            }
        }
        reload()
        return name
    }

    /// 分類資料夾連同裡面的錄音丟到垃圾桶
    func deleteGroup(_ group: String) throws {
        let inside = recordings.filter { $0.group == group }
        try FileManager.default.trashItem(at: folder.appendingPathComponent(group), resultingItemURL: nil)
        for r in inside { status[r.url] = nil }
        reload()
    }

    /// 檔名不能有 / 和 :
    private static func clean(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }

    /// 整個資料夾丟到垃圾桶
    func delete(_ r: Recording) throws {
        try FileManager.default.trashItem(at: r.folder, resultingItemURL: nil)
        status[r.url] = nil
        reload()
    }

    /// 音檔、逐字稿 json、srt、txt
    nonisolated static func related(_ audio: URL) -> [URL] {
        let base = audio.deletingPathExtension()
        return [audio, Transcript.sidecar(for: audio), base.appendingPathExtension("srt"), base.appendingPathExtension("txt")]
    }

}

enum LibraryError: Error, CustomStringConvertible {
    case nameTaken(String)
    var description: String {
        switch self {
        case .nameTaken(let n): return L("那裡已經有叫「\(n)」的錄音或資料夾", "A recording or folder named “\(n)” already exists there")
        }
    }
}
