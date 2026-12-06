import AppKit
import Combine
import TesseraCore

/// What the Find Files panel shows, and what its keys do.
@MainActor
final class FinderModel: ObservableObject {
    enum Mode { case names, contents }

    @Published var query = "" {
        didSet { if query != oldValue { search() } }
    }
    @Published private(set) var hits: [FileHit] = []
    @Published var selection = 0
    @Published private(set) var mode = Mode.names
    @Published private(set) var state = FileCatalog.State.idle
    @Published private(set) var isSearchingContents = false
    /// Bumped each time the panel opens, so the view can put the cursor in the search field.
    @Published private(set) var shown = 0

    private static let limit = 60
    private var folders: [String] = []
    private var isActive = false
    private var searchTask: Task<Void, Never>?
    private lazy var catalog = FileCatalog { [weak self] state in
        Task { @MainActor in self?.catalogChanged(state) }
    }

    /// Folders to search ("~" allowed). Indexing waits for `activate()`.
    func setFolders(_ folders: [String]) {
        self.folders = folders
        guard isActive else { return }
        Task { await catalog.index(folders) }
    }

    /// Starts indexing; called at launch once Find Files has been used, or on its first opening.
    func activate() {
        guard !isActive else { return }
        isActive = true
        Task { await catalog.index(folders) }
    }

    func willShow() {
        activate()
        query = ""
        mode = .names
        search()
        shown += 1
        Task { await catalog.refreshIfStale() }
    }

    var selected: FileHit? { hits.indices.contains(selection) ? hits[selection] : nil }

    func move(_ step: Int) {
        guard !hits.isEmpty else { return }
        selection = min(max(selection + step, 0), hits.count - 1)
    }

    func toggleMode() {
        mode = mode == .names ? .contents : .names
        search()
    }

    // MARK: Actions

    func open(_ hit: FileHit) {
        NSWorkspace.shared.open(URL(fileURLWithPath: hit.path))
    }

    func reveal(_ hit: FileHit) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: hit.path)])
    }

    func copyPath(_ hit: FileHit) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hit.path, forType: .string)
    }

    // MARK: Searching

    private func search() {
        searchTask?.cancel()
        let text = query, mode = mode, folders = folders.map { ($0 as NSString).expandingTildeInPath }
        isSearchingContents = mode == .contents && !text.trimmingCharacters(in: .whitespaces).isEmpty
        searchTask = Task { [catalog] in
            let found: [FileHit]
            switch mode {
            case .names:
                found = await catalog.search(text, limit: Self.limit)
            case .contents:
                try? await Task.sleep(for: .milliseconds(250)) // wait for typing to pause
                guard !Task.isCancelled else { return }
                found = await ContentSearch.run(text, in: folders, limit: Self.limit)
            }
            guard !Task.isCancelled else { return }
            hits = found
            selection = 0
            isSearchingContents = false
        }
    }

    private func catalogChanged(_ state: FileCatalog.State) {
        let wasEmpty: Bool = if case .ready = self.state { false } else { true }
        self.state = state
        // Show results as soon as the first index is ready, without waiting for a keystroke.
        if wasEmpty, case .ready = state, mode == .names { search() }
    }
}
