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
    let url: URL
    let branch: String
    let files: [ChangedFile]
    var id: URL { url }
    var name: String { url.lastPathComponent }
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
    private static let skipped: Set<String> = [
        "node_modules", "Pods", "DerivedData", "build", "dist", "vendor", "target",
    ]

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
                  !skipped.contains(child.lastPathComponent)
            else { return [] }
            return find(in: child, maxDepth: maxDepth - 1)
        }
    }
}

enum Git {
    static func status(of url: URL) async -> Repo? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: statusBlocking(of: url))
            }
        }
    }

    private static func statusBlocking(of url: URL) -> Repo? {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/git")
        // --no-optional-locks keeps background polling from racing the user's own git commands for index.lock.
        process.arguments = ["--no-optional-locks", "-C", url.path, "status", "--porcelain=v1", "-z", "-b"]
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let parsed = Porcelain.parse(String(decoding: data, as: UTF8.self))
        return Repo(url: url, branch: parsed.branch, files: parsed.files)
    }
}
