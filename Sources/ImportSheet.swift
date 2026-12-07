import AppKit
import AVKit
import SwiftUI

/// 匯入：拖檔案、選檔案，或貼 YouTube／Bilibili／X／Podcast 等網址
struct ImportSheet: View {
    let chooseFiles: () -> Void
    /// 回傳有沒有收（只收聲音和影片）
    let dropFiles: ([URL]) -> Bool
    let importLink: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var dropping = false
    @State private var preview: PreviewState?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("匯入", "Import")).font(.title2.weight(.semibold))
                Text(L("匯入後會自動轉逐字稿", "Everything you import is transcribed automatically")).foregroundStyle(.secondary)
            }
            dropZone
            HStack(spacing: 10) {
                VStack { Divider() }
                Text(L("或從網址", "or from a link")).font(.callout).foregroundStyle(.secondary)
                VStack { Divider() }
            }
            linkField
            HStack {
                Spacer()
                Button(L("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("下載並匯入", "Download & Import")) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!valid)
            }
        }
        .padding(24)
        .frame(width: 480)
        .onAppear {
            // 剪貼簿裡剛好是網址就先填好
            if let s = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), s.hasPrefix("http"), !s.contains(" ") { link = s }
        }
        // 網址一變就抓預覽；打字中等一下再抓
        .task(id: url) {
            preview = nil
            guard let url else { return }
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            preview = .loading
            let result = await Task.detached { try? Online.preview(url) }.value
            guard !Task.isCancelled else { return }
            preview = result.map(PreviewState.ready) ?? .failed
        }
    }

    private var dropZone: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform.badge.plus")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(dropping ? Color.accentColor : .secondary)
            Text(L("把音檔或影片拖到這裡", "Drop audio or video files here")).font(.headline)
            Button(L("選擇檔案…", "Choose Files…")) {
                dismiss()
                // 等 sheet 收起來再開檔案面板
                DispatchQueue.main.async(execute: chooseFiles)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .background(RoundedRectangle(cornerRadius: 12).fill(dropping ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(dropping ? Color.accentColor : Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
        .dropDestination(for: URL.self) { urls, _ in
            guard dropFiles(urls) else { return false }
            dismiss()
            return true
        } isTargeted: { dropping = $0 }
        .animation(.easeOut(duration: 0.15), value: dropping)
    }

    private var linkField: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "link").foregroundStyle(.secondary)
                TextField(L("貼上網址", "Paste a link"), text: $link)
                    .textFieldStyle(.plain)
                    .onSubmit(submit)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.3)))
            if let preview { PreviewCard(state: preview).id(url) }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 4), alignment: .leading, spacing: 8) {
                ForEach(LinkSource.allCases, id: \.self) { s in
                    // 認出是哪個平台就只亮那個
                    SourceBadge(source: s).opacity(detected == nil || detected == s ? 1 : 0.3)
                }
            }
            .animation(.easeOut(duration: 0.15), value: detected)
            Text(L("其他影音網站的網址也可以試試。Spotify 的音檔有版權保護，會改從 Apple Podcasts 下載同一集；Spotify 獨家節目沒辦法匯入。",
                   "Links from other video and audio sites often work, too. Spotify audio is copy-protected, so the same episode is downloaded from Apple Podcasts instead. Spotify exclusives can’t be imported."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var url: URL? {
        let s = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: s), u.scheme?.hasPrefix("http") == true, u.host != nil else { return nil }
        return u
    }

    private var valid: Bool { url != nil }
    private var detected: LinkSource? { url.flatMap(LinkSource.init) }

    private func submit() {
        guard valid else { return }
        importLink(link)
        dismiss()
    }
}

private enum PreviewState {
    case loading, ready(LinkPreview), failed
}

/// 網址的預覽：縮圖上按播放，影片就在這裡播，只有聲音的在下面出現播放列
private struct PreviewCard: View {
    let state: PreviewState
    @State private var player: AVPlayer?
    @State private var starting = false
    @State private var playFailed = false
    @State private var pulse = false

    var body: some View {
        switch state {
        case .loading:
            // 載入中：灰色骨架慢慢明暗，不轉圈
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 8).frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 8) {
                    RoundedRectangle(cornerRadius: 4).frame(width: 260, height: 12)
                    RoundedRectangle(cornerRadius: 4).frame(width: 140, height: 10)
                }
            }
            .foregroundStyle(Color.primary.opacity(pulse ? 0.12 : 0.05))
            .animation(.easeInOut(duration: 0.8).repeatForever(), value: pulse)
            .onAppear { pulse = true }
            .help(L("正在讀取預覽", "Loading preview"))
        case .failed:
            Text(L("沒辦法預覽這個網址，還是可以試著下載", "No preview for this link, but importing may still work"))
                .font(.caption)
                .foregroundStyle(.secondary)
        case .ready(let p):
            VStack(alignment: .leading, spacing: 10) {
                if p.hasVideo {
                    ZStack {
                        if let player { PreviewPlayer(player: player, inline: false) } else { poster(p) }
                    }
                    .frame(maxWidth: .infinity)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    info(p)
                } else {
                    HStack(spacing: 12) {
                        poster(p).frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 8))
                        info(p)
                    }
                    if let player { PreviewPlayer(player: player, inline: true).frame(height: 40) }
                }
            }
            .onDisappear { player?.pause() }
        }
    }

    private func info(_ p: LinkPreview) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(p.title).font(.headline).lineLimit(2)
            Text([p.uploader, p.duration.map(Transcript.clock)].compactMap { $0 }.joined(separator: " · "))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func poster(_ p: LinkPreview) -> some View {
        ZStack {
            Rectangle().fill(Color.primary.opacity(0.06))
            AsyncImage(url: p.thumbnail) { $0.resizable().scaledToFill() } placeholder: { EmptyView() }
            if !p.streams.isEmpty && player == nil {
                Button { play(p) } label: {
                    Image(systemName: playFailed ? "exclamationmark.triangle.fill" : "play.fill")
                        .font(.system(size: p.hasVideo ? 20 : 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: p.hasVideo ? 52 : 32, height: p.hasVideo ? 52 : 32)
                        .background(Circle().fill(.black.opacity(0.55)))
                        .opacity(starting ? 0.5 : 1)
                }
                .buttonStyle(.plain)
                .disabled(starting || playFailed)
                .help(playFailed ? L("這個網址沒辦法在這裡播放", "This link can’t be played here") : L("播放預覽", "Play preview"))
                .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
            }
        }
        .clipped()
    }

    private func play(_ p: LinkPreview) {
        starting = true
        Task {
            if let item = try? await p.playerItem() {
                let player = AVPlayer(playerItem: item)
                self.player = player
                player.play()
            } else {
                playFailed = true
            }
            starting = false
        }
    }
}

