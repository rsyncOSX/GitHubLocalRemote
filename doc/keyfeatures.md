# Git Branch Status — Key Features

This document describes the main features of Git Branch Status and how
each one works in code. File references are relative to the repository root.
The `ProcessGit` package is a separate Swift package
(`https://github.com/rsyncOSX/ProcessGit`, pinned to **1.1.5**).
The document reflects version **1.1.9** (build 8).

Contents

1. [Architecture at a glance](#1-architecture-at-a-glance)
2. [Repository discovery](#2-repository-discovery)
3. [GitHub remote qualification and SSH host aliases](#3-github-remote-qualification-and-ssh-host-aliases)
4. [Parallel scanning with a bounded task group](#4-parallel-scanning-with-a-bounded-task-group)
5. [Branch comparison](#5-branch-comparison)
6. [Uncommitted work, stashes, HEAD and shallow clones](#6-uncommitted-work-stashes-head-and-shallow-clones)
7. [Hardened, non-interactive Git execution (GitCommandRunner)](#7-hardened-non-interactive-git-execution-gitcommandrunner)
8. [ProcessGit — the process executor](#8-processgit--the-process-executor)
9. [Timeouts, cancellation and stale-result protection](#9-timeouts-cancellation-and-stale-result-protection)
10. [Live progress and incremental results](#10-live-progress-and-incremental-results)
11. [Single-project rescan](#11-single-project-rescan)
12. [Error handling and warnings](#12-error-handling-and-warnings)
13. [User interface features](#13-user-interface-features)
14. [Persistence](#14-persistence)
15. [Tuning knobs](#15-tuning-knobs)
16. [Performance](#16-performance)
17. [Tests](#17-tests)

---

## 1. Architecture at a glance

```
SwiftUI views (ContentView.swift)
        │  observe
        ▼
AppModel (@MainActor, @Observable)          ← owns scan tasks, cancellation, generations
        │  async calls + @MainActor callbacks
        ▼
RepositoryScanner (Sendable struct)         ← discovery, qualification, parallel scan, comparison
        │                     │
        ▼                     ▼
GitCommandRunner         SSHHostResolver    ← Git policy: environment, config, timeouts, errors
        │                     │
        └──────────┬──────────┘
                   ▼
           ProcessGit (package)             ← posix_spawn, process groups, kqueue, pipe draining
```

| Layer | File | Role |
|---|---|---|
| App entry | `GitBranchStatus/GitBranchStatusApp.swift` | A single `Window` scene, min size 820×520. Owns the `AppModel` and restores the last folder before the first frame |
| UI | `GitBranchStatus/ContentView.swift` | Welcome, scanning, catalog sidebar, branch table |
| State | `GitBranchStatus/AppModel.swift` | Main-actor model; starts and cancels scans |
| Domain | `GitBranchStatus/Models.swift` | `CatalogScan`, `ProjectScan`, `BranchRecord`, `GitHubRemote`, filters |
| Scanning | `GitBranchStatus/RepositoryScanner.swift` | All scanning logic |
| Git policy | `GitBranchStatus/GitCommandRunner.swift` | Wraps `ProcessGit` with Git-specific safety |
| Process | `ProcessGit/Sources/ProcessGit/ProcessGit.swift` | Low-level process execution |

All domain types are value types marked `Sendable`, so they cross task
boundaries without locks.

---

## 2. Repository discovery

**Where:** `RepositoryScanner.performScan` (`RepositoryScanner.swift:217`).

1. The chosen folder is checked for readability; otherwise
   `RepositoryScannerError.cannotReadFolder` is thrown.
2. `verifyGitIsAvailable` runs `git --version` (20 s timeout). If Git cannot
   run (for example, no Command Line Tools), the scan fails with a clear
   `gitUnavailable` error. Without this check the app would report "no GitHub
   projects" instead.
3. A `FileManager` enumerator walks the tree. It skips hidden files, hidden
   folders and symbolic links (so it cannot loop).
4. A folder is a repository when it contains a `.git` *directory*
   (`isRepository`, line 440). When one is found, `skipDescendants()` is
   called, so build output, `node_modules`, vendored checkouts and submodules
   inside it are not searched.
5. If the chosen folder is itself a repository, it is the only project.
6. Repositories are sorted with `localizedStandardCompare` (Finder-like,
   so "Project2" comes before "Project10").
7. `Task.checkCancellation()` runs on every directory, so a cancelled scan
   stops quickly even in a huge tree.

Discovery is sequential. It is file-system bound and cheap compared with
network fetches.

---

## 3. GitHub remote qualification and SSH host aliases

**Where:** `githubRemote(in:hostCache:)` (`RepositoryScanner.swift:486`),
`GitHubRemote` (`Models.swift`), `SSHHostResolver` (`RepositoryScanner.swift:53`),
`SSHHostCache` (`RepositoryScanner.swift:113`).

For each repository:

1. `git remote` lists remote names. They are ordered with **`origin` first**,
   then alphabetically. The first remote that points at GitHub wins.
2. `git remote get-url <name>` reads each URL.
3. `GitHubRemote.parse` understands:
   - `https://github.com/owner/repo(.git)` and `ssh://…` / `git+ssh://…` URLs
   - SCP-style `git@github.com:owner/repo.git`
   - Only `github.com` / `www.github.com` count. GitHub Enterprise and GitLab
     go to "other host" repositories.
   - The path must be exactly `owner/repo`. Percent-encoding and a `.git`
     suffix are removed.
4. **SSH host aliases.** A remote such as `git@github.com-work:me/repo` uses an
   alias from `~/.ssh/config`. `SSHHostResolver.hostName(for:)` runs
   `ssh -G -- <alias>`, which *only evaluates configuration and never
   connects*. It reads the `hostname` line. Safety measures:
   - The alias must contain only `[A-Za-z0-9.-_]` and must not start with
     `-`, so a crafted remote URL cannot inject an `ssh` option. `--` is also
     passed.
   - It has a 5 s timeout through `ProcessGit`. Any failure means "not
     resolved".
   - Results are cached per scan in `SSHHostCache`, a private actor that
     stores one `Task<String?, Error>` per alias. Because repositories are
     qualified concurrently, two repositories using the same alias share a
     single `ssh -G` run: the second caller awaits the first caller's task.
     Negative results (`nil`) are cached too.
5. The outcome is one of three cases:
   - `.github(name, remote)`: the repository is scanned.
   - `.notGitHub`: it is listed under "other hosts" in the sidebar.
   - `.failed(reason)`: it is listed as **skipped**. A typical reason is
     Git's "dubious ownership" refusal on external drives.

The web URL shown for **Open on GitHub** is rebuilt from `owner` and `repo`
(`GitHubRemote.webURL`). It is never taken from the raw remote, so
credentials embedded in an `https://user:token@…` remote never reach the UI.

Qualification runs **concurrently** (`RepositoryScanner.swift:282`). It uses the
same sliding-window task group as the fetch phase (§4), with at most
`maxConcurrentRepositories` lookups in flight. Each lookup is only a couple of
short local Git commands, but reading them one repository at a time delayed
the first fetch by about a second for a few dozen repositories. Results are
stored in a pre-sized array by index, so the sorted order is kept. The
classification into GitHub / other hosts / skipped then runs in a plain loop
over that array.

---

## 4. Parallel scanning with a bounded task group

**Where:** `RepositoryScanner.swift:340–405`, limit in
`RepositoryScanPolicy` (`RepositoryScanner.swift:35`).

The expensive part of a scan is `git fetch` over the network. Repositories are
therefore fetched and compared **concurrently, at most
`maxConcurrentRepositories` (default 12) at a time**. A few slow or dead hosts
cannot hold up the rest. A fetch spends nearly all its time waiting on the
network, so the limit is deliberately well above the number of CPU cores
(it was raised from 6 to 12 in 1.1.9).

```swift
try await withThrowingTaskGroup(of: (Int, ProjectScan).self) { group in
    var nextIndex = 0
    func startNext() -> Bool {
        guard nextIndex < total else { return false }
        let index = nextIndex
        let repository = qualifiedRepositories[index]
        nextIndex += 1
        inFlight[index] = repository.url.lastPathComponent
        group.addTask {
            let project = try await scanRepository(at: repository.url, …)
            return (index, project)
        }
        return true
    }

    while inFlight.count < policy.maxConcurrentRepositories, startNext() {}   // fill window

    while let (index, project) = try await group.next() {                    // drain
        results[index] = project
        inFlight.removeValue(forKey: index)
        completed += 1
        _ = startNext()                                                       // refill one slot
        let partialResult = catalogScan(…)
        let currentProgress = …
        await MainActor.run {                                                 // one hop for both
            update(partialResult)
            progress(currentProgress)
        }
    }
}
```

How it works:

- **Sliding window, not batches.** The window is filled with up to 12 tasks.
  Each time `group.next()` returns a finished one, exactly one new task is
  started. Twelve repositories are always in flight until the queue is empty.
  A slow repository never blocks the slots next to it, which fixed batches
  would.
- **Stable ordering.** `results` is a pre-sized `[ProjectScan?]` indexed by
  the sorted position. Each child returns `(index, project)`, so partial and
  final catalogs keep alphabetical order whatever order the fetches finish in.
- **No locks needed.** `results`, `inFlight`, `completed` and `nextIndex` are
  local to the parent task. They are mutated only in the parent's loop, never
  inside `group.addTask`. Child tasks capture only `Sendable` values
  (`RepositoryScanner`, `QualifiedRepository` fields, `index`).
- **Where the parallelism really is.** Each child task spends most of its time
  awaiting `ProcessGit`, which waits for the child process on a dedicated
  thread (see §8). Up to twelve `git fetch` processes run at the same time,
  and Swift's cooperative thread pool is never blocked.
- **Inside one repository, work is mostly sequential.** `scanRepository` runs
  fetch → one `for-each-ref` → `rev-list` per differing branch in order. The
  independent local checks (shallow clone, `status`, `stash list`, detached
  HEAD) run alongside the branch comparisons with `async let` (see §6). The
  number of processes is therefore bounded at a small multiple of the window.
- **One main-actor hop per result.** The partial catalog and the progress line
  are delivered together in a single `MainActor.run`, so SwiftUI applies both
  in one update instead of two.
- **Cancellation** propagates automatically to all child tasks of the group.
  In `ProcessGit` that kills each running Git process group (§9).
  `try Task.checkCancellation()` in the drain loop stops the refilling.
- **Errors.** `scanRepository` turns almost every failure into a warning on the
  project, so one bad repository does not fail the group. Only
  `CancellationError` escapes, which is the intended behaviour.

---

## 5. Branch comparison

**Where:** `scanRepository` (`RepositoryScanner.swift:538`), `compare`
(line 858), `divergenceCounts` (line 952), `BranchComparison.classify`
(`Models.swift`).

### 5.1 Fetch

```
git fetch --prune --quiet --no-auto-maintenance <remote>
```

- `--prune` removes remote-tracking branches deleted on GitHub.
- `--no-auto-maintenance` disables automatic gc. A fetch killed at its
  deadline therefore cannot leave `gc.pid` or other lock files behind.
- It runs with `allowFailure: true` and a **45 s** timeout
  (`RepositoryScanPolicy.standard`). A failure or timeout does not abort the
  project. It becomes a warning ("cached remote references are shown") and
  the comparison uses the refs already in the repository.

### 5.2 Reading references

A **single** `git for-each-ref` call reads local and remote-tracking
references at once, with no command per branch:

```
git for-each-ref \
  --format=%(refname)%09%(HEAD)%09%(upstream)%09%(upstream:remotename)%09%(objectname) \
  refs/heads/ refs/remotes/
```

The rows are split afterwards by prefix: `refs/heads/…` rows become local
branches, `refs/remotes/…` rows become remote references (for those the HEAD
and upstream fields are simply empty, and the object name is field 5).
Before 1.1.9 this took two separate `for-each-ref` processes.

Details:

- The **full** refname is used. The short form turns into `heads/<name>` when
  a tag has the same name as a branch.
- `%(HEAD)` is `*` for the checked-out branch, which marks the current branch.
- `references(…)` (line 767) splits on tabs and keeps empty fields, because an
  empty upstream matters. A line with the wrong field count is set aside as
  *malformed* and reported in a warning, so one odd ref cannot hide every
  branch.
- `refs/remotes/<remote>/HEAD` is ignored.

### 5.3 Pairing local and remote branches

For each local branch, in sorted order:

1. **Upstream on another remote** (for example a fork tracking `upstream/main`
   while `origin` is scanned). The branch is compared with that upstream's
   *cached* ref and labelled as tracking another remote. It is **not**
   compared with the same-named branch on `origin`, which would give a wrong
   answer.
2. **Configured upstream on the scanned remote.** It wins, even when its name
   differs (`tracksDifferentlyNamedBranch`).
3. **Otherwise** the remote branch with the same name is the counterpart.

Remote branches that were not paired become **remote-only** rows.

### 5.4 Ahead/behind and classification

When both sides exist and point at the **same commit**, the branch is in sync
(0 ahead, 0 behind) and no Git command runs. This is the common case, so most
branches cost nothing beyond the shared `for-each-ref`.

When the commits differ:

```
git rev-list --left-right --count <localOID>...<remoteOID>
```

It returns `ahead behind`. `BranchComparison.classify` maps the counts:

| ahead | behind | Status |
|---|---|---|
| 0 | 0 | In sync |
| > 0 | 0 | Local ahead |
| 0 | > 0 | Remote ahead |
| > 0 | > 0 | Diverged |

When only one side exists:

- **Local only.** Shown as *Local ahead* ("not published"), or "Tracked remote
  branch no longer exists" if a configured upstream was pruned.
- **Remote only.** Shown as *Remote ahead* ("not available locally"). It does
  **not** count as *needs attention*, because it is someone else's work and
  there is nothing to act on locally.

If `rev-list` fails, the branch becomes **Unknown** with a warning. The rest of
the project is still shown.

---

## 6. Uncommitted work, stashes, HEAD and shallow clones

A branch can be *in sync* while real work sits only on disk. Each project also
collects the facts below. They do not depend on the branch comparisons, so
they are started with `async let` right after `for-each-ref` and run
**alongside** the `rev-list` calls. Inside `localChanges`, `status` and
`stash list` also run concurrently.

| Feature | Command | Notes |
|---|---|---|
| Changed / untracked files (`localChanges`, line 794) | `git status --porcelain=v1 -z --no-renames --ignore-submodules=dirty` | NUL-separated with renames off, so each entry is exactly one path. `??` marks untracked files. 20 s timeout |
| Stash count | `git stash list --format=%H` | 20 s timeout |
| Detached HEAD (`detachedHeadOID`, line 830) | `git symbolic-ref --quiet HEAD`, then `git rev-parse --short HEAD` | Skipped entirely when `for-each-ref`'s `%(HEAD)` already marked a checked-out branch. Exit code 1 means detached. A repository with no commits is not reported as detached |
| Shallow clone (`isShallowClone`, line 845) | `git rev-parse --is-shallow-repository` | Ahead/behind counts may be wrong in a shallow clone, so the UI warns |

If `status` or `stash list` fails, `localChanges` is `nil` ("unknown"). It is
never reported as a clean tree. `GIT_OPTIONAL_LOCKS=0` (see §7) keeps
`git status` from taking `index.lock` or rewriting the index.

---

## 7. Hardened, non-interactive Git execution (GitCommandRunner)

**Where:** `GitBranchStatus/GitCommandRunner.swift`.

`GitCommandRunner` is the *Git policy* layer on top of the generic
`ProcessGit` executor. Every Git command in the app goes through
`GitCommandRunner.run(_:in:allowFailure:timeout:environment:)`.

The non-interactive environment (§7.2 and §7.4) is built **once**, in the
runner's initializer, and reused for every command. Merging the whole process
environment again for each Git command was measurable wasted work.

### 7.1 Choosing the Git binary

An app launched from Finder does not inherit the shell's `PATH`, so the
locations are listed explicitly (`candidateExecutablePaths`):

1. `/opt/homebrew/bin/git` (Homebrew, Apple silicon)
2. `/usr/local/bin/git` (Homebrew, Intel)
3. `/usr/bin/git` (Apple's shim)

The first executable one is used.

### 7.2 Never prompt

The environment is merged with values that make every prompt fail
immediately instead of hanging the scan:

| Variable | Value | Effect |
|---|---|---|
| `GIT_TERMINAL_PROMPT` | `0` | Git never asks for a username or password |
| `GCM_INTERACTIVE` | `Never` | Git Credential Manager does not show UI |
| `GIT_ASKPASS`, `SSH_ASKPASS` | `/usr/bin/false` | Askpass helpers fail immediately |
| `SSH_ASKPASS_REQUIRE` | `force` | ssh uses the failing askpass rather than a TTY |
| `GIT_OPTIONAL_LOCKS` | `0` | Read-only commands do not write the index |

Standard input is also `/dev/null` (set by ProcessGit), so nothing can read
from a terminal.

### 7.3 SSH without breaking per-project keys

For `fetch`, `fetchEnvironment(in:)` (`RepositoryScanner.swift:450`) adds
`GIT_SSH_COMMAND="ssh -oBatchMode=yes -oConnectTimeout=10"` **only if** the
user has neither `GIT_SSH_COMMAND`/`GIT_SSH` in the environment nor
`core.sshCommand` in the repository. `GIT_SSH_COMMAND` would override a
repository's `core.sshCommand`, for example a per-project deploy key, so the
app leaves a user's choice alone. Credential helpers are also left working.

### 7.4 Config that repositories cannot override

```swift
static let enforcedConfiguration = [
    ("core.fsmonitor", "false"),
    ("core.hooksPath", "/dev/null"),
]
```

These are injected through `GIT_CONFIG_COUNT` / `GIT_CONFIG_KEY_n` /
`GIT_CONFIG_VALUE_n` (`addingConfiguration`). Git treats them like `git -c`
options, so they **take precedence over the repository's own
`.git/config`** and the argument lists stay unchanged. Entries the user has
already set are kept, and the new ones are appended after them.

Why this matters: scanning a folder of repositories you may not fully trust
must not run programs those repositories name. `core.fsmonitor` can point at
any executable. A fetch also runs the `reference-transaction` hook when it
updates refs. Both are disabled.

### 7.5 Results and errors

- stdout and stderr are decoded as UTF-8 and trimmed.
- A non-zero exit throws `GitCommandError.commandFailed(arguments:exitCode:message:)`
  unless `allowFailure` is set.
- `ProcessGitError.timedOut` → `GitCommandError.timedOut(arguments:)`
- Any other launch problem → `GitCommandError.launchFailed`
- `CancellationError` is always rethrown unchanged, so cancellation is never
  mistaken for a Git error.

---

## 8. ProcessGit — the process executor

**Where:** package `ProcessGit`, file `Sources/ProcessGit/ProcessGit.swift`
(version 1.1.5). It requires macOS 14 and Swift 6.2 tools.

`ProcessGit` is a small, reusable `Sendable` struct that runs **one** process
and returns its full output. It replaces Foundation's `Process`. With
`Process` it is easy to leak file descriptors, deadlock on full pipes,
leave grandchildren running after a timeout, or block a cooperative-pool
thread in `waitUntilExit()`. ProcessGit is built to avoid all of these.

### 8.1 Public API

```swift
public struct ProcessGit: Sendable {
    init(executableURL: URL, arguments: [String] = [],
         currentDirectoryURL: URL? = nil, environment: [String: String]? = nil)
    init(command: String, …)            // "git" is looked up in PATH; "/x/y" is a path
    func run(timeout: Duration? = nil) async throws -> ProcessGitResult
}

public struct ProcessGitResult: Sendable {
    let standardOutput: Data
    let standardError: Data
    let exitCode: Int32
    let terminationReason: ProcessGitTerminationReason   // .exit | .uncaughtSignal
}

public enum ProcessGitError: LocalizedError, Sendable {
    case executableNotFound, invalidExecutablePath(String), invalidWorkingDirectory(String),
         processLaunchFailed(String), processWaitFailed(String),
         outputReadFailed(stream:message:), timedOut(Duration)
}
```

The app uses it in two places: `GitCommandRunner.run` (every Git command) and
`SSHHostResolver.hostName` (`ssh -G`).

### 8.2 Validation before launch (`validateConfiguration`, line 194)

- The executable must exist, be a regular file and be executable.
- The working directory must be an existing directory and a file URL.
- No argument, environment key or value may contain a NUL byte. C strings
  end at NUL, so a value would be truncated silently.

### 8.3 Spawning (`spawn`, line 304)

The process is launched with `posix_spawn`, configured precisely:

| Setting | Purpose |
|---|---|
| `posix_spawn_file_actions_addopen(STDIN ← /dev/null)` | The command can never wait on stdin or a prompt |
| `adddup2(pipe → STDOUT)`, `adddup2(pipe → STDERR)` | Output is captured through two pipes |
| `addchdir` (macOS 26+) / `addchdir_np` | Sets the working directory without changing the parent's |
| `POSIX_SPAWN_CLOEXEC_DEFAULT` | **Only** fds 0/1/2 are inherited. No other descriptor of the app leaks into Git or ssh |
| `POSIX_SPAWN_SETPGROUP` with pgroup 0 | The child gets **its own process group**, so the whole tree (git → ssh → helpers) can be signalled together |
| `SETSIGDEF` (all) + `SETSIGMASK` (empty) | The child starts with default signal handlers and no blocked signals, whatever the app has set |

The environment is passed sorted as `KEY=VALUE` C strings.
`withCStringArray` `strdup`s them and frees them afterwards.

### 8.4 File descriptor hygiene (`DescriptorSet`, line 417)

- Each pipe is created and marked `FD_CLOEXEC` right away. If an end lands on
  0–2 (because the host app closed a standard fd), it is moved above stderr
  with `F_DUPFD_CLOEXEC`. That keeps the `dup2` actions from overwriting each
  other.
- All descriptors created for one launch are tracked. On any failure,
  `closeAll()` closes them, so there are no fd leaks on error paths.
- After a successful spawn, the parent closes its copies of the **write** ends
  right away. Otherwise the readers would never see EOF.

### 8.5 Waiting without blocking Swift concurrency (`execute`, line 253)

```swift
return try await withTaskCancellationHandler {
    … spawn …
    return try await withCheckedThrowingContinuation { continuation in
        let thread = Thread {
            continuation.resume(with: ProcessMonitor.run(…))
        }
        thread.name = "ProcessGit \(processID)"
        thread.start()
    }
} onCancel: {
    controller.abort()
}
```

The blocking wait happens on a **dedicated `Thread` per process**, never on a
cooperative-pool thread. With six repositories in flight there are about six
monitor threads parked in `kevent` (a few more while the concurrent local
checks of §6 run). The Swift concurrency pool stays free for
the UI and the scanner. This avoids the pool starvation that a blocking
`waitUntilExit()` inside `async` code causes.

### 8.6 The monitor: one kqueue for everything (`ProcessMonitor`, line 587)

A single `kqueue` per process watches:

- `EVFILT_READ` on the stdout and stderr pipes. Data is read in 64 KiB chunks
  and appended. A `read` returning 0 means EOF, and that reader closes.
- `EVFILT_PROC` / `NOTE_EXIT` on the PID tells the monitor the process has
  exited.
- `EVFILT_USER` is the wake-up event the cancellation handler triggers.
- `EVFILT_TIMER` is the one-shot SIGKILL escalation timer (see 8.7).

**Both pipes are drained at the same time.** A process that writes a lot to
stderr while the parent is reading stdout, or the reverse, can never deadlock
on a full pipe buffer. Normal completion is *exited **and** both pipes at EOF*,
so no trailing output is lost.

`finish()` then calls `waitpid` to reap the child (retrying on `EINTR`). It
decodes the exit status: `status >> 8` for a normal exit, or the signal number
with `.uncaughtSignal`.

### 8.7 Cancellation and kill escalation (`ProcessController`, line 470)

`ProcessController` is shared by the caller, the cancellation handler and the
monitor thread. Its state is protected by an `OSAllocatedUnfairLock`.

1. **Cancel** (task cancelled, or timeout; see 8.8) → `abort()`:
   - It sends `SIGTERM` to the **whole process group**: `kill(-pgid, SIGTERM)`.
   - It triggers the `EVFILT_USER` event, so the monitor wakes immediately
     from `kevent`.
   - If cancellation happens *before* the PID is known, `attach(processID:)`
     sends the SIGTERM as soon as the spawn returns. There is no race window.
2. The monitor (`beginAbort`) **stops reading immediately**. The output will
   be discarded anyway, and a process *outside* the group (for example a
   daemonised ssh ControlMaster) could keep the pipes open forever.
3. It arms a **250 ms** `EVFILT_TIMER`. When it fires, `escalate()` sends
   `SIGKILL` to the group.
4. The escalation is skipped early when the leader has exited and
   `groupHasLiveMembersBesidesLeader` reports none left. It checks with
   `proc_listpgrppids` and `proc_pidinfo`, ignoring zombies.
   `kill(-pgid, 0)` cannot answer this, because it also succeeds for the
   zombie leader.
5. **PID-reuse safety.** Signals are sent only while the process is
   *unreaped*. Until `waitpid` runs, the PID (and so the group ID) cannot be
   reused by an unrelated process. `markReaped()` is set just before
   `waitpid`, and after that no signal is ever sent.
6. The result of an aborted run is `CancellationError`.

### 8.8 Timeouts (`run(timeout:)`, line 155)

The timeout is a race inside a task group:

```swift
withThrowingTaskGroup(of: Outcome.self) { group in
    group.addTask { .completed(try await execute()) }
    group.addTask { try await Task.sleep(for: timeout); return .timedOut }
    let first = try await group.next()
    group.cancelAll()
    …  // .completed → return result, .timedOut → throw ProcessGitError.timedOut
}
```

If the sleep wins, `cancelAll()` cancels the `execute()` child. Its
cancellation handler runs the full SIGTERM → 250 ms → SIGKILL sequence on the
process group. The task group does not return until that child has finished,
so **the process is reaped before `run` throws `timedOut`**. A timed-out
`git fetch` never leaves a running `git` or `ssh` behind.

### 8.9 Time limits used by the app

| Command | Limit |
|---|---|
| `git --version` (availability check) | 20 s |
| `git fetch` | 45 s (`RepositoryScanPolicy.standard`) |
| `git status`, `git stash list` | 20 s |
| `ssh -G` (alias resolution) | 5 s |
| `ssh` connect during fetch (when the app sets the SSH command) | 10 s (`ConnectTimeout`) |
| Other local Git commands (`for-each-ref`, `rev-list`, …) | none (cancellable) |

---

## 9. Timeouts, cancellation and stale-result protection

**Where:** `AppModel.scan(folderURL:)` (`AppModel.swift:111`) and
`rescanProject(_:)` (line 78).

Cancellation is structured from top to bottom:

```
AppModel.scanTask.cancel()
  → RepositoryScanner task group children cancelled
    → GitCommandRunner.run → ProcessGit.execute onCancel
      → SIGTERM process group → (250 ms) SIGKILL → waitpid
```

On top of cancellation, `AppModel` keeps a **scan generation counter**:

- Each full scan increments `scanGeneration` and records `generation`.
- Every callback (`progress`, `update`) and the final assignment check
  `!Task.isCancelled && scanGeneration == generation` before changing state.
- A late callback from a replaced scan, which can arrive after a cancel
  because hops to the main actor are asynchronous, is therefore **ignored**.
  It never overwrites the newer scan's data.
- A new full scan also cancels all single-project rescans and clears their
  state, because a full scan supersedes them.

`CancellationError` is caught separately everywhere (`catch is
CancellationError`) and rethrown or ignored silently. It is never shown as an
error alert.

---

## 10. Live progress and incremental results

**Where:** `RepositoryScanProgress` (`Models.swift`), callbacks in
`performScan`, `CatalogScan.merging` (`Models.swift`).

The scanner reports to the UI through two `@MainActor @Sendable` closures:

- **`progress`** sends the status line:
  - `.discoveringRepositories` → "Finding Git repositories…"
  - `.foundRepositories` → "Found 12 GitHub repositories among 15 Git
    repositories in 340 folders."
  - `.checking(names, completed, total)` → "Checking A, B, C and 3 more (4 of
    20 done)…". It lists the repositories in flight, at most three names.
  - `.finished` for the last one.
- **`update`** sends a partial `CatalogScan` after **every** completed
  repository, so the sidebar fills in while the scan runs and the first
  project is selected as soon as it exists.

After each completed repository both closures are called inside one
`MainActor.run`, so the catalog and the status line change in the same
SwiftUI update.

When **rescanning the same folder**, `CatalogScan.merging(partial, into:
previous)` keeps projects that have not been rescanned yet visible and
selectable from the previous result. Rescanned projects replace them in
place, and new ones are appended. The list does not empty and then refill.

`await Task.yield()` after each update gives SwiftUI a chance to render
between results.

---

## 11. Single-project rescan

**Where:** `AppModel.rescanProject(_:)` and `RepositoryScanner.rescanProject(at:)`
(`RepositoryScanner.swift:204`). Triggered with **⌘R**, the project header
button or the sidebar context menu.

- It runs the availability check, remote qualification and `scanRepository`
  for that one repository only. The folder is not walked again.
- Each project has its own `Task` in `projectTasks[id]`. Several projects can
  be rescanned at the same time, but the same project cannot be rescanned
  twice at once (`rescanningProjectIDs`).
- It is ignored during a full scan, which checks every project anyway.
- The result is applied with `CatalogScan.replacingProject`. If the
  repository no longer has a GitHub remote (`nil`), it moves to "other hosts"
  and the selection moves to the first project.
- It uses the same generation check as full scans, so a full scan started
  meanwhile wins.

---

## 12. Error handling and warnings

The design principle is that **one bad repository never fails the scan**.

| Situation | Result |
|---|---|
| Folder unreadable | Scan fails: `cannotReadFolder` |
| Git not runnable | Scan fails: `gitUnavailable` (explains why) |
| `git remote` fails (dubious ownership, corrupt repository) | Listed under **Skipped** with the reason |
| No github.com remote | Listed under **Other hosts** |
| Fetch fails or times out | Project warning; cached refs are compared |
| Malformed ref lines | Ignored; "Ignored N unreadable branch records" warning |
| `rev-list` fails for a branch | Branch status **Unknown** + warning |
| Reading refs fails entirely | Project shown with no branches and a warning |
| `status` / `stash` fails | Local changes shown as unknown, not as clean |

Warnings are combined with `RepositoryWarnings.combine`, which trims them,
drops empty ones and joins them with newlines. `ProjectScan.warningMessage`
normalises them again, so an empty diagnostic never shows an orange banner.

---

## 13. User interface features

**Where:** `GitBranchStatus/ContentView.swift`.

- **Folder picker** (`.fileImporter`), ⌘O. The last folder is restored and
  scanned at launch. `GitBranchStatusApp.init` creates the `AppModel` and
  calls `restoreLastFolder()` before the first frame, so launch goes straight
  to the scanning/catalog view and never builds the welcome screen only to
  replace it a frame later.
- **Full rescan:** ⇧⌘R. **Project rescan:** ⌘R.
- **Sidebar** lists projects with a health summary ("N of M local need
  attention", local changes). Below them, labels count the *Other hosts* and
  *Skipped* repositories, and their tooltips list the paths and reasons.
- **Context menu per project:** Rescan Project, Reveal in Finder, Open in
  Terminal (opens Terminal.app with the folder through `NSWorkspace`), and
  Open on GitHub.
- **Project header:** shows the current branch or detached HEAD, a summary
  card per status, local-changes summary and a shallow-clone warning.
- **Branch filter** picker: All, Needs attention, Local ahead, In sync,
  Remote ahead, Diverged, Could not compare (`BranchFilter`).
- **Search** (`.searchable`, toolbar placement) filters branches by name. It is
  attached to the whole detail column, not to the project view, so the
  toolbar search field is created once with the window rather than when the
  first project appears mid-scan. The search text is cleared when another
  project is selected; the status filter is kept.
- **Branch counts** for the sidebar row and the header summary cards come from
  `ProjectScan.branchCounts` (`BranchCounts`, `Models.swift`), which counts
  per status, local, remote-only and needs-attention in a single pass over the
  branches. The visible (filtered) branch list is computed once per update.
- **Branch table** columns: Branch (with current-branch marker and upstream
  info, including a differently named or other-remote upstream), Status,
  Local and Remote short OIDs (8 characters), Ahead, Behind.
- **Warning banner** for fetch and compare problems.

---

## 14. Persistence

- Only one value is persisted: the last scanned folder path, in
  `UserDefaults` under `lastScannedFolderPath` (`AppModel.lastFolderKey`).
- If that folder no longer exists at launch, the key is removed and the
  welcome screen is shown.
- Tests construct `AppModel` with `defaults: nil`, so nothing is remembered.
- The app is **not sandboxed** (`ENABLE_APP_SANDBOX = NO`). It needs to run
  `/opt/homebrew/bin/git`, read `~/.ssh/config`, and use the user's
  credential helpers and SSH agent.

---

## 15. Tuning knobs

| Setting | Location | Default |
|---|---|---|
| Parallel repositories (fetch and remote lookup) | `RepositoryScanPolicy(maxConcurrentRepositories:)` | 12 (minimum 1) |
| Fetch timeout | `RepositoryScanPolicy(fetchTimeout:)` / `.standard` | 45 s |
| Status/stash timeout | `RepositoryScanner.localStatusTimeout` | 20 s |
| Git availability timeout | `RepositoryScanner.gitAvailabilityTimeout` | 20 s |
| SSH alias resolution timeout | `SSHHostResolver.hostName` | 5 s |
| Batch-mode SSH command | `GitCommandRunner.nonInteractiveSSHCommand` | `ssh -oBatchMode=yes -oConnectTimeout=10` |
| Git search order | `GitCommandRunner.candidateExecutablePaths` | Homebrew arm64 → Homebrew Intel → `/usr/bin/git` |
| Kill escalation delay | `ProcessMonitor.escalationDelayMilliseconds` (ProcessGit) | 250 ms |
| Pipe read buffer | `ProcessMonitor.bufferSize` (ProcessGit) | 64 KiB |

The scanner takes these through its initializer, so tests can inject a short
timeout, a lower limit, a fake `GitCommandRunner` environment or a custom
`SSHHostResolver` (with its own `ssh` binary and config file).

---

## 16. Performance

Version 1.1.9 removed work found in an Instruments trace of a full scan. The
changes are described in their sections; in summary:

| Change | Effect | Section |
|---|---|---|
| Concurrency raised from 6 to 12 | Fetches are network-bound and dominated scan time | §4 |
| Remotes read concurrently, shared `SSHHostCache` actor | First fetch starts sooner | §3 |
| One `for-each-ref` for local and remote refs | One process per repository instead of two | §5.2 |
| `rev-list` skipped when both sides are the same commit | No process for in-sync branches | §5.4 |
| `symbolic-ref` skipped when a current branch is known | One process fewer per repository | §6 |
| Shallow, status, stash, detached-HEAD checks run concurrently | Shorter per-repository time | §6 |
| Partial catalog and progress in one main-actor hop | Half as many UI updates during a scan | §4, §10 |
| Git environment built once per runner | Less work per command | §7 |
| Model created and folder restored in `App.init` | Welcome screen not built at launch | §13 |
| Toolbar search attached to the detail column | Toolbar not rebuilt when the first project appears | §13 |
| Branch counts in one pass, visible branches filtered once | Less main-thread work per redraw | §13 |

---

## 17. Tests

The `GitBranchStatusTests` target uses Swift Testing.

| File | Covers |
|---|---|
| `RepositoryScannerTests.swift` | `RepositoryScanner`, `RepositoryScanPolicy` and `SSHHostResolver` against real temporary Git repositories: discovery, qualification, comparison, timeouts, cancellation |
| `ModelsTests.swift` | Model types, remote URL parsing, filters, warnings, catalog merging and `AppModel` |
| `GitCommandRunnerTests.swift` | Git selection, the non-interactive environment and enforced configuration |
| `WelcomeRenderingTests.swift` | Rendering of the welcome screen |
| `TestSupport.swift` | Shared helpers: temporary folders, process checks, `waitUntil` (runs on the caller's actor), repository and scanner fixtures |
