#if DEBUG
import Foundation

/// Takes the simulator link's byte stream apart: `[kind u8][length u16][bytes]`, repeated, little-endian.
/// Kind 1 is one Bluetooth notification, kind 2 a command as JSON.
struct ADASLinkFrames {
    enum Message: Equatable { case packet(Data), command(Data) }
    private var rest: [UInt8] = []

    /// The messages that are complete now. The rest waits for more bytes.
    mutating func take(_ data: Data) -> [Message] {
        rest += [UInt8](data)
        var at = 0, out: [Message] = []
        while rest.count - at >= 3 {
            let length = Int(rest[at + 1]) | Int(rest[at + 2]) << 8
            guard rest.count - at - 3 >= length else { break }
            let bytes = Data(rest[(at + 3)..<(at + 3 + length)])
            switch rest[at] {
            // As on the Bluetooth side, a longer packet isn't one of ours.
            case 1 where length <= 180: out.append(.packet(bytes))
            case 2: out.append(.command(bytes))
            default: break
            }
            at += 3 + length
        }
        rest.removeFirst(at)
        return out
    }
}
#endif
