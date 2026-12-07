import CryptoKit
import Foundation

/// 用 whisper.cpp 轉文字、sherpa-onnx 分說話者，結果存成 Transcript（同時匯出 .srt、.txt）。
/// MeetRec 錄的檔案（metadata 有 tag）：左聲道（麥克風）＝我，右聲道（瀏覽器）＝對方，對方再分成幾個人。
/// 其他音檔：混成單聲道，分成說話者 A、B…；只有一個人就不標。
enum Transcriber {
    /// 一次只轉一個，自動轉和手動加的一起排隊
    static let queue = DispatchQueue(label: "transcriber")

    /// 輔助程式跟主程式放在一起（app 的 Contents/MacOS）
    static let helpers = Bundle.main.executableURL!.deletingLastPathComponent()
    static let whisper = helpers.appendingPathComponent("whisper-cli").path
    static let diarizer = helpers.appendingPathComponent("sherpa-diarize").path
    static let vad = helpers.appendingPathComponent("whisper-vad").path
    static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MeetRec").path
    static let vadModel = dir + "/ggml-silero-v5.1.2.bin"
    static let segmentationModel = dir + "/pyannote-segmentation-3-0.onnx"
    static let embeddingModel = dir + "/3dspeaker-campplus-zh-en.onnx"
    /// MeetRec 錄的檔案在 metadata 的 comment 留這個標記（Recorder.finalize 寫入）
    static let tag = "MeetRec L=mic R=browser"
    /// 分群門檻：越大越容易把不同片段當成同一個人
    static let clusterThreshold = "0.9"

    private typealias Line = (start: Double, end: Double, text: String)

    /// 聲音變文字用誰：本機的 Whisper 模型，或雲端服務。分說話者一律在本機
    enum Engine {
        case local(Models.Model)
        case cloud(TranscriptionService, model: String)

        static var current: Engine {
            Settings.cloudTranscription ? .cloud(Settings.transcriptionService, model: Settings.transcriptionModel) : .local(Models.current)
        }
    }

    /// engine：重新轉錄時可以指定這次用哪個，沒指定就照設定
    static func transcribe(_ audio: URL, engine: Engine = .current, progress: @escaping (Double) -> Void) throws -> Transcript {
        guard Models.support.allSatisfy(Models.installed) else { throw TranscribeError.modelsMissing }
        if case .local(let m) = engine, !Models.installed(m) { throw TranscribeError.modelsMissing }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 雲端轉錄被額度擋下時，做好的段落、說話段落、分說話者的結果先存在這裡，下次從斷點接著做
        let resume = resumeDir(audio, engine)
        var diarizing: [Pending] = []
        do {
            var t: Transcript
            let channels = try Media.decode16k(audio)
            let wav = { (name: String, pcm: [Float]) throws -> (wav: URL, pcm: [Float]) in
                let url = tmp.appendingPathComponent(name).appendingPathExtension("wav")
                try Media.writeWav(pcm, to: url)
                return (url, pcm)
            }
            // 標記可能跟著轉檔被複製到單聲道檔，所以也要確認是雙聲道
            let tagged = try Media.info(audio).comment == tag && channels.count == 2
            let mic = tagged ? try wav("mic", channels[0]) : nil
            let tab = tagged ? try wav("tab", channels[1]) : nil
            let tabDB = tab.map { levels($0.pcm) } ?? []
            // 瀏覽器聲道整場沒聲音＝只錄了麥克風（主動開始錄音），麥克風裡的人要靠分說話者
            if let mic, let tab, (tabDB.max() ?? -120) > -50 {
                let turns = diarizeInBackground(tab.wav, cache: resume)
                diarizing.append(turns)
                let micDB = levels(mic.pcm)
                let heard = try recognize(tab, engine: engine, cache: resume) { progress($0 * 0.6) }
                // 麥克風比瀏覽器小聲的句子是旁人或喇叭漏進麥克風的聲音，不是我。
                // 只跟瀏覽器有人說話的時間比：分頁放著音樂、影片之類沒人講話的聲音時，我的話不能被當成漏音丟掉
                let speechDB = spoken(tabDB, heard)
                let me = try recognize(mic, engine: engine, cache: resume) { progress(0.6 + $0 * 0.3) }
                    .filter { micLouder(micDB, speechDB, $0) }
                // 跟我說的話重複的：我的聲音被對方那邊的麥克風（例如同一間的同事）收進去又傳回來
                let others = heard.filter { o in !me.contains { echoes(o, of: $0) } }
                let who = label(others, turns: try turns.wait(), prefix: "them", single: L("對方", "Them"))
                t = Transcript(segments: me.map { .init(start: $0.start, end: $0.end, speaker: "me", text: $0.text) } + who.segments,
                               speakers: who.names.merging(["me": L("我", "Me")]) { a, _ in a })
            } else {
                let mono = try mic ?? wav("mono", channels.count == 2 ? zip(channels[0], channels[1]).map { ($0 + $1) / 2 } : channels[0])
                let turns = diarizeInBackground(mono.wav, cache: resume)
                diarizing.append(turns)
                let lines = try recognize(mono, engine: engine, cache: resume) { progress($0 * 0.9) }
                let who = label(lines, turns: try turns.wait(), prefix: "s", single: "")
                t = Transcript(segments: who.segments, speakers: who.names)
            }
            t.segments.sort { $0.start < $1.start }
            try t.save(for: audio)
            if let resume { try? FileManager.default.removeItem(at: resume) }
            progress(1)
            return t
        } catch {
            // 額度擋下：分說話者讓它在背景做完存起來，下次直接用；其他錯誤就停掉，不要白白佔著 CPU
            if !(error is CloudTranscriber.RateLimited) { diarizing.forEach { $0.cancel() } }
            throw error
        }
    }

