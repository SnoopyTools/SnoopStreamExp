import Foundation

/// HLS (.m3u8) master and media playlists.
enum HLSParser {
    static func attributes(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        var key = ""
        var value = ""
        var inKey = true
        var inQuotes = false
        for ch in s {
            if inKey {
                if ch == "=" { inKey = false } else if ch != "," { key.append(ch) }
            } else if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "," && !inQuotes {
                let k = key.trimmingCharacters(in: .whitespaces)
                if !k.isEmpty { out[k] = value }
                key = ""; value = ""; inKey = true
            } else {
                value.append(ch)
            }
        }
        let k = key.trimmingCharacters(in: .whitespaces)
        if !k.isEmpty { out[k] = value }
        return out
    }

    static func resolve(_ s: String, base: URL) -> URL? {
        URL(string: s.trimmingCharacters(in: .whitespaces), relativeTo: base)?.absoluteURL
    }

    private static func lines(_ text: String) -> [String] {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// DRM described by an EXT-X-KEY / EXT-X-SESSION-KEY line. Key URIs are never recorded.
    static func drm(fromKey attrs: [String: String]) -> DRMInfo {
        var d = DRMInfo()
        let method = (attrs["METHOD"] ?? "NONE").uppercased()
        guard method != "NONE" else { return d }
        let format = (attrs["KEYFORMAT"] ?? "identity").lowercased()
        if format.contains("streamingkeydelivery") || (attrs["URI"] ?? "").lowercased().hasPrefix("skd://") {
            d.systems.append("FairPlay")
        } else if format.contains("edef8ba9") {
            d.systems.append("Widevine")
        } else if format.contains("playready") || format.contains("9a04f079") {
            d.systems.append("PlayReady")
        } else if format == "identity" {
            d.notes.append(method == "AES-128" ? "AES-128 encrypted (HLS key)" : "\(method) encrypted (HLS key)")
        } else {
            d.notes.append("Encrypted (\(method), \(format))")
        }
        if let kid = attrs["KEYID"], !kid.isEmpty { d.keyIDs.append(kid) }
        return d
    }

    /// Structured key reference for a segment.
    private static func keyRef(_ attrs: [String: String], base: URL) -> KeyRef {
        let method = (attrs["METHOD"] ?? "NONE").uppercased()
        let format = (attrs["KEYFORMAT"] ?? "identity").lowercased()
        var uri: URL?
        if let u = attrs["URI"], !u.lowercased().hasPrefix("skd://") {
            uri = resolve(u, base: base)
        }
        var iv: Data?
        if let hex = attrs["IV"] {
            let h = hex.hasPrefix("0x") || hex.hasPrefix("0X") ? String(hex.dropFirst(2)) : hex
            iv = Data(hexString: h)
        }
        return KeyRef(uri: uri, method: method, format: format, iv: iv, keyID: attrs["KEYID"])
    }

    // MARK: - Master playlist

    static func inspect(_ url: URL, _ ctx: RequestContext) async throws -> StreamInfo {
        let (text, base) = try await Net.text(url, ctx)
        guard text.hasPrefix("#EXTM3U") || text.contains("#EXTM3U") else { throw SnoopError("That isn't an HLS playlist.") }
        var info = StreamInfo(manifestURL: base, format: "HLS", tracks: [])

        // Just a media playlist: one track with everything in it
        if !text.contains("#EXT-X-STREAM-INF") {
            let media = parseMedia(text, base: base)
            var track = Track(id: "main", kind: .video, source: .hls(base))
            track.includesAudio = true
            track.drm = media.drm
            info.tracks = [track]
            info.drm = media.drm
            info.isLive = media.isLive
            info.duration = media.duration
            info.notes.append("Single playlist - video and audio come together.")
            return info
        }

        struct Rendition { var attrs: [String: String] }
        var renditions: [Rendition] = []
        var variants: [(attrs: [String: String], url: URL)] = []
        var pending: [String: String]?

        for line in lines(text) {
            if line.hasPrefix("#EXT-X-SESSION-KEY:") {
                info.drm.merge(drm(fromKey: attributes(String(line.dropFirst("#EXT-X-SESSION-KEY:".count)))))
            } else if line.hasPrefix("#EXT-X-MEDIA:") {
                renditions.append(Rendition(attrs: attributes(String(line.dropFirst("#EXT-X-MEDIA:".count)))))
            } else if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pending = attributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
            } else if !line.hasPrefix("#"), let attrs = pending {
                pending = nil
                if let u = resolve(line, base: base) { variants.append((attrs, u)) }
            }
        }

        // Separate audio and subtitle tracks
        var seen = Set<String>()
        for (i, r) in renditions.enumerated() {
            let type = (r.attrs["TYPE"] ?? "").uppercased()
            guard let uri = r.attrs["URI"], let u = resolve(uri, base: base), seen.insert(u.absoluteString).inserted else { continue }
            let kind: TrackKind
            switch type {
            case "AUDIO": kind = .audio
            case "SUBTITLES": kind = .subtitle
            default: continue
            }
            var t = Track(id: "\(kind.rawValue)-\(i)", kind: kind, source: .hls(u))
            t.language = r.attrs["LANGUAGE"]
            t.name = r.attrs["NAME"]
            t.audioGroup = r.attrs["GROUP-ID"]
            if kind == .subtitle { t.subtitleFormat = "vtt" }
            if let ch = r.attrs["CHANNELS"], kind == .audio { t.name = [t.name, "\(ch.split(separator: "/").first ?? "")ch"].compactMap { $0 }.joined(separator: " ") }
            info.tracks.append(t)
        }

        // Video variants (or audio-only variants for radio)
        for (i, v) in variants.enumerated() {
            guard seen.insert(v.url.absoluteString).inserted else { continue }
            let codecs = v.attrs["CODECS"]
            let lowerCodecs = (codecs ?? "").lowercased()
            let hasVideoCodec = ["avc", "hvc", "hev", "dvh", "av01", "vp09"].contains { lowerCodecs.contains($0) }
            let hasAudioCodec = ["mp4a", "ac-3", "ec-3", "opus"].contains { lowerCodecs.contains($0) }
            let isAudioOnly = v.attrs["RESOLUTION"] == nil && !hasVideoCodec && hasAudioCodec

            var t = Track(id: "\(isAudioOnly ? "audio" : "video")-v\(i)", kind: isAudioOnly ? .audio : .video, source: .hls(v.url))
            t.bandwidth = Int(v.attrs["BANDWIDTH"] ?? "") ?? 0
            if let res = v.attrs["RESOLUTION"] {
                let p = res.lowercased().split(separator: "x")
                if p.count == 2 { t.width = Int(p[0]) ?? 0; t.height = Int(p[1]) ?? 0 }
            }
            if let fr = v.attrs["FRAME-RATE"], let f = Double(fr) { t.frameRate = f.rounded() == f ? String(Int(f)) : String(format: "%.2f", f) }
            t.codecs = codecs
            t.audioGroup = v.attrs["AUDIO"]
            if !isAudioOnly {
                // Audio is inside the video pieces unless the variant points at a separate audio group with files
                let groupHasFiles = renditions.contains {
                    ($0.attrs["TYPE"] ?? "").uppercased() == "AUDIO" && $0.attrs["GROUP-ID"] == t.audioGroup && $0.attrs["URI"] != nil
                }
                t.includesAudio = !groupHasFiles && (hasAudioCodec || codecs == nil)
            } else {
                t.name = "Audio-only variant"
            }
            info.tracks.append(t)
        }

        // Look inside the best video (and first audio) playlist for encryption, length and live status
        var toCheck: [URL] = []
        if let v = info.videos.first, case .hls(let u) = v.source { toCheck.append(u) }
        if let a = info.audios.first, case .hls(let u) = a.source { toCheck.append(u) }
        for u in toCheck {
            guard let result = try? await Net.text(u, ctx) else { continue }
            let media = parseMedia(result.0, base: result.1)
            info.drm.merge(media.drm)
            info.isLive = info.isLive || media.isLive
            info.duration = max(info.duration, media.duration)
        }
        if info.drm.isProtected {
            for i in info.tracks.indices where info.tracks[i].kind != .subtitle { info.tracks[i].drm.merge(info.drm) }
        }
        return info
    }

