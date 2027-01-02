import UIKit

/// Pen tablets on the Mac. UIKit gives a tablet pen's touches no pressure, so
/// it is read from the AppKit event behind them. Everywhere else this stays off.
@MainActor
final class MacPen: ObservableObject {
    static let shared = MacPen()
    /// A pen is in use: brushes are then drawn with its pressure.
    @Published private(set) var active = false
    /// 0…1, nil when the last event came from a mouse or trackpad.
    private(set) var pressure: CGFloat?
    private var monitor: AnyObject?

    /// For tests and the DEBUG launch option.
    func simulate(_ p: CGFloat?) { pressure = p; if active != (p != nil) { active = p != nil } }

    func start() {
        #if targetEnvironment(macCatalyst)
        guard monitor == nil, let event = NSClassFromString("NSEvent") else { return }
        let selector = NSSelectorFromString("addLocalMonitorForEventsMatchingMask:handler:")
        guard let method = class_getClassMethod(event, selector) else { return }
        typealias Handler = @convention(block) (NSObject) -> NSObject?
        // The block as an object: AppKit keeps it, which a plain closure argument may not allow.
        typealias Add = @convention(c) (AnyClass, Selector, UInt64, AnyObject) -> AnyObject?
        let add = unsafeBitCast(method_getImplementation(method), to: Add.self)
        // leftMouseDown, leftMouseUp, mouseMoved, leftMouseDragged, tabletPoint, tabletProximity
        let mask: UInt64 = [1, 2, 5, 6, 23, 24].reduce(0) { $0 | 1 << UInt64($1) }
        let handler: Handler = { event in
            MainActor.assumeIsolated { MacPen.shared.note(event) }
            return event
        }
        monitor = add(event, selector, mask, unsafeBitCast(handler, to: AnyObject.self))
        #endif
    }

    private func note(_ event: NSObject) {
        #if DEBUG && targetEnvironment(macCatalyst)
        if MacMouseTest.asPen { return }
        #endif
        let type = (event.value(forKey: "type") as? NSNumber)?.intValue ?? 0
        if type == 24 {
            set((event.value(forKey: "enteringProximity") as? NSNumber)?.boolValue ?? false)
            return
        }
        // Mouse events carry the pen's data when their subtype is "tablet point".
        let pen = type == 23 || (event.value(forKey: "subtype") as? NSNumber)?.intValue == 1
        set(pen)
        pressure = pen ? CGFloat((event.value(forKey: "pressure") as? NSNumber)?.doubleValue ?? 1) : nil
    }

    private func set(_ on: Bool) {
        if active != on { active = on }
        if !on { pressure = nil }
    }
}
