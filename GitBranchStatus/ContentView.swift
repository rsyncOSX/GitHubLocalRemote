import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var model: AppModel
    @State private var isChoosingFolder = false

    /// The app passes a model that remembers its folder in
    /// `UserDefaults.standard`; tests and previews pass one that remembers
    /// nothing.
    init(model: AppModel) {
        _model = State(initialValue: model)
    }

    var body: some View {
        Group {
            switch model.phase {
            case .idle:
                WelcomeView {
                    isChoosingFolder = true
                }
/*
            case .scanning where model.catalogScan == nil:
                ScanningView(progress: model.scanProgress)
*/
            case .scanning, .loaded:
                CatalogView(
                    model: model,
                    chooseFolder: { isChoosingFolder = true }
                )
            }
        }
        .fileImporter(
            isPresented: $isChoosingFolder,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case let .success(urls):
                if let folderURL = urls.first {
                    model.selectFolder(folderURL)
                }
            case let .failure(error):
                model.errorMessage = error.localizedDescription
            }
        }
        .fileDialogMessage("Choose the folder that contains your local Git projects.")
        .fileDialogConfirmationLabel("Scan Folder")
        .alert(
            "Scan failed",
            isPresented: Binding(
                get: { model.errorMessage != nil },
                set: {
                    if !$0 {
                        model.errorMessage = nil
                    }
                }
            )
        ) {
            Button("OK", role: .cancel) {
                model.errorMessage = nil
            }
        } message: {
            Text(model.errorMessage ?? "An unknown error occurred.")
        }
    }
}

private struct WelcomeView: View {
    let chooseFolder: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 48, weight: .medium))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text("Git Branch Status")
                    .font(.largeTitle.weight(.semibold))
                Text("Compare every local branch with its GitHub remote.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            Button("Choose Projects Folder…", systemImage: "folder") {
                chooseFolder()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut("o", modifiers: .command)
            .accessibilityHint("Opens a folder picker and scans its project folders")
        }
        .padding(48)
    }
}

private struct ScanningView: View {
    let progress: RepositoryScanProgress?

    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)
            Text("Scanning projects and fetching GitHub remotes…")
                .font(.headline)
            ScanStatusLine(progress: progress)
                .frame(minWidth: 360)
        }
        .padding(48)
        .accessibilityElement(children: .combine)
    }
}

private struct CatalogView: View {
    @Bindable var model: AppModel
    let chooseFolder: () -> Void
    @State private var branchSearchText = ""

    var body: some View {
        NavigationSplitView {
            ProjectSidebar(
                model: model,
                scan: model.catalogScan,
                selectedProjectID: $model.selectedProjectID
            )
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 340)
        } detail: {
            Group {
                if let project = model.selectedProject {
                    ProjectDetailView(model: model, project: project, searchText: $branchSearchText)
                } else if let scan = model.catalogScan, scan.projects.isEmpty {
                    NoProjectsView(scan: scan)
                } else {
                    ContentUnavailableView(
                        "Select a Project",
                        systemImage: "arrow.triangle.branch",
                        description: Text("Choose a GitHub project in the sidebar.")
                    )
                }
            }
            // Attached to the whole detail column rather than to the project
            // view, so the toolbar search item is created once with the window
            // instead of when the first project appears mid-scan.
            .searchable(text: $branchSearchText, placement: .toolbar, prompt: "Filter branches")
        }
        .navigationSplitViewStyle(.balanced)
        .safeAreaInset(edge: .bottom) {
            if model.isScanning {
                ScanStatusLine(progress: model.scanProgress)
            }
        }
        .toolbar {
            ToolbarItemGroup {
                Button("Choose Folder", systemImage: "folder") {
                    chooseFolder()
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("Rescan", systemImage: "arrow.clockwise") {
                    model.rescan()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(model.isScanning)
            }
        }
    }
}

private struct ScanStatusLine: View {
    let progress: RepositoryScanProgress?

    private var displayedProgress: RepositoryScanProgress {
        progress ?? .discoveringRepositories
    }

    var body: some View {
        HStack(spacing: 8) {
            if displayedProgress.isFinished {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
            }

            Text(displayedProgress.message)
                .font(.callout)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(displayedProgress.message)
    }
}

private struct ProjectSidebar: View {
    let model: AppModel
    let scan: CatalogScan?
    @Binding var selectedProjectID: ProjectScan.ID?

