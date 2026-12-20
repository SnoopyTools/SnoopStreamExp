import CommonCrypto
import Foundation

enum AES128 {
    /// Decrypt an HLS AES-128 MPEG-TS payload. `iv` must be 16 bytes.
    /// Each 188-byte TS packet: 4-byte header in clear, 184-byte payload AES-128-CBC (no padding).
    static func decryptTS(_ data: Data, key: Data, iv: Data) throws -> Data {
        let packetSize = 188
        guard data.count % packetSize == 0 else { throw SnoopError("TS size isn't a multiple of 188") }
        guard key.count == 16, iv.count == 16 else { throw SnoopError("Bad AES key/IV size") }

        var out = Data(capacity: data.count)
        var offset = 0

        while offset < data.count {
            let header = data.subdata(in: offset..<offset + 4)
            let payload = data.subdata(in: offset + 4..<offset + packetSize)

            var decrypted = Data(count: payload.count)
            var numBytesDecrypted = 0

            let status = decrypted.withUnsafeMutableBytes { decBytes in
                payload.withUnsafeBytes { payBytes in
                    key.withUnsafeBytes { keyBytes in
                        iv.withUnsafeBytes { ivBytes in
                            CCCrypt(
                                CCOperation(kCCDecrypt),
                                CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(0),  // no padding: 184 is a multiple of 16
                                keyBytes.baseAddress, key.count,
                                ivBytes.baseAddress,
                                payBytes.baseAddress, payload.count,
                                decBytes.baseAddress, payload.count,
                                &numBytesDecrypted
                            )
                        }
                    }
                }
            }

            guard status == kCCSuccess else {
                throw SnoopError("AES decrypt failed: \(status)")
            }

            out.append(header)
            out.append(decrypted.prefix(numBytesDecrypted))
            offset += packetSize
        }
        return out
    }

    static func sequenceIV(_ seq: Int64) -> Data {
        var v = seq.bigEndian
        var d = Data(count: 16 - MemoryLayout<Int64>.size)
        withUnsafeBytes(of: &v) { d.append(contentsOf: $0) }
        return d
    }
}

enum Downloader {
    /// True if an MP4 init piece says its samples are encrypted (CENC / cbcs / FairPlay).
    static func mp4IsEncrypted(_ data: Data) -> Bool {
        for box in ["encv", "enca", "tenc", "sinf", "pssh"] {
            if data.range(of: Data(box.utf8)) != nil { return true }
        }
        return false
    }

    /// Downloads pieces in parallel and appends them to `handle` in order.
    static func fetchAll(_ pieces: [Piece], keys: [KeyRef], _ ctx: RequestContext,
                         into handle: FileHandle, parallel: Int = 6,
                         onWritten: @escaping @Sendable (Int64) -> Void) async throws {
        // Fetch each AES-128 key once, up front.
        var keyBytes: [Int: Data] = [:]
        for (i, k) in keys.enumerated() where k.method == "AES-128" && k.format == "identity" {
            guard let uri = k.uri else { throw SnoopError("AES-128 key has no URI") }
            let (data, resp) = try await Net.fetch(uri, ctx)
            guard (200..<300).contains(resp.statusCode), data.count == 16 else {
                throw SnoopError("Key request failed (HTTP \(resp.statusCode), \(data.count) bytes)")
            }
            keyBytes[i] = data
        }

        var next = 0
        var writeIndex = 0
        var inFlight = 0
        var ready: [Int: Data] = [:]
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            while true {
                while next < pieces.count && inFlight < parallel && next - writeIndex < parallel * 4 {
                    let i = next
                    let p = pieces[i]
                    let keysCopy = keys
                    let kb = keyBytes
                    group.addTask {
                        var data = try await Net.piece(p.url, ctx, range: p.range)
                        if let ki = p.keyIndex, ki < keysCopy.count {
                            let ref = keysCopy[ki]
                            if ref.method == "AES-128" && ref.format == "identity" {
                                guard let key = kb[ki] else { throw SnoopError("Missing key for piece \(i)") }
                                let iv = ref.iv ?? AES128.sequenceIV(p.sequence)
                                data = try AES128.decryptTS(data, key: key, iv: iv)
                            }
                        }
                        return (i, data)
                    }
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