    /// 語音輸入：一小段麥克風錄音轉成一段文字，不分說話者、不存檔
    static func dictate(_ audio: URL) throws -> String {
        let engine = Engine.current
        guard Models.support.allSatisfy(Models.installed) else { throw TranscribeError.modelsMissing }
        if case .local(let m) = engine, !Models.installed(m) { throw TranscribeError.modelsMissing }
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        let pcm = try Media.decode16k(audio)[0]
        try Media.writeWav(pcm, to: wav)
        // 英文句子之間要空格，中文不用
        return try recognize((wav, pcm), engine: engine, language: Settings.dictationLanguage) { _ in }.map(\.text).reduce("") { a, b in
            a.last?.isASCII == true && b.first?.isASCII == true ? a + " " + b : a + b
        }
    }

    private static func recognize(_ audio: (wav: URL, pcm: [Float]), engine: Engine, language: Settings.TranscriptLanguage = Settings.transcriptLanguage, cache: URL? = nil, progress: @escaping (Double) -> Void) throws -> [Line] {
        let model: Models.Model
        switch engine {
        case .cloud(let service, let id):
            return try CloudTranscriber.recognize(audio.pcm, wav: audio.wav, service: service, model: id, language: language,
                                                  cache: cache?.appendingPathComponent(audio.wav.deletingPathExtension().lastPathComponent), progress: progress)
        case .local(let m): model = m
        }
        let out = audio.wav.deletingPathExtension()
        let duration = Double(audio.pcm.count) / 16000
        // whisper 自己的進度一次跳 5%（一小時的檔案要 40 秒以上才動一次），所以也看每句印出來的結束時間
        // stdout、stderr 在不同執行緒進來
        let lock = NSLock()
        nonisolated(unsafe) var done = 0.0
        let report = { (p: Double) in
            lock.lock()
            defer { lock.unlock() }
            guard p > done else { return }
            done = p
            progress(min(p, 1))
        }
        // VAD 先剪掉沒人講話的段落，不然 whisper 會在靜音裡編出「(電話響起)」之類的字
        var args = ["-m", model.path, "-l", language.rawValue, "--vad", "-vm", vadModel, "-np", "-pp", "-oj", "-of", out.path]
        // 常用詞每一段都帶著，不然只有開頭 30 秒看得到
        if let prompt = Settings.vocabularyPrompt { args += ["--prompt", prompt, "--carry-initial-prompt"] }
        try run(whisper, args + [audio.wav.path], onStdout: { line in
            // 「[00:01:02.340 --> 00:01:04.560]  句子」
            guard line.hasPrefix("["), let r = line.range(of: "--> "), duration > 0 else { return }
            let parts = line[r.upperBound...].prefix(12).split(separator: ":").compactMap { Double($0) }
            if parts.count == 3 { report((parts[0] * 3600 + parts[1] * 60 + parts[2]) / duration) }
        }, onStderr: { line in
            if let r = line.range(of: "progress ="), let p = Double(line[r.upperBound...].trimmingCharacters(in: .whitespaces).dropLast()) {
                report(p / 100)
            }
        })
        let json = try JSONDecoder().decode(WhisperJSON.self, from: Data(contentsOf: out.appendingPathExtension("json")))
        return json.transcription.compactMap { s in
            // whisper 中文有時繁簡混著出，照設定統一（英文不受影響）
            let text = Settings.script.convert(s.text).trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? nil : (Double(s.offsets.from) / 1000, Double(s.offsets.to) / 1000, text)
        }
    }

