import SwiftUI
import AVFoundation

@main
struct ListenerBarApp: App {
    @StateObject private var store = ItemStore()

    init() {
        // Request mic permission up-front so the daemon (launched as a child process)
        // inherits the bit. Without this, nohup-detached children never trigger a TCC
        // prompt and macOS silently delivers null audio buffers.
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
    }

    var body: some Scene {
        MenuBarExtra {
            PopoverView()
                .environmentObject(store)
                .frame(width: 380, height: 480)
        } label: {
            Image(systemName: store.daemonRunning ? "ear.fill" : "ear")
        }
        .menuBarExtraStyle(.window)
    }
}
