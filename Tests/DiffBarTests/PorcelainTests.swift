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
    #expect(Porcelain.branchState("HEAD (no branch)") == BranchState(name: "detached"))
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
