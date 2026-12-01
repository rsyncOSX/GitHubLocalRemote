import Foundation
import ProcessGit

enum RepositoryScannerError: LocalizedError, Sendable {
    case cannotReadFolder(String)
    case gitUnavailable(String)
    case malformedReferenceOutput(String)
    case cannotReadRepository(path: String, reason: String)

    var errorDescription: String? {
        switch self {
        case let .cannotReadFolder(path):
            "The folder could not be read: \(path)"
        case let .gitUnavailable(message):
            "Git could not be run, so no repositories were checked. \(message)"
        case let .malformedReferenceOutput(line):
            "Git returned an unexpected branch record: \(line)"
        case let .cannotReadRepository(path, reason):
            "\(path) could not be read: \(reason)"
        }
    }
}

enum RepositoryWarnings {
    static func combine(_ warnings: [String?]) -> String? {
        let messages = warnings.compactMap { warning -> String? in
            guard let warning else { return nil }
            let message = warning.trimmingCharacters(in: .whitespacesAndNewlines)
            return message.isEmpty ? nil : message
        }
        return messages.isEmpty ? nil : messages.joined(separator: "\n")
    }
}

struct RepositoryScanPolicy: Sendable {
    static let standard = RepositoryScanPolicy(fetchTimeout: .seconds(45))

    let fetchTimeout: Duration
    /// How many repositories are fetched and compared at the same time, so a
    /// few slow hosts do not hold up the rest of the scan. A fetch spends
    /// nearly all its time waiting on the network, so the limit is well above
    /// the number of CPU cores.
    let maxConcurrentRepositories: Int

    init(fetchTimeout: Duration, maxConcurrentRepositories: Int = 12) {
        self.fetchTimeout = fetchTimeout
        self.maxConcurrentRepositories = max(1, maxConcurrentRepositories)
    }
}

/// Resolves an SSH host alias (for example `github.com-work` from
/// `~/.ssh/config`) to the host name SSH would actually connect to.
struct SSHHostResolver: Sendable {
    static let system = SSHHostResolver()

    private let executableURL: URL
    private let configFileURL: URL?

    init(
        executableURL: URL = URL(fileURLWithPath: "/usr/bin/ssh"),
        configFileURL: URL? = nil
    ) {
        self.executableURL = executableURL
        self.configFileURL = configFileURL
    }

