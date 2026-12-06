import Darwin
import Foundation

/// What Find Files leaves out: hidden items, dependency, environment, build and cache folders,
/// tool installations, the home folder's system and media folders, and the insides of packages
/// such as apps (the package itself is still found).
public struct IndexRules: Sendable {
    public var skippedFolders: Set<String>
    public var skippedFolderSuffixes: [String]
    public var packageExtensions: Set<String>
    /// Whole folders left out by path: by default the parts of the home folder that hold system
    /// files or media libraries rather than the user's own files.
    public var skippedPaths: Set<String> = []
    /// A folder holding any of these is a tool's installation, not the user's files: conda
    /// (`conda-meta`), a Python virtual environment (`pyvenv.cfg`), Go's module cache (`pkg/mod`).
    public var toolMarkers: [String] = ["conda-meta", "pyvenv.cfg", "pkg/mod"]

    public static let homeSystemFolders = ["Library", "Applications", "Movies", "Music", "Pictures", "Public"]

    public static let standard = IndexRules(
        skippedFolders: ["node_modules", "bower_components", "__pycache__", "venv", "site-packages",
                         "build", "dist", "target", "DerivedData", "Pods", "google-cloud-sdk"],
        skippedFolderSuffixes: [".egg-info"],
        packageExtensions: ["app", "appex", "framework", "bundle", "plugin", "kext", "xcodeproj",
                            "xcworkspace", "xcassets", "xcarchive", "playground", "photoslibrary",
                            "musiclibrary", "imovielibrary", "fcpbundle", "logicx", "band", "pages",
                            "numbers", "key", "rtfd", "mlmodelc", "mlpackage"],
        skippedPaths: Set(homeSystemFolders.map { NSHomeDirectory() + "/" + $0 })
    )

    public func skipsFolder(_ name: String) -> Bool {
        skippedFolders.contains(name) || skippedFolderSuffixes.contains { name.hasSuffix($0) }
    }

    public func isPackage(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        return packageExtensions.contains(name[name.index(after: dot)...].lowercased())
    }

    /// True when `path` is somewhere the index doesn't go: below a hidden, skipped or package
    /// folder under `root`, or in a skipped path. Used to ignore file-system events from such
    /// places. (Tool installations are recognised when listing, not here.)
    public func skips(_ path: String, under root: String) -> Bool {
        if skippedPaths.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return true }
        guard path.count > root.count else { return false }
        let relative = path.dropFirst(root.count).split(separator: "/")
        return relative.contains { part in
            part.hasPrefix(".") || skipsFolder(String(part)) || isPackage(String(part))
        }
    }
}

public enum ItemKind: UInt8, Sendable {
    case file, folder, package
}

/// One item of a folder listing.
public struct ListedItem: Sendable, Equatable {
    public let name: String
    public let kind: ItemKind
    /// Seconds since 1970.
    public let modified: UInt32

    public init(name: String, kind: ItemKind, modified: UInt32) {
        self.name = name
        self.kind = kind
        self.modified = modified
    }
}

public enum FolderLister {
    /// The visible items of the folder at `path`, minus skipped folders; nil if it can't be read.
    /// Symbolic links are listed as files and never followed.
    public static func list(_ path: String, rules: IndexRules) -> [ListedItem]? {
        guard let dir = opendir(path) else { return nil }
        defer { closedir(dir) }
        let fd = dirfd(dir)
        let nameOffset = MemoryLayout<dirent>.offset(of: \dirent.d_name)!
        var items: [ListedItem] = []
        while let entry = readdir(dir) {
            let cName = UnsafeRawPointer(entry).advanced(by: nameOffset).assumingMemoryBound(to: CChar.self)
            if cName.pointee == CChar(UInt8(ascii: ".")) { continue } // hidden, "." and ".."
            var info = stat()
            guard fstatat(fd, cName, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let name = String(cString: cName)
            let kind: ItemKind
            if info.st_mode & S_IFMT == S_IFDIR {
                if rules.skipsFolder(name) || rules.skippedPaths.contains(path + "/" + name)
                    || rules.toolMarkers.contains(where: { faccessat(fd, "\(name)/\($0)", F_OK, AT_SYMLINK_NOFOLLOW) == 0 })
                { continue }
                kind = rules.isPackage(name) ? .package : .folder
            } else {
                kind = .file
            }
            items.append(ListedItem(name: name, kind: kind,
                                    modified: UInt32(clamping: info.st_mtimespec.tv_sec)))
        }
        return items
    }
}

/// A search result.
public struct FileHit: Sendable, Hashable, Identifiable {
    public let path: String
    public let isFolder: Bool
    public let modified: Date
    public let score: Int

    public init(path: String, isFolder: Bool, modified: Date, score: Int) {
        self.path = path
        self.isFolder = isFolder
        self.modified = modified
        self.score = score
    }

