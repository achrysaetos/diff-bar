import Foundation
import Observation

enum RepoAction {
    case commit, commitAndPush, push, revert
}

@MainActor @Observable
final class Store {
    private(set) var lastScan: Date?
    private(set) var isScanning = false
    private var reposByURL: [URL: Repo] = [:]

    // Work requested while a scan is running waits here; requests merge, so a burst of
    // file events becomes one follow-up pass instead of overlapping scans.
    private var fullScanPending = false
    private var pendingRepos: Set<URL> = []

    private(set) var busy: Set<URL> = []
    /// Cleared by the next action, or once the repo has nothing left to commit or push.
    private(set) var actionErrors: [URL: String] = [:]

    @ObservationIgnored private var watcher: FolderWatcher?

    let root = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Documents")
    private nonisolated static let maxConcurrentGit = 8
    private static let fallbackInterval: Duration = .seconds(300)

    var repoCount: Int { reposByURL.count }
    /// Most recently worked-on first, so current work sits above forgotten leftovers.
    var reposNeedingAttention: [Repo] {
        reposByURL.values.filter(\.needsAttention).sorted { $0.lastActivity > $1.lastActivity }
    }
    var changedRepoCount: Int { reposByURL.values.count(where: \.hasWork) }
    var changedFileCount: Int { reposByURL.values.reduce(0) { $0 + $1.files.count } }
    var unpushedCommitCount: Int {
        reposByURL.values.reduce(0) { total, repo in
            if case .ok(let branch, _) = repo.status { total + branch.ahead } else { total }
        }
    }
    var lineTotals: LineDelta {
        let lines = reposByURL.values.flatMap(\.files).compactMap(\.lines)
        return LineDelta(added: lines.reduce(0) { $0 + $1.added }, removed: lines.reduce(0) { $0 + $1.removed })
    }
    var failedCount: Int {
        reposByURL.values.count { if case .failed = $0.status { true } else { false } }
    }

    init() {
        watcher = FolderWatcher(root: root) { [weak self] paths in self?.filesChanged(paths) }
        // File events catch nearly everything; the slow full scan picks up newly cloned repos
        // and anything FSEvents dropped.
        Task {
            while true {
                requestFullScan()
                try? await Task.sleep(for: Self.fallbackInterval)
            }
        }
    }

    func perform(_ action: RepoAction, on repo: Repo) {
        guard case .ok(let branch, let files) = repo.status, !busy.contains(repo.url),
              action == .revert ? repo.canRevert
                : (action == .push || repo.canCommit) && (action == .commit || repo.canPush)
        else { return }
        busy.insert(repo.url)
        actionErrors[repo.url] = nil
        Task {
            var failure: Git.RunError?
            if action == .revert, case .failure(let error) = await Git.revertAll(repo.url) {
                failure = error
            }
            if action == .commit || action == .commitAndPush,
               case .failure(let error) = await Git.commitAll(repo.url, message: Git.commitMessage(for: files)) {
                failure = error
            }
            if action == .push || action == .commitAndPush, failure == nil,
               case .failure(let error) = await Git.push(repo.url, branch: branch) {
                failure = error
            }
            actionErrors[repo.url] = failure?.message
            busy.remove(repo.url)
            pendingRepos.insert(repo.url)
            drain()
        }
    }

    func requestFullScan() {
        fullScanPending = true
        drain()
    }

    private func filesChanged(_ paths: [String]) {
        let known = reposByURL.keys.map { ($0, $0.path + "/") }
        var touched: Set<URL> = []
        for path in paths where !RepoFinder.isIgnored(path) {
            let dir = path.hasSuffix("/") ? path : path + "/"
            // Longest match wins so edits in a nested clone rescan that clone, not its parent.
            if let repo = known.filter({ dir.hasPrefix($0.1) }).max(by: { $0.1.count < $1.1.count }) {
                touched.insert(repo.0)
            }
        }
        guard !touched.isEmpty else { return }
        pendingRepos.formUnion(touched)
        drain()
    }

    private func drain() {
        guard !isScanning else { return }
        isScanning = true
        Task {
            while fullScanPending || !pendingRepos.isEmpty {
                if fullScanPending {
                    fullScanPending = false
                    pendingRepos = []
                    let root = root
                    let urls = await Task.detached(priority: .utility) { RepoFinder.find(in: root) }.value
                    let found = await Self.statuses(of: urls)
                    reposByURL = Dictionary(found.map { ($0.url, $0) }, uniquingKeysWith: { a, _ in a })
                } else {
                    let deleted = pendingRepos.filter {
                        !FileManager.default.fileExists(atPath: $0.appending(path: ".git").path)
                    }
                    for url in deleted { reposByURL[url] = nil }
                    let urls = Array(pendingRepos.subtracting(deleted))
                    pendingRepos = []
                    for repo in await Self.statuses(of: urls) { reposByURL[repo.url] = repo }
                }
                actionErrors = actionErrors.filter { reposByURL[$0.key]?.hasWork == true }
                lastScan = .now
            }
            isScanning = false
        }
    }

    private nonisolated static func statuses(of urls: [URL]) async -> [Repo] {
        await withTaskGroup(of: Repo.self) { group in
            var remaining = urls[...]
            for url in remaining.prefix(maxConcurrentGit) {
                group.addTask { await Git.status(of: url) }
            }
            remaining = remaining.dropFirst(maxConcurrentGit)
            var found: [Repo] = []
            for await repo in group {
                found.append(repo)
                if let next = remaining.popFirst() {
                    group.addTask { await Git.status(of: next) }
                }
            }
            return found
        }
    }
}
