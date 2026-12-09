import AppKit
import SwiftUI

/// The fm-rag app: one window to choose a folder, ask questions and read cited answers.
///
/// It uses the same ``FMRagCore`` pipeline as the `fm-rag` command and the same per-folder
/// index, because both binaries embed `Support/Info.plist` with one bundle identifier. A
/// folder indexed by one is up to date for the other.
@main
struct FMRagApplication: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("fm-rag", id: "main") {
            ContentView()
        }
    }
}

/// Makes the bare executable behave like an app.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Started as a plain executable (`swift run FMRagApp`), not from an .app bundle,
        // the process isn't a regular app yet: give it a Dock icon and a menu bar and take focus.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
