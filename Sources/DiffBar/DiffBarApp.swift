import AppKit
import ServiceManagement
import SwiftUI

@main
struct DiffBarApp: App {
    @State private var store = Store()

    var body: some Scene {
        MenuBarExtra {
            PanelView(store: store)
        } label: {
            let count = store.changedFileCount
            Image(systemName: store.lastScan == nil ? "ellipsis.circle"
                  : store.failedCount > 0 ? "exclamationmark.triangle"
                  : count == 0 ? "checkmark.circle" : "arrow.triangle.branch")
            if count > 0 { Text("\(count)") }
        }
        .menuBarExtraStyle(.window)
    }
}

struct PanelView: View {
    let store: Store
    @State private var contentHeight: CGFloat = 0
    @State private var panelHeight: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            if store.reposNeedingAttention.isEmpty {
                ContentUnavailableView(
                    store.lastScan == nil ? "Scanning…" : "All clean",
                    systemImage: store.lastScan == nil ? "magnifyingglass" : "checkmark.circle",
                    description: Text("\(store.repos.count) repos in ~/Documents")
                )
                .frame(height: 180)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(store.reposNeedingAttention) { RepoSection(repo: $0) }
                    }
                    .padding(12)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .frame(height: min(contentHeight, 520))
            }
            Divider()
            Footer(store: store)
        }
        .frame(width: 400)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panelHeight = $0 }
        .background(WindowHeightFitter(height: panelHeight))
        .task { store.requestFullScan() }
    }
}

/// MenuBarExtra's window grows with its content but never shrinks, leaving a see-through gap
/// when the list gets shorter. Resize it ourselves, keeping the top edge pinned under the menu bar.
struct WindowHeightFitter: NSViewRepresentable {
    let height: CGFloat

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        guard let window = view.window, height > 0 else { return }
        let target = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 1, height: height)).height
        var frame = window.frame
        guard abs(frame.height - target) > 0.5 else { return }
        frame.origin.y = frame.maxY - target
        frame.size.height = target
        window.setFrame(frame, display: true)
    }
}

struct RepoSection: View {
    let repo: Repo
    private let visibleLimit = 50

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                openInCursor([repo.url])
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill").foregroundStyle(.secondary)
                    Text(repo.name).fontWeight(.semibold)
                    switch repo.status {
                    case .ok(let branch, let files):
                        Text(branch).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text("\(files.count)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    case .failed:
                        Spacer()
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    }
                }
            }
            .buttonStyle(RowButtonStyle())
            .help(repo.url.path)
            .contextMenu {
                Button("Reveal in Finder") { NSWorkspace.shared.open(repo.url) }
            }

            if case .failed(let reason) = repo.status {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.leading, 30)
            }

            ForEach(repo.files.prefix(visibleLimit)) { file in
                FileRow(file: file, repoURL: repo.url)
            }
            if repo.files.count > visibleLimit {
                Text("+\(repo.files.count - visibleLimit) more")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 30)
            }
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
            }
            .padding(.leading, 6)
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
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        HStack(spacing: 10) {
            if let lastScan = store.lastScan {
                Text("\(store.reposNeedingAttention.count) of \(store.repos.count) repos · \(lastScan, style: .relative) ago")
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
            Menu {
                Toggle("Launch at Login", isOn: $launchAtLogin)
                Divider()
                Button("Quit DiffBar") { NSApp.terminate(nil) }.keyboardShortcut("q")
            } label: {
                Image(systemName: "gearshape")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .onChange(of: launchAtLogin) { _, enabled in
            do {
                if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                launchAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }
}
