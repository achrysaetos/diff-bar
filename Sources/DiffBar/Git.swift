import Foundation

enum ChangeKind: Sendable {
    case modified, added, deleted, renamed, copied, typeChanged, untracked, conflicted

    var letter: String {
        switch self {
        case .modified: "M"
        case .added: "A"
        case .deleted: "D"
        case .renamed: "R"
        case .copied: "C"
        case .typeChanged: "T"
        case .untracked: "U"
        case .conflicted: "!"
        }
    }

    init(x: Character, y: Character) {
        if x == "?" {
            self = .untracked
        } else if x == "U" || y == "U" || (x == "A" && y == "A") || (x == "D" && y == "D") {
            self = .conflicted
        } else {
            switch x == " " ? y : x {
            case "A": self = .added
            case "D": self = .deleted
            case "R": self = .renamed
            case "C": self = .copied
            case "T": self = .typeChanged
            default: self = .modified
            }
        }
    }
}

struct ChangedFile: Sendable, Hashable, Identifiable {
    let path: String
    let kind: ChangeKind
    let staged: Bool
    /// Nil for binary files, untracked folders, and repos without a first commit.
    var lines: LineDelta?
    var id: String { path }
}

struct LineDelta: Sendable, Hashable {
    let added: Int
    let removed: Int
}

struct BranchState: Sendable, Hashable {
    var name: String
    var hasUpstream = false
    /// False when the repo has no remote at all; `ahead` then counts every commit.
    var hasRemote = true
    /// Commits not on the upstream, or on no remote at all when the branch has no upstream.
    var ahead = 0
    /// Counted against the last fetch; DiffBar never fetches.
    var behind = 0
    /// Also true mid-rebase, when HEAD is detached until the rebase finishes.
    var isDetached = false
}

struct Repo: Sendable, Identifiable {
    enum Status: Sendable {
        case ok(branch: BranchState, files: [ChangedFile])
        case failed(reason: String)
    }

    let url: URL
    let status: Status
    /// Newest modification among the changed files and the last commit or checkout.
    var lastActivity: Date = .distantPast
    var id: URL { url }
    var name: String { url.lastPathComponent }

    var files: [ChangedFile] {
        if case .ok(_, let files) = status { files } else { [] }
    }

    var hasWork: Bool {
        guard case .ok(let branch, let files) = status else { return false }
        return !files.isEmpty || branch.ahead > 0 || branch.behind > 0
    }

    var needsAttention: Bool {
        if case .failed = status { true } else { hasWork }
    }

    /// `git add --all` marks conflicts resolved with their markers still in the files, and a detached
    /// HEAD usually means a rebase is in progress, so neither state offers a commit.
    var canCommit: Bool {
        guard case .ok(let branch, let files) = status else { return false }
        return !files.isEmpty && !branch.isDetached && !files.contains { $0.kind == .conflicted }
    }

    var canRevert: Bool { !files.isEmpty }

    var canPush: Bool {
        guard case .ok(let branch, _) = status else { return false }
        return branch.hasRemote && !branch.isDetached
    }
}

/// Parses `git status --porcelain=v1 -z -b`.
enum Porcelain {
    static func parse(_ output: String) -> (branch: BranchState, files: [ChangedFile]) {
        var entries = output.split(separator: "\0", omittingEmptySubsequences: true)[...]
        var branch = BranchState(name: "")
        if let header = entries.first, header.hasPrefix("## ") {
            branch = branchState(header.dropFirst(3))
            entries = entries.dropFirst()
        }
        var files: [ChangedFile] = []
        while let entry = entries.popFirst() {
            guard entry.count > 3 else { continue }
            let x = entry[entry.startIndex]
            let y = entry[entry.index(after: entry.startIndex)]
            files.append(ChangedFile(
                path: String(entry.dropFirst(3)),
                kind: ChangeKind(x: x, y: y),
                staged: x != " " && x != "?"
            ))
            // Renames and copies, staged or in the worktree, carry the original path as a separate entry.
            if "RC".contains(x) || "RC".contains(y) { _ = entries.popFirst() }
        }
        return (branch, files)
    }

