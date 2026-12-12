import SwiftUI

@main
struct WristCardsiOSApp: App {
    @StateObject private var model = ManagerModel()

    var body: some Scene {
        WindowGroup {
            ManagerView()
                .environmentObject(model)
        }
    }
}