    var body: some View {
        List(selection: $selectedProjectID) {
            if let scan {
                Section("GitHub Projects") {
                    ForEach(scan.projects) { project in
                        ProjectSidebarRow(
                            project: project,
                            isRescanning: model.isRescanning(project.id)
                        )
                        .tag(project.id)
                        .contextMenu {
                            Button("Rescan Project", systemImage: "arrow.clockwise") {
                                model.rescanProject(project.id)
                            }
                            .disabled(model.isScanning || model.isRescanning(project.id))
                            Divider()
                            Button("Reveal in Finder", systemImage: "folder") {
                                ProjectLocations.revealInFinder(project.directoryURL)
                            }
                            Button("Open in Terminal", systemImage: "terminal") {
                                ProjectLocations.openInTerminal(project.directoryURL)
                            }
                            Button("Open on GitHub", systemImage: "link") {
                                NSWorkspace.shared.open(project.remoteWebURL)
                            }
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let scan {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(scan.projects.count) GitHub project\(scan.projects.count == 1 ? "" : "s")")
                        .font(.caption.weight(.semibold))
                    Text(
                        "Found \(scan.githubRepositoryCount) GitHub repos among \(scan.gitRepositoryCount) Git repos in \(scan.candidateDirectoryCount) folders"
                    )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !scan.skippedRepositories.isEmpty {
                        SkippedRepositoriesLabel(repositories: scan.skippedRepositories)
                    }
                    if !scan.otherHostRepositories.isEmpty {
                        OtherHostRepositoriesLabel(repositories: scan.otherHostRepositories)
                    }
                    Text(scan.folderURL.path)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(scan.folderURL.path)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.bar)
            }
        }
        .navigationTitle("Projects")
    }
}

/// Repositories that were found but not listed because no remote is on
/// github.com, so they do not silently disappear from the summary.
private struct OtherHostRepositoriesLabel: View {
    let repositories: [URL]

    private var details: String {
        repositories.map(\.path).joined(separator: "\n")
    }

    var body: some View {
        Label(
            "\(repositories.count) without a github.com remote",
            systemImage: "network.slash"
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .help(details)
        .accessibilityHint(details)
    }
}

private struct SkippedRepositoriesLabel: View {
    let repositories: [SkippedRepository]

    private var details: String {
        repositories
            .map { "\($0.directoryURL.path): \($0.reason)" }
            .joined(separator: "\n\n")
    }

    var body: some View {
        Label(
            "\(repositories.count) \(repositories.count == 1 ? "repository" : "repositories") could not be read",
            systemImage: "exclamationmark.triangle.fill"
        )
        .font(.caption)
        .foregroundStyle(.orange)
        .help(details)
        .accessibilityHint(details)
    }
}

private struct ProjectSidebarRow: View {
    let project: ProjectScan
    var isRescanning = false

    private func isHealthy(_ counts: BranchCounts) -> Bool {
        project.warningMessage == nil && !project.branches.isEmpty && counts.attention == 0
            && !project.hasLocalChanges
    }

    private func summary(_ counts: BranchCounts) -> String {
        if project.warningMessage != nil, project.branches.isEmpty {
            return "Could not read branches"
        }
        if project.branches.isEmpty {
            return "No branches found"
        }
        let remoteOnlySuffix = counts.remoteOnly == 0 ? "" : " · \(counts.remoteOnly) remote only"
        let localCount = counts.local
        if counts.attention == 0 {
            let synced = localCount == 1 ? "Local branch in sync" : "All \(localCount) local branches in sync"
            return localCount == 0 ? "\(counts.remoteOnly) remote only" : synced + remoteOnlySuffix
        }
        return "\(counts.attention) of \(localCount) local need attention" + remoteOnlySuffix
    }

    var body: some View {
        // Counted once per row update rather than once per derived value.
        let counts = project.branchCounts
        let isHealthy = isHealthy(counts)
        HStack(spacing: 9) {
            Group {
                if isRescanning {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: isHealthy ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(isHealthy ? .green : .orange)
                }
            }
            .frame(width: 16)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(project.name)
                    .lineLimit(1)
                Text(summary(counts))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if project.hasLocalChanges, let changes = project.localChanges {
                    Label(changes.summary, systemImage: "pencil.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

private struct ProjectDetailView: View {
    let model: AppModel
    let project: ProjectScan
    @Binding var searchText: String
    @State private var filter: BranchFilter = .all

    private var visibleBranches: [BranchRecord] {
        project.branches.filter { branch in
            filter.includes(branch)
                && (searchText.isEmpty || branch.name.localizedCaseInsensitiveContains(searchText))
        }
    }

    var body: some View {
        // Filtered once per update, not once for the check and again for the table.
        let branches = visibleBranches
        VStack(spacing: 0) {
            ProjectHeader(model: model, project: project, filter: $filter)

            if let warning = project.warningMessage {
                WarningBanner(message: warning)
            }

            if branches.isEmpty {
                emptyState
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                BranchTable(branches: branches, remoteName: project.remoteName)
            }
        }
        .navigationTitle(project.name)
        // The status filter is kept while moving between projects, which helps
        // triage, but a branch-name search belongs to one project.
        .onChange(of: project.id) {
            searchText = ""
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !searchText.isEmpty {
            ContentUnavailableView.search(text: searchText)
        } else if project.branches.isEmpty {
            ContentUnavailableView(
                "No Branches",
                systemImage: "arrow.triangle.branch",
                description: Text("No local or \(project.remoteName) branches were found.")
            )
        } else {
            ContentUnavailableView {
                Label("No Matching Branches", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text("None of the \(project.branches.count) branches match “\(filter.title)”.")
            } actions: {
                Button("Show All Branches") {
                    filter = .all
                }
            }
        }
    }
}

private struct ProjectHeader: View {
    let model: AppModel
    let project: ProjectScan
    @Binding var filter: BranchFilter

    private var isRescanning: Bool {
        model.isRescanning(project.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(project.name)
                        .font(.title.bold())
                    Label(project.directoryURL.path, systemImage: "folder")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(project.directoryURL.path)
                        .textSelection(.enabled)
                        .accessibilityLabel("Local repository path: \(project.directoryURL.path)")
                    Link(destination: project.remoteWebURL) {
                        Label(
                            "\(project.remoteWebURL.path.dropFirst()) · \(project.remoteName)",
                            systemImage: "link"
                        )
                    }
                    .font(.callout)
                    if let head = project.headDescription {
                        Label(head, systemImage: project.detachedHeadOID == nil ? "arrow.triangle.branch" : "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(project.detachedHeadOID == nil ? .secondary : Color.orange)
                    }
                    if project.hasLocalChanges, let changes = project.localChanges {
                        Label("Uncommitted work: \(changes.summary)", systemImage: "pencil.circle")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                    if project.isShallowClone {
                        Label(
                            "Shallow clone — ahead and behind counts may be incomplete",
                            systemImage: "square.stack.3d.down.right"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 8) {
                    HStack(spacing: 6) {
                        Button {
                            model.rescanProject(project.id)
                        } label: {
                            if isRescanning {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Label("Rescan", systemImage: "arrow.clockwise")
                            }
                        }
                        .help("Fetch and compare this project again")
                        .keyboardShortcut("r", modifiers: .command)
                        .disabled(model.isScanning || isRescanning)

                        Button("Finder", systemImage: "folder") {
                            ProjectLocations.revealInFinder(project.directoryURL)
                        }
                        .help("Reveal the project folder in Finder")

                        Button("Terminal", systemImage: "terminal") {
                            ProjectLocations.openInTerminal(project.directoryURL)
                        }
                        .help("Open a Terminal window in the project folder")
                    }
                    .controlSize(.small)

                    Picker("Branch status", selection: $filter) {
                        ForEach(BranchFilter.allCases) { filter in
                            Text(filter.title).tag(filter)
                        }
                    }
                    .frame(width: 170)
                }
            }

            let counts = project.branchCounts
            HStack(spacing: 10) {
                SummaryCard(
                    title: "Local ahead",
                    count: counts.count(for: .localAhead),
                    systemImage: "arrow.up.circle.fill",
                    color: .blue
                )
                SummaryCard(
                    title: "In sync",
                    count: counts.count(for: .inSync),
                    systemImage: "checkmark.circle.fill",
                    color: .green
                )
                SummaryCard(
                    title: "Remote ahead",
                    count: counts.count(for: .remoteAhead),
                    systemImage: "arrow.down.circle.fill",
                    color: .orange
                )
                SummaryCard(
                    title: "Diverged",
                    count: counts.count(for: .diverged),
                    systemImage: "arrow.triangle.branch",
                    color: .red
                )
                SummaryCard(
                    title: "Unknown",
                    count: counts.count(for: .unknown),
                    systemImage: "questionmark.circle.fill",
                    color: .gray
                )
            }
        }
        .padding(20)
    }
}

private struct SummaryCard: View {
    let title: String
    let count: Int
    let systemImage: String
    let color: Color

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: systemImage)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(count, format: .number)
                    .font(.title3.bold())
                    .monospacedDigit()
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(color.opacity(0.08), in: .rect(cornerRadius: 9))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(count)")
    }
}

private struct WarningBanner: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(message)
                .font(.callout)
                .textSelection(.enabled)
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.1))
        .accessibilityElement(children: .combine)
    }
}

private struct BranchTable: View {
    let branches: [BranchRecord]
    let remoteName: String

    var body: some View {
        Table(branches) {
            TableColumn("Branch") { branch in
                if branch.tracksDifferentlyNamedBranch || branch.tracksOtherRemote,
                   let upstreamName = branch.upstreamName {
                    let upstream = "\(branch.upstreamRemoteName ?? remoteName)/\(upstreamName)"
                    VStack(alignment: .leading, spacing: 1) {
                        BranchName(branch: branch)
                        Text("tracks \(upstream)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .help(
                        branch.tracksOtherRemote
                            ? "\(branch.name) tracks \(upstream). It is compared with the last fetched state of \(branch.upstreamRemoteName ?? ""), which this scan does not refresh."
                            : "\(branch.name) tracks \(upstream)"
                    )
                } else {
                    BranchName(branch: branch)
                        .help(branch.isCurrent ? "\(branch.name) is checked out" : branch.name)
                }
            }
            .width(min: 160, ideal: 230)

            TableColumn("Status") { branch in
                BranchStatusLabel(branch: branch)
            }
            .width(min: 150, ideal: 190)

            TableColumn("Local") { branch in
                CommitLabel(value: branch.localShortOID)
            }
            .width(78)

            TableColumn("Remote") { branch in
                CommitLabel(value: branch.remoteShortOID)
            }
            .width(78)

            TableColumn("Ahead") { branch in
                CountLabel(value: branch.aheadCount)
            }
            .width(55)

            TableColumn("Behind") { branch in
                CountLabel(value: branch.behindCount)
            }
            .width(55)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
    }
}

/// A branch name, marked when it is the checked-out branch.
private struct BranchName: View {
    let branch: BranchRecord

    var body: some View {
        HStack(spacing: 5) {
            Text(branch.name)
                .fontWeight(branch.isCurrent ? .semibold : .regular)
                .lineLimit(1)
            if branch.isCurrent {
                Text("current")
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.tint.opacity(0.15), in: Capsule())
                    .foregroundStyle(.tint)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Opens a project folder in other apps.
@MainActor
enum ProjectLocations {
    static func revealInFinder(_ folderURL: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([folderURL])
    }

    /// Opens a new Terminal window whose working directory is the folder.
    static func openInTerminal(_ folderURL: URL) {
        guard let terminalURL = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: "com.apple.Terminal"
        ) else { return }
        NSWorkspace.shared.open(
            [folderURL],
            withApplicationAt: terminalURL,
            configuration: NSWorkspace.OpenConfiguration()
        )
    }
}

private struct BranchStatusLabel: View {
    let branch: BranchRecord

    private var color: Color {
        switch branch.status {
        case .localAhead: .blue
        case .inSync: .green
        case .remoteAhead: .orange
        case .diverged: .red
        case .unknown: .gray
        }
    }

    private var systemImage: String {
        switch branch.status {
        case .localAhead: "arrow.up.circle.fill"
        case .inSync: "checkmark.circle.fill"
        case .remoteAhead: "arrow.down.circle.fill"
        case .diverged: "arrow.triangle.branch"
        case .unknown: "questionmark.circle.fill"
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(branch.status.title)
                Text(branch.statusDetail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(branch.status.title), \(branch.statusDetail)")
    }
}

private struct CommitLabel: View {
    let value: String

    var body: some View {
        Text(value)
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(value == "—" ? .tertiary : .secondary)
            .textSelection(.enabled)
    }
}

private struct CountLabel: View {
    let value: Int?

    var body: some View {
        Text(value.map(String.init) ?? "—")
            .monospacedDigit()
            .foregroundStyle(value == nil ? .tertiary : .primary)
    }
}

private struct NoProjectsView: View {
    let scan: CatalogScan

    var body: some View {
        ContentUnavailableView {
            Label("No GitHub Projects Found", systemImage: "questionmark.folder")
        } description: {
            Text(
                "Found \(scan.gitRepositoryCount) Git repositories in \(scan.candidateDirectoryCount) folders, but none has a remote hosted on github.com."
            )
        } actions: {
            if !scan.skippedRepositories.isEmpty {
                SkippedRepositoriesLabel(repositories: scan.skippedRepositories)
            }
            if !scan.otherHostRepositories.isEmpty {
                OtherHostRepositoriesLabel(repositories: scan.otherHostRepositories)
            }
        }
    }
}

#Preview("Welcome") {
    ContentView(model: AppModel())
        .frame(width: 960, height: 620)
}