    // MARK: 說話者

    private typealias Turn = (start: Double, end: Double, cluster: Int)

    private final class Pending {
        private let group = DispatchGroup()
        private var result: Result<[Turn], Error> = .success([])
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false
        init(_ work: @escaping (Pending) throws -> [Turn]) {
            group.enter()
            DispatchQueue.global().async { self.result = Result { try work(self) }; self.group.leave() }
        }
        /// 轉錄失敗時停掉還在跑的 sherpa-diarize
        func cancel() {
            lock.lock()
            cancelled = true
            let p = process
            lock.unlock()
            p?.terminate()
        }
        func started(_ p: Process) {
            lock.lock()
            process = p
            let stop = cancelled
            lock.unlock()
            if stop { p.terminate() }
        }
        func wait() throws -> [Turn] {
            group.wait()
            return try result.get()
        }
    }

    /// sherpa-onnx 跑 CPU、whisper 跑 GPU，兩個同時跑
    private static func diarizeInBackground(_ wav: URL, cache: URL?) -> Pending {
        let saved = cache?.appendingPathComponent("turns-\(wav.deletingPathExtension().lastPathComponent).json")
        return Pending { pending in
            if let saved, let data = try? Data(contentsOf: saved), let rows = try? JSONDecoder().decode([[Double]].self, from: data) {
                return rows.map { ($0[0], $0[1], Int($0[2])) }
            }
            let out = try run(diarizer, ["--segmentation.pyannote-model=\(segmentationModel)", "--embedding.model=\(embeddingModel)",
                                         "--segmentation.num-threads=4", "--embedding.num-threads=4",
                                         "--clustering.cluster-threshold=\(clusterThreshold)", wav.path], started: pending.started)
            // 每行「0.318 -- 6.865 speaker_00」
            let turns: [Turn] = out.split(separator: "\n").compactMap { line in
                let f = line.split(separator: " ")
                guard f.count == 4, let s = Double(f[0]), let e = Double(f[2]), f[3].hasPrefix("speaker_"), let c = Int(f[3].dropFirst(8)) else { return nil }
                return (s, e, c)
            }
            if let saved {
                try? FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? JSONEncoder().encode(turns.map { [$0.start, $0.end, Double($0.cluster)] }).write(to: saved)
            }
            return turns
        }
    }

