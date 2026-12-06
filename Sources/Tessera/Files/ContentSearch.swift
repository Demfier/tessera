import Foundation
import TesseraCore

/// Search inside files, through Spotlight (`mdfind`), limited to the Find Files folders and
/// leaving out the same hidden, dependency and build folders as the name index.
enum ContentSearch {
    static func run(_ text: String, in folders: [String], limit: Int) async -> [FileHit] {
        let query = text.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty, !folders.isEmpty else { return [] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        process.arguments = folders.flatMap { ["-onlyin", $0] } + [query]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        return await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                guard (try? process.run()) != nil else { return [] }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return hits(from: String(decoding: data, as: UTF8.self), folders: folders, limit: limit)
            }.value
        } onCancel: {
            process.terminate()
        }
    }

    /// Spotlight's matches, minus skipped places, most recently changed first.
    static func hits(from output: String, folders: [String], limit: Int) -> [FileHit] {
        let rules = IndexRules.standard
        var hits: [FileHit] = []
        for path in output.split(separator: "\n").lazy.map(String.init) {
            guard let root = folders.first(where: { path.hasPrefix($0 + "/") }),
                  !rules.skips(path, under: root),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            else { continue }
            hits.append(FileHit(path: path, isFolder: attributes[.type] as? FileAttributeType == .typeDirectory,
                                modified: attributes[.modificationDate] as? Date ?? .distantPast, score: 0))
            if hits.count >= limit * 4 { break }
        }
        return Array(hits.sorted { $0.modified > $1.modified }.prefix(limit))
    }
}
