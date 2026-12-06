import Foundation

/// A search typed into Find Files, split for matching. The last word is matched loosely against
/// file names; any earlier words must each appear somewhere in the path. Spaces and slashes both
/// separate words, so "tessera finder" and "tessera/finder" both find `…/tessera/…/Finder.swift`.
public struct FileQuery: Sendable, Equatable {
    /// Lower-cased UTF-8 of the last word.
    public let name: [UInt8]
    /// Lower-cased UTF-8 of the earlier words, at most `maxPathWords`.
    public let pathWords: [[UInt8]]

    public static let maxPathWords = 8

    public init(_ text: String) {
        // ASCII-only lower-casing, the same as the index applies to names, so non-ASCII
        // letters match exactly as typed.
        let words = text.split(whereSeparator: { $0 == " " || $0 == "/" })
            .map { $0.utf8.map(asciiLower) }
        name = words.last ?? []
        pathWords = Array(words.dropLast().suffix(Self.maxPathWords))
    }

    public var isEmpty: Bool { name.isEmpty }
}

/// How well a file name matches the name part of a query. Higher is better; nil means no match.
/// Whole-word and prefix matches beat scattered letters, and shorter names beat longer ones, so
/// "readme" puts `README.md` above `old_readme_draft.txt`.
public enum FileMatch {
    public static func score(_ query: [UInt8], lower: UnsafeBufferPointer<UInt8>,
                             raw: UnsafeBufferPointer<UInt8>) -> Int? {
        let n = lower.count, m = query.count
        guard m > 0, m <= n else { return m == 0 ? 0 : nil }

        if let at = find(query, in: lower) {
            var score = 1000 - (n - m) * 2
            if at == 0 {
                score += 400
            } else if isBoundary(at, lower: lower, raw: raw) {
                score += 250
            }
            if m == n {
                score += 400
            } else if stemLength(lower) == m, at == 0 {
                score += 300 // the whole name apart from its extension
            }
            return score
        }

        // Runs of letters, in order, where every run after the first starts a word: "finpan"
        // finds FinderPanel and "colldb" finds collect_db, while letters that merely occur
        // somewhere in a long name ("index" in admin.caddy.example) don't count.
        guard var j = (0..<n).first(where: { lower[$0] == query[0] && isBoundary($0, lower: lower, raw: raw) })
                ?? (0..<n).first(where: { lower[$0] == query[0] })
        else { return nil }
        var qi = 0, starts = 0, gaps = -1
        while qi < m {
            if qi > 0 {
                guard let next = (j..<n).first(where: { lower[$0] == query[qi] && isBoundary($0, lower: lower, raw: raw) })
                else { return nil }
                j = next
            }
            gaps += 1
            if isBoundary(j, lower: lower, raw: raw) { starts += 1 }
            while qi < m && j < n && lower[j] == query[qi] {
                qi += 1
                j += 1
            }
        }
        return 400 + starts * 40 - gaps * 25 - (n - m)
    }

    /// Bonus for files changed recently: about 300 for today, 120 for a week ago, none after a month.
    public static func recencyBonus(modified: UInt32, now: UInt32) -> Int {
        let days = Double(now > modified ? now - modified : 0) / 86_400
        return max(0, Int(300 - 60 * log2(1 + days)))
    }

    static func find(_ needle: [UInt8], in hay: UnsafeBufferPointer<UInt8>) -> Int? {
        let m = needle.count, n = hay.count
        guard m <= n, let first = needle.first else { return nil }
        var i = 0
        while i <= n - m {
            if hay[i] == first {
                var k = 1
                while k < m && hay[i + k] == needle[k] { k += 1 }
                if k == m { return i }
            }
            i += 1
        }
        return nil
    }

    static func contains(_ needle: [UInt8], in hay: UnsafeBufferPointer<UInt8>) -> Bool {
        find(needle, in: hay) != nil
    }

    /// A letter starts a word: first letter, after a separator, or a capital after a lower-case letter.
    static func isBoundary(_ j: Int, lower: UnsafeBufferPointer<UInt8>, raw: UnsafeBufferPointer<UInt8>) -> Bool {
        if j == 0 { return true }
        switch lower[j - 1] {
        case UInt8(ascii: " "), UInt8(ascii: "_"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "("):
            return true
        default:
            let prev = raw[j - 1], cur = raw[j]
            return (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(prev)
                && (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(cur)
        }
    }

    /// Length of the name without its last extension ("notes.final.md" → 11).
    static func stemLength(_ lower: UnsafeBufferPointer<UInt8>) -> Int {
        var j = lower.count - 1
        while j > 0 {
            if lower[j] == UInt8(ascii: ".") { return j }
            j -= 1
        }
        return lower.count
    }
}

/// ASCII lower-casing for bytes; other bytes (UTF-8 continuation bytes included) pass through.
@inline(__always)
func asciiLower(_ byte: UInt8) -> UInt8 {
    (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte | 0x20 : byte
}
