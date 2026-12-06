import AppKit
import SwiftUI
import TesseraCore

/// The Find Files panel: a search field over a list of matches, opened by a hotkey on the
/// display under the pointer. It takes the keyboard without activating Tessera, like
/// Spotlight, so the app you were in stays in front and a result can be dragged straight into it.
@MainActor
final class FinderPanelController: NSObject, NSWindowDelegate {
    private static let size = NSSize(width: 680, height: 440)

    let model: FinderModel
    private lazy var panel: NSPanel = makePanel()
    private var keyMonitor: Any?

    init(model: FinderModel) {
        self.model = model
    }

    func toggle() {
        panel.isVisible ? hide() : show()
    }

    func show() {
        model.willShow()
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - Self.size.width / 2,
                                         y: frame.maxY - frame.height * 0.18 - Self.size.height))
        }
        panel.makeKeyAndOrderFront(nil)
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let consumed = MainActor.assumeIsolated {
                    guard let self, event.window === self.panel else { return false }
                    return self.handle(event)
                }
                return consumed ? nil : event
            }
        }
    }

    func hide() {
        panel.orderOut(nil)
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        hide()
    }

    /// Returns true when the key was handled here rather than by the search field.
    private func handle(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case KeyCode.escape:
            if model.query.isEmpty { hide() } else { model.query = "" }
        case KeyCode.downArrow:
            model.move(1)
        case KeyCode.upArrow:
            model.move(-1)
        case KeyCode.n where flags == .control:
            model.move(1)
        case KeyCode.p where flags == .control:
            model.move(-1)
        case KeyCode.tab:
            model.toggleMode()
        case KeyCode.returnKey, KeyCode.keypadEnter:
            guard let hit = model.selected else { return true }
            hide()
            flags.contains(.command) ? model.reveal(hit) : model.open(hit)
        case KeyCode.c where flags == .command:
            // ⌘C copies selected text in the field as usual; with nothing selected, the path.
            if let editor = panel.firstResponder as? NSTextView, editor.selectedRange().length > 0 { return false }
            guard let hit = model.selected else { return true }
            model.copyPath(hit)
            hide()
        default:
            return false
        }
        return true
    }

    private func makePanel() -> NSPanel {
        let panel = KeyablePanel(contentRect: NSRect(origin: .zero, size: Self.size),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.delegate = self

        let background = NSVisualEffectView(frame: NSRect(origin: .zero, size: Self.size))
        background.material = .popover
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 14
        background.layer?.masksToBounds = true

        let content = NSHostingView(rootView: FinderView(model: model, controller: self))
        content.frame = background.bounds
        content.autoresizingMask = [.width, .height]
        background.addSubview(content)
        panel.contentView = background
        return panel
    }

    fileprivate func open(_ hit: FileHit) {
        hide()
        model.open(hit)
    }
}

/// A borderless panel that can take the keyboard (borderless windows refuse it by default).
private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private struct FinderView: View {
    @ObservedObject var model: FinderModel
    let controller: FinderPanelController
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: model.mode == .names ? "magnifyingglass" : "doc.text.magnifyingglass")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                TextField(model.mode == .names ? "Find files and folders" : "Search inside files",
                          text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 20))
                    .focused($fieldFocused)
                if model.isSearchingContents { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 16)
            .frame(height: 52)

            Divider()
            results
            Divider()
            footer
        }
        .onChange(of: model.shown, initial: true) { fieldFocused = true }
    }

    @ViewBuilder private var results: some View {
        if model.hits.isEmpty {
            Text(emptyText)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(model.hits.enumerated()), id: \.element.id) { index, hit in
                            ResultRow(hit: hit, selected: index == model.selection)
                                .id(index)
                                .onTapGesture(count: 2) { controller.open(hit) }
                                .onTapGesture { model.selection = index }
                                .onDrag { NSItemProvider(object: URL(fileURLWithPath: hit.path) as NSURL) }
                        }
                    }
                    .padding(6)
                }
                .onChange(of: model.selection) { proxy.scrollTo(model.selection) }
            }
        }
    }

    private var emptyText: String {
        if case .building(let found) = model.state {
            return found == 0 ? "Indexing your folders…" : "Indexing your folders… \(found.formatted()) items so far"
        }
        if model.isSearchingContents { return "Searching inside files…" }
        if model.query.trimmingCharacters(in: .whitespaces).isEmpty {
            return model.mode == .contents ? "Type words to look for inside files" : "No files yet"
        }
        return "No matches"
    }

    private var footer: some View {
        HStack {
            Text(status)
            Spacer()
            Text("↩ Open    ⌘↩ Show in Finder    ⌘C Copy path    ⇥ \(model.mode == .names ? "Inside files" : "Names")")
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 28)
    }

    private var status: String {
        switch (model.mode, model.state) {
        case (.contents, _): "Spotlight"
        case (_, .ready(let count)): "\(count.formatted()) items"
        case (_, .building(let found)): "Indexing… \(found.formatted())"
        case (_, .idle): ""
        }
    }
}

private struct ResultRow: View {
    let hit: FileHit
    let selected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: hit.path))
                .resizable()
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(hit.name)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(Self.abbreviate(hit.folder))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer(minLength: 8)
            Text(Self.age(of: hit.modified))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 10)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 7).fill(selected ? Color.accentColor.opacity(0.2) : .clear))
        .contentShape(Rectangle())
    }

    private static let home = FileManager.default.homeDirectoryForCurrentUser.path

    static func abbreviate(_ path: String) -> String {
        path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    /// "now", "5m", "3h", "2d", then a date.
    static func age(of date: Date) -> String {
        let seconds = Date().timeIntervalSince(date)
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(Int(seconds / 60))m"
        case ..<86_400: return "\(Int(seconds / 3600))h"
        case ..<(7 * 86_400): return "\(Int(seconds / 86_400))d"
        default:
            let sameYear = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
            return date.formatted(sameYear ? .dateTime.month(.abbreviated).day() : .dateTime.month(.abbreviated).year())
        }
    }
}