    /// Returns the lowercased `HostName` for `alias`, or `nil` when it cannot be
    /// resolved. `ssh -G` only evaluates configuration; it never connects.
    func hostName(for alias: String) async throws -> String? {
        // The alias comes from a repository's remote URL. Restricting it to
        // host-name characters keeps it from being read as an ssh option.
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        guard !alias.isEmpty,
              !alias.hasPrefix("-"),
              alias.unicodeScalars.allSatisfy(allowed.contains)
        else {
            return nil
        }

        var arguments = ["-G"]
        if let configFileURL {
            arguments += ["-F", configFileURL.path]
        }
        arguments += ["--", alias]

        let result: ProcessGitResult
        do {
            result = try await ProcessGit(
                executableURL: executableURL,
                arguments: arguments
            ).run(timeout: .seconds(5))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
        guard result.exitCode == 0 else { return nil }

        return String(decoding: result.standardOutput, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .lazy
            .compactMap { line -> String? in
                let fields = line.split(separator: " ", maxSplits: 1)
                guard fields.count == 2, fields[0].lowercased() == "hostname" else { return nil }
                return fields[1].trimmingCharacters(in: .whitespaces).lowercased()
            }
            .first
    }
}

/// SSH host alias lookups for one scan. Repositories are inspected
/// concurrently, so lookups of the same alias share a single `ssh -G`.
private actor SSHHostCache {
    private let resolver: SSHHostResolver
    private var lookups: [String: Task<String?, Error>] = [:]

    init(resolver: SSHHostResolver) {
        self.resolver = resolver
    }

    func hostName(for alias: String) async throws -> String? {
        if let lookup = lookups[alias] {
            return try await lookup.value
        }
        let resolver = resolver
        let lookup = Task { try await resolver.hostName(for: alias) }
        lookups[alias] = lookup
        return try await lookup.value
    }
}

struct RepositoryScanner: Sendable {
    private struct QualifiedRepository {
        let url: URL
        let remoteName: String
        let remote: GitHubRemote
    }

    private enum RemoteLookup {
        case github(name: String, remote: GitHubRemote)
        case notGitHub
        case failed(String)
    }

    /// An upstream configured on a remote other than the scanned one.
    private struct OtherRemoteUpstream {
        let remoteName: String
        let branchName: String
        let reference: String
    }

    private struct LocalBranch {
        let oid: String
        /// True for the branch checked out in the working tree.
        let isCurrent: Bool
        /// The upstream branch name on the scanned remote, when one is configured.
        let upstreamBranch: String?
        /// The upstream when it is on another remote. The branch is then
        /// compared with it, not with the same-named branch on the scanned remote.
        let otherRemoteUpstream: OtherRemoteUpstream?
    }

    /// Bounds the one-time `git --version` check that precedes a scan.
    private static let gitAvailabilityTimeout: Duration = .seconds(20)
    /// Bounds `git status` and `git stash list`, which are local but can be
    /// slow in a very large working tree.
    private static let localStatusTimeout: Duration = .seconds(20)

    private let git: GitCommandRunner
    private let policy: RepositoryScanPolicy
    private let sshHostResolver: SSHHostResolver

    init(
        policy: RepositoryScanPolicy = .standard,
        git: GitCommandRunner = GitCommandRunner(),
        sshHostResolver: SSHHostResolver = .system
    ) {
        self.policy = policy
        self.git = git
        self.sshHostResolver = sshHostResolver
    }

    init(fetchTimeout: Duration, git: GitCommandRunner = GitCommandRunner()) {
        self.init(
            policy: RepositoryScanPolicy(fetchTimeout: fetchTimeout),
            git: git
        )
    }

    func scan(
        folderURL: URL,
        progress: @escaping @MainActor @Sendable (RepositoryScanProgress) -> Void,
        update: @escaping @MainActor @Sendable (CatalogScan) -> Void = { _ in }
    ) async throws -> CatalogScan {
        try await performScan(
            folderURL: folderURL,
            progress: progress,
            update: update
        )
    }

    /// Fetches and compares one repository again, as a full scan would.
    /// Returns `nil` when it no longer has a GitHub remote.
    func rescanProject(at repositoryURL: URL) async throws -> ProjectScan? {
        try await verifyGitIsAvailable(in: repositoryURL)
        let hostCache = SSHHostCache(resolver: sshHostResolver)
        switch try await githubRemote(in: repositoryURL, hostCache: hostCache) {
        case let .github(name, remote):
            return try await scanRepository(at: repositoryURL, remoteName: name, remote: remote)
        case .notGitHub:
            return nil
        case let .failed(reason):
            throw RepositoryScannerError.cannotReadRepository(path: repositoryURL.path, reason: reason)
        }
    }

    private func performScan(
        folderURL: URL,
        progress: @escaping @MainActor @Sendable (RepositoryScanProgress) -> Void,
        update: @escaping @MainActor @Sendable (CatalogScan) -> Void
    ) async throws -> CatalogScan {
        await progress(.discoveringRepositories)

        let fileManager = FileManager.default
        guard (try? fileManager.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isHiddenKey],
            options: [.skipsHiddenFiles]
        )) != nil else {
            throw RepositoryScannerError.cannotReadFolder(folderURL.path)
        }

        guard let descendants = fileManager.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isHiddenKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles],
            errorHandler: { _, _ in true }
        ) else {
            throw RepositoryScannerError.cannotReadFolder(folderURL.path)
        }

        try await verifyGitIsAvailable(in: folderURL)

        var candidateDirectoryCount = 0
        var gitRepositories: [URL] = []
        // When the chosen folder is itself a project it is the only one: like
        // any other repository, its working tree is not searched further.
        let folderIsRepository = Self.isRepository(folderURL)
        if folderIsRepository {
            candidateDirectoryCount = 1
            gitRepositories = [folderURL]
        }
        while !folderIsRepository, let descendant = descendants.nextObject() as? URL {
            try Task.checkCancellation()

            guard let values = try? descendant.resourceValues(
                forKeys: [.isDirectoryKey, .isHiddenKey, .isSymbolicLinkKey]
            ), values.isDirectory == true,
                values.isHidden != true,
                values.isSymbolicLink != true
            else {
                continue
            }

            candidateDirectoryCount += 1

            if Self.isRepository(descendant) {
                gitRepositories.append(descendant)
                // A repository's working tree (build output, dependencies,
                // vendored checkouts) is not searched for further projects.
                descendants.skipDescendants()
            }
        }
        gitRepositories.sort {
            $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }

        // Remotes are read concurrently: each lookup is a couple of short Git
        // commands, and reading them one repository at a time delayed the
        // first fetch by about a second for a few dozen repositories.
        let hostCache = SSHHostCache(resolver: sshHostResolver)
        let lookups = try await withThrowingTaskGroup(of: (Int, RemoteLookup).self) { group in
            var lookups = [RemoteLookup?](repeating: nil, count: gitRepositories.count)
            var nextIndex = 0
            func startNext() -> Bool {
                guard nextIndex < gitRepositories.count else { return false }
                let index = nextIndex
                let repositoryURL = gitRepositories[index]
                nextIndex += 1
                group.addTask {
                    (index, try await githubRemote(in: repositoryURL, hostCache: hostCache))
                }
                return true
            }

            var started = 0
            while started < policy.maxConcurrentRepositories, startNext() {
                started += 1
            }
            while let (index, lookup) = try await group.next() {
                try Task.checkCancellation()
                lookups[index] = lookup
                _ = startNext()
            }
            return lookups
        }

        var qualifiedRepositories: [QualifiedRepository] = []
        var skippedRepositories: [SkippedRepository] = []
        var otherHostRepositories: [URL] = []
        for (repositoryURL, lookup) in zip(gitRepositories, lookups) {
            guard let lookup else { continue }
            switch lookup {
            case let .github(name, remote):
                qualifiedRepositories.append(
                    QualifiedRepository(url: repositoryURL, remoteName: name, remote: remote)
                )
            case .notGitHub:
                otherHostRepositories.append(repositoryURL)
            case let .failed(reason):
                skippedRepositories.append(
                    SkippedRepository(directoryURL: repositoryURL, reason: reason)
                )
            }
        }

        await progress(
            .foundRepositories(
                githubRepositoryCount: qualifiedRepositories.count,
                gitRepositoryCount: gitRepositories.count,
                candidateDirectoryCount: candidateDirectoryCount
            )
        )
        await Task.yield()

        // Repositories are checked concurrently, at most
        // `maxConcurrentRepositories` at a time. Results are stored by position
        // so partial and final catalogs keep the sorted order whatever order
        // the checks finish in.
        let total = qualifiedRepositories.count
        var results = [ProjectScan?](repeating: nil, count: total)
        var inFlight: [Int: String] = [:]
        var completed = 0

        func checkingProgress() -> RepositoryScanProgress {
            .checking(
                repositoryNames: inFlight.sorted { $0.key < $1.key }.map(\.value),
                completed: completed,
                total: total
            )
        }

        try await withThrowingTaskGroup(of: (Int, ProjectScan).self) { group in
            var nextIndex = 0
            func startNext() -> Bool {
                guard nextIndex < total else { return false }
                let index = nextIndex
                let repository = qualifiedRepositories[index]
                nextIndex += 1
                inFlight[index] = repository.url.lastPathComponent
                group.addTask {
                    let project = try await scanRepository(
                        at: repository.url,
                        remoteName: repository.remoteName,
                        remote: repository.remote
                    )
                    return (index, project)
                }
                return true
            }

            while inFlight.count < policy.maxConcurrentRepositories, startNext() {}
            if !inFlight.isEmpty {
                await progress(checkingProgress())
            }

            while let (index, project) = try await group.next() {
                try Task.checkCancellation()

                results[index] = project
                let finishedName = inFlight.removeValue(forKey: index) ?? project.name
                completed += 1
                _ = startNext()

                let partialResult = catalogScan(
                    folderURL: folderURL,
                    candidateDirectoryCount: candidateDirectoryCount,
                    gitRepositoryCount: gitRepositories.count,
                    githubRepositoryCount: total,
                    projects: results.compactMap { $0 },
                    skippedRepositories: skippedRepositories,
                    otherHostRepositories: otherHostRepositories
                )
                let currentProgress: RepositoryScanProgress = inFlight.isEmpty
                    ? .finished(repositoryName: finishedName, number: completed, total: total)
                    : checkingProgress()
                // One hop to the main actor for both, so the UI applies the
                // catalog and the status line in a single update.
                await MainActor.run {
                    update(partialResult)
                    progress(currentProgress)
                }
                await Task.yield()
            }
        }
        let projects = results.compactMap { $0 }

        return catalogScan(
            folderURL: folderURL,
            candidateDirectoryCount: candidateDirectoryCount,
            gitRepositoryCount: gitRepositories.count,
            githubRepositoryCount: qualifiedRepositories.count,
            projects: projects,
            skippedRepositories: skippedRepositories,
            otherHostRepositories: otherHostRepositories
        )
    }

    private func catalogScan(
        folderURL: URL,
        candidateDirectoryCount: Int,
        gitRepositoryCount: Int,
        githubRepositoryCount: Int,
        projects: [ProjectScan],
        skippedRepositories: [SkippedRepository],
        otherHostRepositories: [URL]
    ) -> CatalogScan {
        CatalogScan(
            folderURL: folderURL,
            candidateDirectoryCount: candidateDirectoryCount,
            gitRepositoryCount: gitRepositoryCount,
            githubRepositoryCount: githubRepositoryCount,
            projects: projects,
            scannedAt: Date(),
            skippedRepositories: skippedRepositories,
            otherHostRepositories: otherHostRepositories
        )
    }

    private static func isRepository(_ directory: URL) -> Bool {
        var isDirectory: ObjCBool = false
        let gitPath = directory.appendingPathComponent(".git").path
        return FileManager.default.fileExists(atPath: gitPath, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// Fetch must never prompt. Batch-mode SSH is only imposed when the user
    /// has not chosen an SSH command, because `GIT_SSH_COMMAND` would also
    /// override a repository's `core.sshCommand` (such as a per-project key).
    private func fetchEnvironment(in repositoryURL: URL) async throws -> [String: String] {
        guard !git.usesCustomSSHCommand else { return [:] }
        do {
            let configured = try await git.run(
                ["config", "--get", "core.sshCommand"],
                in: repositoryURL,
                allowFailure: true
            ).output
            if !configured.isEmpty {
                return [:]
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Fall through to the batch-mode default.
        }
        return ["GIT_SSH_COMMAND": GitCommandRunner.nonInteractiveSSHCommand]
    }

    /// Fails the scan up front when Git itself cannot run (for example when
    /// the Command Line Tools are not installed), instead of silently
    /// reporting that no GitHub projects exist.
    private func verifyGitIsAvailable(in folderURL: URL) async throws {
        do {
            _ = try await git.run(
                ["--version"],
                in: folderURL,
                timeout: Self.gitAvailabilityTimeout
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw RepositoryScannerError.gitUnavailable(error.localizedDescription)
        }
    }

    private func githubRemote(
        in repositoryURL: URL,
        hostCache: SSHHostCache
    ) async throws -> RemoteLookup {
        let namesOutput: String
        do {
            namesOutput = try await git.run(["remote"], in: repositoryURL).output
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // For example Git's "dubious ownership" check on external drives.
            return .failed(error.localizedDescription)
        }

        let names = namesOutput
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .sorted { lhs, rhs in
                if lhs == "origin" {
                    return true
                }
                if rhs == "origin" {
                    return false
                }
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            }

        for name in names {
            let remoteURL: String
            do {
                remoteURL = try await git.run(["remote", "get-url", name], in: repositoryURL).output
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
            // An SSH host alias such as "github.com-work" is resolved through
            // the user's SSH configuration; results are cached per scan.
            var resolvedHost: String?
            if let alias = GitHubRemote.sshHost(of: remoteURL), !GitHubRemote.isGitHubHost(alias) {
                resolvedHost = try await hostCache.hostName(for: alias)
            }
            // parse only consults the resolver for this remote's SSH host.
            guard let githubRemote = GitHubRemote.parse(remoteURL, resolveSSHHost: { _ in resolvedHost }) else {
                continue
            }
            return .github(name: name, remote: githubRemote)
        }

        return .notGitHub
    }

    private func scanRepository(
        at repositoryURL: URL,
        remoteName: String,
        remote: GitHubRemote
    ) async throws -> ProjectScan {
        let warning: String?
        let environment = try await fetchEnvironment(in: repositoryURL)
        do {
            let fetchResult = try await git.run(
                // Automatic gc/maintenance is disabled so that a fetch killed at
                // its deadline cannot leave lock files in the user's repository.
                ["fetch", "--prune", "--quiet", "--no-auto-maintenance", remoteName],
                in: repositoryURL,
                allowFailure: true,
                timeout: policy.fetchTimeout,
                environment: environment
            )
            warning = if fetchResult.exitCode != 0 {
                fetchResult.errorOutput.isEmpty
                    ? "Could not refresh \(remoteName); cached remote references are shown."
                    : "Could not refresh \(remoteName): \(fetchResult.errorOutput)"
            } else {
                nil
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as GitCommandError {
            if case .timedOut = error {
                warning = "Refreshing \(remoteName) timed out; cached remote references are shown."
            } else {
                warning = "Could not refresh \(remoteName); cached remote references are shown."
            }
        } catch {
            warning = "Could not refresh \(remoteName); cached remote references are shown."
        }

        do {
            let remotePrefix = "refs/remotes/\(remoteName)/"
            // Local and remote-tracking references in one listing. Remote
            // references leave the HEAD and upstream fields empty.
            let records = try await references(
                arguments: [
                    "for-each-ref",
                    // The full refname is used: the short form becomes
                    // "heads/<name>" when a tag shares the branch name.
                    // %(HEAD) is "*" for the checked-out branch, otherwise " ".
                    "--format=%(refname)%09%(HEAD)%09%(upstream)%09%(upstream:remotename)%09%(objectname)",
                    "refs/heads/",
                    "refs/remotes/",
                ],
                fieldCount: 5,
                in: repositoryURL
            )
            let localBranches = records.rows
                .filter { $0[0].hasPrefix("refs/heads/") }
                .reduce(into: [String: LocalBranch]()) { branches, fields in
                    let upstream = fields[2]
                    let upstreamRemote = fields[3]
                    let upstreamRemotePrefix = "refs/remotes/\(upstreamRemote)/"
                    // An upstream on another remote (for example a fork's
                    // "upstream") must not be replaced by the same-named
                    // branch on the scanned remote.
                    let otherRemoteUpstream: OtherRemoteUpstream? =
                        !upstreamRemote.isEmpty && upstreamRemote != remoteName
                            && upstream.hasPrefix(upstreamRemotePrefix)
                        ? OtherRemoteUpstream(
                            remoteName: upstreamRemote,
                            branchName: Self.removing(upstreamRemotePrefix, from: upstream),
                            reference: upstream
                        )
                        : nil
                    branches[Self.removing("refs/heads/", from: fields[0])] = LocalBranch(
                        oid: fields[4],
                        isCurrent: fields[1] == "*",
                        upstreamBranch: otherRemoteUpstream == nil && upstream.hasPrefix(remotePrefix)
                            ? Self.removing(remotePrefix, from: upstream)
                            : nil,
                        otherRemoteUpstream: otherRemoteUpstream
                    )
                }
            let allRemoteReferences = records.rows
                .filter { $0[0].hasPrefix("refs/remotes/") }
                .reduce(into: [String: String]()) { references, fields in
                    references[fields[0]] = fields[4]
                }

            // These local checks do not depend on the branch comparisons, so
            // they run alongside them. When for-each-ref marked a checked-out
            // branch, HEAD is not detached and that check is skipped.
            let hasCurrentBranch = localBranches.values.contains(where: \.isCurrent)
            async let isShallow = isShallowClone(repositoryURL)
            async let changes = localChanges(in: repositoryURL)
            async let detachedOID = detachedHeadOID(
                in: repositoryURL,
                hasCurrentBranch: hasCurrentBranch
            )
            let remoteReferences = allRemoteReferences
                .reduce(into: [String: String]()) { references, entry in
                    guard entry.key.hasPrefix(remotePrefix) else { return }
                    let name = Self.removing(remotePrefix, from: entry.key)
                    if name != "HEAD" {
                        references[name] = entry.value
                    }
                }

            var branches: [BranchRecord] = []
            var comparisonWarnings: [String] = []
            var pairedRemoteBranches = Set<String>()

            let malformedCount = records.malformedLines.count
            if malformedCount > 0 {
                comparisonWarnings.append(
                    "Ignored \(malformedCount) unreadable branch record\(malformedCount == 1 ? "" : "s") from Git."
                )
            }

            let localNames = localBranches.keys
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            for name in localNames {
                let local = localBranches[name]!
                let comparison: (branch: BranchRecord, warning: String?)
                if let other = local.otherRemoteUpstream {
                    // Compared with the cached reference of the other remote,
                    // which this scan does not fetch.
                    let upstreamOID = allRemoteReferences[other.reference]
                    comparison = try await compare(
                        id: "\(repositoryURL.standardizedFileURL.path)#\(name)",
                        branchName: name,
                        upstreamName: other.branchName,
                        upstreamRemoteName: other.remoteName,
                        upstreamIsMissing: upstreamOID == nil,
                        isCurrent: local.isCurrent,
                        localOID: local.oid,
                        remoteOID: upstreamOID,
                        repositoryURL: repositoryURL
                    )
                } else {
                    // A configured upstream on this remote wins; otherwise the
                    // remote branch with the same name is the counterpart.
                    let remoteBranch = local.upstreamBranch ?? name
                    let remoteOID = remoteReferences[remoteBranch]
                    if remoteOID != nil {
                        pairedRemoteBranches.insert(remoteBranch)
                    }
                    comparison = try await compare(
                        id: "\(repositoryURL.standardizedFileURL.path)#\(name)",
                        branchName: name,
                        upstreamName: local.upstreamBranch,
                        upstreamRemoteName: nil,
                        upstreamIsMissing: local.upstreamBranch != nil && remoteOID == nil,
                        isCurrent: local.isCurrent,
                        localOID: local.oid,
                        remoteOID: remoteOID,
                        repositoryURL: repositoryURL
                    )
                }
                branches.append(comparison.branch)
                if let warning = comparison.warning {
                    comparisonWarnings.append(warning)
                }
            }

            for (name, remoteOID) in remoteReferences where !pairedRemoteBranches.contains(name) {
                let comparison = try await compare(
                    id: "\(repositoryURL.standardizedFileURL.path)#\(remoteName)/\(name)",
                    branchName: name,
                    upstreamName: nil,
                    upstreamRemoteName: nil,
                    upstreamIsMissing: false,
                    localOID: nil,
                    remoteOID: remoteOID,
                    repositoryURL: repositoryURL
                )
                branches.append(comparison.branch)
            }
            branches.sort { lhs, rhs in
                let order = lhs.name.localizedStandardCompare(rhs.name)
                if order != .orderedSame {
                    return order == .orderedAscending
                }
                // Local branches precede a remote-only branch of the same name.
                return lhs.localOID != nil && rhs.localOID == nil
            }

            let isShallowRepository = await isShallow
            let localChangeCounts = try await changes
            let detachedHead = await detachedOID
            return ProjectScan(
                id: repositoryURL.standardizedFileURL.path,
                name: repositoryURL.lastPathComponent,
                directoryURL: repositoryURL,
                remoteName: remoteName,
                remoteWebURL: remote.webURL,
                branches: branches,
                fetchedAt: Date(),
                warning: RepositoryWarnings.combine([
                    warning,
                    comparisonWarnings.isEmpty
                        ? nil
                        : comparisonWarnings.joined(separator: "\n"),
                ]),
                isShallowClone: isShallowRepository,
                localChanges: localChangeCounts,
                detachedHeadOID: detachedHead
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let combinedWarning = RepositoryWarnings.combine([
                warning,
                error.localizedDescription,
            ])

            return ProjectScan(
                id: repositoryURL.standardizedFileURL.path,
                name: repositoryURL.lastPathComponent,
                directoryURL: repositoryURL,
                remoteName: remoteName,
                remoteWebURL: remote.webURL,
                branches: [],
                fetchedAt: Date(),
                warning: combinedWarning
            )
        }
    }

    /// Reads `for-each-ref` records. A line that does not have the expected
    /// shape is set aside rather than failing the whole repository, so one odd
    /// reference cannot hide every branch.
    private func references(
        arguments: [String],
        fieldCount: Int,
        in repositoryURL: URL
    ) async throws -> (rows: [[String]], malformedLines: [String]) {
        let output = try await git.run(arguments, in: repositoryURL).output
        guard !output.isEmpty else { return ([], []) }

        var rows: [[String]] = []
        var malformedLines: [String] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            // Empty fields (an unset upstream) are significant.
            let fields = rawLine
                .split(separator: "\t", omittingEmptySubsequences: false)
                .map(String.init)
            if fields.count == fieldCount, !fields[0].isEmpty, !fields[fieldCount - 1].isEmpty {
                rows.append(fields)
            } else {
                malformedLines.append(String(rawLine))
            }
        }
        return (rows, malformedLines)
    }

    /// Counts uncommitted files and stashes. `GIT_OPTIONAL_LOCKS=0` (set by
    /// the runner) keeps `status` from writing the index. Returns `nil` when
    /// either count is unavailable, rather than reporting a clean tree.
    private func localChanges(in repositoryURL: URL) async throws -> LocalChanges? {
        do {
            // NUL-separated with renames off, so each entry is exactly one path.
            async let statusResult = git.run(
                ["status", "--porcelain=v1", "-z", "--no-renames", "--ignore-submodules=dirty"],
                in: repositoryURL,
                timeout: Self.localStatusTimeout
            )
            async let stashResult = git.run(
                ["stash", "list", "--format=%H"],
                in: repositoryURL,
                timeout: Self.localStatusTimeout
            )
            let status = try await statusResult.output
            let entries = status.split(separator: "\0").filter { !$0.isEmpty }
            let untracked = entries.count { $0.hasPrefix("??") }

            let stashes = try await stashResult.output
            let stashCount = stashes.split(whereSeparator: \.isNewline).count

            return LocalChanges(
                changedFileCount: entries.count - untracked,
                untrackedFileCount: untracked,
                stashCount: stashCount
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    /// The abbreviated commit HEAD points at when no branch is checked out,
    /// otherwise `nil`. A repository with no commits yet is not detached.
    /// `hasCurrentBranch` (from for-each-ref's `%(HEAD)`) settles it without
    /// running Git.
    private func detachedHeadOID(in repositoryURL: URL, hasCurrentBranch: Bool) async -> String? {
        guard !hasCurrentBranch else { return nil }
        guard let symbolic = try? await git.run(
            ["symbolic-ref", "--quiet", "HEAD"],
            in: repositoryURL,
            allowFailure: true
        ), symbolic.exitCode == 1 else {
            return nil
        }
        let commit = try? await git.run(["rev-parse", "--short", "HEAD"], in: repositoryURL)
        return commit.map(\.output).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// In a shallow clone `rev-list` sees truncated history, so ahead and
    /// behind counts may be wrong. A failed check is treated as not shallow.
    private func isShallowClone(_ repositoryURL: URL) async -> Bool {
        let result = try? await git.run(
            ["rev-parse", "--is-shallow-repository"],
            in: repositoryURL,
            allowFailure: true
        )
        return result?.exitCode == 0 && result?.output == "true"
    }

    private static func removing(_ prefix: String, from value: String) -> String {
        value.hasPrefix(prefix) ? String(value.dropFirst(prefix.count)) : value
    }

    private func compare(
        id: String,
        branchName: String,
        upstreamName: String?,
        upstreamRemoteName: String?,
        upstreamIsMissing: Bool,
        isCurrent: Bool = false,
        localOID: String?,
        remoteOID: String?,
        repositoryURL: URL
    ) async throws -> (branch: BranchRecord, warning: String?) {
        switch (localOID, remoteOID) {
        case let (.some(local), .some(remote)):
            do {
                // The same commit is always in sync; Git is only asked when
                // the two differ.
                let counts: (ahead: Int, behind: Int) = if local == remote {
                    (0, 0)
                } else {
                    try await divergenceCounts(
                        localOID: local,
                        remoteOID: remote,
                        repositoryURL: repositoryURL
                    )
                }
                return (
                    BranchRecord(
                        id: id,
                        name: branchName,
                        status: BranchComparison.classify(ahead: counts.ahead, behind: counts.behind),
                        localOID: local,
                        remoteOID: remote,
                        aheadCount: counts.ahead,
                        behindCount: counts.behind,
                        upstreamName: upstreamName,
                        upstreamRemoteName: upstreamRemoteName,
                        isCurrent: isCurrent
                    ),
                    nil
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return (
                    BranchRecord(
                        id: id,
                        name: branchName,
                        status: .unknown,
                        localOID: local,
                        remoteOID: remote,
                        aheadCount: nil,
                        behindCount: nil,
                        upstreamName: upstreamName,
                        upstreamRemoteName: upstreamRemoteName,
                        isCurrent: isCurrent
                    ),
                    "Could not compare \(branchName): \(error.localizedDescription)"
                )
            }
        case let (.some(local), nil):
            return (
                BranchRecord(
                    id: id,
                    name: branchName,
                    status: .localAhead,
                    localOID: local,
                    remoteOID: nil,
                    aheadCount: nil,
                    behindCount: nil,
                    upstreamName: upstreamName,
                    upstreamRemoteName: upstreamRemoteName,
                    upstreamIsMissing: upstreamIsMissing,
                    isCurrent: isCurrent
                ),
                nil
            )
        case let (nil, .some(remote)):
            return (
                BranchRecord(
                    id: id,
                    name: branchName,
                    status: .remoteAhead,
                    localOID: nil,
                    remoteOID: remote,
                    aheadCount: nil,
                    behindCount: nil
                ),
                nil
            )
        case (nil, nil):
            preconditionFailure("A branch must exist locally, remotely, or both")
        }
    }

    private func divergenceCounts(
        localOID: String,
        remoteOID: String,
        repositoryURL: URL
    ) async throws -> (ahead: Int, behind: Int) {
        let output = try await git.run(
            ["rev-list", "--left-right", "--count", "\(localOID)...\(remoteOID)"],
            in: repositoryURL
        ).output

        let fields = output.split(whereSeparator: \.isWhitespace)
        guard fields.count == 2,
              let ahead = Int(fields[0]),
              let behind = Int(fields[1])
        else {
            throw RepositoryScannerError.malformedReferenceOutput(output)
        }
        return (ahead, behind)
    }
}
