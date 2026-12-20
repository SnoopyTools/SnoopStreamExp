import Foundation

/// A tiny XML tree, enough for MPD files.
final class XNode {
    let name: String                 // local name, without namespace prefix
    let attrs: [String: String]
    var children: [XNode] = []
    var text = ""

    init(name: String, attrs: [String: String]) {
        self.name = name
        self.attrs = attrs
    }

    /// Attribute by local name (ignores prefixes like cenc:).
    func attr(_ local: String) -> String? {
        if let v = attrs[local] { return v }
        let lower = local.lowercased()
        for (k, v) in attrs {
            let l = (k.split(separator: ":").last.map(String.init) ?? k).lowercased()
            if l == lower { return v }
        }
        return nil
    }

    func child(_ name: String) -> XNode? { children.first { $0.name == name } }
    func all(_ name: String) -> [XNode] { children.filter { $0.name == name } }
}

final class XMLTreeBuilder: NSObject, XMLParserDelegate {
    private var stack: [XNode] = []
    private(set) var root: XNode?

    static func parse(_ data: Data) -> XNode? {
        let b = XMLTreeBuilder()
        let p = XMLParser(data: data)
        p.delegate = b
        _ = p.parse()
        return b.root
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
        let node = XNode(name: local, attrs: attributeDict)
        if let parent = stack.last { parent.children.append(node) } else { root = node }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if let n = stack.popLast() { n.text = n.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
}

/// MPEG-DASH (.mpd) manifests.
enum DASHParser {
    /// ISO 8601 durations like PT1H2M3.5S or P1DT2H.
    static func duration(_ s: String?) -> Double? {
        guard let s, s.hasPrefix("P") else { return nil }
        var total = 0.0
        var number = ""
        var inTime = false
        for ch in s.dropFirst() {
            if ch == "T" { inTime = true; continue }
            if ch.isNumber || ch == "." { number.append(ch); continue }
            let v = Double(number) ?? 0
            number = ""
            switch ch {
            case "Y": total += v * 365 * 86400
            case "M": total += inTime ? v * 60 : v * 30 * 86400
            case "W": total += v * 7 * 86400
            case "D": total += v * 86400
            case "H": total += v * 3600
            case "S": total += v
            default: break
            }
        }
        return total
    }

    static func base(_ parent: URL, _ node: XNode) -> URL {
        guard let b = node.child("BaseURL")?.text, !b.isEmpty, let u = URL(string: b, relativeTo: parent)?.absoluteURL else {
            return parent
        }
        return u
    }

    static func drm(_ node: XNode) -> DRMInfo {
        var d = DRMInfo()
        for cp in node.all("ContentProtection") {
            let scheme = cp.attr("schemeIdUri") ?? ""
            if let name = DRMSystems.name(forScheme: scheme) {
                if !d.systems.contains(name) { d.systems.append(name) }
            } else {
                let value = cp.attr("value") ?? "cenc"
                let note = "Common Encryption (\(value))"
                if !d.notes.contains(note) { d.notes.append(note) }
            }
            if let kid = cp.attr("default_KID"), !kid.isEmpty, !d.keyIDs.contains(kid.lowercased()) { d.keyIDs.append(kid.lowercased()) }
            for c in cp.children where c.name.lowercased() == "laurl" || c.name.lowercased() == "licenseacquisitionurl" {
                let u = c.attr("licenseUrl") ?? c.text
                if !u.isEmpty, !d.licenseURLs.contains(u) { d.licenseURLs.append(u) }
            }
            if let u = cp.attr("licenseUrl"), !d.licenseURLs.contains(u) { d.licenseURLs.append(u) }
        }
        return d
    }

    /// Fills $RepresentationID$, $Number%05d$, $Time$, $Bandwidth$.
    static func fill(_ template: String, id: String, bandwidth: Int, number: Int64? = nil, time: Int64? = nil) -> String {
        var out = ""
        var i = template.startIndex
        while i < template.endIndex {
            guard template[i] == "$", let close = template[template.index(after: i)...].firstIndex(of: "$") else {
                out.append(template[i]); i = template.index(after: i); continue
            }
            let token = String(template[template.index(after: i)..<close])
            i = template.index(after: close)
            if token.isEmpty { out.append("$"); continue }
            let parts = token.split(separator: "%", maxSplits: 1)
            let name = String(parts[0])
            let fmt = parts.count > 1 ? "%" + parts[1] : nil
            func formatted(_ v: Int64) -> String {
                guard let fmt else { return String(v) }
                // %05d style - make it 64-bit
                let f = fmt.replacingOccurrences(of: "d", with: "lld")
                return String(format: f, v)
            }
            switch name {
            case "RepresentationID": out += id
            case "Bandwidth": out += formatted(Int64(bandwidth))
            case "Number": out += number.map(formatted) ?? ""
            case "Time": out += time.map(formatted) ?? ""
            default: out += "$\(token)$"
            }
        }
        return out
    }

    static func inspect(_ url: URL, _ ctx: RequestContext) async throws -> StreamInfo {
        let (data, resp) = try await Net.fetch(url, ctx)
        guard (200..<300).contains(resp.statusCode) else { throw SnoopError("HTTP \(resp.statusCode) loading the manifest") }
        let manifestURL = resp.url ?? url
        guard let root = XMLTreeBuilder.parse(data), root.name == "MPD" else { throw SnoopError("That isn't a DASH manifest.") }

        var info = StreamInfo(manifestURL: manifestURL, format: "DASH", tracks: [])
        info.isLive = (root.attr("type") ?? "static") == "dynamic"
        let mpdDuration = duration(root.attr("mediaPresentationDuration"))
        let mpdBase = base(manifestURL, root)

        let periods = root.all("Period")
        guard !periods.isEmpty else { throw SnoopError("No periods in the manifest.") }
        func periodLength(_ p: XNode, _ index: Int) -> Double? {
            if let d = duration(p.attr("duration")) { return d }
            if periods.count == 1 { return mpdDuration }
            let start = duration(p.attr("start")) ?? 0
            if index + 1 < periods.count, let next = duration(periods[index + 1].attr("start")) { return next - start }
            if let total = mpdDuration { return total - start }
            return nil
        }
        // Several periods are usually adverts or idents around the programme: use the longest.
        var chosen = 0
        var best = -1.0
        for (i, p) in periods.enumerated() {
            let len = periodLength(p, i) ?? 0
            if len > best { best = len; chosen = i }
        }
        if periods.count > 1 {
            info.notes.append("The manifest has \(periods.count) parts (often adverts). Using the longest one.")
        }
        let period = periods[chosen]
        let periodDuration = periodLength(period, chosen)
        info.duration = periodDuration ?? 0
        let periodBase = base(mpdBase, period)

        for (ai, aset) in period.all("AdaptationSet").enumerated() {
            let asetBase = base(periodBase, aset)
            let asetDRM = drm(aset)
            for (ri, rep) in aset.all("Representation").enumerated() {
                var repDRM = asetDRM
                repDRM.merge(drm(rep))
                let mime = (rep.attr("mimeType") ?? aset.attr("mimeType") ?? "").lowercased()
                let contentType = (aset.attr("contentType") ?? "").lowercased()
                let codecs = rep.attr("codecs") ?? aset.attr("codecs")
                let lc = (codecs ?? "").lowercased()

                let kind: TrackKind
                if mime.hasPrefix("video") || contentType == "video" { kind = .video }
                else if mime.hasPrefix("audio") || contentType == "audio" { kind = .audio }
                else if mime.hasPrefix("text") || mime.contains("ttml") || contentType == "text" || lc.hasPrefix("stpp") || lc.hasPrefix("wvtt") { kind = .subtitle }
                else if mime.contains("image") { continue } // thumbnail tiles
                else { continue }

                let repId = rep.attr("id") ?? "\(ai)-\(ri)"
                let bandwidth = Int(rep.attr("bandwidth") ?? "") ?? 0
                let repBase = base(asetBase, rep)

                let source: TrackSource
                do {
                    source = try pieces(rep: rep, aset: aset, period: period, repBase: repBase,
                                        id: repId, bandwidth: bandwidth, periodDuration: periodDuration)
                } catch {
                    info.notes.append("Skipped \(kind.rawValue) \(repId): \(error.localizedDescription)")
                    continue
                }

                var t = Track(id: "\(kind.rawValue)-\(repId)-\(ai)", kind: kind, source: source)
                t.bandwidth = bandwidth
                t.width = Int(rep.attr("width") ?? aset.attr("width") ?? "") ?? 0
                t.height = Int(rep.attr("height") ?? aset.attr("height") ?? "") ?? 0
                t.frameRate = rep.attr("frameRate") ?? aset.attr("frameRate")
                t.codecs = codecs
                t.language = aset.attr("lang") ?? rep.attr("lang")
                t.name = aset.child("Label")?.text ?? aset.child("Role")?.attr("value")
                if kind == .audio, let acc = aset.child("Accessibility") ?? rep.child("Accessibility"),
                   (acc.attr("value") ?? "") == "1" || (acc.attr("value") ?? "").contains("description") {
                    t.name = [t.name, "audio description"].compactMap { $0 }.joined(separator: " · ")
                }
                if kind == .subtitle {
                    if lc.hasPrefix("stpp") || lc.hasPrefix("wvtt") || mime.contains("mp4") {
                        t.subtitleFormat = "mp4"  // subtitles packed in MP4 pieces - not converted
                    } else if mime.contains("vtt") {
                        t.subtitleFormat = "vtt"
                    } else {
                        t.subtitleFormat = "ttml"
                    }
                }
                t.drm = kind == .subtitle ? DRMInfo() : repDRM
                info.drm.merge(t.drm)
                info.tracks.append(t)
            }
        }
        if info.tracks.isEmpty { throw SnoopError("No video or audio found in the manifest.") }
        return info
    }

    // MARK: - Pieces

    private static func pieces(rep: XNode, aset: XNode, period: XNode, repBase: URL,
                               id: String, bandwidth: Int, periodDuration: Double?) throws -> TrackSource {
        // SegmentTemplate (attributes inherit Period -> AdaptationSet -> Representation)
        var attrs: [String: String] = [:]
        var timeline: XNode?
        var hasTemplate = false
        for node in [period, aset, rep] {
            if let st = node.child("SegmentTemplate") {
                hasTemplate = true
                for (k, v) in st.attrs { attrs[k] = v }
                if let tl = st.child("SegmentTimeline") { timeline = tl }
            }
        }
        if hasTemplate {
            guard let media = attrs["media"] else { throw SnoopError("template has no media address") }
            let timescale = Int64(attrs["timescale"] ?? "") ?? 1
            let startNumber = Int64(attrs["startNumber"] ?? "") ?? 1
            var initPiece: Piece?
            if let ini = attrs["initialization"], let u = URL(string: fill(ini, id: id, bandwidth: bandwidth), relativeTo: repBase)?.absoluteURL {
                initPiece = Piece(url: u)
            }
            var list: [Piece] = []
            func add(number: Int64, time: Int64) throws {
                let s = fill(media, id: id, bandwidth: bandwidth, number: number, time: time)
                guard let u = URL(string: s, relativeTo: repBase)?.absoluteURL else { throw SnoopError("bad piece address") }
                list.append(Piece(url: u))
            }
            if let timeline {
                var time: Int64 = 0
                var number = startNumber
                let end: Int64? = periodDuration.map { Int64($0 * Double(timescale)) + (Int64(attrs["presentationTimeOffset"] ?? "") ?? 0) }
                for s in timeline.all("S") {
                    if let t = Int64(s.attr("t") ?? "") { time = t }
                    guard let d = Int64(s.attr("d") ?? ""), d > 0 else { continue }
                    var repeats = Int64(s.attr("r") ?? "") ?? 0
                    if repeats < 0 {
                        guard let end else { throw SnoopError("open-ended timeline") }
                        repeats = max(0, (end - time + d - 1) / d - 1)
                    }
                    for _ in 0...repeats {
                        try add(number: number, time: time)
                        time += d
                        number += 1
                    }
                }
            } else {
                guard let d = Int64(attrs["duration"] ?? ""), d > 0 else { throw SnoopError("template has no timing") }
                guard let total = periodDuration, total > 0 else { throw SnoopError("unknown length") }
                let count = Int64((total * Double(timescale) / Double(d)).rounded(.up))
                guard count < 200_000 else { throw SnoopError("too many pieces") }
                for n in 0..<count { try add(number: startNumber + n, time: n * d) }
            }
            guard !list.isEmpty else { throw SnoopError("no pieces") }
            return .pieces(initPiece: initPiece, pieces: list)
        }

        // SegmentList
        if let sl = rep.child("SegmentList") ?? aset.child("SegmentList") {
            var initPiece: Piece?
            if let ini = sl.child("Initialization") {
                let u = ini.attr("sourceURL").flatMap { URL(string: $0, relativeTo: repBase)?.absoluteURL } ?? repBase
                initPiece = Piece(url: u, range: ini.attr("range").flatMap(range))
            }
            let list: [Piece] = sl.all("SegmentURL").compactMap { s in
                let u = s.attr("media").flatMap { URL(string: $0, relativeTo: repBase)?.absoluteURL } ?? repBase
                return Piece(url: u, range: s.attr("mediaRange").flatMap(range))
            }
            guard !list.isEmpty else { throw SnoopError("empty segment list") }
            return .pieces(initPiece: initPiece, pieces: list)
        }

        // SegmentBase / plain BaseURL: the whole track is one file
        return .pieces(initPiece: nil, pieces: [Piece(url: repBase)])
    }

    private static func range(_ s: String) -> ClosedRange<Int64>? {
        let p = s.split(separator: "-")
        guard p.count == 2, let a = Int64(p[0]), let b = Int64(p[1]), b >= a else { return nil }
        return a...b
    }
}
