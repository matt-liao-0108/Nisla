import SwiftUI
import AppKit

enum CompactActivityKind { case idle, codex, music }

struct CompactActivity {
    let kind: CompactActivityKind
    var title = "Nisla"
    var track: MusicTrack?
    var running = false
    var waiting = false
    var completed = false
    var count = 0
    var cursor = false

    static func resolve(selectedTab: Int, codexVisible: Bool, running: Int, waiting: Int,
                        completed: Bool, codexTitle: String, musicVisible: Bool, track: MusicTrack?, priority: String = "automatic") -> Self {
        let hasAgent = codexVisible && (running > 0 || waiting > 0 || completed)
        let song = musicVisible ? track : nil
        // Preference applies only to simultaneous activities; an unavailable
        // source never hides the other. Automatic preserves selected-tab behavior.
        let preferMusic = priority == "music" || (priority != "agent" && selectedTab == 3)
        if let song, (hasAgent && preferMusic && (song.playing || priority == "automatic")) || (!hasAgent && song.playing) {
            return Self(kind: .music, title: song.title, track: song, running: song.playing)
        }
        if hasAgent {
            return Self(kind: .codex, title: codexTitle, running: running > 0, waiting: waiting > 0,
                        completed: completed, count: max(running, waiting))
        }
        if let song { return Self(kind: .music, title: song.title, track: song, running: song.playing) }
        return Self(kind: .idle)
    }

    var tab: Int? { switch kind { case .idle: nil; case .codex: 1; case .music: 3 } }
}

struct CompactActivityLabel: View {
    @ObservedObject private var localization = AppLocalization.shared
    let activity: CompactActivity
    let remoteArtwork: Bool
    var showTitle = true
    var body: some View {
        HStack(spacing: 6) {
            Group {
                if activity.kind == .codex {
                    if activity.cursor { CursorApplicationIcon() } else { CodexApplicationIcon() }
                }
                else if let track = activity.track { MusicArtwork(track: track, remoteArtwork: remoteArtwork) }
                else { Image(systemName: "tray").font(.system(size: 14)).foregroundStyle(.white) }
            }.frame(width: 23, height: 23).clipShape(RoundedRectangle(cornerRadius: 5))
            if showTitle { Text(activity.title).font(.system(size: 11, weight: .medium))
                .lineLimit(1).truncationMode(.tail).foregroundStyle(.white.opacity(0.95))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CompactActivityIndicator: View {
    @ObservedObject private var localization = AppLocalization.shared
    let activity: CompactActivity
    let tint: Color
    var showCount = true
    var body: some View {
        HStack(spacing: 5) {
            if activity.waiting {
                Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
            } else if activity.running || activity.kind == .music {
                LiveActivityBars(playing: activity.running, tint: activity.kind == .music ? .white.opacity(0.65) : tint)
            } else if activity.completed {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(tint)
            }
            if activity.kind == .codex && activity.count > 1 && showCount {
                Text("\(activity.count)").font(.system(size: 10, weight: .medium, design: .rounded)).monospacedDigit().foregroundStyle(tint)
            }
        }.frame(minWidth: 24, minHeight: 23)
        .accessibilityLabel(activity.waiting ? L10n.text(activity.cursor ? "Cursor 等待回答" : "Codex 等待回答") : activity.kind == .codex ? L10n.text(activity.cursor ? "Cursor 活动状态" : "Codex 活动状态") : activity.running ? L10n.text("音乐正在播放") : L10n.text("音乐已暂停"))
    }
}

struct LiveActivityBars: View {
    @ObservedObject private var localization = AppLocalization.shared
    let playing: Bool
    var tint: Color = .white.opacity(0.65)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !playing || reduceMotion)) { context in
            HStack(spacing: 2) {
                ForEach(0..<5) { index in
                    Capsule().fill(tint).frame(width: 2.5, height: ActivityBarMotion.height(index: index,
                        time: context.date.timeIntervalSinceReferenceDate, playing: playing, reduceMotion: reduceMotion))
                }
            }.frame(width: 23, height: 18)
        }.accessibilityHidden(true)
    }
}

enum ActivityBarMotion {
    static func height(index: Int, time: Double, playing: Bool, reduceMotion: Bool) -> CGFloat {
        guard playing, !reduceMotion else { return 4 }
        return 4 + 11 * (0.5 + 0.5 * sin(time * 3.6 - Double(index) * 0.85))
    }
}

@MainActor enum CodexIconResolver {
    // The user-selected knot mark is NOT icon-codex-light.png (the blue terminal).
    // Read installed resources locally; do not redistribute another app's art.
    static func image(in applications: [URL], load: (URL) -> NSImage? = { NSImage(contentsOf: $0) }) -> NSImage? {
        for resource in ["icon-chatgpt.png", "icon-chatgpt.icns"] {
            for application in applications {
                if let image = load(application.appendingPathComponent("Contents/Resources/" + resource)) { return image }
            }
        }
        return nil
    }

    static func installedImage() -> NSImage? {
        let applicationFolders = FileManager.default.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask])
        let identifiers = ["com.openai.codex", "com.openai.chat"]
        let registered = identifiers.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
        let named = applicationFolders.flatMap { folder in ["ChatGPT.app", "Codex.app"].map { folder.appendingPathComponent($0) } }
        let applications = (registered + named).filter { url in
            Bundle(url: url)?.bundleIdentifier.map(identifiers.contains) == true
        }
        if let image = image(in: applications) { return image }
        // Older ChatGPT bundles may only declare their app icon in Info.plist.
        if let chat = applications.first(where: { Bundle(url: $0)?.bundleIdentifier == "com.openai.chat" }) {
            return NSWorkspace.shared.icon(forFile: chat.path)
        }
        return nil
    }
}

struct CodexApplicationIcon: View {
    @ObservedObject private var localization = AppLocalization.shared
    @MainActor private static let installedIcon = CodexIconResolver.installedImage()
    var body: some View {
        if let icon = Self.installedIcon {
            Image(nsImage: icon).resizable().scaledToFit()
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 5).fill(.white.opacity(0.10))
                Image(systemName: "sparkles").font(.system(size: 13)).foregroundStyle(.white)
            }.accessibilityLabel("Codex")
        }
    }
}

struct MusicArtwork: View {
    @ObservedObject private var localization = AppLocalization.shared
    let track: MusicTrack?
    let remoteArtwork: Bool
    var body: some View {
        if let data = track?.artwork, let image = NSImage(data: data) {
            Image(nsImage: image).resizable().scaledToFill()
        } else if remoteArtwork, let url = track?.artworkURL {
            AsyncImage(url: url) { image in image.resizable().scaledToFill() } placeholder: { placeholder }
        } else { placeholder }
    }
    private var placeholder: some View {
        ZStack {
            Color.white.opacity(0.09)
            Image(systemName: "music.note").resizable().scaledToFit().padding(7).foregroundStyle(.white.opacity(0.55))
        }
    }
}

struct CursorApplicationIcon: View {
    private static let installed: NSImage? = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.todesktop.230313mzl4w4u92").map { NSWorkspace.shared.icon(forFile: $0.path) }
    var body: some View {
        if let icon = Self.installed { Image(nsImage: icon).resizable().scaledToFit() }
        else { Image(systemName: "cursorarrow").resizable().scaledToFit().padding(4).foregroundStyle(.white) }
    }
}
