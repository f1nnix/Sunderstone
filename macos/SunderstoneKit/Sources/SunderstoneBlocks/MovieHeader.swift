// The size and length of a film, from its header: the place for it is
// known before the player is there. MP4, MOV and 3GP are the same boxes.

public import Foundation

public struct MovieHeader: Equatable, Sendable {
    /// As it is seen, turned if the camera was; nil: only sound.
    public var width: Double?
    public var height: Double?
    public var seconds: Double?

    public static func read(_ url: URL) -> MovieHeader? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        var at: UInt64 = 0
        for _ in 0..<64 {
            guard (try? file.seek(toOffset: at)) != nil, let head = try? file.read(upToCount: 16), head.count >= 8 else { return nil }
            let h = [UInt8](head)
            var size = number(h, 0, 4), start: UInt64 = 8
            if size == 1, h.count == 16 { (size, start) = (number(h, 8, 8), 16) }
            let isMoov = Array(h[4..<8]) == Array("moov".utf8)
            if isMoov {
                guard (try? file.seek(toOffset: at + start)) != nil, let body = try? file.read(upToCount: size > start ? Int(min(size - start, 64 << 20)) : 64 << 20) else { return nil }
                return MovieHeader(moov: [UInt8](body))
            }
            guard size >= start else { return nil }
            let next = at.addingReportingOverflow(size)
            guard !next.overflow else { return nil }
            at = next.partialValue
        }
        return nil
    }

    init(moov b: [UInt8]) {
        for (kind, r) in Self.boxes(b, 0..<b.count) {
            switch kind {
            case "mvhd":
                guard r.count >= 32 else { continue }
                let long = b[r.lowerBound] == 1, at = r.lowerBound + (long ? 20 : 12)
                let scale = Self.number(b, at, 4), length = Self.number(b, at + 4, long ? 8 : 4)
                if scale > 0, length > 0, length < (long ? .max : 0xFFFF_FFFF) { seconds = Double(length) / Double(scale) }
            case "trak" where width == nil:
                var size: (Double, Double)?, isPicture = false
                for (kind, r) in Self.boxes(b, r) {
                    if kind == "tkhd", r.count >= 84 {
                        // Version 1 has longer dates; then the matrix, the width and the height.
                        let matrix = r.lowerBound + (b[r.lowerBound] == 1 ? 52 : 40)
                        guard matrix + 44 <= r.upperBound else { continue }
                        let w = Double(Self.number(b, matrix + 36, 4)) / 65536, h = Double(Self.number(b, matrix + 40, 4)) / 65536
                        let turned = Self.number(b, matrix, 4) == 0 && Self.number(b, matrix + 16, 4) == 0
                        if w > 0, h > 0 { size = turned ? (h, w) : (w, h) }
                    } else if kind == "mdia" {
                        for (kind, r) in Self.boxes(b, r) where kind == "hdlr" && r.count >= 12 { isPicture = Array(b[(r.lowerBound + 8)..<(r.lowerBound + 12)]) == Array("vide".utf8) }
                    }
                }
                if isPicture, let size { (width, height) = size }
            default: break
            }
        }
    }

    private static func boxes(_ b: [UInt8], _ range: Range<Int>) -> [(String, Range<Int>)] {
        var out: [(String, Range<Int>)] = [], at = range.lowerBound
        while at + 8 <= range.upperBound {
            var size = number(b, at, 4), start = 8
            if size == 1, at + 16 <= range.upperBound { (size, start) = (number(b, at + 8, 8), 16) }
            if size == 0 { size = UInt64(range.upperBound - at) }
            guard size >= UInt64(start), size <= UInt64(range.upperBound - at) else { break }
            out.append((String(decoding: b[(at + 4)..<(at + 8)], as: UTF8.self), (at + start)..<(at + Int(size))))
            at += Int(size)
        }
        return out
    }

    private static func number(_ b: [UInt8], _ at: Int, _ count: Int) -> UInt64 {
        guard at >= 0, at + count <= b.count else { return 0 }
        return b[at..<(at + count)].reduce(0) { $0 << 8 | UInt64($1) }
    }
}