extension LinkPreview {
    /// 一條直接播；畫面、聲音分開的兩條合成一個 composition 一起播
    @MainActor
    func playerItem() async throws -> AVPlayerItem {
        let assets = streams.map { AVURLAsset(url: $0, options: ["AVURLAssetHTTPHeaderFieldsKey": headers]) }
        guard assets.count == 2 else { return AVPlayerItem(asset: assets[0]) }
        let video = try await assets[0].loadTracks(withMediaType: .video), audio = try await assets[1].loadTracks(withMediaType: .audio)
        let length = min(try await assets[0].load(.duration), try await assets[1].load(.duration))
        let composition = AVMutableComposition()
        for track in video.prefix(1) + audio.prefix(1) {
            try composition.addMutableTrack(withMediaType: track.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)?
                .insertTimeRange(CMTimeRange(start: .zero, duration: length), of: track, at: .zero)
        }
        return AVPlayerItem(asset: composition)
    }
}

private struct PreviewPlayer: NSViewRepresentable {
    let player: AVPlayer
    let inline: Bool

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = inline ? .inline : .floating
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player?.pause() }
}

/// 實際用 yt-dlp 抓過、AVFoundation 讀得了的平台。Vimeo、Instagram、抖音要登入，TED、Niconico 抓不到，不列
enum LinkSource: CaseIterable {
    case youtube, bilibili, x, tiktok, applepodcasts, spotify, soundcloud, facebook, twitch, dailymotion

    /// 工具列放不下全部，只放這幾個
    static let toolbar: [LinkSource] = [.youtube, .bilibili, .x, .applepodcasts, .spotify]

    init?(_ url: URL) {
        let host = url.host?.lowercased() ?? ""
        func on(_ domains: String...) -> Bool { domains.contains { host == $0 || host.hasSuffix("." + $0) } }
        if on("youtube.com", "youtu.be") { self = .youtube }
        else if on("bilibili.com", "b23.tv") { self = .bilibili }
        else if on("x.com", "twitter.com") { self = .x }
        else if on("tiktok.com") { self = .tiktok }
        else if host == "podcasts.apple.com" { self = .applepodcasts }
        else if on("spotify.com") { self = .spotify }
        else if on("soundcloud.com") { self = .soundcloud }
        else if on("facebook.com", "fb.watch") { self = .facebook }
        else if on("twitch.tv") { self = .twitch }
        else if on("dailymotion.com", "dai.ly") { self = .dailymotion }
        else { return nil }
    }

    var name: String {
        switch self {
        case .youtube: "YouTube"
        case .bilibili: "Bilibili"
        case .x: "X"
        case .tiktok: "TikTok"
        case .applepodcasts: "Podcasts"
        case .spotify: "Spotify"
        case .soundcloud: "SoundCloud"
        case .facebook: "Facebook"
        case .twitch: "Twitch"
        case .dailymotion: "Dailymotion"
        }
    }

    /// X、TikTok、Dailymotion 的 logo 是黑色，用 primary 才跟得上深色模式
    var color: Color {
        switch self {
        case .youtube: Color(red: 1, green: 0, blue: 0)
        case .bilibili: Color(red: 0, green: 0.63, blue: 0.84)
        case .applepodcasts: Color(red: 0.6, green: 0.2, blue: 0.8)
        case .spotify: Color(red: 0.12, green: 0.84, blue: 0.38)
        case .soundcloud: Color(red: 1, green: 0.33, blue: 0)
        case .facebook: Color(red: 0.03, green: 0.4, blue: 1)
        case .twitch: Color(red: 0.57, green: 0.27, blue: 1)
        case .x, .tiktok, .dailymotion: .primary
        }
    }

    var mark: some View { LogoMark(name: "\(self)", color: color, size: 16) }
}

/// Resources/icons 裡的品牌 logo。YouTube 的三角形、Podcast 的圖案是鏤空的，底下墊白色才像原本的 logo
struct LogoMark: View {
    let name: String
    let color: Color
    let size: CGFloat

    var body: some View {
        Image(nsImage: NSImage(contentsOf: Bundle.main.resourceURL!.appendingPathComponent("icons/\(name).svg")) ?? NSImage())
            .resizable()
            .renderingMode(.template)
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background {
                switch name {
                case "youtube": Rectangle().fill(.white).frame(width: size * 0.45, height: size * 0.4)
                case "applepodcasts": RoundedRectangle(cornerRadius: size * 0.2).fill(.white).padding(size * 0.1)
                default: EmptyView()
                }
            }
    }
}

private struct SourceBadge: View {
    let source: LinkSource

    var body: some View {
        HStack(spacing: 6) {
            source.mark
            Text(source.name).font(.callout)
        }
    }
}
