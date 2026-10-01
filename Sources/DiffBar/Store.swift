import Foundation
import Observation

@MainActor @Observable
final class Store {
    private(set) var repos: [Repo] = []
    private(set) var lastScan: Date?
    private(set) var isScanning = false

    let root = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Documents")

    var dirtyRepos: [Repo] { repos.filter { !$0.files.isEmpty } }
    var changedFileCount: Int { repos.reduce(0) { $0 + $1.files.count } }

    init() {
        Task {
            while true {
                await refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    func refresh() async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }

        let root = root
        let urls = await Task.detached(priority: .utility) { RepoFinder.find(in: root) }.value
        let found = await withTaskGroup(of: Repo?.self) { group in
            for url in urls { group.addTask { await Git.status(of: url) } }
            var found: [Repo] = []
            for await repo in group { if let repo { found.append(repo) } }
            return found
        }
        repos = found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        lastScan = .now
    }
}
