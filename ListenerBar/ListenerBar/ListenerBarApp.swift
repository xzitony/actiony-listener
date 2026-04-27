import SwiftUI

@main
struct ListenerBarApp: App {
    @StateObject private var store = ItemStore()

    var body: some Scene {
        MenuBarExtra {
            PopoverView()
                .environmentObject(store)
                .frame(width: 380, height: 480)
        } label: {
            // SF Symbol changes when daemon is detected as running
            Image(systemName: store.daemonRunning ? "ear.fill" : "ear")
        }
        .menuBarExtraStyle(.window)
    }
}
