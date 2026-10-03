import Foundation
import Testing
@testable import DiffBar

@Test func parsesBranchAndEntries() {
    let output = "## main...origin/main [ahead 1]\0 M src/a.swift\0M  staged.txt\0?? new dir/\0 D gone.txt\0"
    let (branch, files) = Porcelain.parse(output)
    #expect(branch == BranchState(name: "main", hasUpstream: true, ahead: 1))
    #expect(files.map(\.path) == ["src/a.swift", "staged.txt", "new dir/", "gone.txt"])
    #expect(files.map(\.kind) == [.modified, .modified, .untracked, .deleted])
    #expect(files.map(\.staged) == [false, true, false, false])
}

@Test func renameSkipsOriginalPath() {
    let (_, files) = Porcelain.parse("## dev\0R  new.txt\0old.txt\0A  added.txt\0")
    #expect(files.map(\.path) == ["new.txt", "added.txt"])
    #expect(files.map(\.kind) == [.renamed, .added])
}

@Test func conflictsAndUnbornBranch() {
    let (branch, files) = Porcelain.parse("## No commits yet on trunk\0UU both.txt\0AA twin.txt\0")
    #expect(branch.name == "trunk")
    #expect(files.allSatisfy { $0.kind == .conflicted })
}

@Test func runKillsHungProcessAtTimeout() async {
    let start = ContinuousClock.now
    let result = await Git.run(URL(filePath: "/bin/sleep"), ["30"], timeout: .milliseconds(300))
    guard case .failure(let error) = result else { Issue.record("expected timeout"); return }
    #expect(error.message.hasPrefix("Timed out"))
    #expect(ContinuousClock.now - start < .seconds(5))
}

@Test func nonRepoReportsFailureInsteadOfClean() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let repo = await Git.status(of: dir)
    guard case .failed(let reason) = repo.status else { Issue.record("expected failure"); return }
    #expect(reason.contains("not a git repository"))
}

@Test func branchHeaderVariants() {
    #expect(Porcelain.branchState("release/1.2...origin/release/1.2 [ahead 2, behind 3]")
        == BranchState(name: "release/1.2", hasUpstream: true, ahead: 2, behind: 3))
    #expect(Porcelain.branchState("feature") == BranchState(name: "feature"))
    #expect(Porcelain.branchState("feature...origin/feature [gone]") == BranchState(name: "feature"))
    #expect(Porcelain.branchState("No commits yet on main...origin/main") == BranchState(name: "main", hasUpstream: true))
    #expect(Porcelain.branchState("HEAD (no branch)") == BranchState(name: "detached", isDetached: true))
}

@Test func worktreeRenameSkipsOriginalPath() {
    let (_, files) = Porcelain.parse("## main\0 R renamed.txt\0original.txt\0")
    #expect(files.map(\.path) == ["renamed.txt"])
}

@Test func numstatSkipsBinaryFiles() {
    let deltas = Porcelain.lineDeltas("1\t3\tf.txt\0-\t-\tb.bin\0")
    #expect(deltas == ["f.txt": LineDelta(added: 1, removed: 3)])
}

@Test func statusReportsSyncAndLineCounts() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let work = root.appending(path: "work")
    func sh(_ script: String) async throws {
        _ = try await Git.run(URL(filePath: "/bin/sh"), ["-c", "set -e; " + script], timeout: .seconds(10)).get()
    }
    try await sh("""
        mkdir -p '\(work.path)' && cd '\(root.path)' && git init -q --bare remote.git && cd work && git init -q -b main
        git config user.email t@t && git config user.name t
        printf 'a\\nb\\n' > f.txt && git add . && git commit -qm 1
        git remote add origin ../remote.git && git push -qu origin main
        echo c >> f.txt && git commit -qam 2
        printf 'x\\n' > f.txt && printf 'n1\\nn2\\nn3' > new.txt
        """)
    let repo = await Git.status(of: work)
    guard case .ok(let branch, let files) = repo.status else { Issue.record("expected ok"); return }
    #expect(branch == BranchState(name: "main", hasUpstream: true, ahead: 1))
    #expect(files.first { $0.path == "f.txt" }?.lines == LineDelta(added: 1, removed: 3))
    #expect(files.first { $0.path == "new.txt" }?.lines == LineDelta(added: 3, removed: 0))
    #expect(repo.lastActivity > .now.addingTimeInterval(-60))

    try await sh("cd '\(work.path)' && git checkout -q . && rm new.txt && git checkout -qb feature && git commit -q --allow-empty -m 3")
    let unpublished = await Git.status(of: work)
    guard case .ok(let feature, let clean) = unpublished.status else { Issue.record("expected ok"); return }
    #expect(clean.isEmpty)
    #expect(feature == BranchState(name: "feature", hasUpstream: false, ahead: 2))
    #expect(unpublished.needsAttention)

    try await sh("cd '\(work.path)' && git remote remove origin")
    let local = await Git.status(of: work)
    guard case .ok(let noRemote, _) = local.status else { Issue.record("expected ok"); return }
    #expect(noRemote == BranchState(name: "feature", hasRemote: false, ahead: 3))
    #expect(local.needsAttention)
}

