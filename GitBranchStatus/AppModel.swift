import Foundation
import Observation

@MainActor
@Observable
final class AppModel {
    var phase: ScanPhase = .idle
    var catalogScan: CatalogScan?
    var selectedProjectID: ProjectScan.ID?
    var errorMessage: String?
    var scanProgress: RepositoryScanProgress?
    /// Projects being rescanned on their own, outside a full scan.
    var rescanningProjectIDs: Set<ProjectScan.ID> = []

    /// The `UserDefaults` key holding the path of the folder chosen last.
    static let lastFolderKey = "lastScannedFolderPath"

    @ObservationIgnored private let scanner: RepositoryScanner
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var projectTasks: [ProjectScan.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var scanGeneration = 0

    /// `defaults` stores the last chosen folder; `nil` (the default, used by
    /// tests) remembers nothing.
    init(
        scanner: RepositoryScanner = RepositoryScanner(policy: .standard),
        defaults: UserDefaults? = nil
    ) {
        self.scanner = scanner
        self.defaults = defaults
    }

    /// Scans the folder chosen in an earlier session, if it still exists.
    /// Does nothing once a folder has been chosen or a scan has started.
    func restoreLastFolder() {
        guard phase == .idle, catalogScan == nil, let defaults,
              let path = defaults.string(forKey: Self.lastFolderKey)
        else { return }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            defaults.removeObject(forKey: Self.lastFolderKey)
            return
        }
        selectFolder(URL(fileURLWithPath: path, isDirectory: true))
    }

    var selectedProject: ProjectScan? {
        guard let selectedProjectID else { return nil }
        return catalogScan?.projects.first { $0.id == selectedProjectID }
    }

    var isScanning: Bool {
        phase == .scanning
    }

    func selectFolder(_ folderURL: URL) {
        defaults?.set(folderURL.standardizedFileURL.path, forKey: Self.lastFolderKey)
        catalogScan = nil
        selectedProjectID = nil
        scan(folderURL: folderURL)
    }

    func rescan() {
        guard let folderURL = catalogScan?.folderURL else { return }
        scan(folderURL: folderURL)
    }

    func isRescanning(_ id: ProjectScan.ID) -> Bool {
        rescanningProjectIDs.contains(id)
    }

    /// Fetches and compares one project again without rescanning the folder.
    /// Ignored during a full scan, which checks every project anyway.
    func rescanProject(_ id: ProjectScan.ID) {
        guard !isScanning, !isRescanning(id),
              let project = catalogScan?.projects.first(where: { $0.id == id })
        else { return }

        let generation = scanGeneration
        rescanningProjectIDs.insert(id)
        projectTasks[id] = Task {
            defer {
                // A full scan started meanwhile has already reset this state.
                if scanGeneration == generation {
                    rescanningProjectIDs.remove(id)
                    projectTasks[id] = nil
                }
            }
            do {
                let updated = try await scanner.rescanProject(at: project.directoryURL)
                guard !Task.isCancelled, scanGeneration == generation,
                      let catalogScan
                else { return }
                self.catalogScan = catalogScan.replacingProject(id, with: updated)
                if updated == nil, selectedProjectID == id {
                    selectedProjectID = self.catalogScan?.projects.first?.id
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, scanGeneration == generation else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func scan(folderURL: URL) {
        scanTask?.cancel()
        // A full scan supersedes single-project rescans.
        projectTasks.values.forEach { $0.cancel() }
        projectTasks = [:]
        rescanningProjectIDs = []
        scanGeneration += 1
        let generation = scanGeneration
        phase = .scanning
        errorMessage = nil
        scanProgress = .discoveringRepositories

        scanTask = Task {
            do {
                let result = try await scanner.scan(
                    folderURL: folderURL,
                    progress: { progress in
                        guard !Task.isCancelled,
                              self.scanGeneration == generation
                        else { return }
                        self.scanProgress = progress
                    },
                    update: { partialResult in
                        guard !Task.isCancelled,
                              self.scanGeneration == generation
                        else { return }
                        self.catalogScan = CatalogScan.merging(
                            partialResult,
                            into: self.catalogScan
                        )
                        if self.selectedProjectID == nil {
                            self.selectedProjectID = partialResult.projects.first?.id
                        }
                    }
                )
                guard !Task.isCancelled, scanGeneration == generation else { return }

                catalogScan = result
                if let selectedProjectID,
                   result.projects.contains(where: { $0.id == selectedProjectID })
                {
                    self.selectedProjectID = selectedProjectID
                } else {
                    selectedProjectID = result.projects.first?.id
                }
                phase = .loaded
                scanProgress = nil
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, scanGeneration == generation else { return }
                phase = catalogScan == nil ? .idle : .loaded
                scanProgress = nil
                errorMessage = error.localizedDescription
            }
        }
    }
}
