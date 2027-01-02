#if DEBUG && targetEnvironment(macCatalyst)
import UIKit

/// DEBUG check of drawing with the mouse without touching the real pointer:
/// `MAC_DRAW="x,y x,y …|x,y …"` (window points from the top left; `|` = next stroke)
/// sends AppKit mouse events to the window. With `MAC_PEN=1` they count as a tablet pen's,
/// pressing harder along the stroke.
@MainActor
enum MacMouseTest {
    static var asPen: Bool { ProcessInfo.processInfo.environment["MAC_PEN"] == "1" }

    static func runIfRequested() {
        guard let text = ProcessInfo.processInfo.environment["MAC_DRAW"] else { return }
        let strokes = text.split(separator: "|").map { $0.split(separator: " ").map { p -> CGPoint in
            let v = p.split(separator: ",").compactMap { Double($0) }
            return CGPoint(x: v[0], y: v[1])
        } }
        Task {
            try? await Task.sleep(nanoseconds: UInt64((ProcessInfo.processInfo.environment["MAC_DRAW_DELAY"].flatMap(Double.init) ?? 5) * 1e9))
            for s in strokes { await drag(s); try? await Task.sleep(nanoseconds: 700_000_000) }
        }
    }

    private static func drag(_ points: [CGPoint]) async {
        guard let app = (NSClassFromString("NSApplication") as? NSObject.Type)?.value(forKey: "sharedApplication") as? NSObject,
              let windows = app.value(forKey: "windows") as? [NSObject],
              let window = windows.first(where: { String(describing: type(of: $0)).contains("UINSWindow") && ($0.value(forKey: "isVisible") as? Bool ?? false) }),
              let frame = window.value(forKey: "frame") as? CGRect, let cls = NSClassFromString("NSEvent") else {
            print("MAC_DRAW: no window"); return
        }
        // The app stays in the background while it is tested: let its window take clicks anyway.
        let yes: @convention(block) (AnyObject, AnyObject?) -> Bool = { _, _ in true }
        let always: @convention(block) (AnyObject) -> Bool = { _ in true }
        func accept(_ view: NSObject) {
            let c: AnyClass = type(of: view)
            class_replaceMethod(c, NSSelectorFromString("acceptsFirstMouse:"), imp_implementationWithBlock(yes), "B@:@")
            (view.value(forKey: "subviews") as? [NSObject])?.forEach(accept)
        }
        if let content = window.value(forKey: "contentView") as? NSObject { accept(content) }
        for name in ["isKeyWindow", "isMainWindow"] {
            class_replaceMethod(type(of: window), NSSelectorFromString(name), imp_implementationWithBlock(always), "B@:")
        }
        class_replaceMethod(type(of: app), NSSelectorFromString("isActive"), imp_implementationWithBlock(always), "B@:")
        let number = (window.value(forKey: "windowNumber") as? NSNumber)?.intValue ?? 0
        let make = NSSelectorFromString("mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:")
        typealias Make = @convention(c) (AnyClass, Selector, UInt, CGPoint, UInt, TimeInterval, Int, AnyObject?, Int, Int, Float) -> NSObject?
        let event = unsafeBitCast(method_getImplementation(class_getClassMethod(cls, make)!), to: Make.self)
        func post(_ type: UInt, _ p: CGPoint, _ pressure: Float) async {
            if let e = event(cls, make, type, CGPoint(x: p.x, y: frame.height - p.y), 0, ProcessInfo.processInfo.systemUptime, number, nil, 1, 1, pressure) {
                if asPen { MacPen.shared.simulate(CGFloat(pressure)) }
                _ = app.perform(NSSelectorFromString("sendEvent:"), with: e)
            }
            try? await Task.sleep(nanoseconds: 12_000_000)
        }
        if asPen { MacPen.shared.simulate(0.1); try? await Task.sleep(nanoseconds: 200_000_000) }
        await post(1, points[0], 0.1)
        let steps = 14 * (points.count - 1)
        for i in 1...max(steps, 1) {
            let k = (i - 1) / 14, t = CGFloat((i - 1) % 14 + 1) / 14
            let a = points[k], b = points[k + 1]
            await post(6, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), 0.1 + 0.9 * Float(i) / Float(steps))
        }
        await post(2, points.last!, 0)
    }
}
#endif
