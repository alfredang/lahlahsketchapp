import CoreBluetooth
import Foundation
import Network

/// One connection to the other device. Delivers whole messages, in order, on the main queue.
@MainActor
protocol LinkConnection: AnyObject {
    var label: String { get }
    /// Bytes handed over and not sent yet.
    var pending: Int { get }
    /// What the other side may put in one Bluetooth packet (guest only).
    var mtu: Int? { get }
    var onMessage: ((Data) -> Void)? { get set }
    /// Bytes arrived (a long message may take a while to complete).
    var onActivity: (() -> Void)? { get set }
    var onDrained: (() -> Void)? { get set }
    var onClosed: (() -> Void)? { get set }
    func send(_ message: Data)
    func close()
}

// MARK: - Wi-Fi

/// A WebSocket, either accepted by `LinkServer` or opened by the guest.
@MainActor
final class LinkSocket: LinkConnection {
    let label = "Wi-Fi"
    private(set) var pending = 0
    var mtu: Int? { nil }
    var onMessage: ((Data) -> Void)?
    var onActivity: (() -> Void)?
    var onDrained: (() -> Void)?
    var onClosed: (() -> Void)?
    var onReady: (() -> Void)?
    private let connection: NWConnection
    private var closed = false

    static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 6
        tcp.enableKeepalive = true
        let p = NWParameters(tls: nil, tcp: tcp)
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = LinkPackets.maxMessage
        p.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        return p
    }

    init(_ connection: NWConnection) { self.connection = connection }

    /// "192.168.1.5:51234"
    convenience init?(address: String) {
        guard let url = URL(string: "ws://\(address)/link") else { return nil }
        self.init(NWConnection(to: .url(url), using: Self.parameters()))
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                switch state {
                case .ready:
                    self.onReady?()
                    self.receive()
                case .failed, .cancelled: self.finish()
                default: break   // .waiting: no route yet, the guest's own timeout decides
                }
            }
        }
        connection.start(queue: .main)
    }

    private func receive() {
        connection.receiveMessage { [weak self] data, context, _, error in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                if error != nil || meta?.opcode == .close { self.finish(); return }
                if let data, meta?.opcode == .binary {
                    self.onActivity?()
                    self.onMessage?(data)
                }
                if !self.closed { self.receive() }
            }
        }
    }

    func send(_ message: Data) {
        guard !closed else { return }
        pending += message.count
        let context = NWConnection.ContentContext(identifier: "link", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
        connection.send(content: message, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                self.pending -= message.count
                if error != nil { self.finish() } else if self.pending == 0 { self.onDrained?() }
            }
        })
    }

    func close() {
        guard !closed else { return }
        closed = true
        // Let what is queued (a `bye`) leave first.
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [connection] _ in
            connection.cancel()
        })
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        connection.cancel()
        onClosed?()
    }
}

/// The computer's side on the local network.
@MainActor
final class LinkServer {
    var onConnection: ((LinkSocket) -> Void)?
    private var listener: NWListener?

    /// The port, or nil when the network can't be used.
    func start() async -> UInt16? {
        guard let listener = try? NWListener(using: LinkSocket.parameters()) else { return nil }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] c in
            MainActor.assumeIsolated { self?.onConnection?(LinkSocket(c)) }
        }
        return await withCheckedContinuation { done in
            var waiting = true
            listener.stateUpdateHandler = { state in
                MainActor.assumeIsolated {
                    guard waiting else { return }
                    switch state {
                    case .ready: waiting = false; done.resume(returning: listener.port?.rawValue)
                    case .failed, .cancelled, .waiting: waiting = false; done.resume(returning: nil)
                    default: break
                    }
                }
            }
            listener.start(queue: .main)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    /// This computer's IPv4 addresses, Wi-Fi and Ethernet first.
    static func addresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var found: [(name: String, ip: String)] = []
        var next = list
        while let item = next {
            defer { next = item.pointee.ifa_next }
            let flags = Int32(item.pointee.ifa_flags)
            guard let addr = item.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, flags & IFF_POINTOPOINT == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            found.append((String(cString: item.pointee.ifa_name), String(cString: host)))
        }
        return found.filter { !$0.ip.hasPrefix("169.254") }
            .sorted { ($0.name.hasPrefix("en") ? 0 : 1, $0.name) < ($1.name.hasPrefix("en") ? 0 : 1, $1.name) }
            .map(\.ip)
    }
}

// MARK: - Bluetooth

enum LinkBluetooth {
    static let service = CBUUID(string: "7A1C0001-5B3E-4C0A-9D52-4C61684C6168")
    static let toGuest = CBUUID(string: "7A1C0002-5B3E-4C0A-9D52-4C61684C6168")
    static let toHost = CBUUID(string: "7A1C0003-5B3E-4C0A-9D52-4C61684C6168")
    static func name(_ code: String) -> String { "LL-\(code)" }
    /// Bluetooth may shorten a name to fit its packet.
    static func matches(_ advertised: String?, _ code: String) -> Bool {
        guard let advertised, advertised.count >= 6 else { return false }
        return name(code).hasPrefix(advertised)
    }
}

