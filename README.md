# Git Branch Status

A native macOS app that scans a folder of local projects and compares every
local branch with the corresponding branch on GitHub.

## What it shows

- **Local ahead** — the local branch contains commits not on GitHub.
- **In sync** — both references point to the same commit.
- **Remote ahead** — GitHub contains commits not in the local branch.
- **Diverged** — both sides contain unique commits and require a merge or rebase.

Branches that exist on only one side are included as local-ahead or
remote-ahead and clearly labeled as local-only or remote-only.

![](images/gitstatus.png)

## How scanning works

1. Choose a folder containing project folders.
2. The app recursively checks every visible subfolder for a `.git` directory.
3. Before scanning, it qualifies repositories with a `github.com` remote,
   preferring `origin`, and reports how many it found.
4. It runs `git fetch --prune` for that remote, checking up to six
   repositories at a time so a few slow hosts do not hold up the rest.
5. It compares local and remote branch commit graphs with
   `git rev-list --left-right --count`.

If fetching fails, the app displays a warning and uses the cached remote
references already present in the repository.

Each project also shows uncommitted files and stashes, since a branch can be
in sync with GitHub while work sits only in the working tree, and marks the
checked-out branch (or a detached HEAD). A single project can be rescanned
with ⌘R or from its right-click menu, which also reveals it in Finder, opens
it in Terminal or opens it on GitHub. The app
remembers the last folder and scans it again at launch.

Git is taken from Homebrew when installed (`/opt/homebrew/bin/git`, then
`/usr/local/bin/git`), otherwise Apple's `/usr/bin/git`. Every command runs
with `GIT_OPTIONAL_LOCKS=0`, `core.fsmonitor=false` and hooks disabled, so
scanning does not rewrite a repository's index or run its monitor or hook
programs. A repository's `core.sshCommand` and credential helper are still
used for fetching, so per-project keys keep working.

The app target explicitly sets `ENABLE_APP_SANDBOX = NO`.

## Build

Open `GitBranchStatus.xcodeproj` in Xcode, or run:

```sh
xcodebuild \
  -project GitBranchStatus.xcodeproj \
  -scheme GitBranchStatus \
  -configuration Debug \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO \
  build
```

The built app will be at:

`build/Build/Products/Debug/GitBranchStatus.app`

Run tests with:

```sh
xcodebuild \
  -project GitBranchStatus.xcodeproj \
  -scheme GitBranchStatus \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO \
  test
```