    /// 同一個檔案、同樣的服務和設定才接著用之前存的結果
    private static func resumeDir(_ audio: URL, _ engine: Engine) -> URL? {
        guard case .cloud(let service, let model) = engine else { return nil }
        let size = (try? audio.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let key = [audio.path, "\(size)", service.rawValue, model, Settings.transcriptLanguage.rawValue, Settings.vocabularyPrompt ?? "", clusterThreshold].joined(separator: "|")
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return URL(fileURLWithPath: dir).appendingPathComponent("resume/" + hash)
    }

    /// 好記又不會跟真名搞混的暫時名字，使用者在逐字稿裡改成真名
    private static var placeholderNames: [String] {
        Settings.english
            ? ["Otter", "Shiba", "Capybara", "Penguin", "Fox", "Owl", "Panda", "Koala", "Hedgehog", "Dolphin",
               "Squirrel", "Raccoon", "Alpaca", "Parrot", "Whale", "Bunny", "Fawn", "Hippo", "Giraffe", "Sloth"]
            : ["海獺", "柴犬", "水豚", "企鵝", "狐狸", "貓頭鷹", "熊貓", "無尾熊", "刺蝟", "海豚",
               "松鼠", "浣熊", "羊駝", "鸚鵡", "鯨魚", "兔子", "小鹿", "河馬", "長頸鹿", "樹懶"]
    }

    /// 每句話分給重疊最多的說話者；講話總長太短的群（多半是分錯的碎片）併進前後的人。
    /// 只剩一個人就叫 single，否則每人隨機一個動物名字
    private static func label(_ lines: [Line], turns: [Turn], prefix: String, single: String)
        -> (segments: [Transcript.Segment], names: [String: String]) {
        guard !lines.isEmpty else { return ([], [:]) }
        var cluster = lines.map { l -> Int in
            let overlap = Dictionary(turns.map { ($0.cluster, max(0, min($0.end, l.end) - max($0.start, l.start))) }, uniquingKeysWith: +)
            if let best = overlap.max(by: { $0.value < $1.value }), best.value > 0 { return best.key }
            return turns.min(by: { distance($0, l) < distance($1, l) })?.cluster ?? 0
        }
        let total = lines.reduce(0) { $0 + $1.end - $1.start }
        var talk: [Int: Double] = [:]
        for (l, c) in zip(lines, cluster) { talk[c, default: 0] += l.end - l.start }
        let minor = Set(talk.filter { $0.value < max(10, total * 0.03) }.keys)
        if minor.count < talk.count {
            for i in cluster.indices where minor.contains(cluster[i]) {
                let before = cluster[..<i].last { !minor.contains($0) }
                let after = cluster[(i + 1)...].first { !minor.contains($0) }
                cluster[i] = before ?? after!
            }
        }
        var order: [Int] = []
        for c in cluster where !order.contains(c) { order.append(c) }
        let key = { (c: Int) in "\(prefix)\(order.firstIndex(of: c)! + 1)" }
        var names: [String: String] = [:]
        let pool = placeholderNames.shuffled()
        for (i, c) in order.enumerated() {
            names[key(c)] = order.count == 1 ? single : i < pool.count ? pool[i] : L("說話者 \(i + 1)", "Speaker \(i + 1)")
        }
        let segments = zip(lines, cluster).map { l, c in Transcript.Segment(start: l.start, end: l.end, speaker: key(c), text: l.text) }
        return (segments, names)
    }

    private static func distance(_ t: Turn, _ l: Line) -> Double {
        max(t.start - l.end, l.start - t.end, 0)
    }

    // MARK: 音量與回音

    /// 每 0.1 秒的 dB
    private static func levels(_ pcm: [Float]) -> [Double] {
        stride(from: 0, to: pcm.count, by: 1600).map { i in
            let frame = pcm[i..<min(i + 1600, pcm.count)]
            let e = frame.reduce(0) { $0 + Double($1 * $1) } / Double(frame.count)
            return 10 * log10(e + 1e-12)
        }
    }

    /// 只留瀏覽器聲道轉出句子的時間（前後各 0.5 秒）的音量，其他時間當作沒聲音
    private static func spoken(_ db: [Double], _ lines: [Line]) -> [Double] {
        var out = [Double](repeating: -120, count: db.count)
        for l in lines {
            let a = max(0, Int((l.start - 0.5) * 10)), b = min(db.count, Int((l.end + 0.5) * 10))
            if a < b { out.replaceSubrange(a..<b, with: db[a..<b]) }
        }
        return out
    }

    /// 只比一句裡麥克風最大聲的那一半時間：whisper（英文尤其常見）會把我前後兩句接成一句、中間跨過對方講話，
    /// 那段麥克風沒聲音、瀏覽器有聲音，整句平均會把我的話判成漏音
    private static func micLouder(_ mic: [Double], _ tab: [Double], _ l: Line) -> Bool {
        let a = min(Int(l.start * 10), mic.count - 1), b = min(max(a + 1, Int(l.end * 10)), mic.count)
        guard a >= 0, a < b else { return false }
        let loudest = (a..<b).sorted { mic[$0] > mic[$1] }.prefix(max(1, (b - a) / 2))
        return loudest.reduce(0) { $0 + mic[$1] - tab[min($1, tab.count - 1)] } > 0
    }

    /// 6 秒內、內容有六成以上一樣（最長共同子序列）就算回音；太短的（「對」「嗯」「yeah okay」）不判斷。
    /// 時間放寬到 6 秒：whisper 合併句子時起點會差好幾秒
    private static func echoes(_ a: Line, of b: Line) -> Bool {
        guard abs(a.start - b.start) <= 6 else { return false }
        let x = tokens(a.text), y = tokens(b.text)
        guard min(x.count, y.count) >= 4 else { return false }
        var dp = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            var prev = 0
            for j in 1...y.count {
                let tmp = dp[j]
                dp[j] = x[i - 1] == y[j - 1] ? prev + 1 : max(dp[j], dp[j - 1])
                prev = tmp
            }
        }
        return Double(dp[y.count]) >= 0.6 * Double(min(x.count, y.count))
    }

