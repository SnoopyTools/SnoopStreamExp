import Foundation

struct Cue: Hashable {
    var begin: Double
    var end: Double
    var text: String
}

enum Subtitles {
    static func srt(_ cues: [Cue]) -> String {
        var seen = Set<Cue>()
        let list = cues.sorted { $0.begin < $1.begin }.filter { seen.insert($0).inserted }
        var out = ""
        for (i, c) in list.enumerated() {
            out += "\(i + 1)\n\(stamp(c.begin)) --> \(stamp(c.end))\n\(c.text)\n\n"
        }
        return out
    }

    static func stamp(_ t: Double) -> String {
        let ms = Int((max(t, 0) * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, (ms / 60_000) % 60, (ms / 1000) % 60, ms % 1000)
    }

    /// "01:02:03.456", "02:03.456" or "3.5"
    static func clock(_ s: String) -> Double? {
        let parts = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").split(separator: ":")
        var total = 0.0
        for p in parts {
            guard let v = Double(p) else { return nil }
            total = total * 60 + v
        }
        return parts.isEmpty ? nil : total
    }

    /// Strips tags like <c.yellow>, <b>, <00:00:01.000>
    private static func plain(_ s: String) -> String {
        var out = ""
        var inTag = false
        for ch in s {
            if ch == "<" { inTag = true; continue }
            if ch == ">" { inTag = false; continue }
            if !inTag { out.append(ch) }
        }
        return out.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }

    /// One WebVTT file. `offset` is added to every time.
    static func vttCues(_ text: String, offset: Double = 0) -> (cues: [Cue], mpegts: Int64?, local: Double) {
        var cues: [Cue] = []
        var mpegts: Int64?
        var local = 0.0
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.hasPrefix("X-TIMESTAMP-MAP") {
                for part in line.dropFirst("X-TIMESTAMP-MAP=".count).split(separator: ",") {
                    let kv = part.split(separator: ":", maxSplits: 1)
                    guard kv.count == 2 else { continue }
                    if kv[0] == "MPEGTS" { mpegts = Int64(kv[1]) }
                    if kv[0] == "LOCAL" { local = clock(String(kv[1])) ?? 0 }
                }
            }
            if line.contains("-->") {
                let sides = line.components(separatedBy: "-->")
                let b = clock(sides[0])
                let e = clock(String(sides[1].trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? ""))
                var body: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    body.append(plain(lines[i]))
                    i += 1
                }
                if let b, let e, !body.isEmpty {
                    cues.append(Cue(begin: b + offset, end: e + offset, text: body.joined(separator: "\n")))
                }
                continue
            }
            i += 1
        }
        return (cues, mpegts, local)
    }

    /// HLS WebVTT pieces: each may carry its own X-TIMESTAMP-MAP.
    static func vttPieces(_ texts: [String]) -> [Cue] {
        var all: [Cue] = []
        var firstTS: Int64?
        for t in texts {
            let parsed = vttCues(t)
            var shift = 0.0
            if let ts = parsed.mpegts {
                if firstTS == nil { firstTS = ts }
                shift = Double(ts - (firstTS ?? ts)) / 90_000 - parsed.local
            }
            all += parsed.cues.map { Cue(begin: $0.begin + shift, end: $0.end + shift, text: $0.text) }
        }
        return all
    }

    static func ttmlCues(_ data: Data) -> [Cue] {
        TTMLParser.cues(data)
    }
}

/// TTML / DFXP subtitles.
final class TTMLParser: NSObject, XMLParserDelegate {
    private var cues: [Cue] = []
    private var inP = false
    private var begin = 0.0
    private var end = 0.0
    private var text = ""
    private var frameRate = 25.0
    private var tickRate = 10_000_000.0

    static func cues(_ data: Data) -> [Cue] {
        let d = TTMLParser()
        let p = XMLParser(data: data)
        p.delegate = d
        _ = p.parse()
        var list = d.cues
        // Broadcast timecode starting at 10:00:00 - move to 0
        if let first = list.min(by: { $0.begin < $1.begin }), first.begin >= 36_000 {
            list = list.map { Cue(begin: $0.begin - 36_000, end: $0.end - 36_000, text: $0.text) }
        }
        return list
    }

    private func time(_ s: String?) -> Double? {
        guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if s.hasSuffix("ms") { return Double(s.dropLast(2)).map { $0 / 1000 } }
        if s.hasSuffix("s") { return Double(s.dropLast()) }
        if s.hasSuffix("t") { return Double(s.dropLast()).map { $0 / tickRate } }
        if s.hasSuffix("f") { return Double(s.dropLast()).map { $0 / frameRate } }
        let parts = s.split(separator: ":").map(String.init)
        if parts.count == 4 {
            let h: Double = Double(parts[0]) ?? 0
            let m: Double = Double(parts[1]) ?? 0
            let sec: Double = Double(parts[2]) ?? 0
            let frames: Double = Double(parts[3]) ?? 0
            return h * 3600 + m * 60 + sec + frames / frameRate
        }
        return Subtitles.clock(s)
    }

    private func local(_ name: String) -> String { name.split(separator: ":").last.map(String.init) ?? name }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes a: [String: String] = [:]) {
        switch local(elementName) {
        case "tt":
            for (k, v) in a {
                if k.hasSuffix("frameRate"), let f = Double(v), f > 0 { frameRate = f }
                if k.hasSuffix("tickRate"), let t = Double(v), t > 0 { tickRate = t }
            }
        case "p":
            inP = true
            text = ""
            begin = time(a["begin"]) ?? 0
            if let e = time(a["end"]) { end = e } else { end = begin + (time(a["dur"]) ?? 3) }
        case "br":
            if inP { text += "\n" }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inP { text += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard local(elementName) == "p" else { return }
        inP = false
        let lines = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !lines.isEmpty, end > begin { cues.append(Cue(begin: begin, end: end, text: lines.joined(separator: "\n"))) }
    }
}
