import PencilKit
import XCTest
@testable import Sketchbook

/// The link between two devices (docs/LINK-PROTOCOL.md): two sessions in one
/// process, over a real socket on this device.
@MainActor
final class LinkTests: XCTestCase {
    private var folders: [URL] = []
    private var devices: [Device] = []
    private var air: Air?   // lives until the sessions have said goodbye

    override func tearDown() async throws {
        // Saves, so no recovery copies are left for other tests.
        devices.forEach { $0.link.stop(); $0.close() }
        devices = []
        try await Task.sleep(nanoseconds: air == nil ? 0 : 500_000_000)
        air = nil
        folders.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    /// One device: its link, its sketches and the editor that is open.
    @MainActor private final class Device {
        let link = LinkSession()
        let store: DocumentStore
        var vm: EditorViewModel?
        init(_ store: DocumentStore, native: Bool) {
            self.store = store
            link.usesBluetooth = false
            link.native = native
            link.store = store
        }
        func open(_ doc: SketchDocument) {
            close()
            let vm = EditorViewModel(document: doc)
            vm.attach(store: store)
            self.vm = vm
            link.attach(vm, store: store)
        }
        func close() {
            guard let vm else { return }
            vm.save()
            link.detach(vm)
            self.vm = nil
        }
        /// What the Gallery does.
        func followGallery() {
            if link.opening != nil { close() }
            if let doc = link.present { link.present = nil; open(doc) }
        }
        var doc: SketchDocument { vm!.linkDocument }
        func draw(_ stroke: PKStroke) { vm!.activeDrawing = PKDrawing(strokes: vm!.activeDrawing.strokes + [stroke]) }
    }

    private func device(native: Bool = true) throws -> Device {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        folders.append(dir)
        let device = Device(DocumentStore(files: SketchFiles(directory: dir, isCloud: false)), native: native)
        devices.append(device)
        return device
    }

    private func wait(_ what: String, _ seconds: Double = 12, for devices: [Device] = [], file: StaticString = #filePath,
                      line: UInt = #line, until done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            devices.forEach { $0.followGallery() }
            if done() { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out: \(what)", file: file, line: line)
    }

    /// Two Bluetooth ends without the radio: small packets, and a send buffer that is often full.
    @MainActor private final class Air {
        var a: LinkBluetoothPipe!, b: LinkBluetoothPipe!
        private var toA: [Data] = [], toB: [Data] = []
        init() {
            a = LinkBluetoothPipe(mtu: nil, packet: { 180 }, write: { [unowned self] in put($0, &toB) }, hangUp: {})
            b = LinkBluetoothPipe(mtu: 182, packet: { 182 }, write: { [unowned self] in put($0, &toA) }, hangUp: {})
        }
        private func put(_ p: Data, _ q: inout [Data]) -> Bool {
            guard q.count < 6 else { return false }
            q.append(p)
            return true
        }
        func deliver() {
            let (x, y) = (toA, toB)
            (toA, toB) = ([], [])
            x.forEach { a.receive($0) }
            y.forEach { b.receive($0) }
            a.pump(); b.pump()
        }
    }

    func testBluetoothCarriesTheWholeSession() async throws {
        let mac = try device(), pad = try device()
        let air = Air()
        self.air = air
        let clock = Timer.scheduledTimer(withTimeInterval: 0.002, repeats: true) { _ in MainActor.assumeIsolated { air.deliver() } }
        defer { clock.invalidate() }
        pad.open(SketchDocument(title: "Air", size: CGSize(width: 400, height: 300)))
        pad.draw(stroke(50))
        await mac.link.host(loopback: true)
        var invite = try XCTUnwrap(mac.link.invite)
        invite.hosts = []
        pad.link.join(invite)
        // The computer greets at once; the iPad still waits for Wi-Fi and listens later.
        mac.link.consider(air.a)
        try await Task.sleep(nanoseconds: 400_000_000)
        pad.link.consider(air.b)
        await wait("linked", 4, for: [mac, pad]) { mac.link.isLinked && pad.link.isLinked && mac.vm != nil }
        XCTAssertEqual(pad.link.status, .linked(Platform.deviceName, over: "Bluetooth"))
        await wait("the sketch", for: [mac, pad]) { mac.doc.layers[0].drawing.strokes.count == 1 }
        mac.draw(stroke(100, .red))
        pad.draw(stroke(150, .blue))
        await wait("both strokes", for: [mac, pad]) {
            mac.doc.layers[0].drawing.strokes.count == 3 && pad.doc.layers[0].drawing.strokes.count == 3
        }
    }

    private func stroke(_ y: CGFloat, _ color: UIColor = .black, x: CGFloat = 40, width: CGFloat = 12) -> PKStroke {
        let points = (0..<20).map {
            PKStrokePoint(location: CGPoint(x: x + CGFloat($0) * 10, y: y), timeOffset: Double($0) * 0.02,
                          size: CGSize(width: width, height: width), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        // Distinct dates: strokes are told apart by them.
        return PKStroke(ink: PKInk(.pen, color: color), path: PKStrokePath(controlPoints: points, creationDate: Date()))
    }

    private func sketch(_ title: String = "Shared") -> SketchDocument {
        SketchDocument(title: title, size: CGSize(width: 400, height: 300))
    }

    private func connect(_ host: Device, _ guest: Device) async {
        await host.link.host(loopback: true)
        let invite = LinkInvite(host.link.invite!.url)
        XCTAssertEqual(invite, host.link.invite)
        guest.link.join(invite!)
        await wait("link", for: [host, guest]) { host.link.isLinked && guest.link.isLinked }
    }

    /// The colour of one canvas pixel of a layer.
    private func pixel(_ doc: SketchDocument, _ layer: Int = 0, x: Int, y: Int) -> [Int] {
        let p = LinkPixels.render(doc.layers[layer], size: doc.canvasSize)
        let i = (y * p.width + x) * 4
        return p.bytes[i..<i + 4].map(Int.init)
    }
    private func painted(_ d: Device, _ layer: Int = 0, x: Int = 100, y: Int) -> Bool { pixel(d.doc, layer, x: x, y: y)[3] > 200 }

    // MARK: - Wire

    func testInviteAcceptsOnlyLocalAddresses() {
        let invite = LinkInvite.make(hosts: ["192.168.1.20:5000"], name: "Anna’s Mac & co")
        XCTAssertEqual(LinkInvite(invite.url), invite)
        let bad = LinkInvite(code: "ABC234", key: invite.key, hosts: ["8.8.8.8:80", "evil.example:80", "10.0.0.2:99999"], name: "x")
        XCTAssertEqual(LinkInvite(bad.url)?.hosts, [])
        XCTAssertNil(LinkInvite("https://alfredang.github.io/sketchbook-cast/?room=ABC234"))
    }

    func testCipherRefusesReplayAndForgery() throws {
        let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        var a = LinkCipher(key: key, role: .host), b = LinkCipher(key: key, role: .guest)
        XCTAssertThrowsError(try a.seal(["t": "ping"]), "nothing goes out before the peer's hello")
        let ha = try a.seal(["t": "hello", "nonce": a.nonce]), hb = try b.seal(["t": "hello", "nonce": b.nonce])
        _ = try a.open(hb)
        _ = try b.open(ha)
        let m = try a.seal(["t": "px"], body: Data([1, 2, 3]))
        XCTAssertEqual(try b.open(m).body, Data([1, 2, 3]))
        XCTAssertThrowsError(try b.open(m), "replay")
        var forged = try a.seal(["t": "px"])
        forged[forged.count - 1] ^= 1
        XCTAssertThrowsError(try b.open(forged))
        XCTAssertThrowsError(try a.open(try a.seal(["t": "px"])), "own message sent back")
    }

    func testPacketsJoin() throws {
        for count in [1, 14, 15, 16, 175, 180, 50_000] {
            let message = Data((0..<count).map { UInt8($0 % 251) })
            var joiner = LinkPackets.Joiner()
            var got: [Data] = []
            for p in LinkPackets.split(message, size: 180) { if let m = try joiner.add(p) { got.append(m) } }
            XCTAssertEqual(got, [message], "\(count) bytes")
        }
    }

    // MARK: - Two devices with PencilKit (iPad and Mac)

    func testSketchOpensOnTheOtherSideAndBothDraw() async throws {
        let mac = try device(), pad = try device()
        var doc = sketch()
        doc.pages[0].layers[0].drawing = PKDrawing(strokes: [stroke(50)])
        pad.open(pad.store.save(doc))
        await connect(mac, pad)
        await wait("sketch on the Mac", for: [mac, pad]) { mac.vm?.sketchID == doc.id }
        XCTAssertEqual(mac.doc.layers[0].drawing.strokes.count, 1)

        mac.draw(stroke(100, .red))
        await wait("Mac stroke on the iPad") { pad.doc.layers[0].drawing.strokes.count == 2 }
        pad.draw(stroke(150, .blue))
        await wait("iPad stroke on the Mac") { mac.doc.layers[0].drawing.strokes.count == 3 }
        XCTAssertTrue(pad.doc.hasSameDrawing(as: mac.doc))

        // Undo takes away one's own stroke, not the other person's.
        mac.vm!.undo()
        await wait("undo on both") { pad.doc.layers[0].drawing.strokes.count == 2 && mac.doc.layers[0].drawing.strokes.count == 2 }
        XCTAssertTrue(painted(pad, y: 150) && painted(pad, y: 50) && !painted(pad, y: 100))
        pad.vm!.undo()
        await wait("second undo") { mac.doc.layers[0].drawing.strokes.count == 1 }
    }

    func testBothDrawAtTheSameMoment() async throws {
        let mac = try device(), pad = try device()
        let doc = sketch()
        pad.open(pad.store.save(doc))
        await connect(mac, pad)
        await wait("open", for: [mac, pad]) { mac.vm?.sketchID == doc.id }
        for i in 0..<6 {
            mac.draw(stroke(20 + CGFloat(i) * 20, .red))
            pad.draw(stroke(160 + CGFloat(i) * 20, .blue))
            if i % 2 == 0 { try await Task.sleep(nanoseconds: 30_000_000) }
        }
        await wait("all twelve on both") {
            mac.doc.layers[0].drawing.strokes.count == 12 && pad.doc.layers[0].drawing.strokes.count == 12
        }
    }

    func testStructureAndPages() async throws {
        let mac = try device(), pad = try device()
        let doc = sketch()
        pad.open(pad.store.save(doc))
        await connect(mac, pad)
        await wait("open", for: [mac, pad]) { mac.vm?.sketchID == doc.id }
        // Both add a layer at once: both keep both.
        mac.vm!.addLayer()
        pad.vm!.addLayer()
        await wait("three layers on both") { mac.doc.layers.count == 3 && pad.doc.layers.count == 3 }
        mac.vm!.setLayerOpacity(1, 0.4)
        mac.vm!.renameLayer(at: 1, to: "Sky")
        let sky = mac.doc.layers[1].id
        await wait("layer details") { pad.doc.layers.first { $0.id == sky }?.name == "Sky" && pad.doc.layers.first { $0.id == sky }?.opacity == 0.4 }
        // Both set the same field at once: they end up the same.
        mac.vm!.setLayerOpacity(1, 0.7)
        pad.vm!.setLayerOpacity(pad.doc.layers.firstIndex { $0.id == sky }!, 0.2)
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertEqual(mac.doc.layers.first { $0.id == sky }?.opacity, pad.doc.layers.first { $0.id == sky }?.opacity)
        pad.vm!.addPage()
        await wait("new page shown on the Mac") { mac.doc.pages.count == 2 && mac.doc.currentPageIndex == 1 }
        mac.vm!.goToPage(0)
        await wait("page turned on the iPad") { pad.doc.currentPageIndex == 0 }
        XCTAssertEqual(mac.doc.pages.map(\.id), pad.doc.pages.map(\.id))
        XCTAssertEqual(mac.doc.layers.map(\.id), pad.doc.layers.map(\.id))
    }

    func testOpeningAnotherSketchIsFollowedAndNothingIsLost() async throws {
        let mac = try device(), pad = try device()
        mac.open(mac.store.save(sketch("On the Mac")))
        mac.draw(stroke(70))
        let first = pad.store.save(sketch("First")), second = pad.store.save(sketch("Second"))
        await connect(mac, pad)
        pad.open(first)
        await wait("first", for: [mac, pad]) { mac.vm?.sketchID == first.id }
        XCTAssertEqual(mac.store.documents.first { $0.title == "On the Mac" }?.layers[0].drawing.strokes.count, 1,
                       "the Mac's own sketch is saved first")
        pad.open(second)
        await wait("second", for: [mac, pad]) { mac.vm?.sketchID == second.id }
        mac.draw(stroke(90))
        await wait("stroke") { pad.doc.layers[0].drawing.strokes.count == 1 }
        mac.close()
        XCTAssertEqual(mac.store.documents.first { $0.id == second.id }?.layers[0].drawing.strokes.count, 1)
        XCTAssertEqual(mac.store.documents.filter { $0.title.hasPrefix("Second") }.count, 1, "no copies")
    }

    func testReconnectMergesWhatBothDrew() async throws {
        let mac = try device(), pad = try device()
        let doc = sketch()
        pad.open(pad.store.save(doc))
        await connect(mac, pad)
        await wait("open", for: [mac, pad]) { mac.vm?.sketchID == doc.id }
        pad.draw(stroke(30))
        await wait("before") { mac.doc.layers[0].drawing.strokes.count == 1 }
        pad.link.link?.close()   // the connection is gone; neither side asked for it
        await wait("drop noticed") { !mac.link.isLinked }
        mac.draw(stroke(80, .red))
        pad.link.link?.onClosed?()
        pad.draw(stroke(130, .blue))
        await wait("linked again", 20, for: [mac, pad]) { mac.link.isLinked && pad.link.isLinked }
        await wait("three strokes on both", for: [mac, pad]) {
            mac.doc.layers[0].drawing.strokes.count == 3 && pad.doc.layers[0].drawing.strokes.count == 3
        }
        XCTAssertEqual(mac.store.documents.count, 1, "merged, no copy")
    }

    // MARK: - One side without PencilKit (Windows): pixels

    func testPixelsBothWays() async throws {
        let pc = try device(native: false), pad = try device()
        var doc = sketch()
        doc.pages[0].layers[0].drawing = PKDrawing(strokes: [stroke(50)])
        pad.open(pad.store.save(doc))
        await connect(pc, pad)
        await wait("open", for: [pc, pad]) { pc.vm?.sketchID == doc.id }
        await wait("first pixels") { self.painted(pc, y: 50) }
        XCTAssertEqual(pad.doc.layers[0].drawing.strokes.count, 1, "the iPad keeps its strokes")
        // Both at the same moment.
        pc.draw(stroke(100, .red))
        pad.draw(stroke(150, .blue))
        await wait("both") { self.painted(pc, y: 150) && self.painted(pad, y: 100) }
        for d in [pc, pad] {
            XCTAssertTrue(painted(d, y: 50) && painted(d, y: 100) && painted(d, y: 150))
            XCTAssertEqual(pixel(d.doc, x: 100, y: 100)[0], 255, accuracy: 3)
            XCTAssertEqual(pixel(d.doc, x: 100, y: 150)[2], 255, accuracy: 3)
        }
        pad.vm!.clearLayer(0)
        await wait("cleared") { !self.painted(pc, y: 50) && !self.painted(pc, y: 100) }
    }

    func testStrokePreviewArrivesWhileDrawing() async throws {
        let mac = try device(), pad = try device()
        let doc = sketch()
        pad.open(pad.store.save(doc))
        await connect(mac, pad)
        await wait("open", for: [mac, pad]) { mac.vm?.sketchID == doc.id }
        let tool = PKInkingTool(.pen, color: .red, width: 9)
        var samples: [StrokeSample] = []
        for i in 0..<12 {
            samples.append(StrokeSample(location: CGPoint(x: 20 + i * 8, y: 60), time: Double(i) * 0.02, force: 1, maximumForce: 1,
                                        altitude: .pi / 2, azimuth: 0, isPencil: false))
            pad.link.captureChanged(samples: samples, tracking: true, cancelled: false, tool: tool)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        await wait("preview") { (mac.link.remoteLive.values.first?.points.count ?? 0) > 8 }
        pad.link.captureChanged(samples: samples, tracking: false, cancelled: false, tool: tool)
        pad.draw(stroke(60, .red))
        await wait("stroke replaces the preview") {
            mac.link.remoteLive.isEmpty && mac.doc.layers[0].drawing.strokes.count == 1
        }
        pad.link.stop()
        await wait("bye") { !mac.link.isOn }
    }
}
