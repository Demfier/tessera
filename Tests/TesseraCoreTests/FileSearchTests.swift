import Foundation
import Testing
@testable import TesseraCore

private func score(_ query: String, _ name: String) -> Int? {
    let lower = Array(name.utf8).map(asciiLower), raw = Array(name.utf8)
    return lower.withUnsafeBufferPointer { l in
        raw.withUnsafeBufferPointer { r in FileMatch.score(FileQuery(query).name, lower: l, raw: r) }
    }
}

@Suite struct Matching {
    @Test func ignoresCase() {
        #expect(score("readme", "README.md") != nil)
        #expect(score("README", "readme.md") != nil)
    }

    @Test func lettersMustAppearInOrder() {
        #expect(score("rmd", "README.md") != nil)
        #expect(score("mdr", "README.md") == nil)
        #expect(score("readmes", "README.md") == nil)
    }

    @Test func laterRunsOfLettersMustStartAWord() {
        #expect(score("finpan", "FinderPanel.swift") != nil)
        #expect(score("colldb", "collect_db.py") != nil)
        #expect(score("fp", "offspring_parser.py") != nil) // skips the p inside "offspring"
        #expect(score("index", "admin.caddy.example") == nil)
        #expect(score("collectdb", "collect_tdc_pubchem.sh") == nil)
        #expect(score("rdm", "README.md") == nil)
    }

    @Test func exactBeatsPrefixBeatsWordBeatsInside() {
        let exact = score("notes", "notes")!, prefix = score("notes", "notes.md")!
        let word = score("notes", "old_notes.md")!, inside = score("notes", "footnotesx.md")!
        #expect(exact > prefix && prefix > word && word > inside)
    }

    @Test func wholeWordsBeatScatteredLetters() {
        #expect(score("panel", "FinderPanel.swift")! > score("panel", "pa_nel.txt")!)
    }

    @Test func wordStartsBeatMiddles() {
        #expect(score("fp", "FinderPanel.swift")! > score("fp", "offspring_parser.py")!)
    }

    @Test func shorterNamesWinTies() {
        #expect(score("index", "index.html")! > score("index", "index_backup_old.html")!)
    }

    @Test func recentFilesGetABonus() {
        let now: UInt32 = 1_800_000_000
        let today = FileMatch.recencyBonus(modified: now, now: now)
        let week = FileMatch.recencyBonus(modified: now - 7 * 86_400, now: now)
        let year = FileMatch.recencyBonus(modified: now - 365 * 86_400, now: now)
        #expect(today == 300 && today > week && week > 0 && year == 0)
        #expect(FileMatch.recencyBonus(modified: now + 99, now: now) == 300) // clock skew
    }

    @Test func queriesSplitIntoPathWordsAndAName() {
        let query = FileQuery("Tessera/sources  Finder")
        #expect(query.name == Array("finder".utf8))
        #expect(query.pathWords == [Array("tessera".utf8), Array("sources".utf8)])
        #expect(FileQuery("   ").isEmpty)
    }
}

@Suite struct Rules {
    let rules = IndexRules.standard

    @Test func skipsDependencyAndBuildFolders() {
        #expect(rules.skipsFolder("node_modules"))
        #expect(rules.skipsFolder("mypkg.egg-info"))
        #expect(!rules.skipsFolder("src"))
    }

    @Test func recognisesPackages() {
        #expect(rules.isPackage("Tessera.app"))
        #expect(rules.isPackage("Deck.KEY"))
        #expect(!rules.isPackage(".app"))
        #expect(!rules.isPackage("notes.md"))
    }

    @Test func ignoresEventsFromSkippedPlaces() {
        #expect(rules.skips("/r/a/node_modules/x", under: "/r"))
        #expect(rules.skips("/r/a/.git/objects", under: "/r"))
        #expect(rules.skips("/r/Tessera.app/Contents", under: "/r"))
        #expect(!rules.skips("/r/a/b", under: "/r"))
        #expect(!rules.skips("/r", under: "/r"))
    }
}

/// A scratch folder tree, removed when the test ends.
private final class Tree {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("scratch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func file(_ path: String, daysOld: Double = 0) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-daysOld * 86_400)],
                                              ofItemAtPath: url.path)
    }

    func folder(_ path: String) throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
    }

    func delete(_ path: String) throws {
        try FileManager.default.removeItem(at: root.appendingPathComponent(path))
    }

    /// Paths of the hits relative to the root, best first.
    func names(_ index: FileIndex, _ query: String) -> [String] {
        index.search(FileQuery(query)).map { String($0.path.dropFirst(root.path.count + 1)) }
    }
}

@Suite struct Indexing {
    @Test func findsFilesAndFoldersButNotSkippedOrHiddenOnes() throws {
        let tree = try Tree()
        try tree.file("work/tessera/Sources/FinderPanel.swift")
        try tree.file("work/tessera/node_modules/finder/index.js")
        try tree.file("work/tessera/.git/finder")
        try tree.file("work/.finder-cache")
        try tree.file("work/Finder.app/Contents/Finder")
        let index = FileIndex.build(roots: [tree.root.path])
        #expect(Set(tree.names(index, "finder")) == ["work/tessera/Sources/FinderPanel.swift", "work/Finder.app"])
        #expect(tree.names(index, "sources") == ["work/tessera/Sources"])
    }