/// What the two Bluetooth ends share: packets out with back-pressure, packets in to messages.
@MainActor
final class LinkBluetoothPipe: LinkConnection {
    let label = "Bluetooth"
    private(set) var pending = 0
    private(set) var mtu: Int?
    /// Messages that come before anyone listens (Wi-Fi still has its head start) wait.
    var onMessage: ((Data) -> Void)? {
        didSet {
            while !early.isEmpty, let onMessage { onMessage(early.removeFirst()) }
        }
    }
    var onActivity: (() -> Void)?
    var onDrained: (() -> Void)?
    var onClosed: (() -> Void)?
    private var early: [Data] = []
    private var queue: [Data] = []
    private var at = 0
    private var joiner = LinkPackets.Joiner()
    private var closed = false
    private let packet: () -> Int
    /// Hands one packet to Bluetooth; false when its buffer is full.
    private let write: (Data) -> Bool
    private let hangUp: () -> Void

    init(mtu: Int?, packet: @escaping () -> Int, write: @escaping (Data) -> Bool, hangUp: @escaping () -> Void) {
        (self.mtu, self.packet, self.write, self.hangUp) = (mtu, packet, write, hangUp)
    }

    func send(_ message: Data) {
        guard !closed else { return }
        queue.append(contentsOf: LinkPackets.split(message, size: packet()))
        pending += message.count
        pump()
    }

    /// Send until the buffer is full; called again when it has room.
    func pump() {
        while at < queue.count {
            guard write(queue[at]) else { return }
            pending = max(0, pending - (queue[at].count - (queue[at].first == 1 ? 5 : 1)))
            at += 1
        }
        guard at > 0 else { return }
        queue.removeAll()
        at = 0
        pending = 0
        if !closed { onDrained?() }
    }

    func receive(_ data: Data) {
        guard !closed else { return }
        onActivity?()
        do {
            guard let message = try joiner.add(data) else { return }
            if let onMessage { onMessage(message) } else if early.count < 8 { early.append(message) }
        } catch { finish() }
    }

    func close() {
        guard !closed else { return }
        closed = true
        // A short goodbye still gets out.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [hangUp] in hangUp() }
    }

    func finish() {
        guard !closed else { return }
        closed = true
        hangUp()
        onClosed?()
    }
}

/// iPad / iPhone: advertises, and the computer connects.
@MainActor
final class LinkBluetoothGuest: NSObject {
    var onConnection: ((LinkBluetoothPipe) -> Void)?
    /// Bluetooth is off or not allowed.
    var onUnavailable: ((String) -> Void)?
    private var manager: CBPeripheralManager?
    private let code: String
    private var outbox: CBMutableCharacteristic?
    private var pipe: LinkBluetoothPipe?
    private var ready = false
    private var generation = 0
    /// Linked: no need to be found.
    var paused = false { didSet { if paused != oldValue { advertise() } } }

    init(code: String) { self.code = code }

    func start() { manager = CBPeripheralManager(delegate: self, queue: .main) }

    func stop() {
        let old = manager
        old?.stopAdvertising()
        old?.delegate = nil
        manager = nil
        pipe = nil
        // A goodbye may still be on its way out.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { old?.removeAllServices() }
    }

    private func advertise() {
        guard let manager, ready, manager.state == .poweredOn else { return }
        manager.stopAdvertising()
        guard !paused else { return }
        manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [LinkBluetooth.service],
                                  CBAdvertisementDataLocalNameKey: LinkBluetooth.name(code)])
    }

    /// Only the computer can end a Bluetooth connection: taking the service
    /// away tells it to, and putting it back lets it connect again.
    private func publish() {
        guard let manager, manager.state == .poweredOn else { return }
        ready = false
        let out = CBMutableCharacteristic(type: LinkBluetooth.toHost, properties: [.notify], value: nil, permissions: [.readable])
        let inbox = CBMutableCharacteristic(type: LinkBluetooth.toGuest, properties: [.write, .writeWithoutResponse],
                                            value: nil, permissions: [.writeable])
        outbox = out
        let service = CBMutableService(type: LinkBluetooth.service, primary: true)
        service.characteristics = [inbox, out]
        manager.removeAllServices()
        manager.add(service)
    }
}