    /// `main...origin/main [ahead 1, behind 2]`, `main`, `No commits yet on main`, or `HEAD (no branch)`.
    static func branchState(_ header: Substring) -> BranchState {
        if header.hasPrefix("HEAD (no branch)") { return BranchState(name: "detached", isDetached: true) }
        var header = header
        for prefix in ["No commits yet on ", "Initial commit on "] where header.hasPrefix(prefix) {
            header = header.dropFirst(prefix.count)
        }
        let names = header.prefix { $0 != " " }
        let tracking = names.range(of: "...")
        var state = BranchState(name: String(tracking.map { names[..<$0.lowerBound] } ?? names))
        state.hasUpstream = tracking != nil && !header.contains("[gone]")
        if let open = header.firstIndex(of: "["), let close = header.lastIndex(of: "]"), open < close {
            for part in header[header.index(after: open)..<close].split(separator: ", ") {
                let words = part.split(separator: " ")
                guard words.count == 2, let count = Int(words[1]) else { continue }
                if words[0] == "ahead" { state.ahead = count }
                if words[0] == "behind" { state.behind = count }
            }
        }
        return state
    }

    /// Parses `git diff --numstat -z --no-renames`. Binary files report `-` and are left out.
    static func lineDeltas(_ output: String) -> [String: LineDelta] {
        var deltas: [String: LineDelta] = [:]
        for entry in output.split(separator: "\0") {
            let fields = entry.split(separator: "\t", maxSplits: 2)
            guard fields.count == 3, let added = Int(fields[0]), let removed = Int(fields[1]) else { continue }
            deltas[String(fields[2])] = LineDelta(added: added, removed: removed)
        }
        return deltas
    }
}

enum RepoFinder {
    /// Dependency and build-output folders: never searched for repos, and churn inside them never triggers a rescan.
    static let ignoredDirectories: Set<String> = [
        "node_modules", "Pods", "DerivedData", "build", "dist", "vendor", "target",
        ".build", ".next", ".turbo", ".cache",
    ]

    static func isIgnored(_ path: String) -> Bool {
        path.split(separator: "/").contains { ignoredDirectories.contains(String($0)) }
    }

    static func find(in root: URL, maxDepth: Int = 4) -> [URL] {
        let fm = FileManager.default
        // Keep descending into repos: people nest clones inside other repos.
        let here = fm.fileExists(atPath: root.appending(path: ".git").path) ? [root] : []
        guard maxDepth > 0,
              let children = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
              )
        else { return here }
        return here + children.flatMap { child -> [URL] in
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true,
                  values?.isPackage != true,
                  values?.isSymbolicLink != true,
                  !ignoredDirectories.contains(child.lastPathComponent)
            else { return [] }
            return find(in: child, maxDepth: maxDepth - 1)
        }
    }
}

enum Git {
    static let timeout: Duration = .seconds(10)