    public var id: String { path }
    public var name: String { (path as NSString).lastPathComponent }
    public var folder: String { (path as NSString).deletingLastPathComponent }
}

/// Every file and folder name under a set of root folders, held compactly in memory (about 40
/// bytes an item) so a search scans them all in a few milliseconds.
///
/// Names live in two byte buffers (as found, and ASCII lower-cased); everything else about an
/// item is a parallel array. Removing an item only marks it, so indices stay valid; rebuild once
/// `removedFraction` grows.
public struct FileIndex: Sendable {
    // Folders, by folder id.
    private var folderPaths: [String] = []
    /// Lower-cased path from the root folder's own name down ("work/tessera/sources"): what
    /// a query's path words are matched against, so "/Users/<name>" never matches.
    private var folderLower: [[UInt8]] = []
    private var folderIDs: [String: Int32] = [:]
    private var folderItems: [[Int32]] = []

    // Items, by item index.
    private var parent: [Int32] = []
    private var nameStart: [Int32] = []
    private var nameLength: [UInt16] = []
    private var modifiedAt: [UInt32] = []
    private var isRemoved: [Bool] = []
    /// The folder id of an item that is a folder; -1 otherwise.
    private var ownFolder: [Int32] = []
    private var rawNames: [UInt8] = []
    private var lowerNames: [UInt8] = []

    public private(set) var roots: [String] = []
    public private(set) var count = 0
    private var removedCount = 0

    public init() {}

    public var removedFraction: Double {
        parent.isEmpty ? 0 : Double(removedCount) / Double(parent.count)
    }

    public static func build(roots: [String], rules: IndexRules = .standard,
                             progress: (@Sendable (Int) -> Void)? = nil) -> FileIndex {
        var index = FileIndex()
        for root in roots { index.addRoot(root, rules: rules, progress: progress) }
        return index
    }

    public mutating func addRoot(_ root: String, rules: IndexRules = .standard,
                                 progress: (@Sendable (Int) -> Void)? = nil) {
        let path = Self.normalized(root)
        guard path != "/", folderIDs[path] == nil else { return }
        roots.append(path)
        let name = (path as NSString).lastPathComponent
        crawl(newFolder(path, lower: name.utf8.map(asciiLower)), rules: rules, progress: progress)
    }

    /// Brings one folder's listing up to date (after a file-system event names it). New folders
    /// are crawled; items that disappeared are removed along with everything inside them. A path
    /// the index doesn't know yet refreshes its nearest known ancestor instead.
    public mutating func refresh(_ path: String, rules: IndexRules = .standard) {
        var path = Self.normalized(path)
        guard let root = roots.first(where: { path == $0 || path.hasPrefix($0 + "/") }),
              !rules.skips(path, under: root) else { return }
        while folderIDs[path] == nil, path != root {
            path = (path as NSString).deletingLastPathComponent
        }
        guard let folder = folderIDs[path] else { return }
        if let items = FolderLister.list(path, rules: rules) {
            reconcile(folder, with: items, rules: rules)
        } else if path != root {
            refresh((path as NSString).deletingLastPathComponent, rules: rules)
        } else {
            reconcile(folder, with: [], rules: rules)
        }
    }

    /// Re-crawls everything under `path` from scratch, for when events below it were dropped.
    public mutating func rescan(_ path: String, rules: IndexRules = .standard) {
        let path = Self.normalized(path)
        guard let folder = folderIDs[path] else { return refresh(path, rules: rules) }
        for item in folderItems[Int(folder)] { remove(item) }
        folderItems[Int(folder)] = []
        crawl(folder, rules: rules, progress: nil)
    }

    // MARK: Search

    /// The best `limit` matches, best first. An empty query lists the most recently changed files.
    public func search(_ query: FileQuery, limit: Int = 50, now: Date = Date()) -> [FileHit] {
        let now = UInt32(clamping: Int(now.timeIntervalSince1970))
        var best = TopScores(limit: limit)
        let words = query.pathWords
        let allWords = UInt16((1 << words.count) - 1)
        let folderMasks: [UInt16] = words.isEmpty ? [] : folderLower.map { path in
            path.withUnsafeBufferPointer { buffer in
                words.enumerated().reduce(UInt16(0)) { mask, word in
                    FileMatch.contains(word.element, in: buffer) ? mask | 1 << word.offset : mask
                }
            }
        }

        rawNames.withUnsafeBufferPointer { raw in
            lowerNames.withUnsafeBufferPointer { lower in
                for item in parent.indices where !isRemoved[item] {
                    if query.isEmpty {
                        if ownFolder[item] < 0 { best.insert(Int(modifiedAt[item]), Int32(item)) }
                        continue
                    }
                    let start = Int(nameStart[item]), range = start..<start + Int(nameLength[item])
                    let name = UnsafeBufferPointer(rebasing: lower[range])
                    guard var score = FileMatch.score(query.name, lower: name,
                                                      raw: UnsafeBufferPointer(rebasing: raw[range]))
                    else { continue }
                    if !words.isEmpty {
                        var mask = folderMasks[Int(parent[item])]
                        for (i, word) in words.enumerated() where mask & 1 << i == 0 {
                            if FileMatch.contains(word, in: name) { mask |= 1 << i }
                        }
                        guard mask == allWords else { continue }
                    }
                    score += FileMatch.recencyBonus(modified: modifiedAt[item], now: now)
                    best.insert(score, Int32(item))
                }
            }
        }
        return best.sorted().map { hit($0.item, score: $0.score) }
    }

