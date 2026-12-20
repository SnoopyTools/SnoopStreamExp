import Foundation

struct SnoopError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Headers a site needs on every request (taken from the page the stream was found on).
struct RequestContext: @unchecked Sendable {
    var userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Mobile/15E148 Safari/604.1"
    var referer: String?
    var origin: String?
    var cookies: [HTTPCookie] = []

    func request(_ url: URL) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let referer { req.setValue(referer, forHTTPHeaderField: "Referer") }
        if let origin { req.setValue(origin, forHTTPHeaderField: "Origin") }
        let matching = cookies.filter { cookie in
            guard let host = url.host?.lowercased() else { return false }
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return host == domain || host.hasSuffix("." + domain)
        }
        if !matching.isEmpty {
            for (k, v) in HTTPCookie.requestHeaderFields(with: matching) { req.setValue(v, forHTTPHeaderField: k) }
        }
        return req
    }
}

enum Net {
    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.httpMaximumConnectionsPerHost = 8
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    static func fetch(_ url: URL, _ ctx: RequestContext, range: ClosedRange<Int64>? = nil) async throws -> (Data, HTTPURLResponse) {
        var req = ctx.request(url)
        if let range { req.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range") }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw SnoopError("No response from \(url.host ?? "server")") }
        return (data, http)
    }

    /// Fetch with retries; for stream pieces.
    static func piece(_ url: URL, _ ctx: RequestContext, range: ClosedRange<Int64>? = nil) async throws -> Data {
        var lastError: Error = SnoopError("Download failed")
        for attempt in 0..<5 {
            try Task.checkCancellation()
            do {
                let (data, resp) = try await fetch(url, ctx, range: range)
                if (resp.statusCode == 200 || resp.statusCode == 206), !data.isEmpty { return data }
                lastError = SnoopError("HTTP \(resp.statusCode) for \(url.lastPathComponent)")
                if [401, 403, 404, 410].contains(resp.statusCode) { break }
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastError = error
            }
            try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 700_000_000)
        }
        throw lastError
    }

    static func text(_ url: URL, _ ctx: RequestContext) async throws -> (String, URL) {
        let (data, resp) = try await fetch(url, ctx)
        guard (200..<300).contains(resp.statusCode) else { throw SnoopError("HTTP \(resp.statusCode) loading \(url.lastPathComponent)") }
        return (String(decoding: data, as: UTF8.self), resp.url ?? url)
    }
}

// MARK: - What a manifest contains

enum TrackKind: String, Sendable { case video, audio, subtitle }

/// A key declared by #EXT-X-KEY / #EXT-X-SESSION-KEY.
struct KeyRef: Sendable, Hashable {
    var uri: URL?              // raw key URI (identity) or skd:// (FairPlay)
    var method: String         // "AES-128", "SAMPLE-AES", "SAMPLE-AES-CTR", "NONE"
    var format: String         // "identity", "com.apple.streamingkeydelivery", ...
    var iv: Data?              // 16 bytes if IV= present
    var keyID: String?
}

/// A piece of a stream, optionally a byte range of a bigger file.
struct Piece: Sendable {
    let url: URL
    var range: ClosedRange<Int64>? = nil
    var sequence: Int64 = 0    // HLS media sequence number (for AES-128 IV when IV= absent)
    var keyIndex: Int? = nil   // index into MediaPlaylist.keys
}

/// Where a track's data comes from.
enum TrackSource: Sendable {
    /// An HLS media playlist, resolved when downloading.
    case hls(URL)
    /// Fixed list of pieces (DASH), with an optional init piece.
    case pieces(initPiece: Piece?, pieces: [Piece])
}

struct DRMInfo: Sendable, Hashable {
    var systems: [String] = []      // e.g. "Widevine", "PlayReady"
    var keyIDs: [String] = []
    var licenseURLs: [String] = []
    var notes: [String] = []
    var isProtected: Bool { !systems.isEmpty || !keyIDs.isEmpty || !notes.isEmpty }

    mutating func merge(_ other: DRMInfo) {
        for s in other.systems where !systems.contains(s) { systems.append(s) }
        for k in other.keyIDs where !keyIDs.contains(k) { keyIDs.append(k) }
        for l in other.licenseURLs where !licenseURLs.contains(l) { licenseURLs.append(l) }
        for n in other.notes where !notes.contains(n) { notes.append(n) }
    }
}

