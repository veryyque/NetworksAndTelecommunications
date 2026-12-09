import SwiftUI

@main struct SnakesApp: App {
    private static let defaultWindowSize = CGSize(width: 1320, height: 850)

    var body: some Scene {
        WindowGroup("Змейка по сети") { SessionView() }
            .defaultSize(width: Self.defaultWindowSize.width, height: Self.defaultWindowSize.height)
    }
}
