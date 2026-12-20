import Foundation

enum Downloader {
    /// True if an MP4 init piece says its samples are encrypted (CENC / cbcs / FairPlay).
    static func mp4IsEncrypted(_ data: Data) -> Bool {
        for box in ["encv", "enca", "tenc", "sinf", "pssh"] {
            if data.range(of: Data(box.utf8)) != nil { return true }
        }
        return false
    }

    /// Downloads pieces in parallel and appends them to `handle` in order.
    static func fetchAll(_ pieces: [Piece], _ ctx: RequestContext, into handle: FileHandle, parallel: Int = 6,
                         onWritten: @escaping @Sendable (Int64) -> Void) async throws {
        var next = 0
        var writeIndex = 0
        var inFlight = 0
        var ready: [Int: Data] = [:]
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            while true {
                while next < pieces.count && inFlight < parallel && next - writeIndex < parallel * 4 {
                    let i = next
                    let p = pieces[i]
                    group.addTask { (i, try await Net.piece(p.url, ctx, range: p.range)) }
                    next += 1
                    inFlight += 1
                }
                guard let result = try await group.next() else { break }
                inFlight -= 1
                ready[result.0] = result.1
                while let data = ready.removeValue(forKey: writeIndex) {
                    try handle.write(contentsOf: data)
                    writeIndex += 1
                    onWritten(Int64(data.count))
                }
            }
        }
    }
}

/// Runs the C muxer off the main thread.
enum Muxer {
    private final class Box {
        let handler: (Double) -> Void
        init(_ handler: @escaping (Double) -> Void) { self.handler = handler }
    }

    static func run(inputs: [URL], output: URL, cancel: UnsafeMutablePointer<Int32>,
                    progress: @escaping (Double) -> Void) async throws {
        let ctx = Unmanaged.passRetained(Box(progress)).toOpaque()
        defer { Unmanaged<Box>.fromOpaque(ctx).release() }
        let paths = inputs.map(\.path)
        let outPath = output.path
        let message: String? = await Task.detached(priority: .userInitiated) { () -> String? in
            let cStrings: [UnsafeMutablePointer<CChar>?] = paths.map { strdup($0) }
            defer { cStrings.forEach { free($0) } }
            var constPointers: [UnsafePointer<CChar>?] = cStrings.map { $0.map { UnsafePointer($0) } }
            let cb: snoop_progress_cb = { context, fraction in
                guard let context else { return }
                Unmanaged<Box>.fromOpaque(context).takeUnretainedValue().handler(fraction)
            }
            let err = constPointers.withUnsafeMutableBufferPointer { buf in
                snoop_mux(buf.baseAddress, Int32(paths.count), outPath, cb, ctx, cancel)
            }
            guard let err else { return nil }
            defer { snoop_mux_free(err) }
            return String(cString: err)
        }.value
        if let message {
            try? FileManager.default.removeItem(at: output)
            throw SnoopError(message)
        }
    }
}

enum Inspector {
    /// Works out whether a link is HLS or DASH and reads it.
    static func inspect(_ url: URL, _ ctx: RequestContext) async throws -> StreamInfo {
        let path = url.path.lowercased()
        if path.hasSuffix(".mpd") { return try await DASHParser.inspect(url, ctx) }
        if path.hasSuffix(".m3u8") || path.hasSuffix(".m3u") { return try await HLSParser.inspect(url, ctx) }
        // Unknown: sniff the content
        let (data, resp) = try await Net.fetch(url, ctx)
        guard (200..<300).contains(resp.statusCode) else { throw SnoopError("HTTP \(resp.statusCode)") }
        let head = String(decoding: data.prefix(2048), as: UTF8.self)
        if head.contains("#EXTM3U") { return try await HLSParser.inspect(resp.url ?? url, ctx) }
        if head.contains("<MPD") { return try await DASHParser.inspect(resp.url ?? url, ctx) }
        throw SnoopError("That link isn't an HLS (.m3u8) or DASH (.mpd) stream.")
    }
}
