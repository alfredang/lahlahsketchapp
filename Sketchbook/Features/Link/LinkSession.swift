import Combine
import PencilKit
import SwiftUI
import UIKit

/// One sketch open on an iPad and a Mac or PC at once, over Bluetooth or the
/// local network. The protocol is docs/LINK-PROTOCOL.md.
///
/// `LinkSession` pairs and keeps the connection; `LinkSession+Sync` keeps the
/// two copies of the sketch the same.
@MainActor
final class LinkSession: ObservableObject {
    static let shared = LinkSession()

    enum Status: Equatable {
        case off
        /// Host: the QR code is showing. Guest: looking for the computer.
        case waiting
        case linked(String, over: String)
        case lost(String)
    }

    @Published private(set) var status: Status = .off
    @Published private(set) var invite: LinkInvite?
    @Published private(set) var role: LinkRole = .guest
    /// Why Bluetooth can't be used, if it can't.
    @Published private(set) var bluetoothNote: String?
    /// A sketch the other side shared, for the Gallery to open.
    @Published var present: SketchDocument?
    /// The same while another sketch is still open: its editor closes first.
    @Published var opening: SketchDocument?
    /// Strokes the other side is drawing right now.
    @Published var remoteLive: [Int: LinkStroke] = [:]

    var isOn: Bool { status != .off }
    var isLinked: Bool { if case .linked = status { return true }; return false }

    // Connection
    private var cipher: LinkCipher?
    private(set) var link: LinkConnection?
    private var candidates: [ObjectIdentifier: (LinkConnection, LinkCipher)] = [:]
    private var server: LinkServer?
    private var bluetoothHost: LinkBluetoothHost?
    private var bluetoothGuest: LinkBluetoothGuest?
    private var wifiPreferredUntil = Date.distantPast
    private var clock: Timer?
    private var lastHeard = Date()
    private var lastPing = Date.distantPast
    private var lastDial = Date.distantPast
    private var background: NSObjectProtocol?
    /// Tests run without Bluetooth (it asks for permission).
    var usesBluetooth = true
    /// Tests: behave like a side without PencilKit (Windows).
    var native = true

    // Peer
    private(set) var peerNative = false
    private(set) var peerName = ""

    // Sync state (LinkSession+Sync)
    weak var editor: EditorViewModel?
    var store: DocumentStore?
    var watch: AnyCancellable?
    /// The sketch as the peer has it: every difference from the open one is still to be sent.
    var agreed: SketchDocument?
    var agreedPixels: [UUID: LinkPixels] = [:]
    var agreedMeta = Data()
    /// The shared sketch whose editor is still opening.
    var awaiting: UUID?
    /// Layers to send whole, whatever `agreed` says (the start of a share).
    var sendFull: Set<UUID> = []
    var sharedByMe = false
    var peerInCloud = false
    /// Goes up when the connection changes, so older background work is dropped.
    var epoch = 0
    var peerWants = false
    var inbox: [LinkMessage] = []
    var applying = false
    var sending = false
    var syncWork: DispatchWorkItem?
    var syncAt: Date?
    var echoWork: DispatchWorkItem?
    // Live stroke being sent
    var strokeNumber = 0
    var liveNumber: Int?
    var liveSent = 0
    var liveLast: CGPoint?
    var liveFlushed = Date.distantPast
    var livePoints: [String] = []
    var liveStyle: [String: Any] = [:]
    var lastLift = Date.distantPast

