import AVFoundation
import Foundation

@MainActor
final class StreamJob: ObservableObject, Identifiable {
    enum State: Equatable {
        case queued, downloading, muxing
        case done(URL)
        case failed(String)
        case cancelled
    }

    let id = UUID()
    let title: String
    let ctx: RequestContext
    let format: String
    let video: Track?
    let audios: [Track]
    let subtitles: [Track]
    let experimentalRawCapture: Bool

    @Published var state: State = .queued
    @Published var progress: Double = 0
    @Published var detail = "Waiting…"

    var task: Task<Void, Never>?
    let cancelFlag: UnsafeMutablePointer<Int32> = {
        let p = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        p.initialize(to: 0)
        return p
    }()

    init(title: String, ctx: RequestContext, format: String, video: Track?, audios: [Track], subtitles: [Track],
         experimentalRawCapture: Bool = false) {
        self.title = title
        self.ctx = ctx
        self.format = format
        self.video = video
        self.audios = audios
        self.subtitles = subtitles
        self.experimentalRawCapture = experimentalRawCapture
    }

    deinit { cancelFlag.deallocate() }

    var isActive: Bool { state == .downloading || state == .muxing }

    var summary: String {
        var parts: [String] = [format]
        if let v = video, v.height > 0 { parts.append("\(v.height)p") }
        if !audios.isEmpty { parts.append("\(audios.count) audio") }
        if !subtitles.isEmpty { parts.append("\(subtitles.count) subs") }
        return parts.joined(separator: " · ")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var pieces = 0
    private var bytes: Int64 = 0
    func add(_ n: Int64) -> (Int, Int64) {
        lock.lock(); defer { lock.unlock() }
        pieces += 1
        bytes += n
        return (pieces, bytes)
    }
}

@MainActor
final class DownloadManager: ObservableObject {
    @Published var jobs: [StreamJob] = []
    @Published var files: [URL] = []
    private var running: StreamJob?

    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    init() { refreshFiles() }

    func add(_ job: StreamJob) {
        jobs.append(job)
        pump()
    }

    func cancel(_ job: StreamJob) {
        job.cancelFlag.pointee = 1
        job.task?.cancel()
        if !job.isActive { job.state = .cancelled; job.detail = "Cancelled" }
    }

    func retry(_ job: StreamJob) {
        job.cancelFlag.pointee = 0
        job.state = .queued
        job.detail = "Waiting…"
        pump()
    }

    func remove(_ job: StreamJob) {
        if job.isActive || job.state == .queued { cancel(job) }
        jobs.removeAll { $0 === job }
    }

    private func pump() {
        guard running == nil else { return }
        guard let next = jobs.first(where: { $0.state == .queued }) else {
            BackgroundKeeper.shared.stop()
            return
        }
        running = next
        BackgroundKeeper.shared.start()
        next.task = Task {
            await self.run(next)
            self.running = nil
            self.refreshFiles()
            self.pump()
        }
    }

