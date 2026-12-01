@testable import GitBranchStatus
import Darwin
import Foundation
import Testing

@Suite("Models and app model", .serialized)
struct ModelsTests {
    @MainActor
    @Test
    func testStartingScanBCancelsActiveScanAAndRejectsItsUpdates() async throws {
        let rootURL = try makeTemporaryDirectory(prefix: "GitBranchStatusScanIsolation-")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let slowFolderURL = rootURL.appendingPathComponent("Slow")
        let fastFolderURL = rootURL.appendingPathComponent("Fast")
        try createSyntheticRepository(in: slowFolderURL)
        try createSyntheticRepository(in: fastFolderURL)

        let scriptURL = rootURL.appendingPathComponent("git-fixture.sh")
        let parentPIDURL = rootURL.appendingPathComponent("parent.pid")
        let childPIDURL = rootURL.appendingPathComponent("child.pid")
        try writeScannerFixture(
            to: scriptURL,
            slowParentPIDURL: parentPIDURL,
            slowChildPIDURL: childPIDURL
        )

        let scanner = RepositoryScanner(
            policy: RepositoryScanPolicy(fetchTimeout: .seconds(10)),
            git: GitCommandRunner(executableURL: scriptURL)
        )
        let model = AppModel(scanner: scanner)

        model.selectFolder(slowFolderURL)
        try await waitUntil(timeout: .seconds(2)) {
            FileManager.default.fileExists(atPath: childPIDURL.path)
        }

        model.selectFolder(fastFolderURL)
        try await waitUntil(timeout: .seconds(2)) {
            model.phase == .loaded && model.catalogScan?.folderURL == fastFolderURL
        }

        let parentPID = try processID(in: parentPIDURL)
        let childPID = try processID(in: childPIDURL)
        try await waitUntil(timeout: .seconds(2)) {
            !processExists(parentPID) && !processExists(childPID)
        }

        #expect(model.catalogScan?.folderURL == fastFolderURL)
        #expect(model.catalogScan?.projects.map(\.name) == ["Repository"])
        #expect(model.phase == .loaded)
        #expect(model.errorMessage == nil)
    }

    @Test
    func testRepositoryScanProgressDescribesCurrentAndFinishedChecks() {
        let checking = RepositoryScanProgress.checking(
            repositoryNames: ["GitBranchStatus"],
            completed: 2,
            total: 5
        )
        let checkingMany = RepositoryScanProgress.checking(
            repositoryNames: ["A", "B", "C", "D", "E"],
            completed: 0,
            total: 9
        )
        let finished = RepositoryScanProgress.finished(
            repositoryName: "GitBranchStatus",
            number: 2,
            total: 5
        )

        #expect(checking.message == "Checking GitBranchStatus (2 of 5 done)…")
        #expect(checkingMany.message == "Checking A, B, C and 2 more (0 of 9 done)…")
        #expect(!(checking.isFinished))
        #expect(finished.message == "Finished GitBranchStatus (2 of 5)")
        #expect(finished.isFinished)
    }

    @Test
    func testRepositoryScanProgressDescribesQualifiedRepositories() {
        let progress = RepositoryScanProgress.foundRepositories(
            githubRepositoryCount: 2,
            gitRepositoryCount: 3,
            candidateDirectoryCount: 8
        )

        #expect(progress.message == "Found 2 GitHub repositories among 3 Git repositories in 8 folders.")
        #expect(!(progress.isFinished))
    }

    @Test
    func testBranchComparisonClassifiesAllCommitRelationships() {
        #expect(BranchComparison.classify(ahead: 0, behind: 0) == .inSync)
        #expect(BranchComparison.classify(ahead: 3, behind: 0) == .localAhead)
        #expect(BranchComparison.classify(ahead: 0, behind: 2) == .remoteAhead)
        #expect(BranchComparison.classify(ahead: 4, behind: 1) == .diverged)
    }

    @Test
    func testUnknownBranchIsNotShownAsInSync() {
        let branch = BranchRecord(
            id: "unknown",
            name: "main",
            status: .unknown,
            localOID: "1234567890abcdef",
            remoteOID: "fedcba0987654321",
            aheadCount: nil,
            behindCount: nil
        )

        #expect(branch.statusDetail == "Could not compare commits")
        #expect(BranchFilter.attention.includes(branch))
        #expect(!(BranchFilter.inSync.includes(branch)))
    }