struct Track: Identifiable, Sendable {
    let id: String
    let kind: TrackKind
    var bandwidth: Int = 0
    var width: Int = 0
    var height: Int = 0
    var frameRate: String?
    var codecs: String?
    var language: String?
    var name: String?
    var subtitleFormat: String?     // "vtt" / "ttml"
    var audioGroup: String?         // HLS: which audio group a video variant uses
    var includesAudio = false       // HLS variant with audio muxed in
    var drm = DRMInfo()
    let source: TrackSource

    var label: String {
        var parts: [String] = []
        switch kind {
        case .video:
            if height > 0 { parts.append("\(width)×\(height)") }
            if let fps = frameRate { parts.append("\(fps) fps") }
        case .audio, .subtitle:
            if let name, !name.isEmpty { parts.append(name) }
            if let language, !language.isEmpty, language != name { parts.append(language) }
        }
        if bandwidth > 0 { parts.append(bandwidth >= 1_000_000 ? String(format: "%.1f Mbps", Double(bandwidth) / 1e6) : "\(bandwidth / 1000) kbps") }
        if let codecs, !codecs.isEmpty { parts.append(Self.niceCodec(codecs)) }
        if kind == .subtitle, let f = subtitleFormat { parts.append(f.uppercased()) }
        if includesAudio { parts.append("+ audio") }
        return parts.isEmpty ? id : parts.joined(separator: " · ")
    }

    static func niceCodec(_ c: String) -> String {
        c.split(separator: ",").map { part -> String in
            let p = part.trimmingCharacters(in: .whitespaces).lowercased()
            if p.hasPrefix("avc") { return "H.264" }
            if p.hasPrefix("hvc") || p.hasPrefix("hev") { return "HEVC" }
            if p.hasPrefix("dvh") || p.hasPrefix("dvhe") { return "Dolby Vision" }
            if p.hasPrefix("av01") { return "AV1" }
            if p.hasPrefix("vp09") || p.hasPrefix("vp9") { return "VP9" }
            if p.hasPrefix("mp4a") { return "AAC" }
            if p.hasPrefix("ec-3") { return "E-AC-3" }
            if p.hasPrefix("ac-3") { return "AC-3" }
            if p.hasPrefix("opus") { return "Opus" }
            if p == "wvtt" || p == "vtt" { return "WebVTT" }
            if p == "stpp" || p.hasPrefix("stpp") { return "TTML (in MP4)" }
            return String(part)
        }.joined(separator: " + ")
    }
}

struct StreamInfo: Sendable {
    let manifestURL: URL
    let format: String              // "HLS" / "DASH"
    var tracks: [Track]
    var drm = DRMInfo()             // everything found anywhere
    var isLive = false
    var duration: Double = 0
    var notes: [String] = []

    var videos: [Track] { tracks.filter { $0.kind == .video }.sorted { $0.bandwidth > $1.bandwidth } }
    var audios: [Track] { tracks.filter { $0.kind == .audio } }
    var subtitles: [Track] { tracks.filter { $0.kind == .subtitle } }
    var isProtected: Bool { drm.isProtected || tracks.contains { $0.drm.isProtected } }
}

/// Names for the DRM system IDs that appear in manifests.
enum DRMSystems {
    static func name(forScheme scheme: String) -> String? {
        let s = scheme.lowercased()
        if s.contains("edef8ba9-79d6-4ace-a3c8-27dcd51d21ed") { return "Widevine" }
        if s.contains("9a04f079-9840-4286-ab92-e65be0885f95") || s.contains("79f0049a-4098-8642-ab92-e65be0885f95") { return "PlayReady" }
        if s.contains("94ce86fb-07ff-4f43-adb8-93d2fa968ca2") { return "FairPlay" }
        if s.contains("e2719d58-a985-b3c9-781a-b030af78d30e") { return "ClearKey" }
        if s.contains("1077efec-c0b2-4d02-ace3-3c1e52e2fb4b") { return "ClearKey (W3C)" }
        if s.contains("3d5e6d35-9b9a-41e8-b843-dd3c6e72c42c") { return "ChinaDRM" }
        if s.contains("f239e769-efa3-4850-9c16-a903c6932efb") { return "Adobe Primetime" }
        if s.contains("urn:mpeg:dash:mp4protection:2011") { return nil } // generic CENC marker, value says scheme
        return "Unknown DRM (\(scheme))"
    }
}

extension Data {
    init?(hexString: String) {
        let chars = Array(hexString)
        guard chars.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = chars[i].hexDigitValue, let lo = chars[i + 1].hexDigitValue else { return nil }
            bytes.append(UInt8(hi << 4 | lo))
            i += 2
        }
        self.init(bytes)
    }
}