#if DEBUG
import PencilKit
import SwiftUI
import UIKit

/// Writes the app's built-in libraries (brushes with their dynamics, presets,
/// gradients, palettes, canvas sizes, templates, tutorials) as one JSON file.
/// The Windows app is generated from it, so the two never drift:
///
///     LIBRARY_JSON_PATH=windows/src/data/library.json <Mac debug build>
enum LibraryExport {
    static func writeIfRequested() {
        guard let path = ProcessInfo.processInfo.environment["LIBRARY_JSON_PATH"] else { return }
        let root: [String: Any] = [
            "version": Platform.version,
            "brushes": BrushType.library.map(brush),
            "categories": BrushType.Category.allCases.map(\.rawValue),
            "sets": StudioBrushSet.all.map { ["id": $0.id, "title": $0.title, "brushes": $0.brushes.map(\.rawValue)] },
            "pencilGrades": PencilGrade.allCases.map {
                ["id": $0.rawValue, "title": $0.title, "pointWidth": Double($0.pointWidth), "white": $0.graphiteWhite]
            },
            "gradients": SketchGradient.presets.map { g in
                ["name": g.name, "stops": g.stops.map { ["at": $0.location, "hex": $0.hex] }]
            },
            "palettes": PaletteStore.builtIn.map { json($0) },
            "canvas": ["standard": json(CanvasPresets.standard), "print": json(CanvasPresets.print),
                       "social": json(CanvasPresets.social), "video": json(CanvasPresets.video),
                       "large": json(CanvasPresets.large)],
            "templates": TemplateKind.allCases.map { ["id": $0.rawValue, "title": $0.title] },
            "tutorials": Tutorial.all.map { json($0) },
        ]
        do {
            let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: URL(fileURLWithPath: path))
            print("library.json: \(BrushType.library.count) brushes")
        } catch { print("library.json failed: \(error)") }
        exit(0)
    }

    private static func brush(_ b: BrushType) -> [String: Any] {
        let native = b.nativeSizeRange
        var out: [String: Any] = [
            "id": b.rawValue, "title": b.title, "category": b.category.rawValue, "ink": b.inkType.rawValue,
            "width": Double(b.defaultWidth), "opacity": Double(b.opacity), "direct": b.drawsDirect,
            "sizeRange": [Double(native.lowerBound), Double(native.upperBound)],
            "dynamics": json(b.dynamics), "effects": b.effects.map { json($0) },
        ]
        if let stamp = b.stamp { out["stamp"] = json(stamp) }
        return out
    }

    /// Any Swift value as JSON: structs become objects, an enum case with
    /// values `{"case": name, …}`, a range `[low, high]`.
    private static func json(_ value: Any) -> Any {
        if CFGetTypeID(value as CFTypeRef) == CGPath.typeID { return Path(value as! CGPath).description }   // "x y m x y l … c … h"
        switch value {
        case let v as Bool: return v
        case let v as Int: return v
        case let v as Double: return v.isFinite ? v : 0
        case let v as CGFloat: return v.isFinite ? Double(v) : 0
        case let v as String: return v
        case let v as UUID: return v.uuidString
        case let v as UIColor:
            var a: CGFloat = 1
            v.getRed(nil, green: nil, blue: nil, alpha: &a)
            return ["hex": v.hexString, "alpha": Double(a)]
        case let v as ClosedRange<CGFloat>: return [Double(v.lowerBound), Double(v.upperBound)]
        case let v as ClosedRange<Double>: return [v.lowerBound, v.upperBound]
        case let v as ClosedRange<Int>: return [v.lowerBound, v.upperBound]
        case let v as CGPoint: return [Double(v.x), Double(v.y)]
        case let v as CGSize: return [Double(v.width), Double(v.height)]
        case let v as CGRect: return [Double(v.minX), Double(v.minY), Double(v.width), Double(v.height)]
        default: break
        }
        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .optional: return mirror.children.first.map { json($0.value) } ?? NSNull()
        case .collection, .set: return mirror.children.map { json($0.value) }
        case .enum:
            guard let child = mirror.children.first else { return "\(value)" }
            var out: [String: Any] = ["case": child.label ?? ""]
            let inner = Mirror(reflecting: child.value)
            if inner.displayStyle == .tuple {
                for (i, part) in inner.children.enumerated() {
                    out[(part.label ?? "\(i)").replacingOccurrences(of: ".", with: "_")] = json(part.value)
                }
            } else { out["value"] = json(child.value) }
            return out
        default:
            return Dictionary(mirror.children.compactMap { c in c.label.map { ($0, json(c.value)) } },
                              uniquingKeysWith: { a, _ in a })
        }
    }
}
#endif
