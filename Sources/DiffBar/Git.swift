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
    var id: String { path }
}

struct Repo: Sendable, Identifiable {
    enum Status: Sendable {
        case ok(branch: String, files: [ChangedFile])
        case failed(reason: String)
    }

    let url: URL
    let status: Status
    var id: URL { url }
    var name: String { url.lastPathComponent }

    var files: [ChangedFile] {
        if case .ok(_, let files) = status { files } else { [] }
    }

    var needsAttention: Bool {
        if case .failed = status { true } else { !files.isEmpty }
    }
}

/// Parses `git status --porcelain=v1 -z -b`.
enum Porcelain {
    static func parse(_ output: String) -> (branch: String, files: [ChangedFile]) {
        var entries = output.split(separator: "\0", omittingEmptySubsequences: true)[...]
        var branch = ""
        if let header = entries.first, header.hasPrefix("## ") {
            branch = branchName(header.dropFirst(3))
            entries = entries.dropFirst()
        }
        var files: [ChangedFile] = []
        while let entry = entries.popFirst() {
            guard entry.count > 3 else { continue }
            let x = entry[entry.startIndex]
            let y = entry[entry.index(after: entry.startIndex)]
            let kind = ChangeKind(x: x, y: y)
            files.append(ChangedFile(
                path: String(entry.dropFirst(3)),
                kind: kind,
                staged: x != " " && x != "?"
            ))
            // Renames and copies carry the original path as a separate NUL-terminated entry.
            if x == "R" || x == "C" { _ = entries.popFirst() }
        }
        return (branch, files)
    }

    private static func branchName(_ header: Substring) -> String {
        for prefix in ["No commits yet on ", "Initial commit on "] where header.hasPrefix(prefix) {
            return String(header.dropFirst(prefix.count))
        }
        if header.hasPrefix("HEAD (no branch)") { return "detached" }
        return String(header.prefix { $0 != "." && $0 != " " })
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
        // --no-optional-locks keeps background scans from racing the user's own git commands for index.lock.
        let result = await run(
            URL(filePath: "/usr/bin/git"),
            ["--no-optional-locks", "-C", url.path, "status", "--porcelain=v1", "-z", "-b"],
            timeout: timeout
        )
        switch result {
        case .success(let output):
            let parsed = Porcelain.parse(output)
            return Repo(url: url, status: .ok(branch: parsed.branch, files: parsed.files))
        case .failure(let error):
            return Repo(url: url, status: .failed(reason: error.message))
        }
    }

    struct RunError: Error {
        let message: String
    }

    static func run(_ executable: URL, _ arguments: [String], timeout: Duration) async -> Result<String, RunError> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: runBlocking(executable, arguments, timeout: timeout))
            }
        }
    }

    private static func runBlocking(_ executable: URL, _ arguments: [String], timeout: Duration) -> Result<String, RunError> {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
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
            let message = String(decoding: errorOutput, as: UTF8.self)
                .split(separator: "\n").first.map(String.init) ?? "git exited with \(process.terminationStatus)"
            return .failure(RunError(message: message))
        }
        return .success(String(decoding: output, as: UTF8.self))
    }
}