    @Test
    func testEmptyWarningsAreNotPresentedAsRepositoryProblems() {
        #expect(RepositoryWarnings.combine([]) == nil)
        #expect(RepositoryWarnings.combine([nil, "", "  \n  "]) == nil)

        let project = ProjectScan(
            id: "project",
            name: "Project",
            directoryURL: URL(fileURLWithPath: "/tmp/Project"),
            remoteName: "origin",
            remoteWebURL: URL(string: "https://github.com/example/project")!,
            branches: [],
            fetchedAt: Date(),
            warning: "\n"
        )

        #expect(project.warningMessage == nil)
    }

    @Test
    func testRepositoryWarningsAreTrimmedAndCombined() {
        #expect(
            RepositoryWarnings.combine(["  Fetch failed.  ", nil, "Compare failed.\n"])
                == "Fetch failed.\nCompare failed."
        )
    }

    @Test
    func testParsesHTTPSGitHubRemote() {
        let remote = GitHubRemote.parse("https://github.com/openai/codex.git")

        #expect(remote?.owner == "openai")
        #expect(remote?.repository == "codex")
        #expect(remote?.webURL.absoluteString == "https://github.com/openai/codex")
    }

    @Test
    func testParsesSCPStyleGitHubRemote() {
        let remote = GitHubRemote.parse("git@github.com:openai/codex.git")

        #expect(remote?.owner == "openai")
        #expect(remote?.repository == "codex")
    }

    @Test
    func testRejectsNonGitHubAndMalformedRemote() {
        #expect(GitHubRemote.parse("https://gitlab.com/openai/codex.git") == nil)
        #expect(GitHubRemote.parse("git@notgithub.com:openai/codex.git") == nil)
        #expect(GitHubRemote.parse("https://github.com/owner") == nil)
        #expect(GitHubRemote.parse("") == nil)
    }

    // MARK: - Review fixes

    @Test
    func testRescanKeepsProjectsThatAreNotYetRescanned() {
        let folderURL = URL(fileURLWithPath: "/tmp/Projects")
        let previous = Self.catalog(folderURL, projects: [
            Self.project("A", warning: "old"),
            Self.project("B", warning: "old"),
        ])
        let partial = Self.catalog(folderURL, projects: [Self.project("A", warning: "new")])

        let merged = CatalogScan.merging(partial, into: previous)
        #expect(merged.projects.map(\.name) == ["A", "B"])
        #expect(merged.projects.map(\.warning) == ["new", "old"])

        let otherFolder = Self.catalog(URL(fileURLWithPath: "/tmp/Other"), projects: [Self.project("C")])
        #expect(CatalogScan.merging(otherFolder, into: previous).projects.map(\.name) == ["C"])
        #expect(CatalogScan.merging(partial, into: nil).projects.map(\.name) == ["A"])
    }

    @MainActor
    @Test
    func testRescanDoesNotHideTheSelectedProject() async throws {
        let rootURL = try makeTemporaryDirectory(prefix: "GitBranchStatusRescan-")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        try createSyntheticRepository(named: "First", in: rootURL)
        try createSyntheticRepository(named: "Second", in: rootURL)

        let scriptURL = rootURL.appendingPathComponent("git-fixture.sh")
        let releaseURL = rootURL.appendingPathComponent("release")
        // Fetching "Second" waits until the test creates the release file.
        try writeExecutable(to: scriptURL, script: """
        #!/bin/sh
        if [ "$1" = "remote" ]; then
            if [ "$2" = "get-url" ]; then echo "https://github.com/example/repo.git"; else echo "origin"; fi
            exit 0
        fi
        if [ "$1" = "fetch" ]; then
            case "$PWD" in *Second) while [ ! -f "\(releaseURL.path)" ]; do /bin/sleep 0.02; done ;; esac
        fi
        exit 0
        """)
        try "".write(to: releaseURL, atomically: true, encoding: .utf8)

        let model = AppModel(scanner: RepositoryScanner(
            policy: RepositoryScanPolicy(fetchTimeout: .seconds(10)),
            git: GitCommandRunner(executableURL: scriptURL)
        ))
        model.selectFolder(rootURL)
        try await waitUntil(timeout: .seconds(5)) { model.phase == .loaded }
        let secondID = try #require(model.catalogScan?.projects.last?.id)
        model.selectedProjectID = secondID

        try FileManager.default.removeItem(at: releaseURL)
        model.rescan()
        try await waitUntil(timeout: .seconds(5)) {
            model.scanProgress == .checking(repositoryNames: ["Second"], completed: 1, total: 2)
        }

        #expect(model.catalogScan?.projects.map(\.name) == ["First", "Second"])
        #expect(model.selectedProject?.id == secondID)

        try "".write(to: releaseURL, atomically: true, encoding: .utf8)
        try await waitUntil(timeout: .seconds(5)) { model.phase == .loaded }
        #expect(model.selectedProject?.id == secondID)
    }

    // MARK: - Review fixes 7–11

    @Test
    func testParsesGitHubSSHHostAliases() {
        let github: (String) -> String? = { $0 == "github.com-work" ? "github.com" : "gitlab.com" }

        let scp = GitHubRemote.parse("git@github.com-work:example/repo.git", resolveSSHHost: github)
        #expect(scp?.owner == "example")
        #expect(scp?.repository == "repo")
        #expect(scp?.webURL.absoluteString == "https://github.com/example/repo")

        let url = GitHubRemote.parse("ssh://git@github.com-work/example/repo.git", resolveSSHHost: github)
        #expect(url?.repository == "repo")

        #expect(GitHubRemote.parse("git@github.com-work:example/repo.git") == nil)
        #expect(GitHubRemote.parse("git@other-alias:example/repo.git", resolveSSHHost: github) == nil)
        // Aliases apply to SSH only, never to an HTTPS host.
        #expect(GitHubRemote.parse("https://github.com-work/example/repo", resolveSSHHost: github) == nil)
        #expect(GitHubRemote.parse("https://www.github.com/example/repo")?.repository == "repo")

        #expect(GitHubRemote.sshHost(of: "git@github.com-work:example/repo.git") == "github.com-work")
        #expect(GitHubRemote.sshHost(of: "ssh://git@host:22/example/repo") == "host")
        #expect(GitHubRemote.sshHost(of: "https://github.com/example/repo") == nil)
        #expect(GitHubRemote.sshHost(of: "/Users/me/repo") == nil)
    }

    @Test
    func testRemoteOnlyBranchesDoNotNeedAttention() {
        let remoteOnly = BranchRecord(
            id: "remote", name: "dependabot/x", status: .remoteAhead,
            localOID: nil, remoteOID: "abc", aheadCount: nil, behindCount: nil
        )
        let behind = BranchRecord(
            id: "behind", name: "main", status: .remoteAhead,
            localOID: "abc", remoteOID: "def", aheadCount: 0, behindCount: 2
        )
        let project = ProjectScan(
            id: "p", name: "P", directoryURL: URL(fileURLWithPath: "/tmp/P"),
            remoteName: "origin", remoteWebURL: URL(string: "https://github.com/e/p")!,
            branches: [remoteOnly, behind], fetchedAt: Date(), warning: nil
        )

        #expect(!remoteOnly.needsAttention)
        #expect(!BranchFilter.attention.includes(remoteOnly))
        #expect(BranchFilter.remoteAhead.includes(remoteOnly))
        #expect(behind.needsAttention)
        #expect(project.attentionCount == 1)
        #expect(project.localBranchCount == 1)
        #expect(project.remoteOnlyCount == 1)
    }

    // MARK: - Local changes and remembered folder

    @Test
    func testLocalChangesSummary() {
        #expect(LocalChanges(changedFileCount: 0, untrackedFileCount: 0, stashCount: 0).summary == "No uncommitted changes")
        #expect(LocalChanges(changedFileCount: 2, untrackedFileCount: 1, stashCount: 1).summary
            == "2 changed · 1 untracked · 1 stash")
        #expect(LocalChanges(changedFileCount: 0, untrackedFileCount: 0, stashCount: 3).summary == "3 stashes")
    }

    @MainActor
    @Test
    func testModelRemembersAndRestoresTheLastFolder() async throws {
        let rootURL = try makeTemporaryDirectory(prefix: "GitBranchStatusRemember-")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let suiteName = "GitBranchStatusTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let scanner = RepositoryScanner(fetchTimeout: .milliseconds(10))

        let first = AppModel(scanner: scanner, defaults: defaults)
        first.selectFolder(rootURL)
        try await waitUntil(timeout: .seconds(5)) { first.phase == .loaded }
        #expect(defaults.string(forKey: AppModel.lastFolderKey) == rootURL.standardizedFileURL.path)

        // A new launch scans the remembered folder without being asked.
        let restored = AppModel(scanner: scanner, defaults: defaults)
        restored.restoreLastFolder()
        try await waitUntil(timeout: .seconds(5)) { restored.phase == .loaded }
        #expect(restored.catalogScan?.folderURL.standardizedFileURL == rootURL.standardizedFileURL)

        // Without defaults nothing is remembered or restored.
        let forgetful = AppModel(scanner: scanner)
        forgetful.restoreLastFolder()
        #expect(forgetful.phase == .idle)
    }

    @MainActor
    @Test
    func testMissingRememberedFolderIsForgotten() throws {
        let suiteName = "GitBranchStatusTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("/nonexistent/\(UUID().uuidString)", forKey: AppModel.lastFolderKey)

        let model = AppModel(defaults: defaults)
        model.restoreLastFolder()

        #expect(model.phase == .idle)
        #expect(defaults.string(forKey: AppModel.lastFolderKey) == nil)
    }

    // MARK: - Current branch and single-project rescan

    @MainActor
    @Test
    func testRescanningOneProjectUpdatesOnlyThatProject() async throws {
        let rootURL = try makeTemporaryDirectory(prefix: "GitBranchStatusRescanOne-")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let firstURL = rootURL.appendingPathComponent("First")
        let git = try await createCommittedGitHubRepository(at: firstURL)
        _ = try await createCommittedGitHubRepository(at: rootURL.appendingPathComponent("Second"))

        let model = AppModel(scanner: RepositoryScanner(fetchTimeout: .milliseconds(10)))
        model.selectFolder(rootURL)
        try await waitUntil(timeout: .seconds(5)) { model.phase == .loaded }
        let before = try #require(model.catalogScan)
        let firstID = try #require(before.projects.first { $0.name == "First" }?.id)
        let second = try #require(before.projects.first { $0.name == "Second" })

        _ = try await git.run(["branch", "added"], in: firstURL)
        model.rescanProject(firstID)
        #expect(model.isRescanning(firstID))
        try await waitUntil(timeout: .seconds(5)) { !model.isRescanning(firstID) }

        let after = try #require(model.catalogScan)
        #expect(after.projects.map(\.name) == ["First", "Second"])
        #expect(after.projects.first { $0.id == firstID }?.branches.contains { $0.name == "added" } == true)
        #expect(after.projects.first { $0.name == "Second" } == second, "other projects are untouched")
        #expect(model.errorMessage == nil)
    }

    @MainActor
    @Test
    func testRescannedProjectWithoutAGitHubRemoteLeavesTheList() async throws {
        let rootURL = try makeTemporaryDirectory(prefix: "GitBranchStatusRescanMoved-")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let firstURL = rootURL.appendingPathComponent("First")
        let git = try await createCommittedGitHubRepository(at: firstURL)
        _ = try await createCommittedGitHubRepository(at: rootURL.appendingPathComponent("Second"))

        let model = AppModel(scanner: RepositoryScanner(fetchTimeout: .milliseconds(10)))
        model.selectFolder(rootURL)
        try await waitUntil(timeout: .seconds(5)) { model.phase == .loaded }
        let firstID = try #require(model.catalogScan?.projects.first { $0.name == "First" }?.id)
        model.selectedProjectID = firstID

        _ = try await git.run(["remote", "set-url", "origin", "https://gitlab.com/example/first.git"], in: firstURL)
        model.rescanProject(firstID)
        try await waitUntil(timeout: .seconds(5)) { !model.isRescanning(firstID) }

        let scan = try #require(model.catalogScan)
        #expect(scan.projects.map(\.name) == ["Second"])
        #expect(scan.githubRepositoryCount == 1)
        #expect(scan.otherHostRepositories.map(\.lastPathComponent) == ["First"])
        #expect(model.selectedProject?.name == "Second")
    }

    private static func catalog(_ folderURL: URL, projects: [ProjectScan]) -> CatalogScan {
        CatalogScan(
            folderURL: folderURL,
            candidateDirectoryCount: projects.count,
            gitRepositoryCount: projects.count,
            githubRepositoryCount: projects.count,
            projects: projects,
            scannedAt: Date()
        )
    }

    private static func project(_ name: String, warning: String? = nil) -> ProjectScan {
        ProjectScan(
            id: "/tmp/Projects/\(name)",
            name: name,
            directoryURL: URL(fileURLWithPath: "/tmp/Projects/\(name)"),
            remoteName: "origin",
            remoteWebURL: URL(string: "https://github.com/example/\(name)")!,
            branches: [],
            fetchedAt: Date(),
            warning: warning
        )
    }
}
