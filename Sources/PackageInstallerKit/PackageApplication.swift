#if os(macOS)
import AppKit

/// The package has synchronous modal entry points rather than application.run().
/// Complete AppKit's launch once before either the confirmation or error alert.
@MainActor public enum PackageApplication {
    public static let shared: NSApplication = {
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        application.finishLaunching()
        return application
    }()
}
#endif
