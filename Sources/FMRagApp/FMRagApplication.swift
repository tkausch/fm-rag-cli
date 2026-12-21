import AppKit
import SwiftUI

/// The fm-rag app: one window to choose a folder, ask questions and read cited answers.
///
/// ## Overview
///
/// It uses the same ``FMRagCore`` pipeline as the `fm-rag` command and the same store, in
/// the folder's `.fm-rag`, so a folder indexed by one is up to date for the other.
@main
struct FMRagApplication: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("fm-rag", id: "main") {
            ContentView()
        }
        .defaultSize(width: 860, height: 680)
    }
}

/// Makes the bare executable behave like an app.
///
/// ## Overview
///
/// SwiftPM builds `FMRagApp` as a plain executable, not an `.app` bundle. Without this
/// delegate it would start without a Dock icon or menu bar and stay open after its window
/// is closed.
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
