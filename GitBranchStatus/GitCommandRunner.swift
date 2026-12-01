import Foundation
import ProcessGit

struct GitCommandResult: Sendable {
    let output: String
    let errorOutput: String
    let exitCode: Int32
}

enum GitCommandError: LocalizedError, Sendable {
    case launchFailed(String)
    case commandFailed(arguments: [String], exitCode: Int32, message: String)
    case timedOut(arguments: [String])

    var errorDescription: String? {
        switch self {
        case let .launchFailed(message):
            "Could not launch Git: \(message)"
        case let .commandFailed(arguments, exitCode, message):
            "git \(arguments.joined(separator: " ")) failed (\(exitCode)): \(message)"
        case let .timedOut(arguments):
            "git \(arguments.joined(separator: " ")) timed out"
        }
    }
}

/// Applies Git-specific policy around the reusable ProcessGit executor.
struct GitCommandRunner: Sendable {
    /// The SSH command used for network operations when the user has not
    /// configured one: batch mode never prompts, and a dead host fails fast.
    static let nonInteractiveSSHCommand = "ssh -oBatchMode=yes -oConnectTimeout=10"

    /// Where Git is looked for, in order: Homebrew on Apple silicon, Homebrew
    /// on Intel, then Apple's `/usr/bin/git`. An app started from Finder does
    /// not inherit the shell's `PATH`, so the locations are listed explicitly.
    static let candidateExecutablePaths = [
        "/opt/homebrew/bin/git",
        "/usr/local/bin/git",
        "/usr/bin/git",
    ]

    /// Settings applied to every command, overriding the repository's own
    /// configuration, so scanning a repository cannot run programs it names:
    /// no file-system monitor and no hooks (a fetch runs the
    /// reference-transaction hook when it updates references).
    static let enforcedConfiguration: [(key: String, value: String)] = [
        ("core.fsmonitor", "false"),
        ("core.hooksPath", "/dev/null"),
    ]

    let executableURL: URL
    private let baseEnvironment: [String: String]
    /// Built once: every command uses the same environment, and merging the
    /// whole process environment again for each command is wasted work.
    private let nonInteractiveEnvironment: [String: String]

    init(
        executableURL: URL = GitCommandRunner.preferredExecutableURL(),
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.executableURL = executableURL
        self.baseEnvironment = baseEnvironment
        self.nonInteractiveEnvironment = Self.nonInteractiveEnvironment(from: baseEnvironment)
    }

    /// The first executable Git among `candidates`, or `/usr/bin/git`.
    static func preferredExecutableURL(
        candidates: [String] = candidateExecutablePaths,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL {
        URL(fileURLWithPath: candidates.first(where: isExecutable) ?? "/usr/bin/git")
    }

    func run(
        _ arguments: [String],
        in directory: URL,
        allowFailure: Bool = false,
        timeout: Duration? = nil,
        environment overrides: [String: String] = [:]
    ) async throws -> GitCommandResult {
        let processResult: ProcessGitResult
        do {
            processResult = try await ProcessGit(
                executableURL: executableURL,
                arguments: arguments,
                currentDirectoryURL: directory,
                environment: nonInteractiveEnvironment.merging(
                    overrides,
                    uniquingKeysWith: { _, override in override }
                )
            ).run(timeout: timeout)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ProcessGitError {
            if case .timedOut = error {
                throw GitCommandError.timedOut(arguments: arguments)
            }
            throw GitCommandError.launchFailed(error.localizedDescription)
        } catch {
            throw GitCommandError.launchFailed(error.localizedDescription)
        }

        let result = GitCommandResult(
            output: String(decoding: processResult.standardOutput, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            errorOutput: String(decoding: processResult.standardError, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            exitCode: processResult.exitCode
        )

        if result.exitCode != 0, !allowFailure {
            throw GitCommandError.commandFailed(
                arguments: arguments,
                exitCode: result.exitCode,
                message: result.errorOutput.isEmpty
                    ? "Unknown Git error"
                    : result.errorOutput
            )
        }

        return result
    }

    /// True when the environment already chooses the SSH program, which Git
    /// then prefers over `core.sshCommand`.
    var usesCustomSSHCommand: Bool {
        ["GIT_SSH_COMMAND", "GIT_SSH"].contains { !(baseEnvironment[$0] ?? "").isEmpty }
    }

    /// Prompts are refused for every command. The SSH program itself is left
    /// alone here: a user's `GIT_SSH_COMMAND` or `core.sshCommand` (for example
    /// a per-repository key) must keep working, so network commands add
    /// ``nonInteractiveSSHCommand`` only when neither is configured.
    private static func nonInteractiveEnvironment(
        from baseEnvironment: [String: String]
    ) -> [String: String] {
        addingConfiguration(
            Self.enforcedConfiguration,
            to: baseEnvironment.merging(
                [
                    "GIT_TERMINAL_PROMPT": "0",
                    "GCM_INTERACTIVE": "Never",
                    "GIT_ASKPASS": "/usr/bin/false",
                    "SSH_ASKPASS": "/usr/bin/false",
                    // Makes ssh use the failing askpass instead of a terminal, so
                    // a custom SSH command cannot wait on a passphrase prompt.
                    "SSH_ASKPASS_REQUIRE": "force",
                    // Read-only commands such as `git status` must not take the
                    // index lock or rewrite the index in the user's repository.
                    "GIT_OPTIONAL_LOCKS": "0",
                ],
                uniquingKeysWith: { _, nonInteractiveValue in nonInteractiveValue }
            )
        )
    }

    /// Appends `settings` to Git's `GIT_CONFIG_COUNT` environment entries,
    /// keeping any the user already set. These act like `git -c` options, so
    /// they win over repository configuration without changing the arguments.
    static func addingConfiguration(
        _ settings: [(key: String, value: String)],
        to environment: [String: String]
    ) -> [String: String] {
        var environment = environment
        var count = environment["GIT_CONFIG_COUNT"].flatMap { Int($0) }.map { max(0, $0) } ?? 0
        for setting in settings {
            environment["GIT_CONFIG_KEY_\(count)"] = setting.key
            environment["GIT_CONFIG_VALUE_\(count)"] = setting.value
            count += 1
        }
        environment["GIT_CONFIG_COUNT"] = String(count)
        return environment
    }
}