    // MARK: - Media playlist

    struct MediaPlaylist {
        var initPiece: Piece?
        var pieces: [Piece] = []
        var keys: [KeyRef] = []
        var drm = DRMInfo()
        var isLive = true
        var duration: Double = 0
    }

    static func media(_ url: URL, _ ctx: RequestContext, depth: Int = 0) async throws -> MediaPlaylist {
        let (text, base) = try await Net.text(url, ctx)
        if text.contains("#EXT-X-STREAM-INF") {
            // A master playlist where a media playlist was expected: take its best variant.
            guard depth < 2 else { throw SnoopError("Playlist loop") }
            let info = try await inspect(base, ctx)
            guard let best = info.videos.first ?? info.audios.first, case .hls(let u) = best.source else {
                throw SnoopError("Empty playlist")
            }
            return try await media(u, ctx, depth: depth + 1)
        }
        return parseMedia(text, base: base)
    }

    private static func byteRange(_ s: String, after previousEnd: Int64) -> ClosedRange<Int64>? {
        let parts = s.split(separator: "@")
        guard let len = Int64(parts.first ?? ""), len > 0 else { return nil }
        let start = parts.count > 1 ? (Int64(parts[1]) ?? previousEnd) : previousEnd
        return start...(start + len - 1)
    }

