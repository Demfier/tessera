import Foundation
import TesseraCore

/// Find Files' index, kept current: built in the background, patched from file-system events,
/// and rebuilt from scratch every few hours (events can be missed while the Mac sleeps) or once
/// it has collected many removals. Searches keep using the old index while a rebuild runs.
actor FileCatalog {
    enum State: Sendable, Equatable {
        case idle
        case building(found: Int)
        case ready(count: Int)
    }

    private static let rebuildInterval: TimeInterval = 6 * 3600
    private static let rebuildRemovedFraction = 0.25

    private let rules = IndexRules.standard
    private let onState: @Sendable (State) -> Void
    private var index = FileIndex()
    private var folders: [String] = []
    private var watcher: FolderWatcher?
    private var generation = 0
    private var isBuilding = false
    private var changedDuringBuild: [FolderWatcher.Event] = []
    private var builtAt = Date.distantPast

    init(onState: @escaping @Sendable (State) -> Void) {
        self.onState = onState
    }

    /// Indexes `folders` ("~" allowed), replacing whatever was indexed before.
    func index(_ folders: [String]) async {
        let expanded = folders.map { ($0 as NSString).expandingTildeInPath }
        guard expanded != self.folders || index.count == 0 && !isBuilding else { return }
        self.folders = expanded
        await rebuild()
    }

    func search(_ text: String, limit: Int) -> [FileHit] {
        index.search(FileQuery(text), limit: limit)
    }

    /// Called when the panel opens: a stale index is rebuilt in the background.
    func refreshIfStale() async {
        if !isBuilding, !folders.isEmpty, Date().timeIntervalSince(builtAt) > Self.rebuildInterval {
            await rebuild()
        }
    }

    private func rebuild() async {
        generation += 1
        let current = generation
        isBuilding = true
        changedDuringBuild = []
        // Watch first, so changes made during the crawl are replayed on the new index.
        watcher = FolderWatcher(paths: folders) { [weak self] events in
            Task { await self?.apply(events) }
        }
        let folders = self.folders, onState = self.onState, firstBuild = index.count == 0
        if firstBuild { onState(.building(found: 0)) }
        var progress: (@Sendable (Int) -> Void)?
        if firstBuild { progress = { @Sendable found in onState(.building(found: found)) } }
        let built = await Task.detached(priority: .utility) {
            FileIndex.build(roots: folders, progress: progress)
        }.value
        guard current == generation else { return } // a newer rebuild replaced this one
        index = built
        isBuilding = false
        for event in changedDuringBuild { patch(event) }
        changedDuringBuild = []
        builtAt = Date()
        onState(.ready(count: index.count))
    }

    private func apply(_ events: [FolderWatcher.Event]) async {
        for event in events {
            if isBuilding { changedDuringBuild.append(event) }
            patch(event)
        }
        guard !isBuilding else { return }
        onState(.ready(count: index.count))
        if index.removedFraction > Self.rebuildRemovedFraction
            || Date().timeIntervalSince(builtAt) > Self.rebuildInterval {
            await rebuild()
        }
    }

    private func patch(_ event: FolderWatcher.Event) {
        if event.mustRescan {
            index.rescan(event.path, rules: rules)
        } else {
            index.refresh(event.path, rules: rules)
        }
    }
}
