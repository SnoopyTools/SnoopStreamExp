import SwiftUI

/// Shows what a manifest contains and lets you save the unencrypted tracks.
struct InspectView: View {
    let url: URL
    let ctx: RequestContext
    let suggestedTitle: String

    @EnvironmentObject private var manager: DownloadManager
    @Environment(\.dismiss) private var dismiss

    @State private var info: StreamInfo?
    @State private var error: String?
    @State private var title = ""
    @State private var videoID: String?
    @State private var audioIDs = Set<String>()
    @State private var subIDs = Set<String>()

    var body: some View {
        NavigationStack {
            Form {
                if let info {
                    summary(info)
                    if isAES(info) {
                        aesSection(info)
                        choices(info)
                    } else if info.isProtected {
                        drmSection(info)
                    } else if info.isLive {
                        Section {
                            Label("Live stream - SnoopStream saves on-demand videos only.", systemImage: "dot.radiowaves.left.and.right")
                                .foregroundStyle(.orange)
                        }
                    } else {
                        choices(info)
                    }
                    if !info.notes.isEmpty {
                        Section("Notes") {
                            ForEach(info.notes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    Section("Manifest") {
                        Text(info.manifestURL.absoluteString).font(.caption2.monospaced()).textSelection(.enabled)
                        Button("Copy address") { UIPasteboard.general.string = info.manifestURL.absoluteString }
                    }
                } else if let error {
                    Section {
                        Text(error).foregroundStyle(.red)
                        Button("Try again") { Task { await load() } }
                    }
                } else {
                    HStack { ProgressView(); Text("Reading the stream…").foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Stream")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Download") { start() }
                        .disabled(!canDownload)
                }
            }
            .task { if info == nil { await load() } }
        }
    }

    private func isAES(_ info: StreamInfo) -> Bool {
        info.drm.systems.isEmpty && info.drm.notes.contains { $0.contains("AES-128") }
    }

    private var canDownload: Bool {
        guard let info, !info.isLive else { return false }
        if isAES(info) { return videoID != nil || !audioIDs.isEmpty }
        guard !info.isProtected else { return false }
        return videoID != nil || !audioIDs.isEmpty
    }

    private func load() async {
        error = nil
        do {
            let i = try await Inspector.inspect(url, ctx)
            info = i
            if title.isEmpty {
                let t = suggestedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                title = t.isEmpty ? url.deletingPathExtension().lastPathComponent : t
            }
            let best = i.videos.first
            videoID = best?.id
            // Pick audio: the one the best video uses, else the first; none if it's already inside the video
            if let best, best.includesAudio {
                audioIDs = []
            } else if let match = i.audios.first(where: { $0.audioGroup != nil && $0.audioGroup == best?.audioGroup }) ?? i.audios.first {
                audioIDs = [match.id]
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: Sections

    @ViewBuilder private func summary(_ info: StreamInfo) -> some View {
        Section {
            HStack {
                Text(info.format).font(.caption.bold())
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                if info.duration > 0 {
                    Text(durationText(info.duration)).foregroundStyle(.secondary)
                }
                Spacer()
                if info.isProtected {
                    Label("Encrypted", systemImage: "lock.fill").foregroundStyle(.red).font(.callout.bold())
                } else {
                    Label("Not encrypted", systemImage: "lock.open.fill").foregroundStyle(.green).font(.callout.bold())
                }
            }
            Text("\(info.videos.count) video · \(info.audios.count) audio · \(info.subtitles.count) subtitle tracks")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func aesSection(_ info: StreamInfo) -> some View {
        Section {
            Text("This stream is AES-128 encrypted. SnoopStream will fetch the key using this page's session and save a decrypted MP4.")
                .font(.callout)
        }
        if !info.drm.keyIDs.isEmpty {
            Section("Protection details") {
                ForEach(info.drm.keyIDs, id: \.self) { kid in
                    VStack(alignment: .leading) {
                        Text("Key ID").font(.caption).foregroundStyle(.secondary)
                        Text(kid).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }
        }
    }

    @ViewBuilder private func drmSection(_ info: StreamInfo) -> some View {
        Section {
            Text("This stream is protected by DRM. SnoopStream only saves unencrypted streams, so downloading is switched off.")
                .font(.callout)
        }
        Section("Protection details") {
            if !info.drm.systems.isEmpty {
                LabeledContent("DRM systems", value: info.drm.systems.joined(separator: ", "))
            }
            ForEach(info.drm.notes, id: \.self) { Text($0).font(.callout) }
            ForEach(info.drm.keyIDs, id: \.self) { kid in
                VStack(alignment: .leading) {
                    Text("Key ID").font(.caption).foregroundStyle(.secondary)
                    Text(kid).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            ForEach(info.drm.licenseURLs, id: \.self) { u in
                VStack(alignment: .leading) {
                    Text("Licence server").font(.caption).foregroundStyle(.secondary)
                    Text(u).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
        }
        Section("Tracks") {
            ForEach(info.tracks) { t in
                HStack {
                    Image(systemName: icon(t.kind)).frame(width: 22)
                    Text(t.label).font(.caption)
                    Spacer()
                    if t.drm.isProtected { Image(systemName: "lock.fill").foregroundStyle(.red) }
                }
            }
        }
    }

    @ViewBuilder private func choices(_ info: StreamInfo) -> some View {
        Section("Save as") {
            TextField("File name", text: $title)
        }
        if !info.videos.isEmpty {
            Section("Video") {
                Button { videoID = nil } label: { row("No video (audio only)", selected: videoID == nil, icon: "nosign") }
                ForEach(info.videos) { t in
                    Button { videoID = t.id } label: { row(t.label, selected: videoID == t.id, icon: "film") }
                }
            }
        }
        if !info.audios.isEmpty {
            Section {
                ForEach(info.audios) { t in
                    Button {
                        if audioIDs.contains(t.id) { audioIDs.remove(t.id) } else { audioIDs.insert(t.id) }
                    } label: { row(t.label, selected: audioIDs.contains(t.id), icon: "waveform", multi: true) }
                }
            } header: {
                Text("Audio")
            } footer: {
                if let v = info.videos.first(where: { $0.id == videoID }), v.includesAudio {
                    Text("This video already has audio inside it. Extra audio tracks are added alongside.")
                }
            }
        }
        if !info.subtitles.isEmpty {
            Section {
                ForEach(info.subtitles) { t in
                    Button {
                        if subIDs.contains(t.id) { subIDs.remove(t.id) } else { subIDs.insert(t.id) }
                    } label: { row(t.label, selected: subIDs.contains(t.id), icon: "captions.bubble", multi: true) }
                    .disabled(t.subtitleFormat == "mp4")
                }
            } header: {
                Text("Subtitles")
            } footer: {
                Text("Saved as .srt files next to the video.")
            }
        }
    }

    private func row(_ text: String, selected: Bool, icon: String, multi: Bool = false) -> some View {
        HStack {
            Image(systemName: icon).frame(width: 22).foregroundStyle(.secondary)
            Text(text).font(.callout).foregroundStyle(.primary)
            Spacer()
            Image(systemName: selected ? (multi ? "checkmark.square.fill" : "largecircle.fill.circle") : (multi ? "square" : "circle"))
                .foregroundStyle(selected ? Color.accentColor : .secondary)
        }
    }

    private func icon(_ k: TrackKind) -> String {
        switch k {
        case .video: return "film"
        case .audio: return "waveform"
        case .subtitle: return "captions.bubble"
        }
    }

    private func durationText(_ s: Double) -> String {
        let t = Int(s)
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }

    private func start() {
        guard let info else { return }
        guard isAES(info) || !info.isProtected else { return }
        let video = info.videos.first { $0.id == videoID }
        let audios = info.audios.filter { audioIDs.contains($0.id) }
        let subs = info.subtitles.filter { subIDs.contains($0.id) }
        let job = StreamJob(title: title.isEmpty ? "Stream" : title, ctx: ctx, format: info.format,
                            video: video, audios: audios, subtitles: subs)
        manager.add(job)
        dismiss()
    }
}