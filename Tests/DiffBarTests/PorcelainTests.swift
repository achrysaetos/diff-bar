import Foundation
import Testing
@testable import DiffBar

@Test func parsesBranchAndEntries() {
    let output = "## main...origin/main [ahead 1]\0 M src/a.swift\0M  staged.txt\0?? new dir/\0 D gone.txt\0"
    let (branch, files) = Porcelain.parse(output)
    #expect(branch == "main")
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
    #expect(branch == "trunk")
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
