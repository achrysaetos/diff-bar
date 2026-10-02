import AppKit
import ServiceManagement
import SwiftUI

@main
enum DiffBarApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        // NSApplication holds its delegate weakly, and Swift may release a local after its last use.
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let store = Store()
    private let popover = NSPopover()
    private var statusItem: NSStatusItem!
    private var outsideClickMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = NSHostingController(rootView: PanelView(store: store))
        controller.sizingOptions = .preferredContentSize
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.delegate = self

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.imagePosition = .imageLeading
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        renderStatusItem()
    }

    /// Redraws whenever a store property read here changes.
    private func renderStatusItem() {
        withObservationTracking {
            let count = store.changedRepoCount
            let symbol = store.lastScan == nil ? "ellipsis.circle"
                : store.failedCount > 0 ? "exclamationmark.triangle"
                : count == 0 ? "checkmark.circle" : "arrow.triangle.branch"
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "DiffBar")!
            statusItem.button?.image = count > 0 ? Self.badged(image, repos: count, files: store.changedFileCount) : image
        } onChange: {
            Task { @MainActor [weak self] in self?.renderStatusItem() }
        }
    }

    /// Stacks the repo count over the file count beside the icon, each taking half the bar's height.
    /// Drawn into the image itself because a button title always sits about 4pt away from its image.
    private static func badged(_ symbol: NSImage, repos: Int, files: Int) -> NSImage {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium),
            .foregroundColor: NSColor.black,
        ]
        let top = NSAttributedString(string: "\(repos)", attributes: attributes)
        let bottom = NSAttributedString(string: "\(files)", attributes: attributes)
        let gap: CGFloat = 1
        let height = max(symbol.size.height, NSStatusBar.system.thickness - 2)
        let width = symbol.size.width + gap + max(top.size().width, bottom.size().width)
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            symbol.draw(in: NSRect(x: 0, y: (height - symbol.size.height) / 2, width: symbol.size.width, height: symbol.size.height))
            let x = symbol.size.width + gap
            top.draw(at: NSPoint(x: x, y: height / 2 + (height / 2 - top.size().height) / 2))
            bottom.draw(at: NSPoint(x: x, y: (height / 2 - bottom.size().height) / 2))
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "DiffBar, \(repos) repos and \(files) files changed"
        return image
    }

    @objc private func statusItemClicked() {
        guard NSApp.currentEvent?.type == .rightMouseUp else { return togglePopover() }
        popover.performClose(nil)
        statusItem.menu = menu()
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            // .transient alone stops working after a context menu inside the panel: the menu takes key
            // focus and AppKit never hands it back to the panel of an app that isn't active.
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                MainActor.assumeIsolated { self?.popover.performClose(nil) }
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        outsideClickMonitor.map(NSEvent.removeMonitor)
        outsideClickMonitor = nil
    }

    private func menu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "Refresh", action: #selector(refresh), keyEquivalent: "").target = self
        let login = menu.addItem(withTitle: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit DiffBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return menu
    }

    @objc private func refresh() { store.requestFullScan() }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        try? service.status == .enabled ? service.unregister() : service.register()
    }
}

struct PanelView: View {
    let store: Store
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            if store.reposNeedingAttention.isEmpty {
                ContentUnavailableView(
                    store.lastScan == nil ? "Scanning…" : "All clean",
                    systemImage: store.lastScan == nil ? "magnifyingglass" : "checkmark.circle",
                    description: Text("\(store.repoCount) repos in ~/Documents")
                )
                .frame(height: 180)
            } else {
                let repos = store.reposNeedingAttention
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(repos) { repo in
                            RepoSection(repo: repo, store: store)
                            if repo.id != repos.last?.id { Divider() }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .frame(height: min(contentHeight, 520))
            }
            Divider()
            Footer(store: store)
        }
        .frame(width: 400)
        .task { store.requestFullScan() }
    }
}

