import SwiftUI

/// The fm-rag iPhone app: choose a folder in Files, ask questions and read cited answers.
///
/// ## Overview
///
/// It uses the same ``FMRagCore`` pipeline and the same ``AppModel`` as the Mac app; only the
/// views are its own. It is built by the `FMRagPhone` target of the Xcode project in `AppStore/`,
/// not by the Swift package, because SwiftPM can't build an iOS app bundle.
@main
struct FMRagPhoneApp: App {
    var body: some Scene {
        WindowGroup {
            PhoneView()
        }
    }
}