    static func status(of url: URL) async -> Repo {
        switch await git(url, ["status", "--porcelain=v1", "-z", "-b"]) {
        case .success(let output):
            var (branch, files) = Porcelain.parse(output)
            if !files.isEmpty {
                files = await withLineDeltas(files, in: url)
            }
            if !branch.hasUpstream, case .success(let remotes) = await git(url, ["remote"]) {
                branch.hasRemote = !remotes.isEmpty
                let unpushed = branch.hasRemote ? ["HEAD", "--not", "--remotes"] : ["HEAD"]
                if case .success(let count) = await git(url, ["rev-list", "--count"] + unpushed) {
                    branch.ahead = Int(count.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                }
            }
            return Repo(url: url, status: .ok(branch: branch, files: files), lastActivity: lastActivity(of: files, in: url))
        case .failure(let error):
            return Repo(url: url, status: .failed(reason: error.message))
        }
    }

    /// Stages every change git sees that isn't ignored, untracked files included, then commits.
    static func commitAll(_ repo: URL, message: String) async -> Result<String, RunError> {
        if case .failure(let error) = await git(repo, ["add", "--all"]) { return .failure(error) }
        return await git(repo, ["commit", "--quiet", "--message", message], timeout: .seconds(60))
    }

    /// Discards every change for good: tracked files go back to HEAD and untracked files are deleted.
    /// Ignored files and nested repos are left alone.
    static func revertAll(_ repo: URL) async -> Result<String, RunError> {
        if case .failure(let error) = await git(repo, ["reset", "--hard", "--quiet"]) { return .failure(error) }
        return await git(repo, ["clean", "-d", "--force", "--quiet"])
    }

    /// `Update a.swift, b.swift and 3 more files`
    static func commitMessage(for files: [ChangedFile]) -> String {
        let names = files.map { URL(filePath: $0.path).lastPathComponent }
        let shown = names.prefix(3).joined(separator: ", ")
        return names.count > 3 ? "Update \(shown) and \(names.count - 3) more files" : "Update \(shown)"
    }

    /// A branch without an upstream is published to `origin` (or the only remote) and starts tracking it.
    /// GIT_TERMINAL_PROMPT=0 makes a missing credential fail fast; the app has no terminal to answer a prompt.
    static func push(_ repo: URL, branch: BranchState) async -> Result<String, RunError> {
        var arguments = ["push"]
        if !branch.hasUpstream {
            let remotes = (try? await git(repo, ["remote"]).get())?.split(separator: "\n") ?? []
            guard let remote = remotes.contains("origin") ? "origin" : remotes.first.map(String.init) else {
                return .failure(RunError(message: "No remote to push to"))
            }
            arguments += ["--set-upstream", remote, branch.name]
        }
        return await git(repo, arguments, timeout: .seconds(60), environment: ["GIT_TERMINAL_PROMPT": "0"])
    }

    /// Hooks need Homebrew's tools on PATH, which an app launched from Finder or at login doesn't inherit.
    private static let hookPath =
        "/opt/homebrew/bin:/usr/local/bin:" + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")

    /// --no-optional-locks keeps background scans from racing the user's own git commands for index.lock.
    private static func git(
        _ repo: URL, _ arguments: [String], timeout: Duration = timeout, environment: [String: String] = [:]
    ) async -> Result<String, RunError> {
        await run(
            URL(filePath: "/usr/bin/git"), ["--no-optional-locks", "-C", repo.path] + arguments,
            timeout: timeout, environment: environment.merging(["PATH": hookPath]) { current, _ in current }
        )
    }

    /// Tracked files come from one `git diff` against HEAD (staged and unstaged together);
    /// untracked files have no diff, so their lines are counted directly.
    private static func withLineDeltas(_ files: [ChangedFile], in repo: URL) async -> [ChangedFile] {
        let tracked = (try? await git(repo, ["diff", "--numstat", "-z", "--no-renames", "HEAD"]).get())
            .map(Porcelain.lineDeltas) ?? [:]
        return files.map { file in
            var file = file
            file.lines = file.kind == .untracked ? untrackedLines(repo.appending(path: file.path)) : tracked[file.path]
            return file
        }
    }

    private static func untrackedLines(_ url: URL) -> LineDelta? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? .max) <= 1_000_000,
              let data = try? Data(contentsOf: url)
        else { return nil }
        // Scanning the raw buffer is ~15x faster than Data's per-byte methods, which matters when
        // thousands of untracked files are recounted on every rescan.
        return data.withUnsafeBytes { bytes -> LineDelta? in
            guard let start = bytes.baseAddress else { return LineDelta(added: 0, removed: 0) }
            guard memchr(start, 0, bytes.count) == nil else { return nil }
            let newlines = bytes.reduce(0) { $0 + ($1 == UInt8(ascii: "\n") ? 1 : 0) }
            return LineDelta(added: newlines + (bytes.last == UInt8(ascii: "\n") ? 0 : 1), removed: 0)
        }
    }

    /// `.git/logs/HEAD` is touched by every commit, checkout, and reset, which covers repos whose
    /// only pending work is unpushed commits.
    private static func lastActivity(of files: [ChangedFile], in repo: URL) -> Date {
        let urls = files.filter { $0.kind != .deleted }.map { repo.appending(path: $0.path) }
            + [repo.appending(path: ".git/logs/HEAD")]
        return urls.compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
            .max() ?? .distantPast
    }

    struct RunError: Error {
        let message: String
    }

    static func run(
        _ executable: URL, _ arguments: [String], timeout: Duration, environment: [String: String] = [:]
    ) async -> Result<String, RunError> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: runBlocking(executable, arguments, timeout: timeout, environment: environment))
            }
        }
    }

    private static func runBlocking(
        _ executable: URL, _ arguments: [String], timeout: Duration, environment: [String: String]
    ) -> Result<String, RunError> {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        do { try process.run() } catch {
            return .failure(RunError(message: error.localizedDescription))
        }
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [process] in
            if process.isRunning { process.terminate() }
        }
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let errorOutput = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        if process.terminationReason == .uncaughtSignal {
            return .failure(RunError(message: "Timed out after \(timeout)"))
        }
        guard process.terminationStatus == 0 else {
            // Push failures put the useful line after a "To <remote>" preamble, so keep everything but hints.
            let lines = String(decoding: errorOutput, as: UTF8.self).split(separator: "\n").filter { !$0.hasPrefix("hint:") }
            let message = lines.isEmpty ? "git exited with \(process.terminationStatus)" : lines.joined(separator: "\n")
            return .failure(RunError(message: message))
        }
        return .success(String(decoding: output, as: UTF8.self))
    }
}
