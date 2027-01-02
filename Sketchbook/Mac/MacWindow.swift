import SwiftUI
import UIKit

/// What a Mac window needs beyond the iPad's.
@MainActor
enum MacWindow {
    /// While a sketch is open the title bar's tabs (Sketches, Tutorials …) can't
    /// be used, so they make way for the canvas.
    static func setEditing(_ editing: Bool) {
        #if targetEnvironment(macCatalyst)
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            scene.sizeRestrictions?.minimumSize = CGSize(width: 900, height: 640)
            scene.titlebar?.titleVisibility = editing ? .hidden : .visible
            if #available(iOS 18.0, *) {
                for window in scene.windows { tabs(window.rootViewController)?.setTabBarHidden(editing, animated: false) }
            }
        }
        #endif
    }

    private static func tabs(_ controller: UIViewController?) -> UITabBarController? {
        guard let controller else { return nil }
        return controller as? UITabBarController ?? controller.children.lazy.compactMap(tabs).first
    }

    /// Quit the way the Quit menu item does.
    static func quit() {
        #if targetEnvironment(macCatalyst)
        guard let app = (NSClassFromString("NSApplication") as? NSObject.Type)?
            .value(forKey: "sharedApplication") as? NSObject else { return }
        _ = app.perform(NSSelectorFromString("terminate:"), with: nil)
        #endif
    }
}