extension LinkBluetoothGuest: @preconcurrency CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ m: CBPeripheralManager) {
        switch m.state {
        case .poweredOn: publish()
        case .poweredOff: pipe?.finish(); onUnavailable?("Bluetooth is off.")
        case .unauthorized: onUnavailable?("LahLah Sketch is not allowed to use Bluetooth. Turn it on in Settings.")
        default: break
        }
    }

    func peripheralManager(_ m: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard error == nil else { onUnavailable?("Bluetooth could not start."); return }
        ready = true
        advertise()
    }

    func peripheralManager(_ m: CBPeripheralManager, central: CBCentral, didSubscribeTo c: CBCharacteristic) {
        guard let outbox else { return }
        m.setDesiredConnectionLatency(.low, for: central)
        let old = pipe
        generation += 1
        let mine = generation
        let new = LinkBluetoothPipe(mtu: central.maximumUpdateValueLength,
                                    packet: { central.maximumUpdateValueLength },
                                    write: { [weak m] in m?.updateValue($0, for: outbox, onSubscribedCentrals: [central]) ?? false },
                                    hangUp: { [weak self] in
                                        guard let self, self.pipe != nil, self.generation == mine else { return }
                                        self.pipe = nil
                                        self.publish()
                                    })
        pipe = new
        old?.finish()
        onConnection?(new)
    }

    func peripheralManager(_ m: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom c: CBCharacteristic) {
        let old = pipe
        pipe = nil
        old?.finish()
    }

    func peripheralManagerIsReady(toUpdateSubscribers m: CBPeripheralManager) { pipe?.pump() }

    func peripheralManager(_ m: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for r in requests { if let v = r.value { pipe?.receive(v) } }
        if let first = requests.first { m.respond(to: first, withResult: .success) }
    }
}

/// Mac: looks for the iPad that scanned this code.
@MainActor
final class LinkBluetoothHost: NSObject {
    var onConnection: ((LinkBluetoothPipe) -> Void)?
    var onUnavailable: ((String) -> Void)?
    private var manager: CBCentralManager?
    private let code: String
    private var peripheral: CBPeripheral?
    private var inbox: CBCharacteristic?
    private var pipe: LinkBluetoothPipe?
    /// Linked: no need to look any more.
    var paused = false { didSet { if paused { manager?.stopScan() } else { scan() } } }

    init(code: String) { self.code = code }

    func start() { manager = CBCentralManager(delegate: self, queue: .main) }

    func stop() {
        let old = manager, p = peripheral
        old?.stopScan()
        old?.delegate = nil
        manager = nil
        peripheral = nil
        pipe = nil
        // A goodbye may still be on its way out.
        if let old, let p {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { old.cancelPeripheralConnection(p) }
        }
    }

    private func scan() {
        guard let manager, manager.state == .poweredOn, peripheral == nil, !paused else { return }
        manager.scanForPeripherals(withServices: [LinkBluetooth.service])
    }

    private func lost() {
        let old = pipe
        pipe = nil
        peripheral = nil
        inbox = nil
        old?.finish()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.scan() }
    }
}

extension LinkBluetoothHost: @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ m: CBCentralManager) {
        switch m.state {
        case .poweredOn: scan()
        case .poweredOff: lost(); onUnavailable?("Bluetooth is off.")
        case .unauthorized: onUnavailable?("LahLah Sketch is not allowed to use Bluetooth. Turn it on in System Settings, Privacy & Security, Bluetooth.")
        default: break
        }
    }

    func centralManager(_ m: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        guard peripheral == nil, LinkBluetooth.matches(advertisementData[CBAdvertisementDataLocalNameKey] as? String, code) else { return }
        m.stopScan()
        peripheral = p
        p.delegate = self
        m.connect(p)
    }

    func centralManager(_ m: CBCentralManager, didConnect p: CBPeripheral) { p.discoverServices([LinkBluetooth.service]) }
    func centralManager(_ m: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) { lost() }
    func centralManager(_ m: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) { lost() }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == LinkBluetooth.service }) else { manager?.cancelPeripheralConnection(p); return }
        p.discoverCharacteristics([LinkBluetooth.toGuest, LinkBluetooth.toHost], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        inbox = s.characteristics?.first { $0.uuid == LinkBluetooth.toGuest }
        guard inbox != nil, let out = s.characteristics?.first(where: { $0.uuid == LinkBluetooth.toHost }) else {
            manager?.cancelPeripheralConnection(p)
            return
        }
        p.setNotifyValue(true, for: out)
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard error == nil, c.isNotifying, let inbox else { manager?.cancelPeripheralConnection(p); return }
        let new = LinkBluetoothPipe(mtu: nil,
                                    packet: { p.maximumWriteValueLength(for: .withoutResponse) },
                                    write: {
                                        guard p.canSendWriteWithoutResponse else { return false }
                                        p.writeValue($0, for: inbox, type: .withoutResponse)
                                        return true
                                    },
                                    hangUp: { [weak self, weak p] in
                                        if let p { self?.manager?.cancelPeripheralConnection(p) }
                                    })
        pipe = new
        onConnection?(new)
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        if let v = c.value { pipe?.receive(v) }
    }

    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) { pipe?.pump() }
    func peripheral(_ p: CBPeripheral, didModifyServices invalidated: [CBService]) {
        if invalidated.contains(where: { $0.uuid == LinkBluetooth.service }) { manager?.cancelPeripheralConnection(p) }
    }
}
