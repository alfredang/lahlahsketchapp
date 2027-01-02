import UIKit

/// The one place that tells the Mac app (this same code, built with Mac
/// Catalyst) from the iPhone and iPad app.
enum Platform {
    #if targetEnvironment(macCatalyst)
    static let isMac = true
    #else
    static let isMac = false
    #endif

    /// A finger (iPhone) or the mouse (Mac) draws; on iPad the Pencil does.
    static var drawsWithoutPencil: Bool { isMac || UIDevice.current.userInterfaceIdiom != .pad }

    /// Reality effects need a back camera with ARKit.
    static var supportsAR: Bool { !isMac }

    /// A folder for the app's own files. On the Mac, which is not sandboxed,
    /// Application Support is shared with other apps, so ours sits in its own folder.
    static func supportFolder(_ name: String) -> URL {
        let base = URL.applicationSupportDirectory
        return (isMac ? base.appendingPathComponent("LahLah Sketch", isDirectory: true) : base)
            .appendingPathComponent(name, isDirectory: true)
    }

    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0" }
    static var build: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1" }

    /// "Anna's MacBook Pro" / "iPad": what the other side of a link shows.
    static let deviceName: String = {
        #if targetEnvironment(macCatalyst)
        // UIDevice says "iPad" here.
        let host = (NSClassFromString("NSHost") as? NSObject.Type)?.value(forKey: "currentHost") as? NSObject
        return host?.value(forKey: "localizedName") as? String ?? "Mac"
        #else
        return UIDevice.current.name
        #endif
    }()
}