    static func parseMedia(_ text: String, base: URL) -> MediaPlaylist {
        var out = MediaPlaylist()
        var pendingRange: ClosedRange<Int64>?
        var lastEnd: [String: Int64] = [:]
        var endList = false
        var vod = false
        var seq: Int64 = 0
        var currentKeyIndex: Int? = nil

        for line in lines(text) {
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                seq = Int64(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count).trimmingCharacters(in: .whitespaces)) ?? 0
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let a = attributes(String(line.dropFirst("#EXT-X-KEY:".count)))
                out.drm.merge(drm(fromKey: a))
                let ref = keyRef(a, base: base)
                if ref.method == "NONE" {
                    currentKeyIndex = nil
                } else {
                    if out.keys.last != ref { out.keys.append(ref) }
                    currentKeyIndex = out.keys.count - 1
                }
            } else if line.hasPrefix("#EXT-X-SESSION-KEY:") {
                let a = attributes(String(line.dropFirst("#EXT-X-SESSION-KEY:".count)))
                out.drm.merge(drm(fromKey: a))
                let ref = keyRef(a, base: base)
                if ref.method != "NONE", out.keys.last != ref { out.keys.append(ref) }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let a = attributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                if let uri = a["URI"], let u = resolve(uri, base: base) {
                    out.initPiece = Piece(url: u,
                                          range: a["BYTERANGE"].flatMap { byteRange($0, after: 0) },
                                          sequence: seq,
                                          keyIndex: currentKeyIndex)
                }
            } else if line.hasPrefix("#EXTINF:") {
                let v = line.dropFirst("#EXTINF:".count).split(separator: ",").first.map(String.init) ?? ""
                out.duration += Double(v) ?? 0
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                pendingRange = byteRange(String(line.dropFirst("#EXT-X-BYTERANGE:".count)), after: -1)
                if let r = pendingRange, r.lowerBound < 0 { pendingRange = nil; pendingRange = Self.placeholder(r) }
            } else if line.hasPrefix("#EXT-X-ENDLIST") {
                endList = true
            } else if line.hasPrefix("#EXT-X-PLAYLIST-TYPE:") {
                vod = line.uppercased().hasSuffix("VOD")
            } else if !line.hasPrefix("#"), let u = resolve(line, base: base) {
                var range = pendingRange
                if let r = range, r.lowerBound == Int64.min {
                    // No offset given: follows on from the previous range of the same file
                    let start = lastEnd[u.absoluteString] ?? 0
                    let len = r.upperBound
                    range = start...(start + len - 1)
                }
                if let r = range { lastEnd[u.absoluteString] = r.upperBound + 1 }
                out.pieces.append(Piece(url: u, range: range, sequence: seq, keyIndex: currentKeyIndex))
                pendingRange = nil
                seq += 1
            }
        }
        out.isLive = !(endList || vod)
        return out
    }

    /// Marks a byte range with no offset (length kept in upperBound) to be fixed up when its URL is known.
    private static func placeholder(_ r: ClosedRange<Int64>) -> ClosedRange<Int64> {
        let len = r.upperBound - r.lowerBound + 1
        return Int64.min...len
    }
}