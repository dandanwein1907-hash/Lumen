import SwiftUI

@main
struct LumenApp: App {
    var body: some Scene {
        WindowGroup {
            CameraScreen()
                .onAppear { UIApplication.shared.isIdleTimerDisabled = true } // keep screen on while framing
        }
    }
}
