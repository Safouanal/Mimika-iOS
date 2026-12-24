import SwiftUI
import Translation

@main
struct MimikaApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .translationTask(model.translationConfig) { session in
                    await model.consume(session: session)
                }
        }
    }
}
