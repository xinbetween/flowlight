import Foundation
import NetworkExtension

/// Store signing changes entitlements, not the macOS content filter's system-extension lifecycle.
@main
enum StoreFilterMain {
    static func main() {
        autoreleasepool {
            NEProvider.startSystemExtensionMode()
            IPCServer.shared.startListener()
        }
        dispatchMain()
    }
}