    init() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["LINK_NO_BLUETOOTH"] == "1" { usesBluetooth = false }
        #endif
    }

    #if DEBUG
    /// DEBUG, two apps on one Mac: `LINK_HOST_FILE=<path>` shows a code at launch and writes
    /// its link there; `LINK_JOIN=<link>` joins it as if it had been scanned.
    func runLaunchOptions() {
        let env = ProcessInfo.processInfo.environment
        if let path = env["LINK_HOST_FILE"] {
            Task { await host(); try? invite?.url.write(toFile: path, atomically: true, encoding: .utf8) }
        }
        if let text = env["LINK_JOIN"], let invite = LinkInvite(text) { join(invite) }
    }
    #endif

    // MARK: - Pairing

    /// Computer: open a session and show its QR code.
    func host(loopback: Bool = false) async {
        stop()
        role = .host
        status = .waiting
        let server = LinkServer()
        self.server = server
        server.onConnection = { [weak self] socket in
            socket.onReady = nil
            self?.consider(socket)
            socket.start()
        }
        let port = await server.start()
        guard status != .off, self.server === server else { return }
        let ips = loopback ? ["127.0.0.1"] : LinkServer.addresses()
        let invite = LinkInvite.make(hosts: port.map { p in ips.map { "\($0):\(p)" } } ?? [], name: Platform.deviceName)
        self.invite = invite
        if usesBluetooth {
            let ble = LinkBluetoothHost(code: invite.code)
            ble.onConnection = { [weak self] in self?.consider($0) }
            ble.onUnavailable = { [weak self] in self?.bluetoothNote = $0 }
            ble.start()
            bluetoothHost = ble
        }
        startClock()
    }

    /// iPad / iPhone: join the session of a scanned QR code.
    func join(_ invite: LinkInvite) {
        stop()
        role = .guest
        self.invite = invite
        status = .waiting
        wifiPreferredUntil = invite.hosts.isEmpty ? .distantPast : Date().addingTimeInterval(2.5)
        if usesBluetooth {
            let ble = LinkBluetoothGuest(code: invite.code)
            ble.onConnection = { [weak self] pipe in
                // Wi-Fi is much faster: give it its head start.
                let wait = max(0, (self?.wifiPreferredUntil ?? .distantPast).timeIntervalSinceNow)
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                    guard let self, self.link == nil, self.isOn else { return }
                    self.consider(pipe)
                }
            }
            ble.onUnavailable = { [weak self] in self?.bluetoothNote = $0 }
            ble.start()
            bluetoothGuest = ble
        }
        dial()
        startClock()
    }

    func stop() {
        if link != nil { send(["t": "bye"]) }
        link?.onClosed = nil
        link?.close()
        link = nil
        candidates.values.forEach { $0.0.onClosed = nil; $0.0.close() }
        candidates = [:]
        server?.stop(); server = nil
        bluetoothHost?.stop(); bluetoothHost = nil
        bluetoothGuest?.stop(); bluetoothGuest = nil
        clock?.invalidate(); clock = nil
        cipher = nil
        invite = nil
        bluetoothNote = nil
        status = .off
        endSync()
    }

    private func startClock() {
        clock?.invalidate()
        clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        let now = Date()
        if link != nil {
            if now.timeIntervalSince(lastHeard) > 15 { dropped(); return }
            if now.timeIntervalSince(lastPing) > 5 { lastPing = now; send(["t": "ping"]) }
            expireLive()
        } else if role == .guest, now.timeIntervalSince(lastDial) > 3 { dial() }
    }

    /// Guest: try every address the computer gave.
    private func dial() {
        guard role == .guest, link == nil, let invite else { return }
        lastDial = Date()
        for host in invite.hosts {
            guard let socket = LinkSocket(address: host) else { continue }
            socket.onReady = { [weak self, weak socket] in
                guard let self, let socket, self.link == nil, self.isOn else { socket?.close(); return }
                self.consider(socket)
            }
            socket.onClosed = { [weak self, weak socket] in
                if let socket { self?.dialing.removeAll { $0 === socket } }
            }
            dialing.append(socket)
            socket.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) { [weak self, weak socket] in
                guard let self, let socket, self.dialing.contains(where: { $0 === socket }) else { return }
                self.dialing.removeAll { $0 === socket }
                if self.link !== socket, self.candidates[ObjectIdentifier(socket)] == nil { socket.close() }
            }
        }
    }
    private var dialing: [LinkSocket] = []

    /// A new connection: it counts once its `hello` proves the key.
    func consider(_ c: LinkConnection) {
        guard let invite, candidates.count < 8 else { c.close(); return }
        let id = ObjectIdentifier(c)
        var cipher = LinkCipher(key: invite.key, role: role)
        var hello: [String: Any] = ["t": "hello", "v": 1, "name": Platform.deviceName, "app": Platform.version,
                                    "os": Platform.isMac ? "macos" : UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios",
                                    "nonce": cipher.nonce, "native": native]
        if let mtu = c.mtu { hello["mtu"] = mtu }
        let greeting = try? cipher.seal(hello)
        candidates[id] = (c, cipher)
        c.onClosed = { [weak self] in self?.candidates[id] = nil }
        c.onMessage = { [weak self, weak c] data in
            guard let self, let c, var (_, cipher) = self.candidates[id] else { return }
            self.candidates[id] = nil
            guard let (header, _) = try? cipher.open(data), header["v"] as? Int == 1 else { c.close(); return }
            self.adopt(c, cipher, header)
        }
        let greet = { if let greeting { c.send(greeting) } }
        if let socket = c as? LinkSocket, role == .host { socket.onReady = greet } else { greet() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self, weak c] in
            guard let self, let c, self.candidates[id] != nil else { return }
            self.candidates[id] = nil
            c.close()
        }
    }

    private func adopt(_ c: LinkConnection, _ cipher: LinkCipher, _ hello: [String: Any]) {
        if let old = link { old.onClosed = nil; old.close() }
        endSync(keepAgreed: true)
        link = c
        self.cipher = cipher
        lastHeard = Date()
        lastPing = Date()
        peerName = String((hello["name"] as? String ?? "the other device").prefix(60))
        peerNative = native && hello["native"] as? Bool ?? false
        c.onActivity = { [weak self] in self?.lastHeard = Date() }
        c.onMessage = { [weak self] in self?.received($0) }
        c.onDrained = { [weak self] in self?.scheduleSync(after: 0.02) }
        c.onClosed = { [weak self] in self?.dropped() }
        status = .linked(peerName, over: c.label)
        bluetoothHost?.paused = true
        bluetoothGuest?.paused = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        beginSync()
    }

    private func dropped() {
        link?.onClosed = nil
        link?.close()
        link = nil
        cipher = nil
        endSync(keepAgreed: true)
        guard isOn else { return }
        status = .lost(peerName)
        bluetoothHost?.paused = false
        bluetoothGuest?.paused = false
        wifiPreferredUntil = .distantPast
        lastDial = .distantPast
    }

    // MARK: - Messages

    func send(_ header: [String: Any], body: Data = Data()) {
        guard let link, var c = cipher, let data = try? c.seal(header, body: body) else { return }
        cipher = c
        link.send(data)
    }

    private func received(_ data: Data) {
        guard var c = cipher else { return }
        guard let (header, body) = try? c.open(data), let type = header["t"] as? String else { dropped(); return }
        cipher = c
        lastHeard = Date()
        switch type {
        case "ping": send(["t": "pong"])
        case "pong": break
        case "bye":
            let name = peerName
            stop()
            status = .off
            editor?.showToast("\(name) ended the link")
        default: handle(LinkMessage(type: type, header: header, body: body))
        }
    }
}

struct LinkMessage {
    let type: String
    let header: [String: Any]
    let body: Data
    func id(_ key: String) -> UUID? { (header[key] as? String).flatMap(UUID.init(uuidString:)) }
    func int(_ key: String) -> Int? { (header[key] as? NSNumber)?.intValue }
    func double(_ key: String) -> Double? { (header[key] as? NSNumber)?.doubleValue }
    func string(_ key: String) -> String? { header[key] as? String }
}

/// A stroke the other side is drawing, shown until its layer update arrives.
struct LinkStroke {
    var page: UUID
    var layer: UUID
    var color: UIColor
    var width: CGFloat
    var erases: Bool
    var points: [(CGPoint, CGFloat)] = []
    var ended: Date?
}