    /// 比對單位：中文一個字一個，英文一個詞一個（用字母比，兩句不相干的英文也會有六成字母對得上）
    private static func tokens(_ text: String) -> [String] {
        var out: [String] = [], word = ""
        for c in text.lowercased() {
            if c.isASCII && (c.isLetter || c.isNumber) {
                word.append(c)
                continue
            }
            if !word.isEmpty { out.append(word); word = "" }
            if c.isLetter || c.isNumber { out.append(String(c)) }
        }
        if !word.isEmpty { out.append(word) }
        return out
    }
}

/// 跑外部指令，回傳 stdout；stderr 一行一行交給 onStderr。給了 onStdout 就改成 stdout 一行一行交給它，回傳空字串
@discardableResult
/// started：拿到 Process，要中途停掉時用
func run(_ tool: String, _ args: [String], onStdout: ((String) -> Void)? = nil, onStderr: ((String) -> Void)? = nil, started: ((Process) -> Void)? = nil) throws -> String {
    let p = Process()
    let out = Pipe(), err = Pipe()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    p.standardOutput = out
    p.standardError = err
    var pending = ""
    // 失敗時把最後幾行 stderr 寫進 log
    var tail: [String] = []
    err.fileHandleForReading.readabilityHandler = { h in
        pending += String(decoding: h.availableData, as: UTF8.self)
        while let r = pending.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
            let line = String(pending[..<r])
            if !line.isEmpty { tail = Array((tail + [line]).suffix(15)) }
            onStderr?(line)
            pending = String(pending[pending.index(after: r)...])
        }
    }
    if let onStdout {
        var line = ""
        out.fileHandleForReading.readabilityHandler = { h in
            line += String(decoding: h.availableData, as: UTF8.self)
            while let r = line.firstIndex(of: "\n") {
                onStdout(String(line[..<r]))
                line = String(line[line.index(after: r)...])
            }
        }
    }
    try p.run()
    started?(p)
    let data = onStdout == nil ? out.fileHandleForReading.readDataToEndOfFile() : Data()
    p.waitUntilExit()
    out.fileHandleForReading.readabilityHandler = nil
    err.fileHandleForReading.readabilityHandler = nil
    if p.terminationStatus != 0 {
        let name = (tool as NSString).lastPathComponent
        // 被我們自己停掉的（SIGTERM）不算出錯
        if !(p.terminationReason == .uncaughtSignal && p.terminationStatus == SIGTERM) {
            Log.write("\(name) exited \(p.terminationStatus) (\(p.terminationReason == .uncaughtSignal ? "signal" : "exit"))\n  " + tail.joined(separator: "\n  "))
        }
        throw TranscribeError.tool(name, p.terminationStatus)
    }
    return String(decoding: data, as: UTF8.self)
}

enum TranscribeError: Error, CustomStringConvertible {
    case tool(String, Int32)
    case modelsMissing
    var description: String {
        switch self {
        case .tool(let tool, let status): return L("\(tool) 失敗（\(status)）", "\(tool) failed (\(status))")
        case .modelsMissing: return L("還沒下載轉逐字稿的模型，請到設定下載", "The transcription models aren't downloaded yet. Download them in Settings.")
        }
    }
}

private struct WhisperJSON: Decodable {
    struct Segment: Decodable {
        struct Offsets: Decodable { let from, to: Int }
        let offsets: Offsets
        let text: String
    }
    let transcription: [Segment]
}
