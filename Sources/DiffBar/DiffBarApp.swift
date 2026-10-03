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
            guard store.lastScan != nil, count > 0 else {
                let symbol = store.lastScan == nil ? "ellipsis.circle"
                    : store.failedCount > 0 ? "exclamationmark.triangle" : "checkmark.circle"
                statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "DiffBar")
                return
            }
            statusItem.button?.image = StatusImage.summary(
                lines: store.lineTotals, repos: count, files: store.changedFileCount, failed: store.failedCount > 0
            )
        } onChange: {
            Task { @MainActor [weak self] in self?.renderStatusItem() }
        }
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

/// Matches Codex Bar's menu bar style: a fixed 22pt height, solid values over faded labels, and
/// the same two fill strengths. Two lines instead of three leave room for larger text.
@MainActor
enum StatusImage {
    private static let height: CGFloat = 22
    private static let ring: CGFloat = 15
    private static let gap: CGFloat = 4
    private static let valueFont = NSFont.systemFont(ofSize: 9, weight: .medium)
    private static let labelFont = NSFont.systemFont(ofSize: 9, weight: .semibold)

    /// A ring split into added and removed lines, beside "N repos" over "N files". Drawn on demand,
    /// so label colors follow the menu bar's current appearance.
    static func summary(lines: LineDelta, repos: Int, files: Int, failed: Bool) -> NSImage {
        let top = plural(repos, "repo")
        let bottom = plural(files, "file")
        let width = ceil(ring + gap + max(textWidth(top, valueFont), textWidth(bottom, labelFont)))
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            let box = NSRect(x: 0, y: (height - ring) / 2, width: ring, height: ring)
            if failed {
                NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(paletteColors: [.systemYellow]))?
                    .draw(in: box)
            } else {
                drawRing(in: box.insetBy(dx: 1.5, dy: 1.5), lines: lines)
            }
            let label = NSColor.labelColor
            drawText(top, valueFont, label, ring + gap, 10.5)
            drawText(bottom, labelFont, label.withAlphaComponent(0.65), ring + gap, 0.5)
            return true
        }
        image.accessibilityDescription = "DiffBar, \(top) and \(bottom) changed, "
            + "\(lines.added) lines added and \(lines.removed) removed"
        return image
    }

    /// Clockwise from twelve o'clock: the added share at 0.6, then the removed share at 0.15, with a
    /// gap at each join. With nothing removed (or no line counts) it's one unbroken ring.
    private static func drawRing(in rect: NSRect, lines: LineDelta) {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        let radius = rect.width / 2
        let lineWidth: CGFloat = 3
        let total = lines.added + lines.removed
        let added = total == 0 ? 360 : 360 * CGFloat(lines.added) / CGFloat(total)
        // Round caps reach past each end, so the gap is a cap's width plus the visible space between.
        let gap = (lineWidth + 1.25) / radius * 180 / .pi
        func arc(from start: CGFloat, sweep: CGFloat, _ alpha: CGFloat) {
            let path = NSBezierPath()
            let trimmed = sweep >= 360 ? 360 : max(0, sweep - gap)
            let from = 90 - start - (sweep >= 360 ? 0 : gap / 2)
            path.appendArc(withCenter: center, radius: radius, startAngle: from, endAngle: from - trimmed, clockwise: true)
            path.lineWidth = lineWidth
            path.lineCapStyle = .round
            NSColor.labelColor.withAlphaComponent(alpha).setStroke()
            path.stroke()
        }
        if added > 0 { arc(from: 0, sweep: added, 0.6) }
        if added < 360 { arc(from: added, sweep: 360 - added, 0.15) }
    }

    private static func plural(_ count: Int, _ word: String) -> String {
        "\(count) \(word)\(count == 1 ? "" : "s")"
    }

    private static func textWidth(_ text: String, _ font: NSFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    private static func drawText(_ text: String, _ font: NSFont, _ color: NSColor, _ x: CGFloat, _ y: CGFloat) {
        (text as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [.font: font, .foregroundColor: color])
    }
}
