import AnytimeRecoderShared
import SwiftUI

@main
struct AnytimeRecoderApp: App {
    init() {
        InitHelperKt.doInitKoin()
        InitHelperKt.doInitNapier()
    }

    var body: some Scene {
        WindowGroup {
            ComposeViewController()
                .ignoresSafeArea()
        }
    }
}
