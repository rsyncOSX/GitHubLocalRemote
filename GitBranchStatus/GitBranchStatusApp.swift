import SwiftUI

@main
struct GitBranchStatusApp: App {
    @State private var model: AppModel

    /// The model is created once, here, and the last folder is restored before
    /// the first frame, so launch builds the catalog directly instead of
    /// building the welcome screen and replacing it a frame later.
    init() {
        let model = AppModel(defaults: .standard)
        model.restoreLastFolder()
        _model = State(initialValue: model)
    }

    var body: some Scene {
        Window("Git Branch Status", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 820, minHeight: 520)
        }
        .defaultSize(width: 1120, height: 720)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
    }
}