    @Test func skipsToolInstallsAndSkippedPaths() throws {
        let tree = try Tree()
        try tree.file("miniconda3/conda-meta/history")
        try tree.file("miniconda3/lib/report.py")
        try tree.file("work/rtoo-env/pyvenv.cfg")
        try tree.file("work/rtoo-env/lib/report.py")
        try tree.file("go/pkg/mod/x/report.go")
        try tree.file("Library/report.txt")
        try tree.file("work/report.md")
        var rules = IndexRules.standard
        rules.skippedPaths = [tree.root.appendingPathComponent("Library").path]
        let index = FileIndex.build(roots: [tree.root.path], rules: rules)
        #expect(tree.names(index, "report") == ["work/report.md"])
        #expect(rules.skips(tree.root.appendingPathComponent("Library/x").path, under: tree.root.path))
    }

    @Test func standardRulesSkipTheHomeSystemFolders() {
        let rules = IndexRules.standard
        #expect(rules.skippedPaths.contains(NSHomeDirectory() + "/Library"))
        #expect(rules.skips(NSHomeDirectory() + "/Pictures/Photos Library.photoslibrary", under: NSHomeDirectory()))
        #expect(!rules.skips(NSHomeDirectory() + "/Work", under: NSHomeDirectory()))
    }

    @Test func pathWordsNarrowTheSearch() throws {
        let tree = try Tree()
        try tree.file("work/tessera/index.html")
        try tree.file("work/site/index.html")
        try tree.file("work/site/tessera-index.html")
        let index = FileIndex.build(roots: [tree.root.path])
        #expect(Set(tree.names(index, "tessera index")) == ["work/tessera/index.html", "work/site/tessera-index.html"])
        #expect(tree.names(index, "site/tessera index") == ["work/site/tessera-index.html"])
    }

    @Test func recentFilesRankFirstAmongEqualMatches() throws {
        let tree = try Tree()
        try tree.file("a/report.pdf", daysOld: 200)
        try tree.file("b/report.pdf", daysOld: 1)
        let index = FileIndex.build(roots: [tree.root.path])
        #expect(tree.names(index, "report") == ["b/report.pdf", "a/report.pdf"])
    }

    @Test func emptyQueryListsRecentFiles() throws {
        let tree = try Tree()
        try tree.file("old.txt", daysOld: 30)
        try tree.file("new.txt", daysOld: 0)
        try tree.file("mid/mid.txt", daysOld: 3)
        let index = FileIndex.build(roots: [tree.root.path])
        #expect(tree.names(index, "") == ["new.txt", "mid/mid.txt", "old.txt"])
    }

    @Test func refreshPicksUpAddedAndRemovedItems() throws {
        let tree = try Tree()
        try tree.file("docs/a.txt")
        try tree.file("docs/old/b.txt")
        var index = FileIndex.build(roots: [tree.root.path])
        #expect(index.count == 4)

        try tree.file("docs/new/deeper/c.txt")
        try tree.delete("docs/old")
        index.refresh(tree.root.appendingPathComponent("docs").path)
        #expect(tree.names(index, "c.txt") == ["docs/new/deeper/c.txt"])
        #expect(tree.names(index, "b.txt").isEmpty)
        #expect(index.count == 5) // docs, a.txt, new, deeper, c.txt
        #expect(index.removedFraction > 0)
    }

    @Test func refreshOfAnUnknownPathRefreshesItsKnownAncestor() throws {
        let tree = try Tree()
        try tree.folder("docs")
        var index = FileIndex.build(roots: [tree.root.path])
        try tree.file("docs/x/y/z.txt")
        index.refresh(tree.root.appendingPathComponent("docs/x/y").path)
        #expect(tree.names(index, "z.txt") == ["docs/x/y/z.txt"])
    }

    @Test func refreshIgnoresSkippedPlacesAndOtherRoots() throws {
        let tree = try Tree()
        try tree.folder("app/node_modules")
        var index = FileIndex.build(roots: [tree.root.path])
        let before = index.count
        try tree.file("app/node_modules/pkg/index.js")
        index.refresh(tree.root.appendingPathComponent("app/node_modules/pkg").path)
        index.refresh("/somewhere/else")
        #expect(index.count == before)
    }

    @Test func rescanRebuildsASubtree() throws {
        let tree = try Tree()
        try tree.file("p/one.txt")
        var index = FileIndex.build(roots: [tree.root.path])
        try tree.file("p/q/two.txt")
        try tree.delete("p/one.txt")
        index.rescan(tree.root.appendingPathComponent("p").path)
        #expect(tree.names(index, "two") == ["p/q/two.txt"])
        #expect(tree.names(index, "one").isEmpty)
    }

    @Test func aFileTurningIntoAFolderIsReplaced() throws {
        let tree = try Tree()
        try tree.file("thing")
        var index = FileIndex.build(roots: [tree.root.path])
        try tree.delete("thing")
        try tree.file("thing/inside.txt")
        index.refresh(tree.root.path)
        #expect(tree.names(index, "inside") == ["thing/inside.txt"])
        #expect(index.search(FileQuery("thing")).first?.isFolder == true)
    }
}

@Suite struct Ranking {
    @Test func keepsOnlyTheBestScores() {
        var top = TopScores(limit: 3)
        for (score, item) in [(5, 0), (1, 1), (9, 2), (7, 3), (3, 4), (9, 5)] { top.insert(score, Int32(item)) }
        #expect(top.sorted().map(\.item) == [2, 5, 3])
        var none = TopScores(limit: 0)
        none.insert(1, 0)
        #expect(none.sorted().isEmpty)
    }
}