    func refreshFiles() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: Self.documents, includingPropertiesForKeys: [.contentModificationDateKey],
                                                                  options: [.skipsHiddenFiles])) ?? []
        files = urls.filter { ["mp4", "m4a", "bin"].contains($0.pathExtension.lowercased()) }.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
    }

    func delete(_ url: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        // and its subtitles
        let base = url.deletingPathExtension().lastPathComponent
        if let all = try? fm.contentsOfDirectory(at: Self.documents, includingPropertiesForKeys: nil) {
            for f in all where f.pathExtension == "srt" && f.lastPathComponent.hasPrefix(base + ".") { try? fm.removeItem(at: f) }
        }
        refreshFiles()
    }

    static func safeName(_ title: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        var name = title.components(separatedBy: bad).joined(separator: " - ")
        name = name.replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { name = "Stream" }
        return String(name.prefix(120))
    }

    private func uniqueURL(_ base: String, ext: String) -> URL {
        var url = Self.documents.appendingPathComponent("\(base).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = Self.documents.appendingPathComponent("\(base) (\(n)).\(ext)")
            n += 1
        }
        return url
    }

    private static func mb(_ bytes: Int64) -> String { String(format: "%.0f MB", Double(bytes) / 1_000_000) }

    static func protectedMessage(_ drm: DRMInfo) -> String {
        let what = (drm.systems + drm.notes).joined(separator: ", ")
        return "This stream is encrypted\(what.isEmpty ? "" : " (\(what))"). SnoopStream only saves unencrypted streams."
    }

    // MARK: - One job

    private func run(_ job: StreamJob) async {
        let fm = FileManager.default
        let work = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SnoopStream/\(job.id.uuidString)", isDirectory: true)
        job.state = .downloading
        job.progress = 0
        job.detail = "Reading the stream…"

        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            let ctx = job.ctx

            // Experimental mode stores the fetched encrypted/live media bytes as opaque diagnostic
            // files. It does not request keys, decrypt media, or claim the result is playable.
            if job.experimentalRawCapture {
                let selected = [job.video].compactMap { $0 } + job.audios
                guard !selected.isEmpty else { throw SnoopError("No video or audio track selected.") }
                var outputs: [URL] = []
                for (index, track) in selected.enumerated() {
                    let output = Self.documents.appendingPathComponent(
                        Self.safeName(job.title) + ".track\(index).bin"
                    )
                    var data = Data()
                    var initPiece: Piece?
                    var pieces: [Piece] = []
                    switch track.source {
                    case .hls(let playlist):
                        let media = try await HLSParser.media(playlist, ctx)
                        initPiece = media.initPiece
                        pieces = media.pieces
                    case .pieces(let initial, let listed):
                        initPiece = initial
                        pieces = listed
                    }
                    if let initial = initPiece {
                        data.append(try await Net.piece(initial.url, ctx, range: initial.range))
                    }
                    for piece in pieces {
                        try Task.checkCancellation()
                        data.append(try await Net.piece(piece.url, ctx, range: piece.range))
                    }
                    try data.write(to: output, options: .atomic)
                    outputs.append(output)
                    job.progress = Double(index + 1) / Double(selected.count)
                    job.detail = "Captured opaque media data for track \(index + 1)/\(selected.count)"
                }
                guard let first = outputs.first else { throw SnoopError("No media segments were available.") }
                job.state = .done(first)
                job.detail = "Experimental capture complete. Raw encrypted/live data; not decrypted or guaranteed playable."
                return
            }

            // 1. Work out every piece of every chosen track, refusing anything encrypted.
            struct Plan { let track: Track; let initPiece: Piece?; let pieces: [Piece]; let fmp4: Bool }
            var plans: [Plan] = []
            for track in [job.video].compactMap({ $0 }) + job.audios {
                if track.drm.isProtected { throw SnoopError(Self.protectedMessage(track.drm)) }
                switch track.source {
                case .hls(let u):
                    let m = try await HLSParser.media(u, ctx)
                    if m.drm.isProtected { throw SnoopError(Self.protectedMessage(m.drm)) }
                    if m.isLive { throw SnoopError("This is a live stream. SnoopStream saves on-demand videos only.") }
                    plans.append(Plan(track: track, initPiece: m.initPiece, pieces: m.pieces, fmp4: m.initPiece != nil))
                case .pieces(let initPiece, let pieces):
                    plans.append(Plan(track: track, initPiece: initPiece, pieces: pieces, fmp4: true))
                }
            }
            guard !plans.isEmpty else { throw SnoopError("Nothing chosen to download.") }

            // 2. Download each track into its own file.
            let totalPieces = plans.reduce(0) { $0 + $1.pieces.count }
            let counter = Counter()
            let started = Date()
            var inputs: [URL] = []
            for (i, plan) in plans.enumerated() {
                let file = work.appendingPathComponent("track\(i).\(plan.fmp4 ? "mp4" : "ts")")
                fm.createFile(atPath: file.path, contents: nil)
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }

                if let ini = plan.initPiece {
                    let data = try await Net.piece(ini.url, ctx, range: ini.range)
                    if Downloader.mp4IsEncrypted(data) {
                        throw SnoopError("This stream is encrypted (found in the video data). SnoopStream only saves unencrypted streams.")
                    }
                    try handle.write(contentsOf: data)
                }
                let kind = plan.track.kind == .video ? "video" : "audio"
                try await Downloader.fetchAll(plan.pieces, ctx, into: handle) { bytes in
                    let (done, saved) = counter.add(bytes)
                    Task { @MainActor in
                        let secs = max(Date().timeIntervalSince(started), 0.5)
                        let mbps = Double(saved) * 8 / secs / 1_000_000
                        let fraction = Double(done) / Double(max(totalPieces, 1))
                        job.progress = max(job.progress, fraction)
                        var text = "\(kind) · \(Self.mb(saved)) · \(String(format: "%.1f", mbps)) Mbps"
                        if fraction > 0.02 {
                            let left = secs / fraction * (1 - fraction)
                            text += " · \(Int(left / 60))m \(Int(left) % 60)s left"
                        }
                        job.detail = text
                    }
                }
                try handle.close()

                // A whole-file MP4 (no init piece) carries its encryption info near the start
                if plan.fmp4, plan.initPiece == nil, let rh = try? FileHandle(forReadingFrom: file) {
                    let head = (try? rh.read(upToCount: 4_000_000)) ?? Data()
                    try? rh.close()
                    if Downloader.mp4IsEncrypted(head) {
                        throw SnoopError("This stream is encrypted (found in the video data). SnoopStream only saves unencrypted streams.")
                    }
                }
                inputs.append(file)
            }

            // 3. Join into one MP4.
            job.state = .muxing
            job.progress = 0
            job.detail = "Making MP4…"
            let base = Self.safeName(job.title)
            let dest = uniqueURL(base, ext: "mp4")
            try await Muxer.run(inputs: inputs, output: dest, cancel: job.cancelFlag) { f in
                Task { @MainActor in job.progress = f }
            }

            // 4. Subtitles as .srt files next to it.
            var subNotes: [String] = []
            let destBase = dest.deletingPathExtension().lastPathComponent
            var usedNames = Set<String>()
            for (i, sub) in job.subtitles.enumerated() {
                job.detail = "Saving subtitles…"
                do {
                    let cues = try await subtitleCues(sub, ctx)
                    guard !cues.isEmpty else { subNotes.append("subtitles \(i + 1) empty"); continue }
                    var tag = Self.safeName(sub.language ?? sub.name ?? "sub\(i + 1)")
                    if !usedNames.insert(tag).inserted { tag += "-\(i + 1)" }
                    let url = Self.documents.appendingPathComponent("\(destBase).\(tag).srt")
                    try Subtitles.srt(cues).write(to: url, atomically: true, encoding: .utf8)
                } catch {
                    subNotes.append(error.localizedDescription)
                }
            }

            try? fm.removeItem(at: work)
            let size = (try? fm.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0
            job.progress = 1
            job.state = .done(dest)
            job.detail = "Saved · \(Self.mb(size))" + (subNotes.isEmpty ? "" : " · " + subNotes.joined(separator: "; "))
        } catch {
            try? fm.removeItem(at: work)
            if Task.isCancelled || job.cancelFlag.pointee != 0 {
                job.state = .cancelled
                job.detail = "Cancelled"
            } else {
                job.state = .failed(error.localizedDescription)
                job.detail = error.localizedDescription
            }
        }
    }

    private func subtitleCues(_ sub: Track, _ ctx: RequestContext) async throws -> [Cue] {
        switch sub.source {
        case .hls(let u):
            let m = try await HLSParser.media(u, ctx)
            if m.drm.isProtected { throw SnoopError("subtitles are encrypted") }
            var texts: [String] = []
            for p in m.pieces {
                let d = try await Net.piece(p.url, ctx, range: p.range)
                texts.append(String(decoding: d, as: UTF8.self))
            }
            return Subtitles.vttPieces(texts)
        case .pieces(_, let pieces):
            if sub.subtitleFormat == "mp4" { throw SnoopError("subtitles packed in MP4 aren't supported yet") }
            var data = Data()
            for p in pieces { data.append(try await Net.piece(p.url, ctx, range: p.range)) }
            if sub.subtitleFormat == "vtt" { return Subtitles.vttCues(String(decoding: data, as: UTF8.self)).cues }
            return Subtitles.ttmlCues(data)
        }
    }
}

/// Plays silence while downloads run, so iOS lets them carry on in the background.
@MainActor
final class BackgroundKeeper {
    static let shared = BackgroundKeeper()
    private var player: AVAudioPlayer?

    func start() {
        guard player == nil else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, options: [.mixWithOthers])
        try? session.setActive(true)
        if let p = try? AVAudioPlayer(data: Self.silentWAV()) {
            p.numberOfLoops = -1
            p.volume = 0.01
            p.play()
            player = p
        }
    }

    func stop() {
        guard let p = player else { return }
        p.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private static func silentWAV() -> Data {
        let sampleRate: UInt32 = 8000
        let dataSize = sampleRate * 2
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataSize)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1)
        u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataSize)
        d.append(Data(count: Int(dataSize)))
        return d
    }
}
