import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto // the tests also run on Linux
#endif

/// Opens the encrypted envelope (`SPAE` v1) around the packets. Only a phone that is paired with the comma can.
///
/// The comma makes a new stream key each time its plugin starts, and sends it to every paired phone locked with that phone's own pairing key.
/// Nothing here ever reports an error to the Bluetooth connection: a packet that doesn't open is dropped.
struct ADASStreamOpener {
    static let dataLength = 180
    static let keyLength = 70
    private static let info = Data("starpilot-spad-v1/wrap".utf8)

    private struct Session {
        let id: Data
        let key: SymmetricKey
        var highest: UInt32?
    }

    private var pairingKey: SymmetricKey?
    private var session: Session?
    private var retired: Set<Data> = []
    private var lastDigest: Data?
    /// When data packets started to arrive with no key that opens them.
    private var unreadableSince: Double?

    /// The pairing key of the current, verified connection, or nil when there is none.
    /// With the same key again, after a reconnect, the session and its highest counter still hold, so nothing old can be played back.
    mutating func use(pairingKey key: SymmetricKey?) {
        unreadableSince = nil
        pairingKey = key
        guard let key else { return }
        let digest = key.withUnsafeBytes { Data(SHA256.hash(data: Data($0))) }
        guard digest != lastDigest else { return }
        lastDigest = digest
        session = nil
        retired = []
    }

    /// True after 10 s of packets that this phone can't read. It then has to be paired again.
    func needsPairing(at now: Double) -> Bool { unreadableSince.map { now - $0 > 10 } ?? false }

    /// The `SPAD` packet inside, or nil for a key packet and for anything that doesn't verify.
    mutating func open(_ packet: Data, at now: Double) -> Data? {
        let packet = Data(packet) // starts at index 0
        guard let pairingKey, packet.count >= 6, packet.prefix(4) == Data("SPAE".utf8), packet[4] == 1 else { return nil }
        switch packet[5] {
        case 1 where packet.count == Self.dataLength:
            guard let current = session, packet[6..<10] == current.id.prefix(4) else {
                if unreadableSince == nil { unreadableSince = now }
                return nil
            }
            let counter = (0..<4).reduce(UInt32(0)) { $0 | UInt32(packet[10 + $1]) << (8 * UInt32($1)) }
            if let highest = current.highest, counter <= highest { return nil }
            guard let nonce = try? AES.GCM.Nonce(data: Data(packet[6..<14]) + Data(count: 4)),
                  let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: packet[14..<164], tag: packet[164..<180]),
                  let plain = try? AES.GCM.open(box, using: current.key, authenticating: packet[0..<14]) else { return nil }
            session?.highest = counter
            unreadableSince = nil
            return plain
        case 2 where packet.count == Self.keyLength:
            let id = Data(packet[6..<22])
            guard id != session?.id, !retired.contains(id) else { return nil }
            let wrap = HKDF<SHA256>.deriveKey(inputKeyMaterial: pairingKey, salt: id, info: Self.info, outputByteCount: 32)
            guard let nonce = try? AES.GCM.Nonce(data: Data(count: 12)),
                  let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: packet[22..<54], tag: packet[54..<70]),
                  let key = try? AES.GCM.open(box, using: wrap, authenticating: packet[0..<22]), key.count == 32 else { return nil }
            if let old = session?.id { retired.insert(old) }
            session = Session(id: id, key: SymmetricKey(data: key))
            unreadableSince = nil
            return nil
        default:
            return nil
        }
    }
}
