import PencilKit
import XCTest
@testable import Sketchbook

/// The parts of iCloud sync that work on plain folders. Transfer between
/// devices needs real hardware with an iCloud account.
final class SketchSyncTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var local: URL { root.appendingPathComponent("Local") }
    private var cloud: SketchFiles { SketchFiles(directory: root.appendingPathComponent("Cloud"), isCloud: false) }

    override func setUpWithError() throws {
        for dir in [local, cloud.directory] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func sketch(_ title: String = "Island") -> SketchDocument {
        SketchDocument(title: title, size: CGSize(width: 64, height: 64))
    }

    private func names(_ dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    }

    private func move(_ from: URL, _ to: URL) throws { try FileManager.default.moveItem(at: from, to: to) }

    // MARK: Moving local sketches

    func testLocalSketchesMoveToCloudOnce() throws {
        let docs = [sketch("A"), sketch("B")]
        for d in docs { try SketchFiles(directory: local, isCloud: false).write(d) }
        XCTAssertEqual(cloud.adopt(from: local, move: move), .init(moved: 2, failed: 0))
        XCTAssertEqual(try names(local), [])
        XCTAssertEqual(try names(cloud.directory), docs.map(\.fileName).sorted())
        XCTAssertEqual(try cloud.read(docs[0].fileName), docs[0])
        XCTAssertEqual(cloud.adopt(from: local, move: move), .init())
    }

    func testFailedMoveKeepsTheLocalSketch() throws {
        let doc = sketch()
        try SketchFiles(directory: local, isCloud: false).write(doc)
        let report = cloud.adopt(from: local) { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        XCTAssertEqual(report, .init(moved: 0, failed: 1))
        XCTAssertEqual(try names(local), [doc.fileName])
    }

    func testMoveNeverOverwritesTheCloudVersion() throws {
        let doc = sketch()
        var edited = doc
        edited.backgroundHex = "#112233"
        try cloud.write(doc)
        try SketchFiles(directory: local, isCloud: false).write(edited)
        XCTAssertEqual(cloud.adopt(from: local, move: move).moved, 1)
        XCTAssertEqual(try cloud.read(doc.fileName), doc)
        let all = try names(cloud.directory).map(cloud.read)
        XCTAssertEqual(Set(all.map(\.backgroundHex)), ["#FFFFFF", "#112233"])
        XCTAssertEqual(try names(local), [])
    }

    // MARK: Scanning

    func testScanReadsOnlyChangedFiles() throws {
        let a = sketch("A"), b = sketch("B")
        try cloud.write(a); try cloud.write(b)
        let first = cloud.scan(known: [:])
        XCTAssertEqual(Set(first.files.values.compactMap(\.doc?.title)), ["A", "B"])
        var changed = b
        changed.title = "B, edited on the other device"
        try cloud.write(changed)
        let second = cloud.scan(known: first.files.mapValues(\.stamp))
        XCTAssertNil(try XCTUnwrap(second.files[a.fileName]).doc)
        XCTAssertEqual(second.files[b.fileName]?.doc?.title, changed.title)
    }

    func testPlaceholderNames() {
        XCTAssertEqual(SketchFiles.sketchName(".X.sketch.icloud"), "X.sketch")
        XCTAssertEqual(SketchFiles.sketchName("X.sketch"), "X.sketch")
        XCTAssertNil(SketchFiles.sketchName(".DS_Store"))
        XCTAssertNil(SketchFiles.sketchName(".photo.png.icloud"))
    }

    func testConflictCopyIsTheSameOnEveryDeviceAndSkipsEqualArtwork() throws {
        let current = sketch()
        var other = current
        other.modifiedAt = .distantPast
        other.thumbnailData = Data([1])
        let same = try JSONEncoder().encode(other)
        XCTAssertNil(SketchFiles.conflictCopy(of: other, data: same, current: current))
        other.backgroundHex = "#000000"
        let data = try JSONEncoder().encode(other)
        let copy = try XCTUnwrap(SketchFiles.conflictCopy(of: other, data: data, current: current))
        XCTAssertNotEqual(copy.id, current.id)
        XCTAssertEqual(copy.id, SketchFiles.conflictCopy(of: other, data: data, current: current)?.id)
    }

    // MARK: Store

    @MainActor
    func testStoreShowsAddedChangedAndDeletedSketches() async throws {
        let store = DocumentStore(files: cloud)
        var doc = sketch("From iPad")
        try cloud.write(doc)
        await store.reload()
        XCTAssertEqual(store.documents.map(\.title), ["From iPad"])
        doc.title = "Renamed on iPad"
        try cloud.write(doc)
        await store.reload()
        XCTAssertEqual(store.documents.map(\.title), ["Renamed on iPad"])
        try cloud.remove(doc.fileName)
        await store.reload()
        XCTAssertTrue(store.documents.isEmpty)
    }

    @MainActor
    func testEditingAnOutdatedVersionKeepsBoth() async throws {
        let store = DocumentStore(files: cloud)
        let opened = store.save(sketch())
        var theirs = opened
        theirs.backgroundHex = "#0000FF"
        theirs.modifiedAt = opened.modifiedAt.addingTimeInterval(5)
        try cloud.write(theirs)
        await store.reload()

        var mine = opened
        mine.backgroundHex = "#FF0000"
        let saved = try XCTUnwrap(store.saveChecked(mine, base: opened.modifiedAt))
        XCTAssertNotEqual(saved.id, opened.id)
        XCTAssertEqual(try cloud.read(opened.fileName).backgroundHex, "#0000FF")
        XCTAssertEqual(try cloud.read(saved.fileName).backgroundHex, "#FF0000")
        // The split happens once: the next save goes to the same copy.
        let again = try XCTUnwrap(store.saveChecked(saved, base: saved.modifiedAt))
        XCTAssertEqual(again.id, saved.id)
        XCTAssertEqual(store.documents.count, 2)
    }

    @MainActor
    func testClosingAnUnchangedSketchDoesNotSaveIt() async throws {
        let store = DocumentStore(files: cloud)
        let vm = EditorViewModel(document: store.save(sketch()))
        vm.attach(store: store)
        XCTAssertTrue(vm.save())   // the first save adds the thumbnail
        let date = try XCTUnwrap(store.documents.first).modifiedAt
        XCTAssertTrue(vm.save())
        XCTAssertEqual(store.documents.first?.modifiedAt, date)
        vm.document.backgroundHex = "#123456"
        XCTAssertTrue(vm.save())
        XCTAssertGreaterThan(try XCTUnwrap(store.documents.first).modifiedAt, date)
    }

    @MainActor
    func testUndoAfterASaveIsNotAConflict() async throws {
        let store = DocumentStore(files: cloud)
        let vm = EditorViewModel(document: store.save(sketch()))
        vm.attach(store: store)
        vm.setTemplate(.grid)
        XCTAssertTrue(vm.save())
        vm.undo()
        XCTAssertTrue(vm.save())
        XCTAssertEqual(store.documents.count, 1)
        XCTAssertEqual(store.documents.first?.template, .blank)
        XCTAssertNil(store.recoveryNotice)
    }

    @MainActor
    func testEveryPageKeepsItsInkWhenReopened() async throws {
        let vm = EditorViewModel(document: sketch())
        vm.attach(store: DocumentStore(files: cloud))
        for page in 0..<5 {
            if page > 0 { vm.addPageAfter() }
            let y = CGFloat(10 * (page + 1))
            let points = [10, 50].map {
                PKStrokePoint(location: CGPoint(x: $0, y: y), timeOffset: 0, size: CGSize(width: 4, height: 4),
                              opacity: 1, force: 1, azimuth: 0, altitude: 1)
            }
            vm.document.layers[0].drawing = PKDrawing(strokes: [
                PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: points, creationDate: Date()))
            ])
            XCTAssertTrue(vm.save())
        }
        let reopened = DocumentStore(files: cloud)
        await reopened.reload()
        let doc = try XCTUnwrap(reopened.documents.first)
        XCTAssertEqual(reopened.documents.count, 1)
        XCTAssertEqual(doc.pages.count, 5)
        for (page, content) in doc.pages.enumerated() {
            let strokes = content.layers[0].drawing.strokes
            XCTAssertEqual(strokes.count, 1)
            XCTAssertEqual(try XCTUnwrap(strokes.first).renderBounds.midY, CGFloat(10 * (page + 1)), accuracy: 2)
        }
    }
}