    // MARK: Building

    private mutating func newFolder(_ path: String, lower: [UInt8]) -> Int32 {
        let id = Int32(folderPaths.count)
        folderPaths.append(path)
        folderLower.append(lower)
        folderIDs[path] = id
        folderItems.append([])
        return id
    }

    private mutating func crawl(_ start: Int32, rules: IndexRules, progress: (@Sendable (Int) -> Void)?) {
        var pending = [start]
        var reported = count
        while let folder = pending.popLast() {
            guard let items = FolderLister.list(folderPaths[Int(folder)], rules: rules) else { continue }
            for listed in items {
                let item = insert(listed, in: folder)
                folderItems[Int(folder)].append(item)
                if ownFolder[Int(item)] >= 0 { pending.append(ownFolder[Int(item)]) }
            }
            if let progress, count - reported >= 10_000 {
                reported = count
                progress(count)
            }
        }
    }

    /// Adds an item (not yet listed in its folder's items; the caller does that).
    private mutating func insert(_ listed: ListedItem, in folder: Int32) -> Int32 {
        let item = Int32(parent.count)
        let bytes = Array(listed.name.utf8.prefix(Int(UInt16.max)))
        parent.append(folder)
        nameStart.append(Int32(rawNames.count))
        nameLength.append(UInt16(bytes.count))
        rawNames.append(contentsOf: bytes)
        lowerNames.append(contentsOf: bytes.map(asciiLower))
        modifiedAt.append(listed.modified)
        isRemoved.append(false)
        ownFolder.append(listed.kind == .folder
            ? newFolder(folderPaths[Int(folder)] + "/" + listed.name,
                        lower: folderLower[Int(folder)] + [UInt8(ascii: "/")] + bytes.map(asciiLower))
            : -1)
        count += 1
        return item
    }

    private mutating func reconcile(_ folder: Int32, with items: [ListedItem], rules: IndexRules) {
        var existing: [String: Int32] = [:]
        for item in folderItems[Int(folder)] { existing[name(of: item)] = item }
        var kept: [Int32] = []
        for listed in items {
            if let item = existing.removeValue(forKey: listed.name) {
                if (ownFolder[Int(item)] >= 0) == (listed.kind == .folder) {
                    modifiedAt[Int(item)] = listed.modified
                    kept.append(item)
                    continue
                }
                remove(item) // a file became a folder or the other way round
            }
            let item = insert(listed, in: folder)
            kept.append(item)
            if ownFolder[Int(item)] >= 0 { crawl(ownFolder[Int(item)], rules: rules, progress: nil) }
        }
        for item in existing.values { remove(item) }
        folderItems[Int(folder)] = kept
    }

    private mutating func remove(_ item: Int32) {
        let i = Int(item)
        guard !isRemoved[i] else { return }
        isRemoved[i] = true
        count -= 1
        removedCount += 1
        let folder = ownFolder[i]
        guard folder >= 0 else { return }
        for child in folderItems[Int(folder)] { remove(child) }
        folderItems[Int(folder)] = []
        folderIDs[folderPaths[Int(folder)]] = nil
    }

    private func name(of item: Int32) -> String {
        let start = Int(nameStart[Int(item)])
        return String(decoding: rawNames[start..<start + Int(nameLength[Int(item)])], as: UTF8.self)
    }

    private func hit(_ item: Int32, score: Int) -> FileHit {
        let i = Int(item)
        return FileHit(path: folderPaths[Int(parent[i])] + "/" + name(of: item), isFolder: ownFolder[i] >= 0,
                       modified: Date(timeIntervalSince1970: TimeInterval(modifiedAt[i])), score: score)
    }

    static func normalized(_ path: String) -> String {
        var path = (path as NSString).expandingTildeInPath
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }
}

/// The `limit` highest scores seen, without sorting everything that matched.
struct TopScores {
    let limit: Int
    private var entries: [(score: Int, item: Int32)] = []
    private var lowest = 0

    init(limit: Int) { self.limit = max(0, limit) }

    mutating func insert(_ score: Int, _ item: Int32) {
        if entries.count < limit {
            entries.append((score, item))
            if entries.count == limit { lowest = entries.indices.min { entries[$0].score < entries[$1].score }! }
        } else if limit > 0, score > entries[lowest].score {
            entries[lowest] = (score, item)
            lowest = entries.indices.min { entries[$0].score < entries[$1].score }!
        }
    }

    /// Best first; ties go to the item indexed first.
    func sorted() -> [(score: Int, item: Int32)] {
        entries.sorted { $0.score != $1.score ? $0.score > $1.score : $0.item < $1.item }
    }
}
