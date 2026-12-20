import AVKit
import SwiftUI

@main
struct SnoopStreamApp: App {
    @StateObject private var manager = DownloadManager()

    var body: some Scene {
        WindowGroup {
            TabView {
                BrowseView()
                    .tabItem { Label("Browse", systemImage: "globe") }
                DownloadsView()
                    .tabItem { Label("Downloads", systemImage: "arrow.down.circle") }
            }
            .environmentObject(manager)
        }
    }
}

struct PlayItem: Identifiable {
    let url: URL
    var id: String { url.path }
}

struct DownloadsView: View {
    @EnvironmentObject private var manager: DownloadManager
    @State private var showAdd = false
    @State private var linkText = ""
    @State private var target: InspectTarget?
    @State private var playing: PlayItem?

    var body: some View {
        NavigationStack {
            List {
                if !manager.jobs.isEmpty {
                    Section("Downloading") {
                        ForEach(manager.jobs) { job in
                            JobRow(job: job)
                                .swipeActions {
                                    Button(role: .destructive) { manager.remove(job) } label: { Label("Remove", systemImage: "trash") }
                                }
                        }
                    }
                }
                Section("Saved") {
                    if manager.files.isEmpty {
                        Text("Nothing yet. Open a page in Browse; when it plays a stream, tap \"streams found\". Or paste a .m3u8 / .mpd link with +.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(manager.files, id: \.self) { url in
                        FileRow(url: url)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if url.pathExtension.lowercased() != "bin" {
                                    playing = PlayItem(url: url)
                                }
                            }
                            .swipeActions {
                                Button(role: .destructive) { manager.delete(url) } label: { Label("Delete", systemImage: "trash") }
                                ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }.tint(.blue)
                            }
                    }
                }
                Section {
                    Text("Experimental .bin files contain opaque captured media bytes. They are diagnostic data, not decrypted or necessarily playable. Only capture streams you are authorised to access and retain.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Downloads")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { linkText = UIPasteboard.general.string ?? ""; showAdd = true } label: { Image(systemName: "plus") }
                }
            }
            .refreshable { manager.refreshFiles() }
            .onAppear { manager.refreshFiles() }
            .alert("Stream link", isPresented: $showAdd) {
                TextField(".m3u8 or .mpd address", text: $linkText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Cancel", role: .cancel) {}
                Button("Open") {
                    if let u = URL(string: linkText.trimmingCharacters(in: .whitespacesAndNewlines)), u.scheme?.hasPrefix("http") == true {
                        target = InspectTarget(url: u, ctx: RequestContext(), title: "")
                    }
                }
            }
            .sheet(item: $target) { t in InspectView(url: t.url, ctx: t.ctx, suggestedTitle: t.title).environmentObject(manager) }
            .fullScreenCover(item: $playing) { item in PlayerView(url: item.url) }
        }
    }
}

struct JobRow: View {
    @EnvironmentObject private var manager: DownloadManager
    @ObservedObject var job: StreamJob

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(job.title).font(.subheadline.bold()).lineLimit(2)
                Text(job.summary).font(.caption2).foregroundStyle(.secondary)
                switch job.state {
                case .queued:
                    Text("Waiting…").font(.caption).foregroundStyle(.secondary)
                case .downloading, .muxing:
                    ProgressView(value: job.progress)
                    Text(job.state == .muxing ? "Making MP4… \(Int(job.progress * 100))%" : job.detail)
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                case .done:
                    Text(job.detail).font(.caption).foregroundStyle(.green)
                case .failed(let message):
                    Text(message).font(.caption).foregroundStyle(.red).lineLimit(5)
                case .cancelled:
                    Text("Cancelled").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            switch job.state {
            case .queued, .downloading, .muxing:
                Button { manager.cancel(job) } label: { Image(systemName: "xmark.circle.fill").font(.title2) }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
            case .failed, .cancelled:
                Button { manager.retry(job) } label: { Image(systemName: "arrow.clockwise.circle.fill").font(.title2) }
                    .buttonStyle(.borderless)
            case .done:
                Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.green)
            }
        }
        .padding(.vertical, 2)
    }
}

struct FileRow: View {
    let url: URL
    var body: some View {
        HStack {
            Image(systemName: url.pathExtension.lowercased() == "bin" ? "doc.zipper" : (url.pathExtension.lowercased() == "m4a" ? "music.note" : "film"))
                .foregroundStyle(Color.accentColor).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(url.deletingPathExtension().lastPathComponent).lineLimit(2)
                Text(sizeText).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var sizeText: String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let base = url.deletingPathExtension().lastPathComponent
        let subs = ((try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? [])
            .filter { $0.hasPrefix(base + ".") && $0.hasSuffix(".srt") }.count
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file) + (subs > 0 ? " · \(subs) subtitle file\(subs == 1 ? "" : "s")" : "")
    }
}

struct PlayerView: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            if let player { VideoPlayer(player: player).ignoresSafeArea() }
            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill").font(.title).foregroundStyle(.white.opacity(0.85)).padding()
            }
        }
        .onAppear {
            let p = AVPlayer(url: url)
            player = p
            p.play()
        }
        .onDisappear { player?.pause() }
    }
}