@Test func pushSendsCommitsAndPublishesNewBranches() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let work = root.appending(path: "work")
    func sh(_ script: String) async throws {
        _ = try await Git.run(URL(filePath: "/bin/sh"), ["-c", "set -e; " + script], timeout: .seconds(10)).get()
    }
    func branch() async throws -> BranchState {
        guard case .ok(let branch, _) = await Git.status(of: work).status else { throw CancellationError() }
        return branch
    }
    try await sh("""
        mkdir -p '\(work.path)' && cd '\(root.path)' && git init -q --bare remote.git && cd work && git init -q -b main
        git config user.email t@t && git config user.name t
        git commit -q --allow-empty -m 1 && git remote add origin ../remote.git && git push -qu origin main
        git commit -q --allow-empty -m 2
        """)
    #expect(try await branch().ahead == 1)
    _ = try await Git.push(work, branch: branch()).get()
    #expect(try await branch() == BranchState(name: "main", hasUpstream: true))

    try await sh("cd '\(work.path)' && git checkout -qb feature && git commit -q --allow-empty -m 3")
    #expect(try await branch() == BranchState(name: "feature", ahead: 1))
    _ = try await Git.push(work, branch: branch()).get()
    #expect(try await branch() == BranchState(name: "feature", hasUpstream: true))

    try await sh("""
        cd '\(root.path)' && git clone -q remote.git other && cd other && git config user.email t@t && git config user.name t
        git checkout -q feature && git commit -q --allow-empty -m theirs && git push -q
        cd ../work && git commit -q --allow-empty -m mine && git fetch -q
        """)
    guard case .failure(let error) = await Git.push(work, branch: try branch()) else {
        Issue.record("expected a rejected push"); return
    }
    #expect(error.message.contains("[rejected]"))
}

@Test func commitAllIncludesUntrackedFiles() async throws {
    let work = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: work) }
    _ = try await Git.run(URL(filePath: "/bin/sh"), ["-c", """
        set -e; mkdir -p '\(work.path)' && cd '\(work.path)' && git init -q -b main
        git config user.email t@t && git config user.name t
        echo a > tracked.txt && git add . && git commit -qm 1
        echo b >> tracked.txt && echo new > untracked.txt
        """], timeout: .seconds(10)).get()
    guard case .ok(_, let files) = await Git.status(of: work).status else { Issue.record("expected ok"); return }
    _ = try await Git.commitAll(work, message: Git.commitMessage(for: files)).get()

    guard case .ok(let branch, let after) = await Git.status(of: work).status else { Issue.record("expected ok"); return }
    #expect(after.isEmpty)
    #expect(branch == BranchState(name: "main", hasRemote: false, ahead: 2))
    let log = try await Git.run(URL(filePath: "/usr/bin/git"), ["-C", work.path, "log", "-1", "--format=%s"], timeout: .seconds(5)).get()
    #expect(log == "Update tracked.txt, untracked.txt\n")
}

@Test func commitMessageNamesUpToThreeFiles() {
    let files = ["a/one.swift", "two.md", "three.txt", "four.txt", "five.txt"].map {
        ChangedFile(path: $0, kind: .modified, staged: false)
    }
    #expect(Git.commitMessage(for: Array(files.prefix(1))) == "Update one.swift")
    #expect(Git.commitMessage(for: files) == "Update one.swift, two.md, three.txt and 2 more files")
}

@Test func conflictsAndDetachedHeadsCannotCommit() {
    func repo(_ branch: BranchState, _ kinds: [ChangeKind]) -> Repo {
        let files = kinds.enumerated().map { ChangedFile(path: "f\($0.offset)", kind: $0.element, staged: false) }
        return Repo(url: URL(filePath: "/r"), status: .ok(branch: branch, files: files))
    }
    let main = BranchState(name: "main", hasUpstream: true)
    #expect(repo(main, [.modified, .untracked]).canCommit)
    #expect(!repo(main, [.modified, .conflicted]).canCommit)
    #expect(!repo(main, []).canCommit)
    let detached = BranchState(name: "detached", isDetached: true)
    #expect(!repo(detached, [.modified]).canCommit)
    #expect(!repo(detached, []).canPush)
    #expect(!repo(BranchState(name: "main", hasRemote: false), []).canPush)
}

@Test func revertDiscardsChangesButKeepsIgnoredFiles() async throws {
    let work = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: work) }
    func sh(_ script: String) async throws -> String {
        try await Git.run(URL(filePath: "/bin/sh"), ["-c", "set -e; cd '\(work.path)'; " + script], timeout: .seconds(10)).get()
    }
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    _ = try await sh("""
        git init -q -b main && git config user.email t@t && git config user.name t
        echo a > tracked.txt && echo '*.log' > .gitignore && git add . && git commit -qm 1
        echo b >> tracked.txt && mkdir newdir && echo new > newdir/untracked.txt
        echo staged > staged.txt && git add staged.txt && echo keep > debug.log
        """)
    _ = try await Git.revertAll(work).get()
    #expect(await Git.status(of: work).files.isEmpty)
    #expect(try await sh("cat tracked.txt; ls") == "a\ndebug.log\ntracked.txt\n")
}

@Test func compactLineCounts() {
    #expect([0, 999, 1000, 1049, 1250, 9_960, 12_345, 1_234_567].map(StatusImage.compact)
        == ["0", "999", "1k", "1k", "1.3k", "10k", "12.3k", "1.2M"])
}

@Test func barShowsSizeAndKeepsSidesProportional() {
    let small = StatusImage.halfLengths(LineDelta(added: 120, removed: 40), half: 18)
    let large = StatusImage.halfLengths(LineDelta(added: 1200, removed: 310), half: 18)
    #expect(small.added < large.added)
    #expect(abs(small.removed / small.added - 40.0 / 120) < 0.001)
    #expect(abs(large.removed / large.added - 310.0 / 1200) < 0.001)
    #expect(StatusImage.halfLengths(LineDelta(added: 50_000, removed: 0), half: 18) == (0, 18))
    #expect(StatusImage.halfLengths(LineDelta(added: 9_000, removed: 1), half: 18).removed == 2)
    #expect(StatusImage.halfLengths(LineDelta(added: 0, removed: 0), half: 18) == (0, 0))
}