struct RepoSection: View {
    let repo: Repo
    let store: Store
    private let visibleLimit = 50

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 2) {
                header
                if store.busy.contains(repo.url) {
                    ProgressView().controlSize(.mini).frame(width: 20)
                }
            }

            if case .failed(let reason) = repo.status {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.leading, 30)
            }
            if let error = store.actionErrors[repo.url] {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .padding(.leading, 30)
            }

            if !repo.files.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(repo.files.prefix(visibleLimit)) { file in
                        FileRow(file: file, repoURL: repo.url)
                    }
                    if repo.files.count > visibleLimit {
                        Text("+\(repo.files.count - visibleLimit) more")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 30)
                            .padding(.vertical, 3)
                    }
                }
                .padding(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
    }

    private var header: some View {
        Button {
            openInCursor([repo.url])
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder.fill").foregroundStyle(.secondary)
                Text(repo.name).fontWeight(.semibold)
                switch repo.status {
                case .ok(let branch, let files):
                    Text(branch.name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                    Spacer(minLength: 4)
                    SyncLabel(branch: branch)
                    if !files.isEmpty {
                        Text("\(files.count)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                case .failed:
                    Spacer()
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                }
            }
        }
        .buttonStyle(RowButtonStyle())
        .help(repo.url.path)
        .contextMenu {
            if case .ok(let branch, let files) = repo.status, !store.busy.contains(repo.url) {
                if repo.canCommit {
                    Button("Commit") { store.perform(.commit, on: repo) }
                    if repo.canPush { Button("Commit and Push") { store.perform(.commitAndPush, on: repo) } }
                } else if files.isEmpty, repo.canPush, branch.ahead > 0 {
                    Button("Push") { store.perform(.push, on: repo) }
                }
                if repo.canRevert {
                    Divider()
                    Button("Revert Changes") { store.perform(.revert, on: repo) }
                }
                Divider()
            }
            Button("Reveal in Finder") { NSWorkspace.shared.open(repo.url) }
        }
    }
}

/// Passing the repo folder alongside a file makes Cursor open the file in that repo's window
/// rather than a loose editor. Falls back to the default app when Cursor isn't installed.
@MainActor
func openInCursor(_ urls: [URL]) {
    let workspace = NSWorkspace.shared
    guard let cursor = workspace.urlForApplication(withBundleIdentifier: "com.todesktop.230313mzl4w4u92") else {
        urls.last.map { _ = workspace.open($0) }
        return
    }
    workspace.open(urls, withApplicationAt: cursor, configuration: NSWorkspace.OpenConfiguration())
}

struct FileRow: View {
    let file: ChangedFile
    let repoURL: URL

    var body: some View {
        let url = repoURL.appending(path: file.path)
        Button {
            openInCursor([repoURL, url])
        } label: {
            HStack(spacing: 8) {
                StatusBadge(file: file)
                Text(file.path)
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 0)
                if let lines = file.lines {
                    LineDeltaLabel(lines: lines)
                }
            }
        }
        .buttonStyle(RowButtonStyle())
        .disabled(file.kind == .deleted)
        .help(file.staged ? "\(file.path) (staged)" : file.path)
        .contextMenu {
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.path, forType: .string)
            }
        }
    }
}

/// Unpushed (↑) and unpulled (↓) commits, or a cloud-slash count when the repo has no remote to push to.
struct SyncLabel: View {
    let branch: BranchState

    var body: some View {
        HStack(spacing: 4) {
            if branch.ahead > 0 {
                if branch.hasRemote {
                    Text("↑\(branch.ahead)")
                } else {
                    Text("\(Image(systemName: "icloud.slash"))\u{2009}\(branch.ahead)").foregroundStyle(.indigo)
                }
            }
            if branch.behind > 0 { Text("↓\(branch.behind)").foregroundStyle(.blue) }
        }
        .font(.caption.weight(.medium))
        .monospacedDigit()
        .foregroundStyle(.orange)
        .help(help)
    }

    private var help: String {
        var parts: [String] = []
        if branch.ahead > 0 {
            parts.append(!branch.hasRemote ? "\(branch.ahead) commits, and this repo has no remote yet"
                : branch.hasUpstream ? "\(branch.ahead) commits not pushed"
                : "\(branch.ahead) commits on no remote (branch has no upstream)")
        }
        if branch.behind > 0 { parts.append("\(branch.behind) commits to pull, as of the last fetch") }
        return parts.joined(separator: "\n")
    }
}

struct LineDeltaLabel: View {
    let lines: LineDelta

    var body: some View {
        HStack(spacing: 4) {
            if lines.added > 0 { Text("+\(lines.added)").foregroundStyle(.green) }
            if lines.removed > 0 { Text("−\(lines.removed)").foregroundStyle(.red) }
        }
        .font(.system(.caption, design: .monospaced))
        .fixedSize()
    }
}

struct StatusBadge: View {
    let file: ChangedFile

    private var color: Color {
        switch file.kind {
        case .modified, .typeChanged: .orange
        case .added, .copied: .green
        case .deleted: .red
        case .renamed: .purple
        case .untracked: .cyan
        case .conflicted: .pink
        }
    }

    var body: some View {
        Text(file.kind.letter)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(file.staged ? .white : color)
            .frame(width: 16, height: 16)
            .background(RoundedRectangle(cornerRadius: 4).fill(file.staged ? color : color.opacity(0.18)))
    }
}

struct RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverRow(configuration: configuration)
    }

    private struct HoverRow: View {
        let configuration: Configuration
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .padding(.vertical, 3)
                .padding(.horizontal, 6)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(hovering && isEnabled ? Color.primary.opacity(0.08) : .clear)
                )
                .opacity(isEnabled ? 1 : 0.6)
                .onHover { hovering = $0 }
        }
    }
}

struct Footer: View {
    let store: Store

    var body: some View {
        HStack(spacing: 10) {
            if let lastScan = store.lastScan {
                Text("\(store.reposNeedingAttention.count) of \(store.repoCount) repos · Updated \(lastScan.formatted(date: .omitted, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                store.requestFullScan()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .symbolEffect(.rotate, isActive: store.isScanning)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("r")
            .help("Refresh")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
