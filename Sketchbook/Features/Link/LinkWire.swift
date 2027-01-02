import CryptoKit
import Foundation

/// What the QR code on the computer carries (docs/LINK-PROTOCOL.md).
struct LinkInvite: Equatable {
    var code: String
    var key: Data
    /// "192.168.1.5:51234" of the computer, possibly none.
    var hosts: [String]
    var name: String

    static let page = "https://alfredang.github.io/sketchbook-cast/"
    private static let alphabet = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")

    static func make(hosts: [String], name: String) -> LinkInvite {
        LinkInvite(code: String((0..<6).map { _ in alphabet.randomElement()! }),
                   key: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) },
                   hosts: hosts, name: name)
    }

    var url: String {
        var c = URLComponents(string: Self.page)!
        c.queryItems = [.init(name: "link", value: "1"), .init(name: "c", value: code),
                        .init(name: "k", value: Self.base64url(key)),
                        .init(name: "h", value: hosts.joined(separator: ",")), .init(name: "n", value: name)]
        return c.string ?? Self.page
    }

    init(code: String, key: Data, hosts: [String], name: String) {
        (self.code, self.key, self.hosts, self.name) = (code, key, hosts, name)
    }

    /// nil when the text is not a link QR code.
    init?(_ text: String) {
        guard let items = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines))?.queryItems else { return nil }
        func value(_ name: String) -> String { items.first { $0.name == name }?.value ?? "" }
        guard value("link") == "1", let key = Self.data(base64url: value("k")), key.count == 32 else { return nil }
        let code = value("c")
        guard code.count == 6, code.allSatisfy({ Self.alphabet.contains($0) }) else { return nil }
        let hosts = value("h").split(separator: ",").map(String.init).filter(Self.isLocalAddress)
        self.init(code: code, key: key, hosts: Array(hosts.prefix(6)), name: String(value("n").prefix(60)))
    }

    /// Only a numeric IPv4 address and a port: a QR code must not send the app to some server by name.
    private static func isLocalAddress(_ text: String) -> Bool {
        let parts = text.split(separator: ":")
        guard parts.count == 2, let port = UInt16(parts[1]), port > 0 else { return false }
        let bytes = parts[0].split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard bytes.count == 4 else { return false }
        switch (bytes[0], bytes[1]) {
        case (10, _), (192, 168), (169, 254), (127, _): return true
        case (172, 16...31), (100, 64...127): return true
        default: return false
        }
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func data(base64url text: String) -> Data? {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }
}

enum LinkRole: String { case host = "H", guest = "G" }

enum LinkError: Error { case badMessage, replay, unexpected }

/// Seals and opens the messages of ONE connection.
struct LinkCipher {
    let key: SymmetricKey
    let role: LinkRole
    /// Ours, sent in our `hello`; the peer's, from its `hello`.
    let nonce: String
    private(set) var peerNonce: String?
    private var sent = 0
    private var received = 0

    init(key: Data, role: LinkRole) {
        self.key = SymmetricKey(data: key)
        self.role = role
        nonce = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    mutating func seal(_ header: [String: Any], body: Data = Data()) throws -> Data {
        sent += 1
        var header = header
        header["i"] = sent
        let json = try JSONSerialization.data(withJSONObject: header)
        var plain = Data(capacity: 4 + json.count + body.count)
        withUnsafeBytes(of: UInt32(json.count).bigEndian) { plain.append(contentsOf: $0) }
        plain.append(json)
        plain.append(body)
        let hello = header["t"] as? String == "hello"
        guard hello || peerNonce != nil else { throw LinkError.unexpected }
        let aad = role.rawValue + (hello ? "" : peerNonce!)
        guard let box = try AES.GCM.seal(plain, using: key, authenticating: Data(aad.utf8)).combined else {
            throw LinkError.badMessage
        }
        return box
    }

    /// The first message must be the peer's `hello`.
    mutating func open(_ data: Data) throws -> (header: [String: Any], body: Data) {
        let peer: LinkRole = role == .host ? .guest : .host
        let first = peerNonce == nil
        let aad = peer.rawValue + (first ? "" : nonce)
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: Data(aad.utf8))
        guard plain.count >= 4 else { throw LinkError.badMessage }
        let size = plain.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard size <= plain.count - 4 else { throw LinkError.badMessage }
        let start = plain.startIndex + 4
        guard let header = try JSONSerialization.jsonObject(with: plain[start..<start + size]) as? [String: Any],
              let type = header["t"] as? String, let i = header["i"] as? Int else { throw LinkError.badMessage }
        guard i > received else { throw LinkError.replay }
        received = i
        if first {
            guard type == "hello", let n = header["nonce"] as? String, n.count == 32 else { throw LinkError.unexpected }
            peerNonce = n
        } else if type == "hello" { throw LinkError.unexpected }
        return (header, Data(plain[(start + size)...]))
    }
}

/// Cuts messages into Bluetooth packets and puts them back together.
enum LinkPackets {
    static let maxMessage = 96 * 1024 * 1024

    static func split(_ message: Data, size: Int) -> [Data] {
        let size = max(20, size)
        var out: [Data] = []
        var head = Data([1])
        withUnsafeBytes(of: UInt32(message.count).bigEndian) { head.append(contentsOf: $0) }
        let first = min(message.count, size - head.count)
        out.append(head + message.prefix(first))
        var at = first
        while at < message.count {
            let n = min(size - 1, message.count - at)
            out.append(Data([0]) + message[message.startIndex + at ..< message.startIndex + at + n])
            at += n
        }
        return out
    }

    struct Joiner {
        private var buffer = Data()
        private var total = 0

        /// A whole message once its last packet is in.
        mutating func add(_ packet: Data) throws -> Data? {
            guard let flag = packet.first else { return nil }
            if flag == 1 {
                guard packet.count >= 5 else { throw LinkError.badMessage }
                total = packet.dropFirst().prefix(4).reduce(0) { $0 << 8 | Int($1) }
                guard total > 0, total <= LinkPackets.maxMessage else { throw LinkError.badMessage }
                buffer = Data(packet.dropFirst(5))
            } else {
                guard total > 0 else { throw LinkError.badMessage }
                buffer.append(packet.dropFirst())
            }
            guard buffer.count >= total else { return nil }
            guard buffer.count == total else { throw LinkError.badMessage }
            defer { buffer = Data(); total = 0 }
            return buffer
        }
    }
}

extension Data {
    /// Raw deflate (the same bytes as `zlib.deflateRawSync` on Windows).
    var deflated: Data? { try? (self as NSData).compressed(using: .zlib) as Data }
    var inflated: Data? { try? (self as NSData).decompressed(using: .zlib) as Data }
}
