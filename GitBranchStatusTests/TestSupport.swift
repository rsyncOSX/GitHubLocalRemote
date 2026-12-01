@testable import GitBranchStatus
import Darwin
import Foundation
import Testing

// Helpers shared by the test suites.

// MARK: - Temporary folders and processes

func makeTemporaryDirectory(prefix: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)\(UUID().uuidString)")
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true
    )
    return directory
}

/// Reads a process ID that a fixture script wrote to `url`.
func processID(in url: URL) throws -> pid_t {
    let contents = try String(contentsOf: url, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return try #require(pid_t(contents))
}

func processExists(_ processID: pid_t) -> Bool {
    kill(processID, 0) == 0 || errno == EPERM
}

/// Polls `condition` until it holds, recording an issue on timeout. Runs on
/// the caller's actor, so main-actor tests can check main-actor state.
func waitUntil(
    timeout: Duration,
    isolation: isolated (any Actor)? = #isolation,
    condition: () -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !condition() {
        guard clock.now < deadline else {
            Issue.record("Condition was not satisfied before timeout")
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

func writeExecutable(to url: URL, script: String) throws {
    try script.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
}

// MARK: - Repositories

/// Creates a folder that looks like a repository (`<name>/.git`) without
/// running Git.
func createSyntheticRepository(named name: String, in folderURL: URL) throws {
    try FileManager.default.createDirectory(
        at: folderURL.appendingPathComponent(name).appendingPathComponent(".git"),
        withIntermediateDirectories: true
    )
}

func createSyntheticRepository(in folderURL: URL) throws {
    try createSyntheticRepository(named: "Repository", in: folderURL)
}

func createGitRepository(at repositoryURL: URL, remoteURL: String) async throws {
    try FileManager.default.createDirectory(
        at: repositoryURL,
        withIntermediateDirectories: true
    )

    let git = GitCommandRunner()
    _ = try await git.run(["init", "--quiet"], in: repositoryURL)
    _ = try await git.run(
        ["remote", "add", "origin", remoteURL],
        in: repositoryURL
    )
}

func createGitHubRepository(at repositoryURL: URL) async throws {
    try await createGitRepository(
        at: repositoryURL,
        remoteURL: "https://github.com/example/\(repositoryURL.lastPathComponent).git"
    )
}

func createCommittedGitHubRepository(at repositoryURL: URL) async throws -> GitCommandRunner {
    try await createGitHubRepository(at: repositoryURL)
    let git = GitCommandRunner()
    _ = try await git.run(["config", "user.email", "tests@example.com"], in: repositoryURL)
    _ = try await git.run(["config", "user.name", "Tests"], in: repositoryURL)
    _ = try await git.run(
        ["-c", "commit.gpgsign=false", "commit", "--allow-empty", "--quiet", "-m", "Initial"],
        in: repositoryURL
    )
    return git
}

// MARK: - Scanner fixture

/// Writes a fake `git` that reports a GitHub remote and, for repositories
/// whose path matches `slowPathPattern`, hangs in `fetch` while ignoring
/// SIGTERM. The hanging process and its child write their PIDs to the two
/// URLs.
func writeScannerFixture(
    to scriptURL: URL,
    slowParentPIDURL: URL,
    slowChildPIDURL: URL,
    slowPathPattern: String = "*Slow*"
) throws {
    let script = """
    #!/bin/sh
    if [ "$1" = "remote" ]; then
        if [ "$2" = "get-url" ]; then
            echo "https://github.com/example/repository.git"
        else
            echo "origin"
        fi
        exit 0
    fi

    if [ "$1" = "fetch" ]; then
        case "$PWD" in
            \(slowPathPattern))
                echo $$ > "\(slowParentPIDURL.path)"
                trap '' TERM
                /bin/sleep 30 &
                child=$!
                echo "$child" > "\(slowChildPIDURL.path)"
                wait "$child"
                while :; do /bin/sleep 30; done
                ;;
        esac
    fi
    exit 0
    """
    try writeExecutable(to: scriptURL, script: script)
}
